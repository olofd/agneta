// What a user allows an app when they pair it, and how every session is held to
// it. The app asks for a scope with `agneta/pair` (the most built-in tools it
// will use, and the folders it will work in); the approval window shows it; the
// grant keeps it; and each session's policy must fit inside: no more tools, no
// folder outside the granted ones. A session can't widen what the user saw.
import Foundation

extension SessionPolicy.Tools: Codable {
    /// Ordered by what the engine may do: app-only < read < workspace.
    var rank: Int {
        switch self {
        case .appOnly: 0
        case .read: 1
        case .workspace: 2
        }
    }
}

public enum GrantScope {
    /// What an app asks for when it pairs. Each part narrows the approval window to it; left out, the user decides.
    public struct Request: Sendable, Equatable {
        /// The most built-in tools, and folders of the user's beyond the app's own workspace.
        public var tools: SessionPolicy.Tools = .appOnly
        public var folders: [URL] = []
        /// The provider kinds asked for: nil leaves it to the user (one provider ticked to start), every kind for "all".
        public var providers: [AccountKind]?
        /// The engines asked for: nil for all of them.
        public var engines: [String]?
        /// The mode asked for: nil for any (the window's picker starts on developer access).
        public var sandbox: Sandbox?
        public init(
            tools: SessionPolicy.Tools = .appOnly, folders: [URL] = [], providers: [AccountKind]? = nil,
            engines: [String]? = nil, sandbox: Sandbox? = nil
        ) {
            (self.tools, self.folders, self.providers, self.engines, self.sandbox) = (
                tools, folders, providers, engines, sandbox
            )
        }
    }

    /// The scope an app asks for: `{"tools": "app-only" | "read" | "workspace", "folders": [absolute paths],
    /// "providers": "all" | [kinds], "engines": "all" | [engine ids], "sandbox": "contained" | "developer" | "any"}`.
    /// No scope asks for app-only tools and no folders of the user's (the app still gets its own workspace), and leaves
    /// providers, engines and mode to the user. Folders follow the session policy's rules: absolute, and nothing that
    /// reaches the home folder as a whole, other apps' storage, Agneta's data or secrets. `engines` names engines Agneta
    /// knows (`known`); an unknown kind or engine is refused, with the ones there are.
    public static func requested(_ value: JSONValue?, context: PolicyContext, known engines: Set<String>) throws
        -> Request
    {
        guard let value, value != .null else { return Request() }
        guard let fields = value.objectValue else {
            throw PolicyRejection(field: "scope", reason: "expected an object")
        }
        let unknown = Set(fields.keys).subtracting(["tools", "folders", "sandbox", "providers", "engines"])
        guard unknown.isEmpty else {
            throw PolicyRejection(field: "scope", reason: "unknown fields \(unknown.sorted().joined(separator: ", "))")
        }
        var request = Request()
        if let raw = fields["tools"] {
            guard let name = raw.stringValue, let parsed = SessionPolicy.Tools(rawValue: name) else {
                throw PolicyRejection(field: "scope.tools", reason: "expected app-only, read or workspace")
            }
            request.tools = parsed
        }
        if let raw = fields["folders"] {
            guard let items = raw.arrayValue else {
                throw PolicyRejection(field: "scope.folders", reason: "expected a list of absolute paths")
            }
            for item in items {
                guard let path = item.stringValue else {
                    throw PolicyRejection(field: "scope.folders", reason: "expected absolute paths")
                }
                let folder = try SessionPolicy.canonical(path, field: "scope.folders", context: context)
                try refuseAgnetaWork(folder, context: context)
                request.folders.append(folder)
            }
        }
        if let raw = fields["sandbox"] {
            switch raw.stringValue {
            case "any"?: request.sandbox = nil
            case let name? where Sandbox(rawValue: name) != nil: request.sandbox = Sandbox(rawValue: name)
            default: throw PolicyRejection(field: "scope.sandbox", reason: "expected contained, developer or any")
            }
        }
        if let raw = fields["providers"] {
            let kinds = AccountKind.allCases.map(\.rawValue)
            request.providers = try list(raw, field: "scope.providers", all: kinds, valid: kinds).compactMap(
                AccountKind.init(rawValue:))
        }
        if let raw = fields["engines"] {
            request.engines = try list(raw, field: "scope.engines", all: engines.sorted(), valid: engines.sorted())
        }
        return request
    }

    /// `"all"`, or a non-empty list of distinct known names.
    private static func list(_ raw: JSONValue, field: String, all: [String], valid: [String]) throws -> [String] {
        if raw.stringValue == "all" { return all }
        guard let items = raw.arrayValue?.compactMap(\.stringValue), items.count == raw.arrayValue?.count,
            !items.isEmpty
        else {
            throw PolicyRejection(
                field: field, reason: "expected \"all\" or a list of: \(valid.joined(separator: ", "))")
        }
        if let bad = items.first(where: { !valid.contains($0) }) {
            throw PolicyRejection(field: field, reason: "\(bad) isn't one of: \(valid.joined(separator: ", "))")
        }
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    /// Why a session doesn't fit its app's grant, or nil when it does: no more built-in tools than granted, and
    /// every folder it names (workspace, readable, writable, read-only) inside a granted folder.
    public static func check(_ policy: SessionPolicy, against grant: Router.Grant) -> PolicyRejection? {
        if policy.tools.rank > grant.tools.rank {
            return PolicyRejection(
                field: "tools",
                reason: "\(grant.app) was allowed \(grant.tools.rawValue) tools, not \(policy.tools.rawValue)")
        }
        // Real paths on both sides (/tmp is /private/tmp): the policy's folders are resolved when parsed, the grant's when
        // the app paired, and never again: a session may have replaced a granted folder, or one above a granted
        // folder, with a link to somewhere it wasn't granted.
        let granted = grant.folders.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let named =
            [("cwd", policy.workspace)] + policy.readable.map { ("readable", $0) }
            + policy.writable.map { ("writable", $0) }
            + policy.readOnly.map { ("readOnly", $0) }
        for (field, folder) in named where !granted.contains(where: { folder.isInside($0) }) {
            return PolicyRejection(
                field: field,
                reason: "\(folder.path(percentEncoded: false)) is outside the folders \(grant.app) was allowed")
        }
        return nil
    }

    /// Whether `url` (a real path) is inside one of the folders `grant` allows, its own workspace included.
    static func inGrantedFolder(_ url: URL, _ grant: Router.Grant) -> Bool {
        grant.folders.contains { url.isInside(URL(filePath: $0, directoryHint: .isDirectory)) }
    }

    /// Why a session's `toolSockets` and `toolPorts` reach past its app, or nil when they don't. Under Contained a
    /// socket must be inside a granted folder or served by the app itself, and a port served by the app itself, as
    /// found when the session opened (`servedByApp`, ToolReach). `sandbox` is what the task can really do: developer
    /// access reaches every local server, as a terminal does, and is never narrowed here.
    public static func reach(_ policy: SessionPolicy, against grant: Router.Grant, sandbox: Sandbox) -> PolicyRejection?
    {
        guard sandbox == .contained else { return nil }
        let who =
            grant.verified && grant.team != nil
            ? "\(grant.app) (a process signed by its developer)" : "\(grant.app)'s own process or one it started"
        let limit = "; developer access allows it"
        for socket in policy.toolSockets where !inGrantedFolder(socket, grant) {
            let path = socket.path(percentEncoded: false)
            guard !policy.servedByApp.contains(.socket(path)) else { continue }
            return PolicyRejection(
                field: "toolSockets",
                reason:
                    "\(path) is outside the folders \(grant.app) was allowed, and isn't served by \(who): a contained "
                    + "task reaches only its app's own sockets and those in its folders" + limit)
        }
        for port in policy.toolPorts where !policy.servedByApp.contains(.port(port)) {
            return PolicyRejection(
                field: "toolPorts",
                reason:
                    "loopback port \(port) isn't served by \(who): a contained task reaches only its app's own "
                    + "ports" + limit)
        }
        return nil
    }

    /// Agneta's own working places, which no folder an app is granted may reach: every app's workspace and build
    /// caches (the app gets its own workspace without asking), and Agneta's items in the temp folder (engines' temp
    /// folders, the tool broker's socket, downloads), or the temp folder whole. A folder elsewhere in the temp folder
    /// is the app's to ask for. Case is ignored, as the disk ignores it: a path that doesn't exist yet keeps the case
    /// it was written in.
    static func refuseAgnetaWork(_ folder: URL, context: PolicyContext) throws {
        func reaches(_ place: URL) -> Bool {
            folder.isInside(place, ignoringCase: true) || place.isInside(folder, ignoringCase: true)
        }
        let reason = "\(folder.path(percentEncoded: false)) reaches Agneta's own working files"
        if let workspaces = context.appWorkspaces?.realFileURL, reaches(workspaces) {
            throw PolicyRejection(field: "scope.folders", reason: reason)
        }
        let temp = FileManager.default.temporaryDirectory.realFileURL
        if temp.isInside(folder, ignoringCase: true) { throw PolicyRejection(field: "scope.folders", reason: reason) }
        // The folder's first name inside the temp folder, if it's inside it.
        var item = folder.standardized
        while item.pathComponents.count > temp.pathComponents.count + 1 { item = item.deletingLastPathComponent() }
        if item.pathComponents.count == temp.pathComponents.count + 1,
            item.deletingLastPathComponent().isInside(temp, ignoringCase: true),
            item.lastPathComponent.wholeMatch(of: agnetaTempItem.ignoresCase()) != nil
        {
            throw PolicyRejection(field: "scope.folders", reason: reason)
        }
    }

    /// What Agneta keeps in the temp folder: Claude Code engines' temp folders (`agneta-e…`, ClaudeCodeAdapter), a
    /// Claude plan's (`agneta-c…`, Subscription), the tool broker's socket (`agneta-<pid>-<id>.sock`, EngineSupervisor),
    /// downloads in progress, and app workspaces where there's no data folder for them.
    nonisolated(unsafe) static let agnetaTempItem =
        /agneta-(?:[ec][0-9a-z]{1,8}|[0-9]+-[0-9a-f]{8}\.sock|download-[0-9A-F-]{36}|apps)/

    /// Whether the app connecting with a verified grant's token is still that app: same signing identifier and
    /// team, with a checkable signature. A token alone (copied to another program) isn't enough. Grants made
    /// without a verified identity have nothing to compare, and pass.
    public static func identityMatches(_ grant: Router.Grant, _ peer: PeerIdentity?) -> Bool {
        guard grant.verified else { return true }
        guard let peer, peer.trusted, peer.identifier == grant.identifier else { return false }
        return grant.team == nil || peer.team == grant.team
    }
}
