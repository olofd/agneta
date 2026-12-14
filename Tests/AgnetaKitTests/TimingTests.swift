// Tests that hold Agneta to a wall-clock bound: a starved task pool, a bounded wait, a request that must end.
//
// Their bounds measure Agneta, so CI runs them on their own after the rest (ci.yml: --skip TimingTests, then
// --filter TimingTests), one at a time: inside the full suite, GitHub's 3-core runners were busy with hundreds of
// parallel tests and stretched 0.1 s sleeps past 10 s, failing them for the suite's load rather than Agneta's.
// Locally a plain `swift test` runs them with everything else.
import Foundation
import Testing

@testable import AgnetaKit

@Suite(.serialized) struct TimingTests {
    /// The token challenge has a 15-second deadline. Parallel CI load can delay even loopback beyond it.
    @Test func grantCommandRequiresAListenerThatKnowsTheToken() async throws {
        let listener = try LocalHTTPServer(port: 0) { request in
            #expect(request.headers["authorization"] == nil)
            #expect(request.body.isEmpty)
            return .init(status: 200)
        }
        defer { listener.stop() }
        try await listener.start()
        let url = try #require(GrantCommand.endpoint("http://127.0.0.1:\(listener.port)/mcp"))
        let result = try await GrantCommand.call(GrantCommand.parse("requests", []), url: url, token: "agd_dev_test")
        #expect(result.isError)
    }

    /// A long line arriving in small chunks is scanned once: each push looks only at the bytes it brought.
    /// (Rescanning the whole buffer per 64 KB chunk took 32 MB to ~9 s, quadratic in the line's length.) Judged by
    /// growth, not a wall clock, so a slow machine can't fail it: eight times the line takes about eight times as
    /// long, while a rescan would take sixty-four. The best of three runs each, and a limit far from both, so a busy
    /// runner's noise can't decide it (one CI run measured 10.5x at four times the line, against a limit of 8). Here
    /// rather than with the line tests: inside the parallel suite a loaded runner measured 25x (0.10.0's CI).
    @Test func aLongLineIsFramedInLinearTime() throws {
        let chunk = Data(repeating: UInt8(ascii: "x"), count: 64 << 10)
        func frame(chunks: Int) throws -> Duration {
            var splitter = LineSplitter(limit: 128 << 20)
            let started = ContinuousClock.now
            for _ in 0..<chunks { #expect(try splitter.push(chunk).isEmpty) }
            let lines = try splitter.push(Data("y\nz\r\n".utf8))
            #expect(lines.map(\.count) == [chunks * (64 << 10) + 1, 1] && lines.first?.last == UInt8(ascii: "y"))
            return ContinuousClock.now - started
        }
        func best(chunks: Int) throws -> Duration { try (0..<3).map { _ in try frame(chunks: chunks) }.min()! }
        let small = try best(chunks: 64), large = try best(chunks: 512)
        #expect(large < small * 24, "framing 32 MB took \(large), 4 MB \(small): more than linear growth")
        #expect(large < .seconds(20))
    }

    /// `uniqueItems` on a 100 000-item array is checked in linear time, and names the first duplicate. Here rather
    /// than with the schema tests: inside the parallel suite a loaded Intel runner took 5.6 s (0.10.0's CI).
    @Test func uniqueItemsStaysLinearOnLongArrays() throws {
        let schema = try ResultSchema.compile(
            ["type": "object", "properties": ["xs": ["type": "array", "uniqueItems": true]]])
        var items: [JSONValue] = (0..<100_000).map { .int(Int64($0)) }
        let started = ContinuousClock.now
        #expect(schema.validate(["xs": .array(items)]).isEmpty)
        items.append(.double(5.0))
        #expect(
            schema.validate(["xs": .array(items)]).first?.message
                == "items 5 and 100000 are the same; every item must be different")
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    /// More engines than the task pool has threads stop reading their stdin mid-write; Agneta keeps running,
    /// and the stuck writes fail once the engines go.
    @Test func stalledEnginesDontFreezeAgneta() async throws {
        let count = ProcessInfo.processInfo.activeProcessorCount + 2
        var children: [ChildProcess] = []
        for _ in 0..<count {
            children.append(try ChildProcess(executable: "/bin/sleep", arguments: ["30"], environment: [:]))
        }
        defer { for child in children { kill(child.pid, SIGKILL) } }
        let payload = Data(repeating: 0x41, count: 512 << 10) // well past a pipe's 64 KB
        let failures = Counter()
        let writes = children.map { child in
            let writer = LineWriter(child.stdin)
            return Task.detached { do { try await writer.write(payload) } catch { failures.add() } }
        }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(100))
        // A starved pool never wakes the sleep at all; a busy CI runner has stretched it to 2.9 s.
        #expect(ContinuousClock.now - start < .seconds(10), "the task pool is starved")
        for child in children { kill(child.pid, SIGKILL) }
        for write in writes { await write.value }
        #expect(failures.value == count)
    }

    /// Closing waits at most the bound: work that would take 30 s gives up at the 0.2 s bound. Judged against 10 s, far
    /// from both, since a busy CI runner has stretched the 0.2 s to 2.5 s.
    @Test func boundedWorkGivesUp() async {
        let started = ContinuousClock.now
        await Router.bounded(seconds: 0.2) { try? await Task.sleep(for: .seconds(30)) }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    /// An error that isn't a well-formed JSON-RPC error (no message, a string code) was dropped as malformed, so the
    /// request it answered waited forever: a turn, or a permission request to an app, stuck until the connection
    /// closed. It's an error all the same, and now ends the request as one.
    @Test func aMalformedErrorStillEndsTheRequest() async throws {
        // A usable integer code is kept (the router acts on -32000, sign-in required); otherwise an internal error.
        for (error, code) in [
            (#"{"code":-32000}"#, -32000), (#"{"code":"E1","message":"failed"}"#, RPCError.internalError),
            (#""failed""#, RPCError.internalError), (#"null"#, RPCError.internalError)
        ] {
            let parsed = try RPCMessage.parse(Data(#"{"jsonrpc":"2.0","id":4,"error":\#(error)}"#.utf8))
            guard case .response(.int(4), .failure(let failure)) = parsed else {
                Issue.record("\(error): \(parsed)"); continue
            }
            #expect(failure.code == code, "\(error)")
        }

        let (lines, input) = AsyncThrowingStream<Data, Error>.makeStream()
        let peer = RPCPeer { data in
            guard let id = try? RPCMessage.parse(data), case .request(let rid, _, _) = id else { return }
            input.yield(Data(#"{"jsonrpc":"2.0","id":\#(rid.description),"error":{"code":-32000}}"#.utf8))
        }
        Task { await peer.run(lines) }
        let outcome = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                do { _ = try await peer.request("session/prompt"); return "answered" } catch let error as RPCError {
                    return "error \(error.code)"
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5)); return "hung"
            }
            let first = try await group.next() ?? "none"
            group.cancelAll()
            return first
        }
        #expect(outcome == "error -32000")
        input.finish()
    }
}
