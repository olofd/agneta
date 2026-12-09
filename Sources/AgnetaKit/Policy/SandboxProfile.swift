// Seatbelt profiles for engines and their tool shells. macOS refuses to apply
// a second sandbox inside a restricted one (sandbox_apply: EPERM, measured),
// so the two profiles never nest: the engine runs under the engine profile,
// and shell commands are executed by Agneta under the stricter tool profile
// through the GOOSE_SHELL broker.
import Foundation

public struct SandboxProfile: Sendable {
    public enum Kind: Sendable { case engine, tool }

    public var kind: Kind
    /// Folders the process may write (workspace, writable extras, its own home and temp).
    public var writable: [URL]
    /// Folders whose contents may not be read, even when inside a readable folder.
    public var denied: [URL]
    /// Readable folders beyond `writable` and the system locations. Everything else is
    /// unreadable: other projects, other volumes, the user's home.
    public var readable: [URL]
    /// Loopback TCP ports the process may connect to (the app's MCP server, a local model).
    public var loopbackPorts: [Int]
    /// Remote TCP ports allowed (the engine needs 443 for providers; tools get none by default).
    public var remotePorts: [Int]
    /// Unix sockets the process may connect to (the engine reaches Agneta's tool broker).
    public var unixSockets: [URL] = []
    /// Readable but never writable, even inside a writable folder.
    public var readOnly: [URL] = []
    /// Any loopback TCP port: for shared engines whose sessions bring different app tool servers.
    public var allLoopback = false
    /// The engine runs a private server of its own on loopback (OpenCode's ACP bridge talks to one):
    /// it may listen on loopback and connect to itself there, and nothing else inbound.
    public var ownLoopbackServer = false
    /// Developer access's outer layer (DeveloperAccess.widen): what it keeps out of the home folder it opens, and the
    /// process's own folders allowed back inside that. Rendered before `denied` and `exceptions`, so a folder the policy
    /// or the engine denies stays denied even inside a folder allowed back here (the last matching rule wins).
    public var outerDenied: [URL] = []
    public var outerExceptions: [URL] = []
    /// Paths denied like `outerDenied`, by regular expression (sandbox syntax): a family of folders, such as every build's
    /// copy of Agneta's data, including ones made after the profile was written.
    public var deniedPatterns: [String] = []
    /// The session's own families of denied paths (SessionPolicy.deniedPatterns), with its own folders allowed back
    /// inside them as the session has them: `sessionWritable` read and written, `sessionReadable` read only. Rendered
    /// first among the denials, so everything after (developer access's outer layer, `denied`, `readOnly`) still holds.
    public var sessionPatterns: [String] = []
    public var sessionWritable: [URL] = []
    public var sessionReadable: [URL] = []
    /// Folders allowed back after `denied` (the last matching rule wins), e.g. a session's own part of a denied folder.
    public var exceptions: [URL] = []
    /// Folders allowed back for reading only, in the outer layer: a program or sign-in inside a folder developer access keeps out.
    public var readExceptions: [URL] = []
    /// The engine's own programs (EngineLaunch.programs): read-only, allowed back after every denial, the policy's
    /// included, so none hides what the engine runs.
    public var programs: [URL] = []
    /// Any TCP host and port (developer access), beyond `remotePorts`.
    public var anyRemote = false
    /// Developer access: commands may use the Security service too, which TLS certificate checks need.
    public var developer = false
    /// Ports never reached, on any address, whatever else is allowed: Agneta's own (its apps' port and diagnostics,
    /// release's and development's, and this instance's when isolated), so nothing a task runs can ask Agneta for a grant
    /// or read its traces, even under developer access's every-port loopback. Another isolated instance's ports, which
    /// any free pair can be, aren't known here and aren't covered.
    public var closedPorts: [Int] = SandboxProfile.agnetaPorts
    /// The repositories in the writable folders, and what of them stays read-only (GitGuard).
    var git = GitGuard.Found()
    public static let agnetaPorts = [47321, 47323, 47331, 47333]

    /// System locations every process needs: binaries, libraries, the toolchain, settings. `/usr` but not `/usr/local`,
    /// where Intel Homebrew keeps its databases' data and its tools' configuration (as `/opt/homebrew` on Apple silicon,
    /// which isn't here either).
    public static let systemReadable =
        [
            "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/lib", "/usr/libexec", "/usr/share", "/usr/standalone",
            "/System", "/Library/Apple", "/Library/Developer",
            "/Library/Frameworks", "/Library/Preferences", "/Applications/Xcode.app",
            "/private/etc", "/private/var/db", "/private/var/run", "/dev"
        ].map { URL(filePath: $0, directoryHint: .isDirectory) }
        + selectedXcode

    /// The developer folder `xcode-select` would pick, as it picks it: `DEVELOPER_DIR`, the folder `xcode-select -s`
    /// chose, else Xcode in /Applications, else the Command Line Tools. A Mac with only Xcode, never switched, has no
    /// link at all (and the system's shims find Xcode through LaunchServices, which commands can't reach).
    static func developerDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        link: () -> String? = {
            try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")
        },
        exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        if let chosen = environment["DEVELOPER_DIR"], exists(chosen) { return chosen }
        if let chosen = link(), exists(chosen) { return chosen }
        return ["/Applications/Xcode.app/Contents/Developer", "/Library/Developer/CommandLineTools"].first(
            where: exists)
    }

    static let developer = developerDirectory()

    /// The selected Xcode's own tools (`git`, `python3`, `make`; `clang`, `cc`, `ld`, `swift`), ahead of `/usr/bin`'s
    /// shims, which go through xcrun and its cache outside the sandbox's folders, and the SDK they build against:
    /// commands get these on PATH and as SDKROOT, so `cc` and `git` run without xcrun (as apps that run Codex do).
    public static let xcodeTools: [String] = {
        guard let developer else { return [] }
        return [developer + "/usr/bin", developer + "/Toolchains/XcodeDefault.xctoolchain/usr/bin"]
            .filter { FileManager.default.fileExists(atPath: $0) }
    }()
    public static let sdkRoot: String? = {
        guard let developer else { return nil }
        // Xcode's, or the Command Line Tools'.
        return [developer + "/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk", developer + "/SDKs/MacOSX.sdk"]
            .first { FileManager.default.fileExists(atPath: $0) }
    }()

    /// The Xcode the developer folder is in, wherever it's installed (`/Applications/Xcode-26.6.0.app`): the system's
    /// `python3`, `cc` and `git` are shims that load it (measured: python3 failed when only Xcode.app was readable).
    /// The Command Line Tools are under /Library/Developer, readable already.
    static let selectedXcode: [URL] = {
        guard let developer else { return [] }
        var url = URL(filePath: developer, directoryHint: .isDirectory)
        while url.path(percentEncoded: false) != "/", url.pathExtension != "app" {
            url = url.deletingLastPathComponent()
        }
        return url.pathExtension == "app" ? [url] : []
    }()

    public init(
        kind: Kind, writable: [URL], denied: [URL], readable: [URL] = [], loopbackPorts: [Int] = [],
        remotePorts: [Int] = []
    ) {
        self.kind = kind
        self.writable = writable
        self.denied = denied
        self.readable = readable
        self.loopbackPorts = loopbackPorts
        self.remotePorts = remotePorts
    }

    /// Paths checked when the session was authorized (already resolved, inside the grant, clear of protected places):
    /// written exactly as checked, never resolved again. Resolving here would let a folder swapped for a symlink
    /// since then widen the profile to wherever the link points, past every check. The sandbox matches real paths,
    /// so a path that has become a symlink grants nothing beyond its original folder.
    public var verbatim: Set<String> = []
    /// Agneta's own roots (its data, the app workspaces, its temp folder), which no session can write: a path under one
    /// is written with the root resolved and the rest literally, never through a link a session planted below it.
    public var literalRoots: [URL] = []

    /// A path for a rule, quoted: verbatim when it was checked, else resolved (Agneta's own folders, system locations).
    func quote(_ url: URL) -> String { Self.quoted(rulePath(url)) }

    /// The path a rule names, unescaped, for comparing paths and checking the file system.
    func rulePath(_ url: URL) -> String {
        let given = url.path(percentEncoded: false).trimmingSuffix("/")
        var literal = verbatim.contains(given) ? given : nil
        if literal == nil {
            for root in literalRoots {
                let real = root.realFileURL.path(percentEncoded: false).trimmingSuffix("/")
                for base in [root.path(percentEncoded: false).trimmingSuffix("/"), real]
                where given.hasPrefix(base + "/") {
                    literal = real + given.dropFirst(base.count)
                    break
                }
                if literal != nil { break }
            }
        }
        return literal ?? url.realFileURL.path(percentEncoded: false).trimmingSuffix("/")
    }

    /// A path as the start of a sandbox regular expression. A `"` would end the rule's `#"…"` (no escape works inside
    /// it: measured, sandbox-exec then refuses the whole profile), so it's matched as any character: the rules built
    /// on this are denials, so they cover that path and, at worst, a neighbour that differs only there.
    static func regexPath(_ path: String) -> String {
        NSRegularExpression.escapedPattern(for: path).replacingOccurrences(of: "\"", with: ".")
    }

    static func quoted(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// A denial's paths: as written, and resolved too when that differs, so it holds whichever way the path is reached.
    func denialPaths(_ url: URL) -> [String] {
        let written = quote(url),
            resolved = Self.quoted(url.realFileURL.path(percentEncoded: false).trimmingSuffix("/"))
        return written == resolved ? [written] : [written, resolved]
    }

    /// Folders a session may write inside but not rename, remove or replace: each writable folder, and each folder
    /// between one and a denied or read-only path inside it. Measured: without this, `mv W elsewhere` carries a denied
    /// file out of its rule (and back), and a folder can be swapped for a link; creating, removing and renaming what's
    /// inside still works with it, and so do the folder's own times and attributes (only its unlink and create are
    /// refused). A folder that doesn't exist yet isn't pinned: it holds nothing yet, a session may make it, and a link
    /// made in its place grants nothing, since the profile names it as it is.
    func pinnedFolders() -> [String] {
        // Raw paths throughout (a folder's name may hold a quote or a backslash); escaped only in the rule.
        let roots = (writable + outerExceptions + exceptions).map(rulePath)
        var pinned = Set(roots)
        for protected in (denied + readOnly + git.protected + git.pinned).map(rulePath) + gitMetadata() {
            for root in roots where protected.hasPrefix(root + "/") {
                var folder = (protected as NSString).deletingLastPathComponent
                while folder.count > root.count {
                    pinned.insert(folder)
                    folder = (folder as NSString).deletingLastPathComponent
                }
            }
        }
        // A repository's `.git` itself too: moved aside, it could be replaced by one with settings of its own.
        pinned.formUnion(git.pinned.map(rulePath))
        return pinned.filter { FileManager.default.fileExists(atPath: $0) }.sorted().map(Self.quoted)
    }

    public func render() -> String {
        let writableRules = writable.map { "(subpath \(quote($0)))" }
        // Reading a folder's contents needs it to be allowed; listing the way there needs its ancestors.
        let allowedReads = (writable + readable + readOnly + programs + Self.systemReadable)
            .flatMap { ["(require-not (subpath \(quote($0))))", "(require-not (path-ancestors \(quote($0))))"] }
            .joined(separator: " ")
        // Programs run only from where reading is allowed: one in a folder it can't read (another project's tools,
        // the user's own scripts) stays out of reach too (measured: exec didn't need read access).
        let allowedExec = (writable + readable + readOnly + programs + Self.systemReadable).map {
            "(require-not (subpath \(quote($0))))"
        }.joined(separator: " ")
        var rules = [
            "(version 1)",
            "(allow default)",
            // Writes only inside the allowed folders and the usual device files.
            "(deny file-write* (require-not (require-any \((writableRules + ["(literal \"/dev/null\")", "(literal \"/dev/tty\")", "(literal \"/dev/dtracehelper\")", "(regex #\"^/dev/fd/\")"]).joined(separator: " ")))))",
            // Reads are allow-listed: the session's folders and system locations only.
            "(deny file-read-data (require-all (require-not (literal \"/\")) \(allowedReads)))",
            "(deny process-exec* (require-all \(allowedExec)))",
            // Any path's existence, size and times may be read (finding the way to a folder needs it), but not a
            // denied one's (below).
            "(allow file-read-metadata)"
        ]
        // `file-read*` leaves out a file's metadata (measured: `stat` of a denied file still answered), so each
        // denial names it too, and each folder allowed back inside one gets it again with the way to it (`mkdir -p`
        // and recursive mkdirs look at every folder on the way).
        func deny(_ filter: String) {
            rules.append("(deny file-read* file-write* \(filter))")
            rules.append("(deny file-read-metadata \(filter))")
        }
        func allowBack(_ folder: URL, write: Bool) {
            rules.append("(allow file-read*\(write ? " file-write*" : "") (subpath \(quote(folder))))")
            rules.append("(allow file-read-metadata (subpath \(quote(folder))) (path-ancestors \(quote(folder))))")
        }
        // The session's own families first, then developer access's outer layer, then the policy's and the engine's
        // own denials and exceptions.
        if !sessionPatterns.isEmpty {
            for pattern in sessionPatterns { deny("(regex #\"\(pattern)\")") }
            for folder in sessionWritable { allowBack(folder, write: true) }
            for folder in sessionReadable { allowBack(folder, write: false) }
        }
        for folder in outerDenied { deny("(subpath \(quote(folder)))") }
        for pattern in deniedPatterns { deny("(regex #\"\(pattern)\")") }
        for folder in outerExceptions { allowBack(folder, write: true) }
        for folder in readExceptions { allowBack(folder, write: false) }
        for folder in denied {
            for path in denialPaths(folder) { deny("(subpath \(path))") }
        }
        for folder in exceptions { allowBack(folder, write: true) }
        for folder in programs { allowBack(folder, write: false) }
        // Last, so no exception (a session's folder allowed back inside a denied one) makes these writable again.
        for folder in readOnly {
            for path in denialPaths(folder) { rules.append("(deny file-write* (subpath \(path)))") }
        }
        // What the user's own git runs later, outside any sandbox, never written here (as Codex and Claude Code keep it):
        // an existing repository's config and hooks, and a hook in any repository, a new one included.
        for path in gitMetadata() { rules.append("(deny file-write* (subpath \(Self.quoted(path))))") }
        for root in writable.map(rulePath) {
            let base = Self.regexPath(root)
            rules.append("(deny file-write* (regex #\"^\(base)/(.*/)?\\.git/(.*/)?hooks/(\(Self.gitHooks))$\"))")
        }
        for folder in pinnedFolders() { rules.append("(deny file-write-unlink file-write-create (literal \(folder)))") }
        // What git runs later, as the user, in the repositories already in the writable folders at any depth
        // (GitGuard, beside `gitMetadata` above): last, so no exception makes them writable again.
        for path in git.protected.map(rulePath) { rules.append("(deny file-write* (subpath \(Self.quoted(path))))") }
        // Network: deny, then allow only what the session needs.
        // Name lookups go through mDNSResponder. Engines need them for their provider, and developer access for the
        // internet; a contained command doesn't, and a lookup of `<data>.example.com` would carry data out, so its
        // commands reach no resolver (loopback addresses are literals).
        if kind == .tool && !developer {
            rules.append("(deny network-outbound)")
        } else {
            rules.append(
                "(deny network-outbound (require-not (remote unix-socket (path-literal \"/private/var/run/mDNSResponder\"))))"
            )
        }
        if allLoopback { rules.append("(allow network-outbound (remote tcp \"localhost:*\"))") }
        for port in loopbackPorts { rules.append("(allow network-outbound (remote tcp \"localhost:\(port)\"))") }
        for port in remotePorts { rules.append("(allow network-outbound (remote tcp \"*:\(port)\"))") }
        if anyRemote { rules.append("(allow network-outbound (remote tcp \"*:*\"))") }
        for socket in unixSockets {
            rules.append("(allow network-outbound (remote unix-socket (path-literal \(quote(socket)))))")
        }
        // Every address form: `localhost` alone misses an IPv4-mapped IPv6 address (`::ffff:127.0.0.1`), which any-host
        // TCP (developer access) would otherwise let through (measured).
        for port in closedPorts {
            rules.append("(deny network-outbound (remote tcp \"localhost:\(port)\"))")
            rules.append("(deny network-outbound (remote tcp \"*:\(port)\"))")
        }
        if ownLoopbackServer {
            rules.append("(allow network-bind (local tcp \"localhost:*\"))")
            rules.append("(allow network-inbound (local tcp \"localhost:*\"))")
            if !allLoopback { rules.append("(allow network-outbound (remote tcp \"localhost:*\"))") }
            rules.append("(deny network-bind network-inbound (require-not (local tcp \"localhost:*\")))")
        } else {
            rules.append("(deny network-bind network-inbound)")
        }
        // Nothing inside can see or signal processes outside its sandbox, script other apps, or have
        // LaunchServices open something outside it (`open x.command` ran in Terminal). Tools never
        // reach the Keychain. Engines must: TLS certificate checks go through the Security service (measured:
        // Codex couldn't reach chatgpt.com without it).
        // Developer access reads other processes' information, as a terminal does: `nohup` needs it to detach from the
        // console (measured: without it, "can't detach from console"). Signalling them stays out. (`ps` is setuid,
        // which no sandbox runs.)
        if !developer { rules.append("(deny process-info* (require-not (target same-sandbox)))") }
        rules += [
            "(deny signal (require-not (target same-sandbox)))",
            "(deny appleevent-send)",
            "(deny lsopen)",
            "(deny mach-lookup (global-name \"com.apple.coreservices.appleevents\") (global-name \"com.apple.coreservices.launchservicesd\"))",
            // System services that make connections for their caller, from outside its sandbox: a page WebKit loads
            // reaches any host and port (measured: past `deny network-outbound`), and so does a background download.
            "(deny mach-lookup (xpc-service-name-prefix \"com.apple.WebKit.\") (global-name-prefix \"com.apple.WebKit.\") (global-name \"com.apple.nsurlsessiond\"))"
        ]
        // A contained command reaches no service but these, none of which acts for it outside: no network on its
        // behalf, no Keychain, no other app's preferences (cfprefsd reads and writes any app's, Terminal's startup
        // command included), no pasteboard. Measured: git, cc, make, python3, perl and swiftc run with only these.
        if kind == .tool, !developer {
            rules.append("(deny mach-lookup)")
            rules.append(
                "(allow mach-lookup " + Self.containedServices.map { "(global-name \"\($0)\")" }.joined(separator: " ")
                    + ")")
        }
        return rules.joined(separator: "\n") + "\n"
    }

    /// The git metadata of each repository at the top of a writable folder (its submodules' and worktrees' too) that
    /// makes git run a program: `config` (core.fsmonitor, core.hooksPath, filters, aliases, includes), `hooks`, and
    /// `commondir`, which would send git to a config and hooks elsewhere (git writes it only when it makes a worktree).
    /// Raw paths. A repository a session makes itself keeps its config writable (`git init` writes it); its hooks are
    /// still kept out by name (`render`). Not covered: repositories deeper in a writable folder, and one a session makes
    /// inside a repository (docs/ARCHITECTURE.md).
    func gitMetadata() -> [String] {
        var paths: [String] = []
        for root in writable.map(rulePath) {
            let git = root + "/.git"
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: git, isDirectory: &isFolder) else { continue }
            // A linked worktree or submodule points Git at its metadata with a .git file. Keep that pointer read-only.
            guard isFolder.boolValue else { paths.append(git); continue }
            func folders(_ name: String) -> [String] {
                ((try? FileManager.default.contentsOfDirectory(atPath: git + "/" + name)) ?? []).sorted().map {
                    git + "/" + name + "/" + $0
                }
            }
            for folder in [git] + folders("modules") + folders("worktrees") {
                paths += ["config", "config.worktree", "hooks", "commondir"].map { folder + "/" + $0 }
            }
        }
        return paths
    }

    /// The hooks git runs, by name (`git help hooks`); `git init` copies only their `.sample`s.
    static let gitHooks = [
        "applypatch-msg", "pre-applypatch", "post-applypatch", "pre-commit", "pre-merge-commit", "prepare-commit-msg",
        "commit-msg", "post-commit", "pre-rebase", "post-checkout", "post-merge", "pre-push", "pre-receive", "update",
        "proc-receive", "post-receive", "post-update", "reference-transaction", "push-to-checkout", "pre-auto-gc",
        "post-rewrite", "sendemail-validate", "fsmonitor-watchman", "p4-changelist", "p4-prepare-changelist",
        "p4-post-changelist", "p4-pre-submit", "post-index-change"
    ].joined(separator: "|")

    /// The services a contained command may look up: user and group names, and logging.
    static let containedServices = [
        "com.apple.system.opendirectoryd.libinfo", "com.apple.system.opendirectoryd.membership",
        "com.apple.system.notification_center", "com.apple.system.logger", "com.apple.logd", "com.apple.diagnosticd"
    ]
}
