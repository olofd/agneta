import Foundation
import Testing

@testable import AgnetaKit

/// A Claude plan's login, renewed outside the sandbox (ClaudeCodeSignIn.renew, EngineSupervisor.renewLogin): Claude
/// Code inside an engine's sandbox can't save a renewed login, so a login that ran out failed every request while
/// Agneta showed the account as ready.
@Suite struct PlanLoginTests {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-login-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL

    /// A stand-in for the user's Claude Code: answers `-p /usage` as `script` says, and counts its runs.
    func fakeClaude(_ script: String) throws -> (cli: URL, runs: URL, account: SubscriptionAccount) {
        let bin = root.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appending(path: "claude"), runs = root.appending(path: "runs")
        try Data(
            """
            #!/bin/bash
            echo "$*|$CLAUDE_CONFIG_DIR|$HOME" >> '\(runs.path(percentEncoded: false))'
            \(script)
            """.utf8
        ).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path(percentEncoded: false))
        let home = root.appending(path: "Accounts/claude", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return (cli, runs, SubscriptionAccount(route: .claudeCode, home: home, claudeCode: cli))
    }

    func runs(_ file: URL) -> [String] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Claude Code's own words (2.1.330): only a login that ran out for good needs the user.
    @Test func classifiesClaudeCodesWords() {
        #expect(
            ClaudeCodeSignIn.classify("Login expired · Please run /login")
                == .signedOut("Login expired · Please run /login"))
        #expect(ClaudeCodeSignIn.classify("OAuth token revoked · Please run /login") != .unknown(""))
        if case .signedOut = ClaudeCodeSignIn.classify(
            "Failed to authenticate: this login reached its time limit and cannot be renewed.")
        {
        } else {
            Issue.record("a login past its time limit needs signing in")
        }
        // Saving failed (a locked keychain): its words name `claude auth login`, but signing in wouldn't help.
        let keychain =
            "Failed to refresh OAuth token: can't save to the Keychain. If locked, run `security unlock-keychain`. "
            + "If sandboxed, use `claude setup-token`. Otherwise, retry, then `claude auth login`"
        #expect(ClaudeCodeSignIn.classify(keychain) == .unknown(keychain))
        #expect(ClaudeCodeSignIn.classify("") == .unknown("Claude Code said nothing"))
    }

    /// Runs Claude Code itself, outside any sandbox, as the account's sign-in does: no model call, no session kept.
    @Test func renewsThroughClaudeCode() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = try fakeClaude(#"echo '{"is_error":false,"num_turns":0,"result":"usage"}'"#)
        let login = ClaudeCodeSignIn(cli: fake.cli, configDirectory: fake.account.claudeConfig)
        #expect(await login.renew() == .current)
        let run = try #require(runs(fake.runs).first)
        #expect(run.hasPrefix("-p /usage --output-format json --no-session-persistence --strict-mcp-config --tools"))
        #expect(run.contains("|\(ClaudeCodeSignIn.configPath(fake.account.claudeConfig))|"))
    }

    @Test func reportsASignedOutLoginAndAnUnknownOne() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let signedOut = try fakeClaude(
            #"echo '{"is_error":true,"result":"Login expired · Please run /login"}'; exit 1"#)
        let login = ClaudeCodeSignIn(cli: signedOut.cli, configDirectory: signedOut.account.claudeConfig)
        #expect(await login.renew() == .signedOut("Login expired · Please run /login"))
        try Data("#!/bin/bash\necho 'network down' >&2; exit 1\n".utf8).write(to: signedOut.cli)
        #expect(await login.renew() == .unknown("network down"))
    }

    @Test func aClaudeCodeThatHangsIsStopped() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        // Stopped, not waited out: well under the hang's minute. The bound leaves room for a busy runner, where the
        // 500 ms watchdog and the 3 s grace came back after 12.5 s (GitHub's 3-core Intel, 29 November 2026).
        let fake = try fakeClaude("sleep 60")
        let login = ClaudeCodeSignIn(cli: fake.cli, configDirectory: fake.account.claudeConfig)
        let started = ContinuousClock.now
        guard case .unknown = await login.renew(timeout: .milliseconds(500)) else {
            Issue.record("a timeout concludes nothing")
            return
        }
        #expect(ContinuousClock.now - started < .seconds(30))
    }

    /// Before an engine starts the login is renewed, at most once per interval; every renewal is reported, and a
    /// signed-out one stops the engine from starting with the error the router names the account by.
    @Test func theSupervisorRenewsBeforeEnginesAndReports() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = try fakeClaude(#"echo '{"is_error":false}'"#)
        let supervisor = EngineSupervisor(
            .init(shellTool: URL(filePath: "/usr/bin/true"), root: root.appending(path: "agneta")),
            accounts: [
                "plan": ProviderSetup(kind: .claudeCode, subscription: fake.account),
                "key": ProviderSetup(kind: .anthropic, apiKey: "k")
            ])
        let events = LoginBox<[(String, ClaudeCodeSignIn.Renewal)]>([])
        supervisor.onLogin { account, renewal, _ in events.mutate { $0.append((account, renewal)) } }
        #expect(await supervisor.renewLogin("plan", force: false) == .current)
        #expect(await supervisor.renewLogin("plan", force: false) == .current)
        #expect(runs(fake.runs).count == 1)
        #expect(await supervisor.renewLogin("plan", force: true) == .current)
        #expect(runs(fake.runs).count == 2)
        #expect(await supervisor.renewLogin("key", force: true) == nil)
        #expect(await supervisor.renewSignIn(account: "plan"))
        #expect(events.value.map(\.0) == ["plan", "plan", "plan"])
        try Data("#!/bin/bash\necho '{\"is_error\":true,\"result\":\"Please run /login\"}'\n".utf8).write(to: fake.cli)
        #expect(await supervisor.renewSignIn(account: "plan") == false)
        #expect(events.value.last?.1 == .signedOut("Please run /login"))
        // Signed out, nothing is remembered as current: the next engine asks again.
        #expect(await supervisor.renewLogin("plan", force: false) == .signedOut("Please run /login"))
    }

    /// The login is renewed before the engine starts, which takes seconds: an account signed out meanwhile gets no
    /// engine (one would start with its sign-in, writing into a folder being deleted).
    @Test func anAccountRemovedWhileItsLoginRenewsGetsNoEngine() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = try fakeClaude(#"sleep 1; echo '{"is_error":false}'"#)
        let supervisor = EngineSupervisor(
            .init(shellTool: URL(filePath: "/usr/bin/true"), root: root.appending(path: "agneta")),
            accounts: ["plan": ProviderSetup(kind: .claudeCode, subscription: fake.account)])
        let workspace = root.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let policy = try SessionPolicy.parse(
            ["tools": "app-only"], cwd: workspace.path(percentEncoded: false),
            context: PolicyContext(userHome: FileManager.default.homeDirectoryForCurrentUser, agnetaRoots: []))
        let opening = Task {
            try await supervisor.open(
                account: "plan", engine: SharedProbeAdapter(), policy: policy, mcpPorts: [], key: nil, session: nil)
        }
        try await Task.sleep(for: .milliseconds(300))
        await supervisor.remove(account: "plan")
        do {
            _ = try await opening.value
            Issue.record("an engine was handed out for a removed account")
        } catch let error as RPCError {
            // Refused before any engine started, not one started and then thrown away.
            #expect(error.code == RPCError.invalidParams, "\(error.message)")
        }
        #expect(await supervisor.processCount == 0)
        await supervisor.stopAll()
    }

    /// The router: Claude Code's words for a login that ran out name the account; a renewal that failed only to save
    /// (inside the sandbox) is renewed outside instead.
    @Test func theRouterTellsTheTwoApart() {
        #expect(Router.isAuthRequired(RPCError(code: -32603, message: "Login expired · Please run /login")))
        #expect(Router.isAuthRequired(RPCError(code: -32603, message: "OAuth token revoked · Please run /login")))
        let save = RPCError(
            code: -32603,
            message:
                "Failed to refresh OAuth token: can't save to the Keychain. If locked, run `security unlock-keychain`.")
        #expect(!Router.isAuthRequired(save))
        #expect(Router.isRenewalFailure(save))
        #expect(
            Router.isRenewalFailure(
                RPCError(code: -32603, message: "Could not refresh your login: can't save to the Keychain")))
        #expect(!Router.isRenewalFailure(RPCError(code: -32603, message: "The engine stopped")))
    }
}

final class LoginBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}
