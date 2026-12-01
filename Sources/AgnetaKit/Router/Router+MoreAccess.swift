// An app that has access asks for more (`agneta/requestAccess`): another provider, an engine, more tools, folders of
// the user's, or developer access. The user decides in the approval window, which starts from what the app has and
// shows what it adds; a yes changes the grant in place, so its token, workspace, tasks and limits stay, and every
// connection holding it hears what it may use now. Before this, more meant pairing again, which for an app Agneta
// can't verify starts a new grant and cuts off its connections and tasks.
import Foundation

extension Router {
    /// What `asked` adds to `grant`, or nil when the grant already gives all of it.
    struct MoreAccess: Equatable {
        var tools: SessionPolicy.Tools
        /// Folders of the user's asked for that the grant doesn't cover.
        var folders: [URL]
        /// Provider kinds asked for that the grant has no account of.
        var kinds: [AccountKind]
        /// Engines asked for that the grant doesn't allow.
        var engines: [String]
        var developer: Bool
    }

    func more(_ asked: GrantScope.Request, than grant: Grant) -> MoreAccess? {
        let granted = grant.folders.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let folders = asked.folders.filter { folder in !granted.contains { folder.isInside($0) } }
        let kinds = Set(grant.accounts.compactMap { accounts[$0]?.kind })
        let more = MoreAccess(
            tools: asked.tools.rank > grant.tools.rank ? asked.tools : grant.tools,
            folders: folders,
            kinds: (asked.providers ?? []).filter { !kinds.contains($0) },
            engines: (asked.engines ?? []).filter { !grant.engines.allows($0) },
            developer: asked.sandbox == .developer && grant.ceiling != .developer)
        let nothing =
            more.tools == grant.tools && more.folders.isEmpty && more.kinds.isEmpty && more.engines.isEmpty
            && !more.developer
        return nothing ? nil : more
    }

    /// `agneta/requestAccess {"scope"}`: the same scope as pairing, asked by a connection that holds a grant.
    func requestAccess(
        _ appID: UUID, grant: Grant, port: Int?, serverPort: Int?, params: JSONValue?
    ) async -> Result<JSONValue, RPCError> {
        // A script grant's bounds are its checkout's entry in Settings → Developer: nothing widens it from here.
        if grant.script != nil {
            return .failure(
                RPCError(
                    code: -32002,
                    message:
                        "A developer script's grant can't ask for more: change its checkout in Settings → Developer"))
        }
        let asked: GrantScope.Request
        do {
            asked = try GrantScope.requested(params?["scope"], context: context, known: Set(catalog.entries.keys))
        } catch let rejection as PolicyRejection {
            return .failure(rejection.rpcError)
        } catch {
            return .failure(RPCError(code: RPCError.invalidParams, message: "Invalid scope"))
        }
        guard let more = more(asked, than: grant) else {
            return .success(["changed": false, "access": access(grant), "unmet": .array(unmet(asked, grant: grant))])
        }
        guard pairing[appID] == nil else {
            return .failure(
                RPCError(code: RPCError.invalidRequest, message: "An earlier request is waiting for the user"))
        }
        // The app's own workspace stays the grant's last folder; the user's folders are what the window lists.
        let workspace = context.appWorkspaces.map {
            $0.appending(path: grant.id, directoryHint: .isDirectory).realFileURL.path(percentEncoded: false)
        }
        let userFolders = grant.folders.filter { $0 != workspace }.map {
            URL(filePath: $0, directoryHint: .isDirectory)
        }
        // An app Agneta can't verify shows a code again, as when it paired: the window and the app show the same one.
        var code: String?
        if !grant.verified {
            code = String(format: "%06ld", Int.random(in: 0..<1_000_000))
            try? await apps[appID]?.peer.notify(
                "agneta/pairingCode", ["code": .string(code!), "name": .string(grant.app)])
        }
        let peer = port.flatMap { client in serverPort.flatMap { PeerIdentity.forLoopbackPort(client, serverPort: $0) }
        }
        var request = PairingRequest(
            id: UUID(), app: grant.app, peer: grant.verified ? peer : nil, code: code, tools: more.tools,
            folders: userFolders + more.folders)
        request.sandbox = more.developer ? .developer : grant.sandbox
        // The kinds it has and the kinds it asks for; nil (every provider on offer) when it asked for any.
        let had = grant.accounts.compactMap { accounts[$0]?.kind }
        request.providers = asked.providers.map { Array(Set(had + $0)) }
        if case .only(let allowed) = grant.engines {
            request.engines = Array(allowed.union(asked.engines ?? []))
        } else {
            request.engines = nil
        }
        request.current = grant
        request.adds =
            more.kinds.map(\.offerName) + more.engines + more.folders.map { $0.path(percentEncoded: false) }
            + (more.developer ? ["developer access"] : [])
            + (more.tools != grant.tools ? ["\(more.tools.rawValue) tools"] : [])
        pairing[appID] = request.id
        let decision = await approve(request)
        pairing[appID] = nil
        guard let answer = decision, !answer.accounts.isEmpty else {
            return .failure(RPCError(code: -32002, message: "\(grant.app) wasn't given more access"))
        }
        guard !shutDown, apps[appID] != nil, let current = tokens.values.first(where: { $0.id == grant.id }) else {
            return .failure(RPCError(code: RPCError.internalError, message: "The app disconnected or lost access"))
        }
        var changed = current
        changed.accounts = answer.accounts
        changed.engines = answer.engines
        changed.tools = more.tools
        changed.sandbox = answer.sandbox
        changed.folders =
            (userFolders + more.folders).map { $0.path(percentEncoded: false) } + (workspace.map { [$0] } ?? [])
        for (hash, held) in tokens where held.id == grant.id {
            var next = held
            (next.accounts, next.engines, next.tools, next.sandbox, next.folders) = (
                changed.accounts, changed.engines, changed.tools, changed.sandbox, changed.folders
            )
            if next.saved, let commit {
                do { try await commit(hash, next, nil) } catch {
                    return .failure(
                        RPCError(
                            code: RPCError.internalError,
                            message: "Agneta couldn't save \(grant.app)'s access: \(error.localizedDescription)"))
                }
            }
            guard tokens[hash]?.id == grant.id else { continue } // removed while it was saved: stays removed
            tokens[hash] = next
            onEvent(.grantChanged(tokenHash: hash, grant: next))
        }
        await apply(changed)
        return .success(["changed": true, "access": access(changed), "unmet": .array(unmet(asked, grant: changed))])
    }
}
