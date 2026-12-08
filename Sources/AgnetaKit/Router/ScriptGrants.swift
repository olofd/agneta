// Developer script grants (Agneta Dev only): a script started from a checkout the user listed once in Settings →
// Developer gets a grant without the approval window (`agneta/scriptGrant`). Listing the checkout is the approval; what
// a request may get is bounded by that entry (its folders, its developer access), and who may ask is decided by the
// kernel: the process holding the connection, named by its pid, working in the checkout or running a script there.
// The token lives only in the script's memory; Agneta keeps its hash, and the grant ends when the process exits, the
// user revokes it, its checkout is removed, or after a day. The released Agneta never offers it (docs/APP_PROTOCOL.md,
// Developer script grants).
import CryptoKit
import Darwin
import Foundation

/// A checkout the user listed in Settings → Developer, whose scripts Agneta Dev grants access without asking.
public struct DeveloperCheckout: Codable, Sendable, Equatable, Identifiable, Hashable {
    /// The checkout's real path (links resolved). Worktrees and folders under it count as part of it.
    public var path: String
    /// Further folders its scripts' sessions may name, beyond the checkout and the user's toolchains.
    public var folders: [String]
    /// Whether its scripts get developer access (the default) or stay contained.
    public var developerAccess: Bool
    public var added: Date
    public var id: String { path }

    public init(path: String, folders: [String] = [], developerAccess: Bool = true, added: Date = Date()) {
        self.path = path
        self.folders = folders
        self.developerAccess = developerAccess
        self.added = added
    }

    /// A folder as a checkout or one of its folders: its real path, or why it can't be one (the home folder or what
    /// holds it, other apps' private storage, Agneta's own data, launch agents, keychains, `~/.ssh`), by the same rules
    /// as a session's folders.
    public static func folder(_ url: URL, context: PolicyContext) -> Result<String, PolicyRejection> {
        do {
            return .success(
                try SessionPolicy.canonical(url.path(percentEncoded: false), field: "folder", context: context)
                    .path(percentEncoded: false).trimmingSuffix("/"))
        } catch let rejection as PolicyRejection {
            return .failure(rejection)
        } catch {
            return .failure(
                PolicyRejection(field: "folder", reason: "\(url.path(percentEncoded: false)) can't be used"))
        }
    }

    /// The list as Agneta saves it (a setting), tolerant of nothing: an unreadable list is empty.
    public static func decode(_ text: String?) -> [DeveloperCheckout] {
        guard let text, let data = text.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([DeveloperCheckout].self, from: data)) ?? []
    }

    public static func encode(_ checkouts: [DeveloperCheckout]) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(checkouts)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }
}

/// A live developer script grant, as Settings and the log show it: one script process's token. Never holds the token.
/// Every script of a checkout shares one app grant (`grant`): its workspace, its tasks to resume (`session/load` needs
/// the same grant) and its usage; each process has a token of its own (`id`), which ends with that process.
public struct ScriptGrant: Sendable, Equatable, Identifiable {
    /// This process's grant: what Settings revokes and the log names.
    public var id: String
    /// The checkout's app grant, the same for every script of it, across processes and launches.
    public var grant: String
    /// The name the script gave (shown in the menu and Settings).
    public var name: String
    /// The listed checkout it was granted under, and the checkout the script said it runs from (inside it).
    public var entry: String
    public var checkout: String
    /// The script's entry file, when it named one.
    public var script: String?
    public var pid: Int32
    public var started: Date
    public var expires: Date
    public var sandbox: Sandbox
    public var folders: [String]
    /// Tasks opened under it so far.
    public var tasks = 0

    /// How a task under it is shown: "Example (development), script build.ts".
    public var taskLabel: String {
        script.map { "\(name), script \(URL(filePath: $0).lastPathComponent)" } ?? "\(name), developer script"
    }

    /// What a task's trace and Agneta's records say about the grant it ran under.
    public var record: JSONValue {
        [
            "id": .string(id), "kind": "auto-accepted-script", "grant": .string(grant), "checkout": .string(checkout),
            "script": script.map(JSONValue.string) ?? .null
        ]
    }
}

extension DeveloperCheckout {
    /// The app grant every script of this checkout shares: stable for its path, so a task one script started can be
    /// resumed by the next.
    public var grantID: String {
        "sg_" + SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Why a script grant ended, as the log and Settings say it.
public enum ScriptGrantEnd: String, Sendable {
    case processExited = "process exited"
    case revoked
    case expired
    case checkoutRemoved = "checkout removed"
}

/// How Agneta Dev checks a script grant request: the kernel's answers, replaceable in tests.
public struct ScriptGrantLookup: Sendable {
    /// The processes holding the connection: its client port, and Agneta's.
    public var connection: @Sendable (_ client: Int, _ server: Int) -> [pid_t]
    public var workingDirectory: @Sendable (pid_t) -> String?
    public var arguments: @Sendable (pid_t) -> [String]?
    /// Calls the handler once when the process exits; returns what stops watching.
    public var watchExit: @Sendable (pid_t, @escaping @Sendable () -> Void) -> @Sendable () -> Void
    /// Whether the process is sandboxed (nil: can't tell, which refuses).
    public var sandboxed: @Sendable (pid_t) -> Bool?
    /// The process as an instance (pid and start time).
    public var instance: @Sendable (pid_t) -> ToolReach.Instance?
    /// The process's parent (nil: gone, or can't tell).
    public var parent: @Sendable (pid_t) -> pid_t?
    /// How long a grant lasts at most.
    public var lifetime: Duration

    public init(
        connection: @escaping @Sendable (Int, Int) -> [pid_t],
        workingDirectory: @escaping @Sendable (pid_t) -> String?, arguments: @escaping @Sendable (pid_t) -> [String]?,
        watchExit: @escaping @Sendable (pid_t, @escaping @Sendable () -> Void) -> @Sendable () -> Void,
        sandboxed: @escaping @Sendable (pid_t) -> Bool? = ProcessFacts.isSandboxed,
        instance: @escaping @Sendable (pid_t) -> ToolReach.Instance? = ProcessFacts.instance(of:),
        parent: @escaping @Sendable (pid_t) -> pid_t? = PeerIdentity.parent(of:),
        lifetime: Duration = .seconds(86_400)
    ) {
        self.sandboxed = sandboxed
        self.instance = instance
        self.parent = parent
        self.connection = connection
        self.workingDirectory = workingDirectory
        self.arguments = arguments
        self.watchExit = watchExit
        self.lifetime = lifetime
    }

    public static let system = ScriptGrantLookup(
        connection: { PeerIdentity.owners(ofLoopbackPort: $0, serverPort: $1) },
        workingDirectory: ProcessFacts.workingDirectory(of:), arguments: ProcessFacts.arguments(of:),
        watchExit: ProcessFacts.watchExit)
}
