// The diagnostics MCP server over real HTTP on loopback (docs/DIAGNOSTICS.md, D3).
import Foundation
import Testing

@testable import AgnetaKit

@Test func aStoppedListenerCannotStartLaterAndItsReplacementCanBind() async throws {
    let abandoned = try LocalHTTPServer(port: 0) { _ in .init(status: 200) }
    abandoned.stop()
    await #expect(throws: CancellationError.self) { try await abandoned.start() }
    await abandoned.waitUntilStopped()

    let listener = try LocalHTTPServer(port: 0) { _ in .init(status: 200) }
    try await listener.start()
    let port = listener.port
    listener.stop()
    await listener.waitUntilStopped()
    #expect(!listener.isListening)
    let replacement = try LocalHTTPServer(port: port) { _ in .init(status: 200) }
    defer { replacement.stop() }
    try await replacement.start()
    #expect(replacement.isListening)
}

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

@Suite(.serialized) struct DiagnosticsMCPTests {
    struct Reply { var status: Int; var body: JSONValue? }

    static func post(_ port: UInt16, _ body: JSONValue, token: String? = "agd_test", origin: String? = nil) async throws
        -> Reply
    {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        request.httpBody = try JSONCoding.encode(body)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return Reply(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: try? JSONCoding.decode(data))
    }

    static func call(_ port: UInt16, _ tool: String, _ arguments: JSONValue) async throws -> (
        text: String, isError: Bool
    ) {
        let reply = try await post(
            port,
            [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": .string(tool), "arguments": arguments]
            ])
        let result = reply.body?["result"]
        return (
            result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "", result?["isError"]?.boolValue == true
        )
    }

    @Test func toolsReadTracesWithTheTokenOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-dmcp-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let traces = Traces(folder: root.appending(path: "Traces", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: traces.folder, withIntermediateDirectories: true)
        // A finished task (seq numbers as a real trace has them) and one still running.
        let finished = TraceSummaryTests.records.enumerated().map { index, record in
            record.setting("seq", to: .int(Int64(index + 1))).setting("turn", to: 1)
        }
        try TraceExport.write(finished, to: traces.file(for: "s_finished"), redactContent: false)
        let running = traces.open(task: "s_running", lease: "acct/x", engineSession: "e")
        running.writer.record("meta", ["app": ["name": "Example App"], "engine": ["key": "acct/x", "dedicated": true]])
        running.writer.flush()

        let port: UInt16 = 47481
        let log = OperationalLog(folder: root.appending(path: "Logs", directoryHint: .isDirectory))
        log.log("start", ["port": 1])
        log.error("server-unavailable", ["port": 2])
        let server = DiagnosticsMCP(traces: traces, root: root, tokens: ["agd_test"], log: log)
        try await server.start(port: port)
        defer { server.stop() }

        #expect(
            try await Self.post(port, ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], token: nil).status == 401)
        #expect(
            try await Self.post(port, ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], token: "wrong").status == 401
        )
        #expect(
            try await Self.post(
                port, ["jsonrpc": "2.0", "id": 1, "method": "tools/list"], origin: "https://example.com"
            ).status == 403)

        let initialized = try await Self.post(
            port, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        #expect(initialized.body?["result"]?["serverInfo"]?["name"]?.stringValue == "agneta-diagnostics")
        #expect(try await Self.post(port, ["jsonrpc": "2.0", "method": "notifications/initialized"]).status == 202)
        let tools = try await Self.post(port, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        #expect(tools.body?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }.count == 8)

        let list = try await Self.call(port, "list_tasks", [:])
        #expect(list.text.contains("s_finished") && list.text.contains("s_running"))
        let summary = try await Self.call(port, "task_summary", ["task": "s_fin"])
        #expect(summary.text.contains("app/echo: 2×, 1 failed") && summary.text.contains("ended"))
        let failed = try await Self.call(port, "tool_calls", ["task": "s_fin", "errors_only": true])
        #expect(failed.text.contains("c2") && !failed.text.contains("c1 "))
        let echo = try await Self.call(port, "tool_calls", ["task": "s_fin", "name": "app/echo", "json": true])
        #expect(try JSONCoding.decode(Data(echo.text.utf8)).arrayValue?.count == 2)
        let models = try await Self.call(port, "model_calls", ["task": "s_fin"])
        #expect(models.text.contains("in 100 out 10") && models.text.contains("compaction"))
        #expect(try await Self.call(port, "task_summary", ["task": "s_"]).isError) // ambiguous prefix
        #expect(try await Self.call(port, "task_summary", ["task": "../x"]).isError)
        let errors = try await Self.call(port, "agneta_log", ["errors_only": true])
        #expect(errors.text.contains("server-unavailable") && !errors.text.contains(#""event":"start""#))

        // tail waits for new records of a running task.
        let waiting = Task { try await Self.call(port, "tail", ["task": "s_running", "after": 1, "wait_ms": 5000]) }
        try await Task.sleep(for: .milliseconds(400))
        running.writer.record("event", ["kind": "tool-call", "call": "c1", "tool": "render"])
        running.writer.flush()
        let tail = try await waiting.value
        let page = try JSONCoding.decode(Data(tail.text.utf8))
        #expect(page["records"]?.arrayValue?.first?["tool"]?.stringValue == "render")
        #expect(page["complete"]?.boolValue == false)
        traces.close(task: "s_running")
    }

    /// Agneta Dev's grant control, as a host gives it: what the tools read, and the answers they got.
    final class Desk: @unchecked Sendable {
        private let lock = NSLock()
        var allowed = false
        var waiting: [WaitingRequest] = []
        var answered: [(UUID, Bool, Bool?)] = []

        var control: GrantControl {
            GrantControl(
                grants: {
                    var grant = Router.Grant(
                        id: "g1", app: "Example App", verified: true, accounts: ["acct-1"], engines: .only(["goose"]),
                        tools: .workspace, folders: ["/tmp/project"], remembered: true, sandbox: .developer)
                    grant.identifier = "com.example.app"
                    return [
                        GrantFacts(Router.GrantInForce(grant: grant, connections: 2)) {
                            ProviderFacts(id: $0, label: "Work", kind: "claude")
                        }
                    ]
                },
                requests: { [self] in lock.withLock { waiting } },
                answersAllowed: { [self] in lock.withLock { allowed } },
                answer: { [self] id, allow, remember in
                    lock.withLock {
                        answered.append((id, allow, remember))
                        let request = waiting.first { $0.id == id }!
                        waiting.removeAll { $0.id == id }
                        return .success(
                            RequestAnswer(
                                id: id, kind: request.kind, app: request.app, allowed: allow,
                                remember: remember ?? request.remember, providers: request.providers,
                                engines: request.engines, sandbox: request.sandbox))
                    }
                })
        }
    }

    /// The grant tools exist only where the host gives a control (Agneta Dev); reads work with the token alone, and
    /// answers only once the developer's setting is on, through the host's own answer.
    @Test func grantToolsOnlyInDevelopmentAndAnswerOnlyWhenAllowed() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-dmcp-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let traces = Traces(folder: root.appending(path: "Traces", directoryHint: .isDirectory))

        // A release build: no control, no tools.
        let release = DiagnosticsMCP(traces: traces, root: root, tokens: ["agd_test"])
        try await release.start(port: 47482)
        defer { release.stop() }
        let releaseTools = try await Self.post(47482, ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let releaseNames = releaseTools.body?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        #expect(releaseNames?.count == 8 && releaseNames?.contains("list_grants") == false)
        #expect(try await Self.call(47482, "list_requests", [:]).isError)
        #expect(try await Self.call(47482, "answer_request", ["id": "A", "allow": true]).isError)

        // Agneta Dev.
        let desk = Desk()
        let asked = Date(timeIntervalSince1970: 1_000)
        let request = WaitingRequest(
            id: UUID(uuidString: "A1B2C3D4-0000-0000-0000-000000000001")!, kind: .pairing, app: "Example App",
            identifier: nil, verified: false, code: "123456", asks: ["tools workspace"],
            providers: [ProviderFacts(id: "acct-1", label: "Work", kind: "claude")], engines: .all,
            sandbox: .developer, remember: true, asked: asked)
        desk.waiting = [request]
        let server = DiagnosticsMCP(
            traces: traces, root: root, tokens: ["agd_test"], grantControl: desk.control,
            developerToolsToken: "agd_dev_tools")
        server.now = { asked.addingTimeInterval(42) }
        try await server.start(port: 47483)
        defer { server.stop() }
        let tools = try await Self.post(47483, ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let names = tools.body?["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
        #expect(names.count == 11 && names.contains("answer_request"))

        let grants = try JSONCoding.decode(Data(try await Self.call(47483, "list_grants", ["json": true]).text.utf8))
        let grant = grants.arrayValue?.first
        #expect(grant?["app"]?.stringValue == "Example App" && grant?["connections"]?.intValue == 2)
        #expect(grant?["providers"]?.arrayValue?.first?["label"]?.stringValue == "Work")
        #expect(grant?["engines"]?.arrayValue == ["goose"] && grant?["sandbox"]?.stringValue == "developer")
        #expect(!(try await Self.call(47483, "list_grants", [:]).text.lowercased().contains("token")))
        let listed = try await Self.call(47483, "list_requests", [:])
        #expect(listed.text.contains("code 123456") && listed.text.contains("waited 42 s"))
        let requests = try JSONCoding.decode(
            Data(try await Self.call(47483, "list_requests", ["json": true]).text.utf8))
        #expect(requests.arrayValue?.first?["waitedSeconds"]?.intValue == 42)
        #expect(requests.arrayValue?.first?["ticked"]?["remember"]?.boolValue == true)

        // agneta-diag's grant commands, with the developer tools' token beside the user's.
        let url = URL(string: "http://127.0.0.1:47483/mcp")!
        let viaCommand = try await GrantCommand.call(
            GrantCommand.parse("requests", []), url: url, token: "agd_dev_tools")
        #expect(!viaCommand.isError && viaCommand.text.contains("code 123456"))
        #expect(try await GrantCommand.call(GrantCommand.parse("grants", []), url: url, token: "agd_wrong").isError)

        // The setting off: refused, saying how to turn it on, and the host was never asked.
        let refused = try await Self.call(47483, "answer_request", ["id": "a1b2", "allow": true])
        #expect(refused.isError && refused.text == GrantControl.off.reason && desk.answered.isEmpty)

        // On: answered by a prefix of the id, as the host answers it.
        desk.allowed = true
        #expect(try await Self.call(47483, "answer_request", ["id": "FFFF", "allow": true]).isError)
        let answer = try await Self.call(47483, "answer_request", ["id": "a1b2", "allow": true])
        #expect(!answer.isError && answer.text.hasPrefix("Developer tools approved the request from Example App"))
        #expect(answer.text.contains("list_grants to check effective access"))
        #expect(desk.answered.count == 1 && desk.answered[0].0 == request.id && desk.answered[0].2 == nil)
        #expect(try await Self.call(47483, "list_requests", [:]).text == "No approval requests waiting.")
    }
}
