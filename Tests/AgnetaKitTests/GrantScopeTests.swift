// What a user allows an app at pairing, and every session held to it: tools, folders, "Allow Once", the saved
// grant, and the app's identity on reconnect.
import Foundation
import Testing

@testable import AgnetaKit

@Suite struct GrantScopeTests {
    let home = FileManager.default.homeDirectoryForCurrentUser
    var context: PolicyContext {
        PolicyContext(userHome: home, agnetaRoots: [home.appending(path: "Library/Application Support/Agneta")])
    }

    @Test func aScopeIsParsedStrictly() throws {
        let none = try GrantScope.requested(nil, context: context, known: ["claude-code", "codex", "goose", "opencode"])
        #expect(none.tools == .appOnly && none.folders.isEmpty)
        let asked = try GrantScope.requested(
            ["tools": "workspace", "folders": ["/tmp/project"]], context: context, known: [])
        #expect(
            asked.tools == .workspace
                && asked.folders.map { $0.path(percentEncoded: false).hasSuffix("/tmp/project/") } == [true])
        for bad: JSONValue in [
            ["tools": "everything"], ["folders": "/tmp"], ["folders": [.string(home.path(percentEncoded: false))]],
            ["folders": [.string(home.appending(path: ".ssh").path(percentEncoded: false))]], ["extra": true],
            "workspace"
        ] {
            #expect(throws: PolicyRejection.self, "\(bad)") {
                _ = try GrantScope.requested(bad, context: context, known: [])
            }
        }
    }

    /// No folder an app asks for may reach Agneta's own working places: every app's workspace and build caches, and
    /// Agneta's items in the temp folder (engines' temp folders, the broker's socket). Granted, they would let a session
    /// work in another app's workspace or plant files in its build caches, and developer access would allow them back
    /// past the rule that keeps them out. Elsewhere in the temp folder is fine.
    @Test func aScopeCantReachAgnetasWorkingPlaces() throws {
        let workspaces = FileManager.default.temporaryDirectory.appending(
            path: "scope-\(UUID().uuidString.prefix(8)) Workspaces", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workspaces, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspaces) }
        let context = PolicyContext(userHome: home, agnetaRoots: [], appWorkspaces: workspaces)
        let temp = FileManager.default.temporaryDirectory
        for folder in [
            workspaces, workspaces.appending(path: "another-app"), workspaces.appending(path: ".build-caches/g1"),
            temp, temp.appending(path: "agneta-e1234abcd"), temp.deletingLastPathComponent(),
            // Not made yet, so not resolved to the case it would have: the disk ignores case, and so does the check.
            temp.appending(path: "AGNETA-E1234ABCD/sub"),
            URL(filePath: workspaces.path(percentEncoded: false).uppercased())
        ] {
            #expect(throws: PolicyRejection.self, "\(folder.path(percentEncoded: false))") {
                _ = try GrantScope.requested(
                    ["folders": [.string(folder.path(percentEncoded: false))]], context: context, known: [])
            }
        }
        let project = temp.appending(path: "a-project", directoryHint: .isDirectory)
        let fine = try GrantScope.requested(
            ["folders": [.string(project.path(percentEncoded: false))]], context: context, known: [])
        #expect(fine.folders.count == 1)
    }

    @Test func aSessionMustFitItsGrant() throws {
        // As pairing stores it: resolved (/tmp is /private/tmp), and never resolved again.
        let grant = Router.Grant(app: "App", accounts: ["a"], tools: .read, folders: ["/private/tmp/allowed"])
        func policy(_ tools: String, cwd: String, readable: [String] = []) throws -> SessionPolicy {
            try SessionPolicy.parse(
                ["tools": .string(tools), "readable": .array(readable.map(JSONValue.string))], cwd: cwd,
                context: context)
        }
        #expect(GrantScope.check(try policy("read", cwd: "/tmp/allowed/project"), against: grant) == nil)
        #expect(GrantScope.check(try policy("workspace", cwd: "/tmp/allowed"), against: grant)?.field == "tools")
        #expect(GrantScope.check(try policy("app-only", cwd: "/tmp/elsewhere"), against: grant)?.field == "cwd")
        #expect(
            GrantScope.check(try policy("read", cwd: "/tmp/allowed", readable: ["/tmp/elsewhere"]), against: grant)?
                .field == "readable")
        // A prefix isn't containment: /tmp/allowed-not is outside /tmp/allowed.
        #expect(GrantScope.check(try policy("read", cwd: "/tmp/allowed-not"), against: grant)?.field == "cwd")
    }

    @Test func aVerifiedGrantChecksWhoReconnects() {
        let grant = Router.Grant(
            app: "App", identifier: "com.example.app", team: "TEAM1", verified: true, accounts: ["a"])
        let same = PeerIdentity(
            pid: 1, path: nil, identifier: "com.example.app", team: "TEAM1", valid: true, trusted: true)
        #expect(GrantScope.identityMatches(grant, same))
        var adHoc = same
        adHoc.trusted = false
        #expect(!GrantScope.identityMatches(grant, adHoc))
        var otherTeam = same
        otherTeam.team = "TEAM2"
        #expect(!GrantScope.identityMatches(grant, otherTeam))
        var otherApp = same
        otherApp.identifier = "com.example.other"
        #expect(!GrantScope.identityMatches(grant, otherApp))
        #expect(!GrantScope.identityMatches(grant, nil))
        #expect(GrantScope.identityMatches(Router.Grant(app: "Unsigned", accounts: ["a"]), nil)) // nothing verified to compare
    }
}

extension RouterContractTests {
    /// No scope asked: app-only tools, and only in the app's own workspace, which Agneta reports.
    @Test func aDefaultGrantIsAppOnlyInTheAppsOwnWorkspace() async throws {
        let stack = try await Stack.start(port: 47612, appWorkspaces: true)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Plain", scope: .null)
        let initialized = try await app.request(
            "initialize",
            [
                "protocolVersion": 1, "clientCapabilities": [:],
                "_meta": ["agneta": ["token": .string(try #require(app.token))]]
            ])
        let workspace = try #require(initialized["_meta"]?["agneta"]?["access"]?["workspace"]?.stringValue)
        #expect(FileManager.default.fileExists(atPath: workspace))
        func newSession(_ cwd: String, tools: String?) async throws -> JSONValue {
            var meta: [String: JSONValue] = ["agneta": ["account": "brokered"]]
            if let tools { meta[SessionPolicy.key] = ["tools": .string(tools)] }
            return try await app.request("session/new", ["cwd": .string(cwd), "mcpServers": [], "_meta": .object(meta)])
        }
        _ = try await newSession(workspace, tools: "app-only")
        _ = try await newSession(workspace, tools: nil) // no policy: the grant's tools, not workspace
        for (cwd, tools, field) in [
            (workspace, "workspace", "tools"),
            (stack.root.appending(path: "work").path(percentEncoded: false), "app-only", "cwd")
        ] {
            do {
                _ = try await newSession(cwd, tools: tools)
                Issue.record("\(field) beyond the grant was let through")
            } catch let error as RPCError {
                #expect(
                    error.code == RPCError.invalidParams
                        && error.data?["agneta"]?["unenforceable"]?.arrayValue?.first?.stringValue == field)
            }
        }
    }

    /// "Allow Once" works for the connection that paired, only while it lasts, and is never saved.
    @Test func allowOnceEndsWithItsConnection() async throws {
        let saved = Recorder()
        let stack = try await Stack.start(
            port: 47613, commit: { _, grant, _ in saved.add(grant.app) },
            approve: { _ in Router.PairingAnswer(accounts: ["brokered"], remember: false) })
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        try await app.pairAndInitialize("Once")
        _ = try await stack.session(app, account: "brokered")
        let token = try #require(app.token)
        let other = AppClient(port: stack.port)
        defer { other.close() }
        await #expect(throws: RPCError.self) {
            _ = try await other.request(
                "initialize",
                ["protocolVersion": 1, "clientCapabilities": [:], "_meta": ["agneta": ["token": .string(token)]]])
        }
        app.close()
        try await Task.sleep(for: .milliseconds(200))
        let later = AppClient(port: stack.port)
        defer { later.close() }
        await #expect(throws: RPCError.self) {
            _ = try await later.request(
                "initialize",
                ["protocolVersion": 1, "clientCapabilities": [:], "_meta": ["agneta": ["token": .string(token)]]])
        }
        #expect(saved.all.isEmpty)
    }

    /// A grant that can't be saved isn't handed out: the token would work until the next launch and then fail.
    @Test func aGrantThatCantBeSavedIsntGiven() async throws {
        struct DiskFull: Error {}
        let stack = try await Stack.start(port: 47614, commit: { _, _, _ in throw DiskFull() })
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        await #expect(throws: RPCError.self) { try await app.pairAndInitialize("Unsaved") }
    }
}

/// A signature verifies an app only when it's an app bundle's own program: a signed runtime (nodejs.org's `node`,
/// python.org's Python.app, Electron.app running an app in development) is the same for every script it runs, so two
/// apps on it would share one "verified" identity, and with it each other's grant.
@Test func onlyAnAppBundlesOwnProgramIsVerified() {
    let example = "/Applications/Example.app/Contents/MacOS/Example"
    #expect(PeerIdentity.isAnApp(identifier: "com.example.app", path: example))
    #expect(
        PeerIdentity.isAnApp(
            identifier: "com.example.app.helper",
            path: "/Applications/Example.app/Contents/Frameworks/Example Helper.app/Contents/MacOS/Example Helper"))
    #expect(!PeerIdentity.isAnApp(identifier: "node", path: "/usr/local/bin/node"))
    #expect(
        !PeerIdentity.isAnApp(
            identifier: "com.github.Electron",
            path: "/Users/u/app/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron"))
    #expect(
        !PeerIdentity.isAnApp(
            identifier: "org.python.python",
            path: "/Library/Frameworks/Python.framework/Versions/3.13/Resources/Python.app/Contents/MacOS/Python"))
    #expect(!PeerIdentity.isAnApp(identifier: nil, path: example))
    #expect(!PeerIdentity.isAnApp(identifier: "com.example.app", path: nil))
}
