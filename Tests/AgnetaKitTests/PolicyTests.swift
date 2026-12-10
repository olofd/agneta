import Foundation
import Testing

@testable import AgnetaKit

@Suite struct PolicyTests {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-policy-\(UUID().uuidString)", directoryHint: .isDirectory)
    var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
    var context: PolicyContext {
        PolicyContext(userHome: home, agnetaRoots: [home.appending(path: "Library/Application Support/Agneta")])
    }

    init() throws {
        for path in [
            "home/Documents/Example/Project.example/Workspace", "home/Documents/Example/Project.example/Private",
            "home/Library/Containers/com.example.app/Data", "home/Library/Application Support/Agneta/Accounts/a"
        ] {
            try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
    }

    var workspace: String {
        home.appending(path: "Documents/Example/Project.example/Workspace").path(percentEncoded: false)
    }

    @Test func missingPolicyFallsBackToWorkspaceToolsWithAppApproval() throws {
        let policy = try SessionPolicy.parse(nil, cwd: workspace, context: context)
        #expect(policy.tools == .workspace)
        #expect(policy.approval == .askApp)
        #expect(policy.network == .none)
    }

    @Test func parsesAProjectPackagePolicy() throws {
        let privateFolder = home.appending(path: "Documents/Example/Project.example/Private").path(
            percentEncoded: false)
        let policy = try SessionPolicy.parse(
            [
                "tools": "workspace", "denied": [.string(privateFolder)], "network": "none", "approval": "never-ask",
                "limits": ["maxTurns": 50]
            ],
            cwd: workspace, context: context)
        #expect(policy.denied.count == 1)
        #expect(policy.approval == .neverAsk)
        #expect(policy.limits.maxTurns == 50)
    }

    /// An app's documents by their extension, even ones never named to Agneta (a copy made in Finder), stay out of a
    /// session; the session's own workspace inside one of them stays in, and its `denied` still applies there.
    @Test func deniedPatternsKeepAFamilyOutButTheSessionsOwnFolders() throws {
        let privateFolder = home.appending(path: "Documents/Example/Project.example/Private").path(
            percentEncoded: false)
        let policy = try SessionPolicy.parse(
            ["tools": "workspace", "denied": [.string(privateFolder)], "deniedPatterns": [#"\.example(/|$)"#]],
            cwd: workspace, context: context)
        #expect(policy.deniedPatterns == [#"\.example(/|$)"#])
        let profile = policy.toolProfile(scratch: root.appending(path: "scratch")).render()
        let pattern = profile.range(of: #"(deny file-read* file-write* (regex #"\.example(/|$)"))"#)
        let back = profile.range(
            of:
                "(allow file-read* file-write* (subpath \"\(URL(filePath: workspace).realFileURL.path(percentEncoded: false))\"))"
        )
        let denied = profile.range(
            of:
                "(deny file-read* file-write* (subpath \"\(URL(filePath: privateFolder).realFileURL.path(percentEncoded: false))\"))"
        )
        #expect(pattern != nil && back != nil && denied != nil)
        // In that order: the family out, the session's own folders back in, its denied folders out again.
        if let pattern, let back, let denied {
            #expect(pattern.lowerBound < back.lowerBound && back.lowerBound < denied.lowerBound)
        }
        for bad: JSONValue in [
            ["a\"b"], [""], "x", ["a\nb"], ["a\u{0}b"], ["a\\"], [.string(String(repeating: "å", count: 257))]
        ] {
            #expect(throws: PolicyRejection.self) {
                _ = try SessionPolicy.parse(["deniedPatterns": bad], cwd: workspace, context: context)
            }
        }
    }

    /// Any JSON number an app sends as a limit is refused or used, never a crash: `Int(1e300)` traps.
    @Test func outOfRangeLimitsAreRefusedNotACrash() {
        for limits: JSONValue in [
            ["maxTurns": .double(1e300)], ["maxSeconds": .double(-1e300)], ["maxTurns": .double(2.5)],
            ["maxSeconds": .double(Double(Int32.max) + 1)], ["maxTurns": 0], ["maxCostUSD": .double(-1)]
        ] {
            #expect(throws: PolicyRejection.self, "\(limits)") {
                _ = try SessionPolicy.parse(["limits": limits], cwd: workspace, context: context)
            }
        }
        #expect(
            (try? SessionPolicy.parse(
                ["limits": ["maxTurns": .double(12), "maxSeconds": 600, "maxCostUSD": .double(0.5)]], cwd: workspace,
                context: context))?.limits.maxTurns == 12)
    }

    /// A field of the wrong type is refused, not taken as left out (which would quietly mean the default).
    @Test func aFieldOfTheWrongTypeIsRefused() {
        for policy: JSONValue in [
            ["tools": 5], ["tools": .null], ["approval": .bool(true)], ["toolSockets": "/tmp/x.sock"], ["network": 0]
        ] {
            #expect(throws: PolicyRejection.self, "\(policy)") {
                _ = try SessionPolicy.parse(policy, cwd: workspace, context: context)
            }
        }
    }

    /// A folder checked when the session was authorized and swapped for a symlink before the sandbox profile is written
    /// stays the folder that was checked: the profile never follows the new link past the checks.
    @Test func aFolderSwappedForASymlinkAfterTheCheckGainsNothing() throws {
        let notes = URL(filePath: workspace).appending(path: "notes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let secret = root.appending(path: "home/Library/Containers/com.example.app/Data", directoryHint: .isDirectory)
        let policy = try SessionPolicy.parse(
            ["tools": "workspace", "writable": [.string(notes.path(percentEncoded: false))]], cwd: workspace,
            context: context)
        try FileManager.default.removeItem(at: notes)
        try FileManager.default.createSymbolicLink(at: notes, withDestinationURL: secret)
        for profile in [
            policy.toolProfile(scratch: root.appending(path: "scratch")).render(),
            {
                var engine = SandboxProfile(kind: .engine, writable: [policy.workspace] + policy.writable, denied: [])
                engine.verbatim = policy.checkedPaths
                return engine.render()
            }()
        ] {
            #expect(
                !profile.contains(secret.realFileURL.path(percentEncoded: false)),
                "the profile followed the swapped-in link")
            #expect(profile.contains("\"\(policy.writable[0].path(percentEncoded: false).trimmingSuffix("/"))\""))
        }
    }

    @Test func projectPackageRequirements() throws {
        // Read-only folders inside the workspace, and the one port and Unix socket its tools may reach.
        let tests = home.appending(path: "Documents/Example/Project.example/Workspace/tests").path(
            percentEncoded: false)
        let policy = try SessionPolicy.parse(
            ["readOnly": [.string(tests)], "toolPorts": [47392], "toolSockets": ["/tmp/tools.sock"]], cwd: workspace,
            context: context)
        let profile = policy.toolProfile(scratch: root.appending(path: "scratch")).render()
        #expect(
            profile.contains(
                "(deny file-write* (subpath \"\(URL(filePath: tests).realFileURL.path(percentEncoded: false))\"))"))
        #expect(profile.contains("(allow network-outbound (remote tcp \"localhost:47392\"))"))
        #expect(
            profile.contains("(allow network-outbound (remote unix-socket (path-literal \"/private/tmp/tools.sock\")))")
        )
        #expect(throws: PolicyRejection.self) {
            try SessionPolicy.parse(["toolPorts": [0]], cwd: workspace, context: context)
        }
    }

    @Test func refusesWhatItCantEnforce() {
        func rejection(_ value: JSONValue, cwd: String? = nil) -> String? {
            do { _ = try SessionPolicy.parse(value, cwd: cwd ?? workspace, context: context); return nil } catch let
                error as PolicyRejection
            { return error.field } catch { return "other" }
        }
        #expect(rejection(["tools": "everything"]) == "tools")
        #expect(rejection(["network": ["allow": ["example.com"]]]) == "network")
        #expect(rejection(["readable": ["relative/path"]]) == "readable")
        #expect(
            rejection(
                [:], cwd: home.appending(path: "Library/Containers/com.example.app/Data").path(percentEncoded: false))
                == "cwd")
        #expect(
            rejection(
                [:],
                cwd: home.appending(path: "Library/Application Support/Agneta/Accounts/a").path(percentEncoded: false))
                == "cwd")
        #expect(rejection([:], cwd: home.path(percentEncoded: false)) == "cwd")
        #expect(rejection(["denied": [.string(workspace)]]) == "denied")
    }

    /// A Unix socket is reached by connecting, not reading, so the folder checks never saw `toolSockets`: an app (a
    /// sandboxed one included) could hand its commands another app's socket, such as a password manager's SSH agent in
    /// its group container, or one under Agneta's own data. Sockets get the same protected places as folders.
    @Test func toolSocketsCantReachProtectedPlaces() throws {
        for socket in [
            "Library/Group Containers/TEAM.com.example.vault/t/agent.sock",
            "Library/Containers/com.example.app/Data/app.sock",
            "Library/Application Support/Agneta/broker.sock", ".ssh/agent.sock"
        ] {
            let path = home.appending(path: socket).path(percentEncoded: false)
            #expect(throws: PolicyRejection.self, "\(socket)") {
                _ = try SessionPolicy.parse(["toolSockets": [.string(path)]], cwd: workspace, context: context)
            }
        }
        // An ordinary socket is still a socket: no trailing slash, as the profile's path-literal needs.
        let policy = try SessionPolicy.parse(["toolSockets": ["/tmp/tools.sock"]], cwd: workspace, context: context)
        #expect(
            policy.toolSockets.map { $0.path(percentEncoded: false) } == [
                URL(filePath: "/tmp/tools.sock").realFileURL.path(percentEncoded: false)
            ])
        #expect(policy.toolSockets.allSatisfy { !$0.path(percentEncoded: false).hasSuffix("/") })
    }

    /// The disk and the sandbox ignore case, and a path that doesn't exist yet keeps the case it was given: on a Mac
    /// without `~/Library/LaunchAgents`, `~/Library/launchagents` passed the check, and a session could make the folder
    /// and leave a job there for launchd to run at the next login, outside any sandbox. Protected places are refused in
    /// any case.
    @Test func protectedPlacesAreRefusedInAnyCase() throws {
        for path in [
            "Library/launchagents/x.plist", "LIBRARY/LaunchAgents", "library/keychains", ".SSH",
            "library/application support/AGNETA/Accounts", "Library/group containers/TEAM.x"
        ] {
            let folder = home.appending(path: path).path(percentEncoded: false)
            #expect(throws: PolicyRejection.self, "\(path)") {
                _ = try SessionPolicy.parse(["writable": [.string(folder)]], cwd: workspace, context: context)
            }
        }
    }

    /// Under /private (/tmp, the temporary folder), whether a path existed changed how it was compared, so a missing
    /// folder under an existing one wasn't inside it: a writable folder not made yet slipped past its denied parent.
    @Test func aMissingFolderIsInsideItsExistingParent() throws {
        let parent = URL(filePath: "/private/tmp", directoryHint: .isDirectory).appending(
            path: "agneta-inside-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect(parent.appending(path: "not-yet/deeper", directoryHint: .isDirectory).isInside(parent))
        #expect(!URL(filePath: "/private/tmp/elsewhere").isInside(parent))

        let workspace = parent.appending(path: "ws", directoryHint: .isDirectory)
        let denied = parent.appending(path: "ws-secrets", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: denied, withIntermediateDirectories: true)
        let tmpContext = PolicyContext(userHome: home, agnetaRoots: [])
        #expect(throws: PolicyRejection.self) {
            _ = try SessionPolicy.parse(
                [
                    "denied": [.string(denied.path(percentEncoded: false))],
                    "writable": [.string(denied.appending(path: "made-later").path(percentEncoded: false))]
                ],
                cwd: workspace.path(percentEncoded: false), context: tmpContext)
        }
    }

    @Test func realPathsKeepPrivate() {
        #expect(URL(filePath: "/tmp/agneta-x/y").realFileURL.path(percentEncoded: false) == "/private/tmp/agneta-x/y")
    }

    @Test func refusalIsATypedRPCError() {
        let error = PolicyRejection(field: "network", reason: "x").rpcError
        #expect(error.code == RPCError.invalidParams)
        #expect(error.data?["agneta"]?["unenforceable"] == ["network"])
    }

    @Test func toolProfileHasNoNetworkAndNoKeychain() {
        let profile = SandboxProfile(kind: .tool, writable: [URL(filePath: "/w")], denied: [URL(filePath: "/w/held")])
            .render()
        #expect(profile.contains("(deny file-write* (require-not (require-any (subpath \"/w\")"))
        #expect(profile.contains("(deny file-read* file-write* (subpath \"/w/held\"))"))
        // No network at all, not even the resolver: a lookup could carry data out.
        #expect(profile.contains("(deny network-outbound)\n"))
        #expect(!profile.contains("mDNSResponder"))
        #expect(!profile.contains("(allow network-outbound"))
        // Services are allow-listed too: none that reaches the Keychain, preferences or the network for it.
        #expect(profile.contains("(deny mach-lookup)\n(allow mach-lookup (global-name"))
        let outside = ["com.apple.securityd", "com.apple.SecurityServer", "com.apple.cfprefsd", "pasteboard", "WebKit"]
        for service in outside {
            #expect(!SandboxProfile.containedServices.contains { $0.contains(service) }, "\(service)")
        }
        // Reads are allow-listed: the session's folders and system locations, nothing else.
        #expect(
            profile.contains(
                "(deny file-read-data (require-all (require-not (literal \"/\")) (require-not (subpath \"/w\")) (require-not (path-ancestors \"/w\"))"
            ))
        #expect(profile.contains("(require-not (subpath \"/usr/bin\"))"))
        #expect(!profile.contains("(subpath \"/usr\")") && !profile.contains("/usr/local"))
    }

    @Test func engineProfileAllowsProvidersAndTheToolServer() {
        let profile = SandboxProfile(
            kind: .engine, writable: [URL(filePath: "/w")], denied: [], loopbackPorts: [47392], remotePorts: [443]
        ).render()
        #expect(profile.contains("(allow network-outbound (remote tcp \"localhost:47392\"))"))
        #expect(profile.contains("(allow network-outbound (remote tcp \"*:443\"))"))
        #expect(profile.contains("(deny appleevent-send)")) // engines script no other apps either
    }

    /// Commands get the selected developer tools on PATH (the /usr/bin shims would look for Xcode through
    /// LaunchServices, which commands can't reach, and fail with "Failed to locate 'git'"). The selection is found as
    /// xcode-select finds it, a Mac with only Xcode that never ran `xcode-select -s` (no link) included.
    @Test func theDeveloperFolderIsFoundAsXcodeSelectFindsIt() {
        let xcode = "/Applications/Xcode.app/Contents/Developer", tools = "/Library/Developer/CommandLineTools"
        func find(_ environment: [String: String] = [:], link: String? = nil, present: Set<String>) -> String? {
            SandboxProfile.developerDirectory(environment: environment, link: { link }, exists: present.contains)
        }
        #expect(find(present: [xcode, tools]) == xcode) // never switched: Xcode
        #expect(find(present: [tools]) == tools)
        #expect(find(link: tools, present: [xcode, tools]) == tools) // what xcode-select -s chose
        let other = "/opt/X.app/Contents/Developer"
        #expect(find(["DEVELOPER_DIR": other], link: tools, present: [other, tools]) == other)
        #expect(find(link: "/gone", present: [xcode]) == xcode)
        #expect(find(present: []) == nil)
    }
}
