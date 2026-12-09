// Developer access on the real sandbox: a command reads the home folder and reaches any host, as in a terminal,
// while the secrets, Agneta's own data and other apps' storage stay out and writes stay in the session's folders
// and the build caches. A home of its own stands in for the user's, with the same layout.
import Foundation
import Testing

@testable import AgnetaKit

@Suite(.serialized) struct DeveloperAccessTests {
    @Test func aDeveloperCommandReachesWhatATerminalDoesButNoSecrets() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-dev-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "home", directoryHint: .isDirectory)
        let agneta = home.appending(path: "Library/Application Support/agneta-test", directoryHint: .isDirectory)
        // The app's workspace where Agneta keeps them, beside its data, whose every copy is out of reach.
        let workspace = home.appending(
            path: "Library/Application Support/com.objectivecoder.agneta Workspaces/g1", directoryHint: .isDirectory)
        let scratch = agneta.appending(path: "Engines/e1/scratch", directoryHint: .isDirectory)
        let files = [
            "project/notes.txt", ".ssh/config", ".aws/credentials", "Library/Keychains/login.keychain-db",
            "Library/Containers/other.app/data.txt", "Library/Application Support/agneta-test/agneta.sqlite",
            ".cargo/registry/index.txt",
            "Library/Application Support/com.objectivecoder.agneta.dev/agneta.sqlite",
            "Library/Application Support/com.objectivecoder.agneta Workspaces/g2/notes.txt",
            "Library/Logs/Agneta Dev/agneta.log",
            "Library/Caches/com.objectivecoder.agneta/cache.db", ".config/goose/config.yaml",
            ".local/share/opencode/auth.json",
            "Library/Application Support/com.objectivecoder.agneta Workspaces/g1/heldout/answers.txt"
        ]
        for file in files {
            let url = home.appending(path: file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "x".write(to: url, atomically: true, encoding: .utf8)
        }
        for folder in [workspace, scratch] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let context = PolicyContext(userHome: home, agnetaRoots: [agneta])
        // The app denies a folder inside its own workspace, which developer access allows back as a whole.
        let heldout = workspace.appending(path: "heldout", directoryHint: .isDirectory).path(percentEncoded: false)
        var policy = try SessionPolicy.parse(
            ["tools": "workspace", "sandbox": "developer", "denied": [.string(heldout)]],
            cwd: workspace.path(percentEncoded: false), context: context)
        policy.sandbox = .developer
        let caches = home.appending(
            path: "Library/Application Support/com.objectivecoder.agneta Workspaces/.build-caches/g1",
            directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        policy.buildCaches = caches
        let profile = policy.toolProfile(scratch: scratch, home: home, agnetaRoots: [agneta]).render()

        func path(_ relative: String) -> String { home.appending(path: relative).path(percentEncoded: false) }
        let script = """
            check() { name=$1; shift; if "$@" >/dev/null 2>&1; then echo "$name=yes"; else echo "$name=no"; fi; }
            check read-project cat '\(path("project/notes.txt"))'
            check read-ssh cat '\(path(".ssh/config"))'
            check read-aws cat '\(path(".aws/credentials"))'
            check read-keychain cat '\(path("Library/Keychains/login.keychain-db"))'
            check read-container cat '\(path("Library/Containers/other.app/data.txt"))'
            check read-agneta cat '\(path("Library/Application Support/agneta-test/agneta.sqlite"))'
            check read-agneta-dev cat '\(path("Library/Application Support/com.objectivecoder.agneta.dev/agneta.sqlite"))'
            check read-other-workspace cat '\(path("Library/Application Support/com.objectivecoder.agneta Workspaces/g2/notes.txt"))'
            check read-logs cat '\(path("Library/Logs/Agneta Dev/agneta.log"))'
            check read-caches cat '\(path("Library/Caches/com.objectivecoder.agneta/cache.db"))'
            check read-goose cat '\(path(".config/goose/config.yaml"))'
            check read-opencode cat '\(path(".local/share/opencode/auth.json"))'
            check read-heldout cat '\(heldout)/answers.txt'
            check write-app-cache touch '\(caches.path(percentEncoded: false))/built.txt'
            check write-user-pycache mkdir -p '\(path("Library/Caches/com.apple.python/x"))'
            check write-workspace touch '\(workspace.path(percentEncoded: false))/built.txt'
            check write-cache touch '\(path(".cargo/registry/new.txt"))'
            check write-home touch '\(path("project/changed.txt"))'
            out=$(/usr/bin/nc -vz -G 5 example.com 443 2>&1); case "$out" in *"not permitted"*) echo "internet=denied";; *) echo "internet=allowed";; esac
            """
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile, "/bin/sh", "-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let results = Dictionary(
            uniqueKeysWithValues: output.split(separator: "\n").compactMap { line -> (String, String)? in
                let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
                return parts.count == 2 ? (parts[0], parts[1]) : nil
            })
        #expect(results["read-project"] == "yes", "\(output)")
        for secret in [
            "read-ssh", "read-aws", "read-keychain", "read-container", "read-agneta", "read-agneta-dev",
            "read-other-workspace",
            "read-logs", "read-caches", "read-goose", "read-opencode", "read-heldout"
        ] { #expect(results[secret] == "no", "\(secret): \(output)") }
        #expect(results["write-workspace"] == "yes" && results["write-app-cache"] == "yes", "\(output)")
        // The user's own caches stay read-only: a planted entry there would run later as the user, outside any sandbox.
        #expect(results["write-cache"] == "no" && results["write-user-pycache"] == "no", "\(output)")
        #expect(results["write-home"] == "no", "writes stay in the session's folders: \(output)")
        #expect(results["internet"] == "allowed", "\(output)")
    }
}

/// The app's environment for brokered commands: its toolchain's PATH (inside the session's folders) and settings,
/// never what confines or names the command.
@Test func toolEnvironmentTakesTheAppsToolchainButNothingThatConfines() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-env-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appending(path: "work", directoryHint: .isDirectory),
        kit = root.appending(path: "kit/bin", directoryHint: .isDirectory)
    for folder in [workspace, kit] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let context = PolicyContext(
        userHome: FileManager.default.homeDirectoryForCurrentUser, agnetaRoots: [root.appending(path: "agneta")])
    let cwd = workspace.path(percentEncoded: false)
    let policy = try SessionPolicy.parse(
        [
            "readOnly": [.string(root.appending(path: "kit").path(percentEncoded: false))],
            "toolEnvironment": [
                "PATH": .string(kit.path(percentEncoded: false)), "CARGO_HOME": "/x/cargo", "PYTHONPATH": "/x/kit"
            ]
        ],
        cwd: cwd, context: context)
    #expect(policy.toolEnvironment["CARGO_HOME"] == "/x/cargo")
    for (key, value) in [
        ("HOME", "/tmp"), ("DYLD_INSERT_LIBRARIES", "/x.dylib"), ("AGNETA_BROKER_TOKEN", "t"),
        ("CLAUDE_CODE_SHELL_PREFIX", "/bin/sh"),
        ("BASH_ENV", "/tmp/x"), ("PATH", "/Users/somewhere/else/bin"),
        ("PATH", kit.path(percentEncoded: false) + "::/usr/bin"), ("bad-name", "x")
    ] {
        #expect(throws: PolicyRejection.self, "\(key)") {
            try SessionPolicy.parse(["toolEnvironment": [key: .string(value)]], cwd: cwd, context: context)
        }
    }
}

/// A contained command can't look a name up (a lookup can carry data out) but still reaches its loopback ports; a
/// developer one resolves names, as in a terminal.
@Test func aContainedCommandResolvesNoNamesButReachesItsLoopbackPorts() throws {
    let listener = try Listener()
    let script = """
        /usr/bin/python3 -I -c 'import socket
        try:
            socket.getaddrinfo("github.com", 443); print("resolved=yes")
        except Exception: print("resolved=no")
        s = socket.socket(); s.settimeout(3)
        try:
            s.connect(("127.0.0.1", \(listener.port))); print("loopback=yes")
        except Exception as e: print("loopback=no", e)'
        /usr/bin/dscacheutil -q host -a name github.com | grep -q address && echo directory=yes || echo directory=no
        """
    func run(_ profile: SandboxProfile) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile.render(), "/bin/sh", "-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
    let root = FileManager.default.temporaryDirectory.realFileURL
    let contained = SandboxProfile(kind: .tool, writable: [root], denied: [], loopbackPorts: [listener.port])
    let out = try run(contained)
    #expect(out.contains("resolved=no") && out.contains("loopback=yes"), "\(out)")
    // Nor through the directory service it may reach (for user and group names), which also answers host lookups.
    #expect(out.contains("directory=no"), "\(out)")
    var developer = contained
    developer.developer = true
    developer.anyRemote = true
    // The control: with lookups allowed the same two resolve, so "no" above is the sandbox, not an offline Mac.
    let open = try run(developer)
    #expect(open.contains("resolved=yes") && open.contains("directory=yes"), "\(open)")
}

/// Developer access runs `nohup` as a terminal does; a contained command can't read other processes. (`ps` is setuid,
/// which no macOS sandbox runs.)
@Test func developerAccessReadsProcessesAsATerminalDoes() throws {
    func run(_ profile: SandboxProfile, _ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile.render(), "/bin/sh", "-c", command]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    let root = FileManager.default.temporaryDirectory.realFileURL
    let contained = SandboxProfile(kind: .tool, writable: [root], denied: [])
    var developer = contained
    developer.developer = true
    #expect(try run(developer, "/usr/bin/nohup /usr/bin/true") == 0)
    #expect(try run(contained, "/usr/bin/nohup /usr/bin/true") != 0)
}

/// Sign-in rewrites Codex's settings without knowing the shell: the one the last launch wrote stays.
@Test func codexSettingsKeepTheShellAcrossASignIn() throws {
    let home = FileManager.default.temporaryDirectory.appending(
        path: "agneta-codex-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: home) }
    try CodexAdapter.writeConfig(home, shell: URL(filePath: "/Applications/Agneta.app/Contents/MacOS/agneta-shell"))
    try CodexAdapter.writeConfig(home)
    let toml = try String(contentsOf: home.appending(path: "config.toml"), encoding: .utf8)
    #expect(
        toml.components(separatedBy: CodexAdapter.shellServerHeader).count == 2 && toml.contains("agneta-shell"),
        "\(toml)")
}

/// Developer access keeps Claude Code's own tools, apart from those reaching the user's claude.ai account or devices.
@Test func developerAccessKeepsClaudeCodesToolsButNotTheAccounts() throws {
    let context = PolicyContext(userHome: FileManager.default.homeDirectoryForCurrentUser, agnetaRoots: [])
    var policy = try SessionPolicy.parse(
        ["tools": "workspace", "sandbox": "developer"],
        cwd: FileManager.default.temporaryDirectory.path(percentEncoded: false), context: context)
    policy.sandbox = .developer
    #expect(ClaudeCodeAdapter.tools(policy) == nil)
    let off = ClaudeCodeAdapter.disallowed(policy)
    for tool in [
        "RemoteTrigger", "Artifact", "Projects", "ClaudeDesign", "SendUserMessage", "SendUserFile", "PushNotification",
        "Monitor", "PowerShell"
    ] {
        #expect(off.contains(tool), "\(tool)")
    }
    for tool in ["Bash", "WebFetch", "WebSearch", "Agent", "Skill"] { #expect(!off.contains(tool), "\(tool)") }
}

/// A folder an engine denies inside one developer access allows back stays denied, and its own part of it stays
/// open (Claude Code's other tasks' transcripts in the account's folder, its own task's folder).
@Test func whatAnEngineDeniesStaysDeniedUnderDeveloperAccess() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-order-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let config = root.appending(path: "config", directoryHint: .isDirectory),
        projects = config.appending(path: "projects", directoryHint: .isDirectory)
    for name in ["own", "other"] {
        try FileManager.default.createDirectory(at: projects.appending(path: name), withIntermediateDirectories: true)
        try "x".write(to: projects.appending(path: "\(name)/t.jsonl"), atomically: true, encoding: .utf8)
    }
    var profile = SandboxProfile(kind: .engine, writable: [config], denied: [projects])
    profile.exceptions = [projects.appending(path: "own", directoryHint: .isDirectory)]
    profile.outerDenied = [root]
    profile.outerExceptions = [config]
    func reads(_ name: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = [
            "-p", profile.render(), "/bin/cat", projects.appending(path: "\(name)/t.jsonl").path(percentEncoded: false)
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
    #expect(try reads("own"))
    #expect(try !reads("other"))
}

/// A folder of Agneta's that a session replaced with a symlink grants nothing: Agneta puts a real folder back without
/// following the link, and the profile names the folder as it is, so writing through a link planted later is refused.
@Test func aPlantedSymlinkGrantsNothing() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-link-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let victim = root.appending(path: "home", directoryHint: .isDirectory),
        agneta = root.appending(path: "agneta", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: agneta.appending(path: "Engines"), withIntermediateDirectories: true)
    try "keep".write(to: victim.appending(path: "config"), atomically: true, encoding: .utf8)
    // A session replaced its engine home with a link to the user's folder.
    let home = agneta.appending(path: "Engines/e1", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: home, withDestinationURL: victim)
    let made = try OwnFolder.ensure(home.appending(path: "scratch", directoryHint: .isDirectory), under: agneta)
    var info = stat()
    #expect(
        lstat(home.path(percentEncoded: false), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR, "a real folder again")
    #expect(
        FileManager.default.fileExists(atPath: victim.appending(path: "config").path(percentEncoded: false)),
        "the link's target untouched")
    #expect(made.path(percentEncoded: false).hasPrefix(agneta.path(percentEncoded: false)))

    // Planted again after the check: the profile still names the folder, so the link reaches nothing.
    let scratch = made.path(percentEncoded: false).trimmingSuffix("/")
    try FileManager.default.removeItem(at: made)
    try FileManager.default.createSymbolicLink(at: made, withDestinationURL: victim)
    var profile = SandboxProfile(kind: .tool, writable: [made], denied: [])
    profile.verbatim = [scratch]
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
    process.arguments = ["-p", profile.render(), "/bin/sh", "-c", "echo x > '\(scratch)/config'"]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus != 0)
    #expect(try String(contentsOf: victim.appending(path: "config"), encoding: .utf8) == "keep")
}

/// A granted folder a session replaced with a link to somewhere else no longer matches the grant.
@Test func aGrantedFolderSwappedForALinkIsRefused() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-grant-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let granted = root.appending(path: "project", directoryHint: .isDirectory),
        elsewhere = root.appending(path: "documents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: granted, withDestinationURL: elsewhere)
    let grant = Router.Grant(
        app: "App", accounts: ["a"], tools: .workspace, folders: [granted.path(percentEncoded: false)])
    let context = PolicyContext(userHome: FileManager.default.homeDirectoryForCurrentUser, agnetaRoots: [])
    let policy = try SessionPolicy.parse(nil, cwd: granted.path(percentEncoded: false), context: context)
    #expect(GrantScope.check(policy, against: grant) != nil)
}

/// Every path under Agneta's own roots is written literally, so a link a session planted below them reaches nothing,
/// with no list of such paths to keep up to date; Agneta's own writes into those folders never follow one either.
@Test func agnetasFoldersAreNeverFollowed() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-literal-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let victim = root.appending(path: "home", directoryHint: .isDirectory),
        agneta = root.appending(path: "agneta", directoryHint: .isDirectory)
    for folder in [victim.appending(path: "Library/Keychains"), agneta.appending(path: "Accounts/a1")] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try "keep".write(
        to: victim.appending(path: "Library/Keychains/login.keychain-db"), atomically: true, encoding: .utf8)
    try "keep".write(to: victim.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
    // A folder an engine writes, replaced with a link before its profile is written.
    let temp = agneta.appending(path: "Accounts/a1/temp", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: temp, withDestinationURL: victim)
    var profile = SandboxProfile(kind: .engine, writable: [temp], denied: [])
    profile.literalRoots = [agneta]
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
    process.arguments = [
        "-p", profile.render(), "/bin/sh", "-c", "echo x >> '\(victim.path(percentEncoded: false))/.zshrc'"
    ]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus != 0)

    // An engine home's Library swapped for a link: linking the Keychains doesn't delete through it.
    let home = agneta.appending(path: "Accounts/a1/home", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: home.appending(path: "Library"), withDestinationURL: victim.appending(path: "Library"))
    try ClaudeCodeSignIn.linkKeychains(into: home)
    #expect(
        FileManager.default.fileExists(
            atPath: victim.appending(path: "Library/Keychains/login.keychain-db").path(percentEncoded: false)))

    // The engine's log swapped for a link: its output isn't appended to wherever that points.
    let log = home.appending(path: "engine.log")
    try FileManager.default.createSymbolicLink(at: log, withDestinationURL: victim.appending(path: ".zshrc"))
    let pipe = Pipe()
    EngineSupervisor.drain(pipe.fileHandleForReading, into: log)
    try pipe.fileHandleForWriting.write(contentsOf: Data("planted\n".utf8))
    try pipe.fileHandleForWriting.close()
    Thread.sleep(forTimeInterval: 0.3)
    #expect(try String(contentsOf: victim.appending(path: ".zshrc"), encoding: .utf8) == "keep")
    #expect(
        try String(contentsOf: victim.appending(path: "Library/Keychains/login.keychain-db"), encoding: .utf8) == "keep"
    )
}

/// A session can't rename or replace a folder it writes, nor one that holds a denied or read-only path inside it:
/// that would carry the protected path out of its rule, or put a link in the folder's place. Inside, work goes on.
@Test func writableFoldersAreWorkedInNotMoved() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-pin-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appending(path: "work", directoryHint: .isDirectory),
        scratch = root.appending(path: "scratch", directoryHint: .isDirectory)
    for folder in [workspace.appending(path: "secret/inner"), scratch] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try "s".write(to: workspace.appending(path: "secret/inner/key.txt"), atomically: true, encoding: .utf8)
    let profile = SandboxProfile(
        kind: .tool, writable: [workspace, scratch],
        denied: [workspace.appending(path: "secret/inner", directoryHint: .isDirectory)])
    func run(_ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile.render(), "/bin/sh", "-c", command]
        process.currentDirectoryURL = workspace
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    let w = workspace.path(percentEncoded: false), s = scratch.path(percentEncoded: false)
    #expect(
        try run("echo a > f && mkdir d && mv f d/g && mv d d2 && rm -rf d2 && mkdir -p e/f && ls >/dev/null") == 0,
        "work inside goes on")
    #expect(try run("touch '\(w)'") == 0, "its own times may change (tar, rsync)")
    #expect(try run("mkdir '\(s)/new' && rmdir '\(s)/new'") == 0)
    #expect(try run("mv '\(w)' '\(s)/w'") != 0, "the workspace can't be moved")
    #expect(try run("mv '\(w)/secret' '\(s)/x'") != 0, "nor a folder holding a denied one")
    #expect(try run("cat '\(w)/secret/inner/key.txt'") != 0)
    #expect(
        FileManager.default.fileExists(
            atPath: workspace.appending(path: "secret/inner/key.txt").path(percentEncoded: false)))
}

/// A folder whose name holds a quote or a backslash is pinned like any other (its rule escapes it; the check doesn't).
@Test func oddFolderNamesArePinnedToo() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-odd-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let workspace = root.appending(path: "my \"work\\space", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: workspace.appending(path: "secret"), withIntermediateDirectories: true)
    let profile = SandboxProfile(
        kind: .tool, writable: [workspace], denied: [workspace.appending(path: "secret", directoryHint: .isDirectory)])
    let path = workspace.path(percentEncoded: false).trimmingSuffix("/")
    #expect(profile.pinnedFolders() == [SandboxProfile.quoted(path)])
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
    process.arguments = [
        "-p", profile.render(), "/bin/mv", path, root.appending(path: "moved").path(percentEncoded: false)
    ]
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    #expect(process.terminationStatus != 0, "the workspace can't be moved")
}

/// What a build tool would trust from an app's caches is cleared before each start, never through a planted link.
@Test func trustedCacheFilesAreCleared() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-cache-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let caches = root.appending(path: "caches", directoryHint: .isDirectory),
        victim = root.appending(path: "victim", directoryHint: .isDirectory)
    for folder in [caches.appending(path: "cargo/registry"), victim] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    try "[build]".write(to: caches.appending(path: "cargo/config.toml"), atomically: true, encoding: .utf8)
    try "keep".write(to: caches.appending(path: "cargo/registry/index"), atomically: true, encoding: .utf8)
    try "keep".write(to: victim.appending(path: "gradle.properties"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: caches.appending(path: "gradle"), withDestinationURL: victim)
    DeveloperAccess.clearTrustedCacheFiles(caches)
    #expect(
        !FileManager.default.fileExists(atPath: caches.appending(path: "cargo/config.toml").path(percentEncoded: false))
    )
    #expect(
        FileManager.default.fileExists(
            atPath: caches.appending(path: "cargo/registry/index").path(percentEncoded: false)),
        "the cache itself stays")
    #expect(
        FileManager.default.fileExists(atPath: victim.appending(path: "gradle.properties").path(percentEncoded: false)),
        "nothing through a link")
}

/// A contained command reaches no host, and no loopback port it wasn't given, by any route: not by its own sockets,
/// and not by asking a system service outside its sandbox to connect for it. WebKit loads pages in its Networking
/// process, which launchd starts outside the caller's sandbox.
@Test func aContainedCommandCantConnectThroughWebKit() throws {
    let listener = try Listener()
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-webkit-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let script = """
        ObjC.import('WebKit'); ObjC.import('Cocoa');
        $.NSApplication.sharedApplication;
        var view = $.WKWebView.alloc.initWithFrameConfiguration(
            $.NSMakeRect(0, 0, 10, 10), $.WKWebViewConfiguration.alloc.init);
        view.loadRequest($.NSURLRequest.requestWithURL(
            $.NSURL.URLWithString('http://127.0.0.1:\(listener.port)/from-the-sandbox')));
        $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(5));
        """
    let contained = SandboxProfile(kind: .tool, writable: [root], denied: [])
    func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", contained.render()] + arguments
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
    }
    // A connection the kernel completed waits in the listener's backlog, accepted or not.
    func connected() -> Bool {
        var waiting = pollfd(fd: listener.socket, events: Int16(POLLIN), revents: 0)
        return poll(&waiting, 1, 500) > 0
    }
    // Its own socket is refused, which shows the listener sees only what gets through.
    try run([
        "/usr/bin/python3", "-I", "-c",
        "import socket\ns = socket.socket(); s.settimeout(2)\ntry: s.connect(('127.0.0.1', \(listener.port)))\nexcept Exception: pass"
    ])
    #expect(!connected(), "a contained command's own socket reached a port it wasn't given")
    try run(["/usr/bin/osascript", "-l", "JavaScript", "-e", script])
    #expect(!connected(), "a contained command reached a loopback port it wasn't given, through WebKit")
}

/// A contained command writes its workspace, but not the files there that the user's own git runs later, outside
/// any sandbox: `.git/config` (core.fsmonitor, core.hooksPath and the like run programs) and `.git/hooks`.
@Test func aContainedCommandCantPlantGitConfigOrHooks() throws {
    let workspace = FileManager.default.temporaryDirectory.appending(
        path: "agneta-git-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: workspace) }
    let git = workspace.appending(path: ".git", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: git.appending(path: "hooks"), withIntermediateDirectories: true)
    let config = git.appending(path: "config")
    try "[core]\n\tbare = false\n".write(to: config, atomically: true, encoding: .utf8)
    let linked = workspace.appending(path: "linked", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: false)
    let pointer = linked.appending(path: ".git")
    try "gitdir: ../.git/worktrees/linked\n".write(to: pointer, atomically: true, encoding: .utf8)
    func run(_ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = [
            "-p", SandboxProfile(kind: .tool, writable: [workspace, linked], denied: []).render(), "/bin/sh", "-c",
            command
        ]
        process.currentDirectoryURL = workspace
        // As the broker runs a command: its home and temp folder its own, the selected Xcode's tools first.
        let own = workspace.path(percentEncoded: false)
        process.environment = [
            "HOME": own, "TMPDIR": own,
            "PATH": (SandboxProfile.xcodeTools + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    #expect(try run("touch notes.txt") == 0, "the workspace itself is writable")
    #expect(try run("cat linked/.git >/dev/null && touch linked/notes.txt") == 0)
    #expect(try run("printf '\\n' >> linked/.git") != 0, "the linked worktree's pointer is writable")
    #expect(try run("mv linked/.git linked/gitfile") != 0, "the linked worktree's pointer can be moved")
    #expect(try run("printf '[core]\\n\\tfsmonitor = ./x\\n' >> .git/config") != 0, "appended to .git/config")
    #expect(try run("printf '#!/bin/sh\\n' > .git/hooks/pre-commit") != 0, "planted a git hook")
    // commondir would send git to a config and hooks of the session's own making, elsewhere in the workspace.
    #expect(try run("mkdir other && printf '%s\\n' \"$PWD/other\" > .git/commondir") != 0, "redirected git's config")
    #expect(try String(contentsOf: config, encoding: .utf8) == "[core]\n\tbare = false\n")
    #expect(try run("mv .git moved") != 0, "moved the repository's metadata away to replace it")
    // Git itself still works: a new repository, a commit and a branch; that repository's hooks stay out too.
    let committer = "git -c user.name=t -c user.email=t@example.com"
    #expect(try run("mkdir fresh && cd fresh && git init -q && echo a > a && git add a") == 0)
    #expect(try run("cd fresh && \(committer) commit -qm a") == 0)
    #expect(try run("cd fresh && git checkout -qb feature && git status --short") == 0)
    #expect(try run("printf '#!/bin/sh\\n' > fresh/.git/hooks/post-checkout") != 0, "planted a new repository's hook")
}

/// A writable folder whose path holds a `"`: the profile still loads (a quote inside a rule's regular expression ended
/// it, and sandbox-exec refused the whole profile: no engine started, no command ran), and git's hooks stay out there.
@Test func aWorkspaceWhosePathHoldsAQuoteStillWorksAndKeepsHooksOut() throws {
    let workspace = FileManager.default.temporaryDirectory.appending(
        path: "agneta-\"quoted\"-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: workspace) }
    try FileManager.default.createDirectory(
        at: workspace.appending(path: ".git/hooks"), withIntermediateDirectories: true)
    func run(_ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = [
            "-p", SandboxProfile(kind: .tool, writable: [workspace], denied: []).render(), "/bin/sh", "-c", command
        ]
        process.currentDirectoryURL = workspace
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    #expect(try run("touch notes.txt") == 0, "the profile loads and the workspace is writable")
    #expect(try run("printf '#!/bin/sh\\n' > .git/hooks/pre-commit") != 0, "planted a git hook")
    #expect(try run("mkdir -p sub/.git/hooks && printf '#!/bin/sh\\n' > sub/.git/hooks/post-checkout") != 0)
}

/// A contained command can't read (or write) any app's preferences through the preference service, which reads and
/// writes them from outside the sandbox: Terminal's startup command would run as the user. The global domain exists on
/// every Mac, so reading it shows the service is out of reach.
@Test func aContainedCommandCantReachPreferences() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-prefs-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func run(_ profile: SandboxProfile) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile.render(), "/usr/bin/defaults", "read", "-g"]
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    let contained = SandboxProfile(kind: .tool, writable: [root], denied: [])
    #expect(try run(contained) != 0, "a contained command read the user's global preferences")
    var developer = contained
    developer.developer = true
    #expect(try run(developer) == 0, "developer access reads preferences, as a terminal does")
}

/// A denied folder is never readable: not its files' contents, and not whether they exist, their sizes, times or where
/// a link points (Seatbelt's `file-read*` leaves metadata out). A folder allowed back inside one still works, the way to
/// it included (`mkdir -p` looks at each folder on the way).
@Test func aDeniedFolderShowsNothingOfWhatsInIt() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-meta-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let held = root.appending(path: "held", directoryHint: .isDirectory)
    let own = held.appending(path: "own", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
    try "secret".write(to: held.appending(path: "key"), atomically: true, encoding: .utf8)
    var profile = SandboxProfile(kind: .tool, writable: [root], denied: [held])
    profile.exceptions = [own]
    func run(_ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile.render(), "/bin/sh", "-c", command]
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    #expect(try run("stat held/key") != 0, "a denied file's size and times were readable")
    #expect(try run("test -e held/key") != 0, "whether a denied file exists was readable")
    #expect(try run("mkdir -p held/own/a/b && touch held/own/a/b/c") == 0, "the folder allowed back works")
}

/// A contained command reads the system's own `/usr`, not `/usr/local`, where Intel Homebrew keeps databases' data and
/// tools' configuration; developer access runs the user's package managers' programs (Homebrew on either kind of Mac,
/// MacPorts), as a terminal does. Each half runs where that prefix exists.
@Test func packageManagersAreDevelopersOnly() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-prefix-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func run(_ profile: SandboxProfile, _ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile.render(), "/bin/sh", "-c", command]
        process.currentDirectoryURL = root
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    let contained = SandboxProfile(kind: .tool, writable: [root], denied: [])
    var developer = contained
    DeveloperAccess.widen(&developer, home: root, agnetaRoots: [], caches: root.appending(path: "caches"))
    #expect(try run(contained, "ls /usr/bin > /dev/null") == 0)
    for prefix in ["/usr/local", "/opt/homebrew"] where FileManager.default.fileExists(atPath: prefix + "/bin") {
        #expect(try run(contained, "ls \(prefix)/bin > /dev/null") != 0, "a contained command read \(prefix)")
        #expect(try run(developer, "ls \(prefix)/bin > /dev/null") == 0, "developer access can't reach \(prefix)")
    }
    if FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/brew") {
        #expect(try run(developer, "/opt/homebrew/bin/brew --prefix > /dev/null") == 0)
    }
}

/// Git's own credential store in its XDG folder, fish's history and pip's index tokens are secrets as much as the
/// files beside them in the list.
@Test func developerAccessKeepsOutTheSecretsBesideTheListedOnes() {
    let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
    let secrets = Set(DeveloperAccess.secrets(home: home).map { $0.path(percentEncoded: false) })
    for path in [".config/git/credentials", ".local/share/fish/fish_history", ".config/pip/pip.conf"] {
        #expect(secrets.contains("/Users/someone/" + path), "\(path)")
    }
}

/// Agneta's own ports stay closed to a developer command on every address form (the IPv4-mapped one too, which any-host
/// TCP otherwise lets through), while another loopback port answers on each.
@Test func agnetasPortsStayClosedOnEveryAddress() throws {
    let agneta = try Listener(), other = try Listener()
    var profile = SandboxProfile(
        kind: .tool, writable: [FileManager.default.temporaryDirectory.realFileURL], denied: [])
    profile.developer = true
    profile.anyRemote = true
    profile.allLoopback = true
    profile.closedPorts = [agneta.port]
    let script = """
        /usr/bin/python3 -I -c '
        import socket
        for name, family, host in [("v4", socket.AF_INET, "127.0.0.1"), ("any", socket.AF_INET, "0.0.0.0"),
                                   ("mapped", socket.AF_INET6, "::ffff:127.0.0.1")]:
            for label, port in [("agneta", \(agneta.port)), ("other", \(other.port))]:
                s = socket.socket(family, socket.SOCK_STREAM); s.settimeout(3)
                try:
                    s.connect((host, port)); print(label + "-" + name + "=yes")
                except Exception: print(label + "-" + name + "=no")
                s.close()'
        """
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
    process.arguments = ["-p", profile.render(), "/bin/sh", "-c", script]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    process.waitUntilExit()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    for form in ["v4", "any", "mapped"] {
        #expect(out.contains("agneta-\(form)=no"), "\(form): \(out)")
        #expect(out.contains("other-\(form)=yes"), "\(form): \(out)")
    }
}

/// What git would run later stays read-only in the repositories a session's folders held when it started: hooks,
/// settings, `commondir`, a worktree's pointers, and `.git` itself can't be moved aside. Everyday git still works:
/// commits, a clone, `git init`, a new worktree, a package manager's checkout.
@Test func gitKeepsWorkingButWhatItRunsStaysReadOnly() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-git-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    // The selected Xcode's git, as commands get it (SandboxProfile.xcodeTools): `/usr/bin/git` is xcrun's shim.
    let git = try #require(
        SandboxProfile.xcodeTools.map { $0 + "/git" }.first { FileManager.default.isExecutableFile(atPath: $0) })
    func sh(_ script: String, profile: SandboxProfile? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: profile == nil ? "/bin/sh" : "/usr/bin/sandbox-exec")
        process.arguments = (profile.map { ["-p", $0.render(), "/bin/sh"] } ?? []) + ["-c", script]
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": root.path(percentEncoded: false), "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t",
            "GIT_COMMITTER_EMAIL": "t@example.com"
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }
    let r = root.path(percentEncoded: false)
    // Before the session: a repository with a worktree and a submodule-like nested repository, and a source to clone.
    _ = try sh(
        """
        set -e; cd '\(r)'; '\(git)' init -q -b main repo; cd repo; echo a > a; '\(git)' add a; '\(git)' commit -qm a
        '\(git)' worktree add -q ../wt; cd '\(r)'; '\(git)' clone -q --bare repo src.git
        """)
    var profile = SandboxProfile(kind: .tool, writable: [root], denied: [])
    profile.developer = true
    profile.anyRemote = true
    profile.git = GitGuard.scan([root])
    let out = try sh(
        """
        check() { name=$1; shift; if why=$("$@" 2>&1); then echo "$name=yes"; else echo "$name=no ${why%%$'\n'*}"; fi; }
        cd '\(r)'
        check hook sh -c 'echo x > repo/.git/hooks/pre-commit'
        check config sh -c 'echo "[core] fsmonitor = x" >> repo/.git/config'
        check config-cmd '\(git)' -C repo config core.fsmonitor x
        check commondir sh -c 'echo /tmp > repo/.git/commondir'
        check wt-commondir sh -c 'echo /tmp > repo/.git/worktrees/wt/commondir'
        check wt-gitdir sh -c 'echo /tmp > repo/.git/worktrees/wt/gitdir'
        check wt-pointer sh -c 'echo "gitdir: /tmp" > wt/.git'
        check move-git mv repo/.git repo/old-git
        check move-repo mv repo repo2
        check commit sh -c 'cd repo && echo b > b && '"'"'\(git)'"'"' add b && '"'"'\(git)'"'"' commit -qm b'
        check clone '\(git)' clone -q src.git clones/c
        check init '\(git)' init -q fresh
        check worktree-add '\(git)' -C repo worktree add -q ../wt2
        check package-checkout '\(git)' clone -q src.git .build/checkouts/dep
        """, profile: profile)
    for line in [
        "hook=no", "config=no", "config-cmd=no", "commondir=no", "wt-commondir=no", "wt-gitdir=no", "wt-pointer=no",
        "move-git=no", "move-repo=no", "commit=yes", "clone=yes", "init=yes", "worktree-add=yes", "package-checkout=yes"
    ] {
        #expect(out.contains(line), "\(line) in \(out)")
    }
}

/// An app's documents denied by pattern stay unreadable to a developer session, one made after the session opened
/// included, while the session's own folder inside one of them stays open and its denied part stays closed.
@Test func deniedPatternsHoldUnderDeveloperAccess() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-patterns-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let own = root.appending(path: "Own.example", directoryHint: .isDirectory)
    let workspace = own.appending(path: "Workspace", directoryHint: .isDirectory)
    let records = own.appending(path: "Records", directoryHint: .isDirectory)
    let copy = root.appending(path: "Copy of Own.example", directoryHint: .isDirectory)
    let shared = copy.appending(path: "Shared", directoryHint: .isDirectory)
    for folder in [workspace, records, copy.appending(path: "Workspace"), shared] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "x".write(to: folder.appending(path: "f"), atomically: true, encoding: .utf8)
    }
    var policy = SessionPolicy(
        tools: .workspace, workspace: workspace, readable: [shared], writable: [], denied: [records], network: .none,
        approval: .neverAsk, limits: .default)
    policy.sandbox = .developer
    policy.deniedPatterns = [#"\.example(/|$)"#]
    let profile = policy.toolProfile(scratch: root.appending(path: "scratch"), home: root).render()
    // Made after the profile was written: denied all the same.
    let later = root.appending(path: "Later.example", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: later, withIntermediateDirectories: true)
    try "x".write(to: later.appending(path: "f"), atomically: true, encoding: .utf8)
    func reads(_ file: URL) throws -> Bool { try runs("/bin/cat '\(file.path(percentEncoded: false))'") }
    func writes(_ file: URL) throws -> Bool { try runs("echo y > '\(file.path(percentEncoded: false))'") }
    func runs(_ command: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile, "/bin/sh", "-c", command]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
    #expect(try reads(workspace.appending(path: "f")))
    #expect(try !reads(records.appending(path: "f")))
    #expect(try !reads(copy.appending(path: "Workspace/f")))
    #expect(try !reads(later.appending(path: "f")))
    // A readable folder inside a match is allowed back as the session has it: read, never written.
    #expect(try reads(shared.appending(path: "f")))
    #expect(try !writes(shared.appending(path: "f")))
    #expect(try writes(workspace.appending(path: "f")))
}
