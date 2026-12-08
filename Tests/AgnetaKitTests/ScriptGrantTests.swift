import Foundation
import Testing

@testable import AgnetaKit

/// Developer script grants (`agneta/scriptGrant`, Agneta Dev only): given without the approval window to a script whose
/// process works in (or runs a script from) a checkout the user listed, no wider than that checkout's entry, ending with
/// the process, a revoke, the checkout's removal or the lifetime. The kernel's answers are replaced by `Kernel`.
@Suite(.serialized) struct ScriptGrantTests {
    typealias Stack = RouterContractTests.Stack

    /// What the kernel says, as a test sets it: who holds the connection, where it works, its arguments, its exit.
    final class Kernel: @unchecked Sendable {
        private let lock = NSLock()
        var holder: pid_t = getpid()
        var cwd: String?
        var arguments: [String] = ["node"]
        private var exits: [pid_t: [@Sendable () -> Void]] = [:]
        func set(_ change: (Kernel) -> Void) { lock.withLock { change(self) } }
        func exit(_ pid: pid_t) { for handler in lock.withLock({ exits.removeValue(forKey: pid) ?? [] }) { handler() } }

        func lookup(lifetime: Duration = .seconds(86_400)) -> ScriptGrantLookup {
            ScriptGrantLookup(
                connection: { [self] _, _ in lock.withLock { [holder] } },
                workingDirectory: { [self] _ in lock.withLock { cwd } },
                arguments: { [self] _ in lock.withLock { arguments } },
                watchExit: { [self] pid, handler in
                    lock.withLock { exits[pid, default: []].append(handler) }
                    return {}
                }, lifetime: lifetime)
        }
    }

    struct Setup {
        let stack: Stack
        let kernel: Kernel
        let repo: URL
        let asked: Recorder
        func request(
            checkout: URL? = nil, script: String? = nil, pid: pid_t = getpid(), folders: [URL]? = nil,
            sandbox: String = "developer"
        ) -> JSONValue {
            [
                "name": "Example (development)", "kind": "developer-script",
                "checkout": .string((checkout ?? repo).path(percentEncoded: false)),
                "script": script.map(JSONValue.string) ?? .null, "pid": .int(Int64(pid)),
                "scope": [
                    "tools": "workspace", "sandbox": .string(sandbox), "providers": "all", "engines": "all",
                    "folders": .array((folders ?? [repo]).map { .string($0.path(percentEncoded: false)) })
                ]
            ]
        }
        /// A connection that asks for the grant and initializes with its token.
        func granted(_ params: JSONValue? = nil) async throws -> (AppClient, JSONValue) {
            let app = AppClient(port: stack.port)
            let reply = try await app.request("agneta/scriptGrant", params ?? request())
            let token = try #require(reply["token"]?.stringValue)
            _ = try await app.request(
                "initialize",
                ["protocolVersion": 1, "clientCapabilities": [:], "_meta": ["agneta": ["token": .string(token)]]])
            return (app, reply)
        }
        func refusal(_ params: JSONValue) async throws -> RPCError {
            let app = AppClient(port: stack.port)
            defer { app.close() }
            do {
                _ = try await app.request("agneta/scriptGrant", params)
            } catch let error as RPCError {
                return error
            }
            throw RPCError(code: 0, message: "granted")
        }
    }

    static func setup(port: UInt16, developerAccess: Bool = true, lifetime: Duration = .seconds(86_400)) async throws
        -> Setup
    {
        let asked = Recorder()
        let stack = try await Stack.start(
            port: port, appWorkspaces: true,
            approve: { _ in
                asked.add("approval window")
                return nil
            })
        let repo = stack.root.appending(path: "repo", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: repo.appending(path: "work/trees/one"), withIntermediateDirectories: true)
        let kernel = Kernel()
        kernel.set { $0.cwd = repo.appending(path: "work/trees/one").path(percentEncoded: false) }
        await stack.router.setDeveloperCheckouts(
            [DeveloperCheckout(path: repo.realFileURL.path(percentEncoded: false), developerAccess: developerAccess)],
            lookup: kernel.lookup(lifetime: lifetime))
        return Setup(stack: stack, kernel: kernel, repo: repo.realFileURL, asked: asked)
    }

    @Test func theReleasedAgnetaDoesntOfferIt() async throws {
        let stack = try await Stack.start(port: 47740)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        do {
            _ = try await app.request("agneta/scriptGrant", ["kind": "developer-script"])
            Issue.record("must be unknown")
        } catch let error as RPCError {
            #expect(error.code == RPCError.methodNotFound)
        }
    }

    @Test func aListedCheckoutsScriptGetsAccessWithoutAsking() async throws {
        let setup = try await Self.setup(port: 47741)
        defer { setup.stack.stop() }
        let events = Recorder()
        await setup.stack.router.observe { event in
            if case .scriptGrantStarted(let grant) = event { events.add("started \(grant.pid)") }
        }
        // A worktree inside the listed checkout counts as part of it.
        let worktree = setup.repo.appending(path: "work/trees/one", directoryHint: .isDirectory)
        let (app, reply) = try await setup.granted(setup.request(checkout: worktree))
        defer { app.close() }
        #expect(reply["remembered"]?.boolValue == false)
        // Only the kinds this Agneta has no provider of are unmet: everything else asked for was given.
        #expect(
            reply["unmet"]?.arrayValue?.allSatisfy { $0["reason"]?.stringValue == "not connected in Agneta" } == true)
        let grant = try #require(reply["grant"])
        #expect(grant["id"]?.stringValue?.hasPrefix("sg_") == true)
        #expect(grant["checkout"]?.stringValue == worktree.path(percentEncoded: false))
        #expect(grant["expiresAt"]?.stringValue != nil)
        let scope = try #require(reply["access"]?["scope"])
        #expect(scope["sandbox"]?.stringValue == "developer" && scope["tools"]?.stringValue == "workspace")
        #expect(reply["access"]?["providers"]?.arrayValue?.count == 2)
        #expect(setup.asked.all.isEmpty)
        #expect(events.all == ["started \(getpid())"])
        // A task under it says so in its trace's first record, and is shown as the script's.
        let shown = Recorder()
        await setup.stack.router.observe { event in if case .sessionStarted(let info) = event { shown.add(info.app) } }
        let task = try await app.request(
            "session/new",
            [
                "cwd": .string(setup.repo.path(percentEncoded: false)), "mcpServers": [],
                "_meta": [
                    SessionPolicy.key: ["tools": "app-only", "approval": "never-ask"],
                    "agneta": ["account": "brokered"]
                ]
            ])
        let id = try #require(task["sessionId"]?.stringValue)
        let meta = try await setup.stack.meta(id)
        #expect(meta["grant"]?["kind"]?.stringValue == "auto-accepted-script")
        #expect(meta["grant"]?["id"]?.stringValue == grant["id"]?.stringValue)
        #expect(meta["grant"]?["checkout"]?.stringValue == worktree.path(percentEncoded: false))
        #expect(meta["app"]?["grant"]?.stringValue == grant["appGrant"]?.stringValue)
        #expect(shown.all == ["Example (development), developer script"])
        #expect(await setup.stack.router.scriptGrantList().first?.tasks == 1)
        // The token never reaches the trace.
        let text = try setup.stack.traces.text(of: id)
        #expect(!text.contains(try #require(reply["token"]?.stringValue)))
    }

    @Test func eachConditionRefusesInOneSentenceWithoutAsking() async throws {
        let setup = try await Self.setup(port: 47742)
        defer { setup.stack.stop() }
        let elsewhere = setup.stack.root.appending(path: "work", directoryHint: .isDirectory).realFileURL
        var error = try await setup.refusal(setup.request(checkout: elsewhere, folders: [elsewhere]))
        #expect(error.code == -32002)
        #expect(error.message.contains("only for checkouts in Settings → Developer"))
        error = try await setup.refusal(setup.request(pid: 1))
        #expect(error.code == -32002 && error.message.contains("isn't held by process 1"))
        setup.kernel.set { $0.cwd = elsewhere.path(percentEncoded: false) }
        error = try await setup.refusal(setup.request())
        #expect(error.code == -32002 && error.message.contains("isn't running from"))
        // A script inside the checkout counts only when the process runs it.
        let script = setup.repo.appending(path: "tool.ts").path(percentEncoded: false)
        error = try await setup.refusal(setup.request(script: script))
        #expect(error.message.contains("isn't running from"))
        setup.kernel.set { $0.arguments = ["node", script] }
        let (app, _) = try await setup.granted(setup.request(script: script))
        app.close()
        setup.kernel.set { $0.cwd = setup.repo.path(percentEncoded: false) }
        error = try await setup.refusal(setup.request(folders: [setup.repo, elsewhere]))
        #expect(error.code == -32002 && error.message.contains("is outside"))
        // A malformed request is invalid, not refused.
        error = try await setup.refusal(["name": "x", "kind": "app"])
        #expect(error.code == RPCError.invalidParams)
        #expect(setup.asked.all.isEmpty)
    }

    @Test func itEndsWithTheProcessARevokeOrItsLifetime() async throws {
        let setup = try await Self.setup(port: 47743, lifetime: .milliseconds(600))
        defer { setup.stack.stop() }
        func initializeFails(_ token: String) async throws -> Bool {
            let again = AppClient(port: setup.stack.port)
            defer { again.close() }
            do {
                _ = try await again.request(
                    "initialize",
                    ["protocolVersion": 1, "clientCapabilities": [:], "_meta": ["agneta": ["token": .string(token)]]])
                return false
            } catch let error as RPCError { return error.code == -32001 }
        }
        // The process exits: its token stops working, its connection closes.
        let (first, reply) = try await setup.granted()
        let token = try #require(reply["token"]?.stringValue)
        #expect(try await !initializeFails(token))
        setup.kernel.exit(getpid())
        for _ in 0..<50 where !first.isClosed { try await Task.sleep(for: .milliseconds(20)) }
        #expect(first.isClosed)
        #expect(try await initializeFails(token))
        // A day (here, its short lifetime) passes.
        let (third, last) = try await setup.granted()
        defer { third.close() }
        try await Task.sleep(for: .milliseconds(900))
        #expect(try await initializeFails(try #require(last["token"]?.stringValue)))
        #expect(await setup.stack.router.scriptGrantList().isEmpty)
        // Revoked in Settings (last: a revoked process is refused from then on).
        let (second, again) = try await setup.granted()
        defer { second.close() }
        await setup.stack.router.endScriptGrant(try #require(again["grant"]?["id"]?.stringValue), .revoked)
        #expect(try await initializeFails(try #require(again["token"]?.stringValue)))
    }

    /// A script grant's token is its process's: another process that reads it (an Agneta task the script started, a
    /// process elsewhere) can't connect with it; one the script started itself can.
    @Test func aScriptGrantsTokenWorksOnlyFromItsOwnProcesses() async throws {
        let setup = try await Self.setup(port: 47752)
        defer { setup.stack.stop() }
        let (first, reply) = try await setup.granted()
        defer { first.close() }
        let token = try #require(reply["token"]?.stringValue)
        func initializes(heldBy holder: pid_t) async throws -> Bool {
            setup.kernel.set { $0.holder = holder }
            let again = AppClient(port: setup.stack.port)
            defer { again.close() }
            do {
                _ = try await again.request(
                    "initialize",
                    ["protocolVersion": 1, "clientCapabilities": [:], "_meta": ["agneta": ["token": .string(token)]]])
                return true
            } catch let error as RPCError where error.code == -32001 { return false }
        }
        #expect(try await !initializes(heldBy: getppid()), "a process the script didn't start connected with its token")
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["10"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        #expect(try await initializes(heldBy: child.processIdentifier), "the script's own child was refused")
        #expect(try await initializes(heldBy: getpid()))
    }

    @Test func scriptsOfOneCheckoutShareItsGrantButNotTheirTokens() async throws {
        let setup = try await Self.setup(port: 47744)
        defer { setup.stack.stop() }
        let (one, first) = try await setup.granted()
        defer { one.close() }
        let (two, second) = try await setup.granted()
        defer { two.close() }
        #expect(first["grant"]?["appGrant"] == second["grant"]?["appGrant"])
        #expect(first["grant"]?["id"] != second["grant"]?["id"])
        #expect(first["access"]?["workspace"] == second["access"]?["workspace"])
        await setup.stack.router.endScriptGrant(try #require(first["grant"]?["id"]?.stringValue), .revoked)
        for _ in 0..<50 where !one.isClosed { try await Task.sleep(for: .milliseconds(20)) }
        #expect(one.isClosed && !two.isClosed)
        let access = try await two.request("agneta/access", [:])
        #expect(access["scope"]?["sandbox"]?.stringValue == "developer")
        // A script's grant never asks for more.
        do {
            _ = try await two.request("agneta/requestAccess", ["scope": ["providers": ["claude"]]])
            Issue.record("must be refused")
        } catch let error as RPCError {
            #expect(error.code == -32002)
        }
        // Removing the checkout ends the rest.
        await setup.stack.router.setDeveloperCheckouts([])
        for _ in 0..<50 where !two.isClosed { try await Task.sleep(for: .milliseconds(20)) }
        #expect(two.isClosed)
        #expect(setup.asked.all.isEmpty)
    }

    @Test func developerAccessOffKeepsItContained() async throws {
        let setup = try await Self.setup(port: 47745, developerAccess: false)
        defer { setup.stack.stop() }
        let (app, reply) = try await setup.granted()
        defer { app.close() }
        #expect(reply["access"]?["scope"]?["sandbox"]?.stringValue == "contained")
        let unmet = reply["unmet"]?.arrayValue ?? []
        #expect(unmet.contains { $0["sandbox"]?.stringValue == "developer" })
    }

    /// The hole a cold review found: an agent inside an Agneta task (always sandboxed, and its children inherit it) that
    /// `cd`s into a listed checkout and asks for itself. The kernel's own answer refuses it; the same script outside a
    /// sandbox is granted, so the refusal is the sandbox's. The profile is the one the end-to-end test used.
    @Test(.enabled(if: Self.node != nil, "needs node on PATH")) func aSandboxedRequesterIsRefused() async throws {
        let setup = try await Self.setup(port: 47748)
        defer { setup.stack.stop() }
        await setup.stack.router.setDeveloperCheckouts(
            [DeveloperCheckout(path: setup.repo.path(percentEncoded: false))], lookup: .system)
        let profile = """
            (version 1)
            (deny default)
            (allow process-exec process-fork)
            (allow file-read*)
            (allow file-write* (literal "/dev/null") (literal "/dev/stdout") (literal "/dev/stderr") (regex #"^/dev/tty"))
            (allow sysctl-read)
            (allow mach-lookup)
            (allow ipc-posix-shm)
            (allow signal (target self))
            (allow network-outbound (remote ip "localhost:*"))
            (allow network-bind network-inbound (local ip "localhost:*"))
            (allow system-socket)
            """
        let script = """
            const ws = new WebSocket('ws://127.0.0.1:\(setup.stack.port)/acp');
            ws.onopen = () => ws.send(JSON.stringify({jsonrpc: '2.0', id: 1, method: 'agneta/scriptGrant', params: {
              name: 'Probe', kind: 'developer-script', checkout: process.cwd(), script: null, pid: process.pid,
              scope: {tools: 'workspace', folders: [process.cwd()]}}}));
            ws.onmessage = (event) => { console.log(event.data); process.exit(0); };
            ws.onerror = () => { console.log('socket error'); process.exit(1); };
            setTimeout(() => process.exit(2), 10000);
            """
        func ask(sandboxed: Bool) throws -> JSONValue {
            let process = Process()
            let node = try #require(Self.node)
            process.executableURL = URL(filePath: sandboxed ? "/usr/bin/sandbox-exec" : node)
            process.arguments = (sandboxed ? ["-p", profile, node] : []) + ["-e", script]
            process.currentDirectoryURL = setup.repo
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return try JSONCoding.decode(Data(text.utf8))
        }
        let granted = try ask(sandboxed: false)
        #expect(granted["result"]?["token"]?.stringValue != nil, "\(granted)")
        let refused = try ask(sandboxed: true)
        #expect(refused["error"]?["code"]?.intValue == -32002, "\(refused)")
        #expect(refused["error"]?["message"]?.stringValue?.contains("runs in a sandbox") == true)
    }

    static let node: String? = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        .map { "\($0)/node" }.first { FileManager.default.isExecutableFile(atPath: $0) }

    @Test func aRevokedProcessIsRefusedWhileItLives() async throws {
        let setup = try await Self.setup(port: 47749)
        defer { setup.stack.stop() }
        let (app, reply) = try await setup.granted()
        app.close()
        await setup.stack.router.endScriptGrant(try #require(reply["grant"]?["id"]?.stringValue), .revoked)
        let error = try await setup.refusal(setup.request())
        #expect(error.code == -32002 && error.message.contains("revoked"))
    }

    @Test func boundsNestingAndEnds() async throws {
        let setup = try await Self.setup(port: 47750)
        defer { setup.stack.stop() }
        // The innermost listed checkout's terms win.
        let inner = setup.repo.appending(path: "work", directoryHint: .isDirectory)
        await setup.stack.router.setDeveloperCheckouts([
            DeveloperCheckout(path: setup.repo.path(percentEncoded: false)),
            DeveloperCheckout(path: inner.path(percentEncoded: false), developerAccess: false)
        ])
        let (nested, reply) = try await setup.granted(setup.request(checkout: inner, folders: [inner]))
        nested.close()
        #expect(reply["access"]?["scope"]?["sandbox"]?.stringValue == "contained")
        // Toolchains aren't grant folders (developer access reads them already); the refusal says what to do.
        let cargo = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cargo")
        let error = try await setup.refusal(setup.request(folders: [setup.repo, cargo]))
        #expect(error.message.contains("add it to this checkout in Settings → Developer"))
        // A process holds a few grants at most.
        await setup.stack.router.setDeveloperCheckouts([DeveloperCheckout(path: setup.repo.path(percentEncoded: false))]
        )
        var clients: [AppClient] = []
        for _ in 0..<Router.grantsPerProcess { clients.append(try await setup.granted().0) }
        let capped = try await setup.refusal(setup.request())
        #expect(capped.message.contains("already holds"))
        // Its process exits: its tasks stop by the grant's end, not by the user.
        let session = try await clients[0].request(
            "session/new",
            [
                "cwd": .string(setup.repo.path(percentEncoded: false)), "mcpServers": [],
                "_meta": [
                    SessionPolicy.key: ["tools": "app-only", "approval": "never-ask"], "agneta": ["account": "brokered"]
                ]
            ])
        #expect(session["sessionId"] != nil)
        setup.kernel.exit(getpid())
        // Up to 5 s: a loaded runner took more than 1 s to deliver the stop (8 December).
        for _ in 0..<250 where clients[0].notifications("agneta/sessionStopped").isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        let stopped = try #require(clients[0].notifications("agneta/sessionStopped").first)
        #expect(stopped["stoppedBy"]?.stringValue == "grant")
        #expect(stopped["reason"]?.stringValue?.contains("process exited") == true)
        clients.forEach { $0.close() }
        // Removing the checkout takes its workspace too.
        let grantID = DeveloperCheckout(path: setup.repo.path(percentEncoded: false)).grantID
        let workspace = setup.stack.root.appending(path: "apps/\(grantID)")
        #expect(FileManager.default.fileExists(atPath: workspace.path(percentEncoded: false)))
        await setup.stack.router.setDeveloperCheckouts([])
        #expect(!FileManager.default.fileExists(atPath: workspace.path(percentEncoded: false)))
    }

    @Test func theKernelIsAskedOnlySoOften() async throws {
        let setup = try await Self.setup(port: 47751)
        defer { setup.stack.stop() }
        var refusals: [String] = []
        for _ in 0..<(Router.scansPerTenSeconds + 1) {
            refusals.append((try await setup.refusal(setup.request(pid: 1))).message)
        }
        #expect(refusals.last?.contains("try again in a few seconds") == true)
        #expect(refusals.dropLast().allSatisfy { $0.contains("isn't held by process 1") })
    }

    @Test func aSandboxedProcessIsSeenAsOne() throws {
        func spawn(_ sandboxed: Bool) throws -> Process {
            let process = Process()
            process.executableURL = URL(filePath: sandboxed ? "/usr/bin/sandbox-exec" : "/bin/sleep")
            process.arguments = (sandboxed ? ["-p", "(version 1)(allow default)", "/bin/sleep"] : []) + ["5"]
            try process.run()
            return process
        }
        let plain = try spawn(false), boxed = try spawn(true)
        defer {
            plain.terminate()
            boxed.terminate()
            plain.waitUntilExit()
            boxed.waitUntilExit()
        }
        usleep(200_000) // sandbox-exec applies the profile, then runs sleep in its place
        #expect(ProcessFacts.isSandboxed(plain.processIdentifier) == false)
        #expect(ProcessFacts.isSandboxed(boxed.processIdentifier) == true)
        #expect(ProcessFacts.isSandboxed(getpid()) == false)
    }

    @Test func checkoutsAreSavedAndCheckedAsFolders() throws {
        let saved = DeveloperCheckout.encode([DeveloperCheckout(path: "/tmp/x", folders: ["/tmp/y"])])
        #expect(DeveloperCheckout.decode(saved).first?.folders == ["/tmp/y"])
        #expect(DeveloperCheckout.decode("not json").isEmpty)
        let context = PolicyContext(userHome: FileManager.default.homeDirectoryForCurrentUser, agnetaRoots: [])
        if case .success = DeveloperCheckout.folder(FileManager.default.homeDirectoryForCurrentUser, context: context) {
            Issue.record("the home folder can't be a checkout")
        }
        #expect(DeveloperCheckout(path: "/a").grantID == DeveloperCheckout(path: "/a").grantID)
        #expect(DeveloperCheckout(path: "/a").grantID != DeveloperCheckout(path: "/b").grantID)
    }

    @Test func anExitIsSeenOnceWhenTheProcessEnds() async throws {
        let sleeper = Process()
        sleeper.executableURL = URL(filePath: "/bin/sleep")
        sleeper.arguments = ["0.3"]
        try sleeper.run()
        let seen = Recorder()
        let stop = ProcessFacts.watchExit(sleeper.processIdentifier) { seen.add("exit") }
        defer { stop() }
        #expect(seen.all.isEmpty)
        sleeper.waitUntilExit()
        for _ in 0..<50 where seen.all.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(seen.all == ["exit"])
        // A process already gone is reported at once.
        let gone = Recorder()
        let stopGone = ProcessFacts.watchExit(sleeper.processIdentifier) { gone.add("exit") }
        stopGone()
        #expect(gone.all == ["exit"])
    }

    @Test func processFactsReadThisProcess() throws {
        let cwd = try #require(ProcessFacts.workingDirectory(of: getpid()))
        #expect(URL(filePath: cwd).realFileURL == URL(filePath: FileManager.default.currentDirectoryPath).realFileURL)
        let arguments = try #require(ProcessFacts.arguments(of: getpid()))
        #expect(arguments.count == CommandLine.arguments.count)
        #expect(arguments.dropFirst().elementsEqual(CommandLine.arguments.dropFirst()))
    }
}
