// `agneta/scriptGrant`: a developer script's grant, given without the approval window (ScriptGrants). Every condition
// is checked before anything is granted, each refusal says in one sentence which one failed, and nothing here ever asks
// the user: the user's approval was listing the checkout in Settings → Developer.
import Foundation

extension Router {
    static let notAllowed: Int64 = -32002

    /// Offers script grants (Agneta Dev), for these checkouts. Called again when the user changes them: a checkout
    /// removed or changed ends the grants made under it, since they were made on its old terms, and a removed one's
    /// workspace goes with it.
    public func setDeveloperCheckouts(_ checkouts: [DeveloperCheckout], lookup: ScriptGrantLookup? = nil) async {
        if let lookup { scriptGrantLookup = lookup }
        let before = developerCheckouts ?? []
        developerCheckouts = checkouts
        let changed = Set(before).subtracting(checkouts).map(\.path)
        for live in scriptGrants.values where changed.contains(live.grant.entry) {
            await endScriptGrant(live.grant.id, .checkoutRemoved)
        }
        let kept = Set(checkouts.map(\.path))
        for removed in before where !kept.contains(removed.path) {
            if let root = context.appWorkspaces {
                try? FileManager.default.removeItem(
                    at: root.appending(path: removed.grantID, directoryHint: .isDirectory))
            }
        }
    }

    /// The live script grants, oldest first, for Settings.
    public func scriptGrantList() -> [ScriptGrant] {
        scriptGrants.values.map(\.grant).sorted { $0.started < $1.started }
    }

    /// Ends one script process's grant: its token stops working, and the tasks and connections that came in with it
    /// stop and close. Revoked, they're stopped by the user (`stoppedBy: "user"`); otherwise by the grant's end
    /// (`stoppedBy: "grant"`, with the reason). Other scripts of the same checkout keep theirs.
    public func endScriptGrant(_ id: String, _ reason: ScriptGrantEnd) async {
        guard let live = scriptGrants.removeValue(forKey: id) else { return }
        live.stopWatching()
        live.expiry.cancel()
        // A revoked process asks in vain from now on: Revoke means this script, not this request.
        if reason == .revoked { revokedScripts.insert(live.instance) }
        onEvent(.scriptGrantEnded(live.grant, reason))
        tokens = tokens.filter { $0.value.script?.id != id }
        let affected = apps.filter { $0.value.grant?.script?.id == id }.map(\.key)
        // As Remove Access does: the connection answers nothing more until it's closed below.
        for appID in affected {
            apps[appID]?.grant = nil
            apps[appID]?.revoked = true
        }
        for appID in affected {
            for (session, entry) in sessions where entry.app == appID {
                if reason == .revoked {
                    await stop(session)
                } else {
                    await stop(session, byLimit: nil, by: "grant", reason: "the script grant ended: \(reason.rawValue)")
                }
            }
            if let app = apps[appID] { await hangUp(app, reason: "script grant ended: \(reason.rawValue)") }
        }
    }

    /// How many live grants one process may hold, and how many refusals a minute the log hears of.
    static let grantsPerProcess = 8
    static let refusalsLogged = 10
    /// How many requests the kernel is asked about every ten seconds.
    static let scansPerTenSeconds = 20

    /// What the kernel said about a requesting process.
    enum ProcessCheck: Sendable {
        case notHeld
        case sandboxed(ToolReach.Instance)
        case elsewhere(ToolReach.Instance)
        case running(ToolReach.Instance)
    }

    /// `agneta/scriptGrant {"name", "kind", "checkout", "script", "pid", "scope"}`, before `initialize`.
    func scriptGrant(_ appID: UUID, port: Int?, serverPort: Int?, params: JSONValue?) async -> Result<
        JSONValue, RPCError
    > {
        guard let checkouts = developerCheckouts else {
            return .failure(RPCError(code: RPCError.methodNotFound, message: "Agneta doesn't offer agneta/scriptGrant"))
        }
        guard apps[appID]?.grant == nil else {
            return .failure(RPCError(code: RPCError.invalidRequest, message: "This connection already has a grant"))
        }
        let request: Request
        switch Self.parseScriptGrant(params, context: context, known: Set(catalog.entries.keys)) {
        case .success(let parsed): request = parsed
        case .failure(let error): return .failure(error)
        }
        func refuse(_ reason: String) -> Result<JSONValue, RPCError> {
            // The log hears of a few a minute: anything on this Mac can ask, as often as it likes.
            let now = Date()
            refusalTimes.removeAll { now.timeIntervalSince($0) > 60 }
            if refusalTimes.count < Self.refusalsLogged {
                refusalTimes.append(now)
                onEvent(
                    .scriptGrantRefused(
                        name: request.name, checkout: request.checkout.path(percentEncoded: false), pid: request.pid,
                        reason: reason))
            }
            return .failure(RPCError(code: Self.notAllowed, message: reason))
        }
        let checkout = request.checkout
        let shown = checkout.path(percentEncoded: false).trimmingSuffix("/")
        // 1. A checkout the user listed (worktrees and folders under it count as part of it); of nested ones, the
        // innermost, whose terms are the most particular.
        guard
            let entry = checkouts.filter({ checkout.isInside(URL(filePath: $0.path).realFileURL) })
                .max(by: { $0.path.count < $1.path.count })
        else {
            return refuse(
                "Agneta Dev auto-accepts script grants only for checkouts in Settings → Developer: \(shown) isn't one.")
        }
        // 2. The process holding this connection is the one named, as one instance throughout (its start time: a pid
        // used again by another process is never taken for it), outside any sandbox (an Agneta task, and everything
        // it starts, is inside one: it must never grant itself more), working in the checkout or running a script
        // there. Asked of the kernel off the router (finding a connection's holder reads every process's
        // descriptors), and only so often: anything on this Mac can ask.
        let asked = Date()
        scriptGrantScans.removeAll { asked.timeIntervalSince($0) > 10 }
        guard scriptGrantScans.count < Self.scansPerTenSeconds else {
            return refuse("Agneta Dev is checking many script grant requests: try again in a few seconds.")
        }
        scriptGrantScans.append(asked)
        let lookup = scriptGrantLookup
        let pid = request.pid, script = request.script
        let facts = await Task.detached { () -> ProcessCheck in
            let owners = port.flatMap { client in serverPort.map { lookup.connection(client, $0) } } ?? []
            guard owners == [pid], let instance = lookup.instance(pid) else { return .notHeld }
            guard lookup.sandboxed(pid) == false else { return .sandboxed(instance) }
            let cwd = lookup.workingDirectory(pid).map { URL(filePath: $0, directoryHint: .isDirectory).realFileURL }
            let fromCheckout = cwd?.isInside(checkout) == true
            let runsScript =
                script.map { script in
                    script.isInside(checkout)
                        && (lookup.arguments(pid) ?? []).dropFirst().contains { argument in
                            let url =
                                argument.hasPrefix("/")
                                ? URL(filePath: argument) : cwd.map { $0.appending(path: argument) }
                            return url?.realFileURL == script
                        }
                } ?? false
            guard fromCheckout || runsScript, lookup.instance(pid) == instance else { return .elsewhere(instance) }
            return .running(instance)
        }.value
        // The connection may have gone, or got a grant, while the kernel was asked.
        guard let app = apps[appID], app.grant == nil, developerCheckouts?.contains(entry) == true else {
            return .failure(RPCError(code: RPCError.invalidRequest, message: "This connection changed while it asked"))
        }
        let instance: ToolReach.Instance
        switch facts {
        case .notHeld: return refuse("This connection isn't held by process \(request.pid) alone.")
        case .sandboxed:
            return refuse("Process \(request.pid) runs in a sandbox: script grants are for scripts the developer runs.")
        case .elsewhere: return refuse("This connection's process isn't running from \(shown).")
        case .running(let running): instance = running
        }
        // Those gone since are forgotten: a pid used again is another process.
        revokedScripts = revokedScripts.filter { lookup.instance($0.pid) == $0 }
        guard !revokedScripts.contains(instance) else {
            return refuse(
                "The developer revoked process \(request.pid)'s script grant in Agneta: start the script again.")
        }
        guard scriptGrants.values.count(where: { $0.grant.pid == request.pid }) < Self.grantsPerProcess else {
            return refuse("Process \(request.pid) already holds \(Self.grantsPerProcess) script grants.")
        }
        // 3. No wider than the checkout and the folders listed with it. The user's toolchains aren't grant folders:
        // developer access reads them already, read-only, without their credentials.
        let roots = [URL(filePath: entry.path).realFileURL] + entry.folders.map { URL(filePath: $0).realFileURL }
        if let outside = request.scope.folders.first(where: { folder in !roots.contains { folder.isInside($0) } }) {
            return refuse(
                "Script grants cover the checkout and the folders listed with it: \(outside.path(percentEncoded: false).trimmingSuffix("/")) is outside; add it to this checkout in Settings → Developer."
            )
        }
        // 4. Developer access, unless the app asks for less or the user turned it off for this checkout.
        let sandbox: Sandbox = request.scope.sandbox == .contained || !entry.developerAccess ? .contained : .developer
        let kinds = Set(request.scope.providers ?? AccountKind.allCases)
        let id = "sg_" + SecureRandom.bytes(8).map { String(format: "%02x", $0) }.joined()
        let shared = entry.grantID
        let now = Date()
        var info = ScriptGrant(
            id: id, grant: shared, name: request.name, entry: entry.path,
            checkout: checkout.path(percentEncoded: false),
            script: request.script?.path(percentEncoded: false), pid: request.pid, started: now,
            expires: now.addingTimeInterval(Double(lookup.lifetime.components.seconds)), sandbox: sandbox,
            folders: request.scope.folders.map { $0.path(percentEncoded: false) })
        var grant = Grant(
            id: shared, app: request.name,
            accounts: accounts.keys.filter { accounts[$0].map { kinds.contains($0.kind) } ?? false }
                .sorted(),
            engines: request.engines, tools: request.scope.tools, folders: info.folders, remembered: true,
            sandbox: sandbox)
        // The checkout's own workspace, as a paired app's: shared by its scripts, kept between them.
        if let root = context.appWorkspaces {
            let workspace = root.appending(path: shared, directoryHint: .isDirectory)
            guard
                (try? FileManager.default.createDirectory(
                    at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
            else {
                return .failure(
                    RPCError(code: RPCError.internalError, message: "Agneta couldn't create the script's workspace"))
            }
            grant.folders.append(workspace.realFileURL.path(percentEncoded: false))
        }
        info.folders = grant.folders
        grant.script = info
        let token = Self.newToken()
        tokens[Self.hash(token)] = grant
        apps[appID]?.grant = grant
        // It ends with its process, or after its lifetime, whichever comes first. The watch is on this instance: if
        // the pid is already another process's, the grant ends at once.
        let stop = lookup.watchExit(request.pid) { [weak self] in
            Task { await self?.endScriptGrant(id, .processExited) }
        }
        let lifetime = lookup.lifetime
        let expiry = Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            await self?.endScriptGrant(id, .expired)
        }
        scriptGrants[id] = LiveScriptGrant(grant: info, instance: instance, stopWatching: stop, expiry: expiry)
        onEvent(.scriptGrantStarted(info))
        if lookup.instance(request.pid) != instance {
            Task { await self.endScriptGrant(id, .processExited) }
        }
        var unmet = unmet(request.scope, grant: grant)
        if request.scope.sandbox != .contained, !entry.developerAccess {
            unmet.append([
                "sandbox": "developer", "reason": "developer access is off for this checkout in Settings → Developer"
            ])
        }
        return .success([
            "token": .string(token), "remembered": false, "access": access(grant), "unmet": .array(unmet),
            "grant": [
                "id": .string(id), "appGrant": .string(shared), "checkout": .string(info.checkout),
                "expiresAt": .string(TraceWriter.timestamp(info.expires))
            ]
        ])
    }

    /// A script grant request, parsed strictly: an unknown field or a wrong type is refused, never ignored.
    struct Request {
        var name: String
        var checkout: URL
        var script: URL?
        var pid: Int32
        var scope: GrantScope.Request
        var engines: EngineAllowance
    }

    static func parseScriptGrant(_ params: JSONValue?, context: PolicyContext, known: Set<String>) -> Result<
        Request, RPCError
    > {
        func invalid(_ field: String, _ reason: String) -> Result<Request, RPCError> {
            .failure(PolicyRejection(field: field, reason: reason).rpcError)
        }
        guard let fields = params?.objectValue else { return invalid("params", "expected an object") }
        let unknown = Set(fields.keys).subtracting(["name", "kind", "checkout", "script", "pid", "scope"])
        guard unknown.isEmpty else {
            return invalid("params", "unknown fields \(unknown.sorted().joined(separator: ", "))")
        }
        guard let name = fields["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
            name.count <= 100
        else { return invalid("name", "expected the script's name, at most 100 characters") }
        guard fields["kind"]?.stringValue == "developer-script" else {
            return invalid("kind", "expected developer-script")
        }
        guard let path = fields["checkout"]?.stringValue, path.hasPrefix("/") else {
            return invalid("checkout", "expected the checkout's absolute path")
        }
        var script: URL?
        switch fields["script"] {
        case nil, .null?: script = nil
        case .string(let value)? where value.hasPrefix("/"): script = URL(filePath: value).realFileURL
        default: return invalid("script", "expected the script's absolute path, or null")
        }
        guard let pid = fields["pid"]?.intValue, pid > 0, pid <= Int64(Int32.max) else {
            return invalid("pid", "expected the requesting process's id")
        }
        let scope: GrantScope.Request
        do { scope = try GrantScope.requested(fields["scope"], context: context, known: known) } catch let rejection
            as PolicyRejection
        {
            return .failure(rejection.rpcError)
        } catch {
            return invalid("scope", "invalid")
        }
        // `"all"` engines include those Agneta adds later, as the approval window's default does.
        let engines: EngineAllowance =
            fields["scope"]?["engines"].map { $0.stringValue == "all" ? .all : .only(Set(scope.engines ?? [])) } ?? .all
        return .success(
            Request(
                name: name, checkout: URL(filePath: path, directoryHint: .isDirectory).realFileURL, script: script,
                pid: Int32(pid), scope: scope, engines: engines))
    }

    /// Whether a connection presenting a script grant's token is held by that grant's process, or by processes it
    /// started, none of them sandboxed: the token alone, read by anything else (an Agneta task the script started
    /// included), isn't enough.
    func scriptGrantHeld(_ id: String, port: Int?, serverPort: Int?) async -> Bool {
        guard let instance = scriptGrants[id]?.instance else { return false }
        let lookup = scriptGrantLookup
        return await Task.detached {
            let owners = port.flatMap { client in serverPort.map { lookup.connection(client, $0) } } ?? []
            return !owners.isEmpty
                && owners.allSatisfy { pid in
                    guard lookup.sandboxed(pid) == false else { return false }
                    var current = pid
                    for _ in 0..<64 {
                        if lookup.instance(current) == instance { return true }
                        guard let parent = lookup.parent(current), parent > 1, parent != current else { return false }
                        current = parent
                    }
                    return false
                }
        }.value
    }
}
