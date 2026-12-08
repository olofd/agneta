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
        let tools = asked.tools.rank > grant.tools.rank ? asked.tools : grant.tools
        let more = MoreAccess(
            tools: tools,
            folders: folders,
            kinds: (asked.providers ?? []).filter { !kinds.contains($0) },
            engines: (asked.engines ?? []).filter { !grant.engines.allows($0) },
            // Developer access is for workspace tools (Grant.ceiling): without them it would be asked for, allowed and
            // still not given; `unmet` says why instead.
            developer: asked.sandbox == .developer && grant.ceiling != .developer && tools == .workspace)
        let nothing =
            more.tools == grant.tools && more.folders.isEmpty && more.kinds.isEmpty && more.engines.isEmpty
            && !more.developer
        return nothing ? nil : more
    }

    /// The grant as it is now (`current`), with what the user allowed of what was asked. The window showed the grant as
    /// it was when asked (`shown`); what Settings changed since stays changed, whichever way (a provider or engine taken
    /// away or added, the mode lowered or raised), as does a folder another request added: the answer adds what was
    /// asked, and takes away only what the user unticked of what the window showed.
    static func granting(
        _ answer: PairingAnswer, more: MoreAccess, to current: Grant, shown: Grant, workspace: String?
    ) -> Grant {
        var changed = current
        let takenMeanwhile = Set(shown.accounts).subtracting(current.accounts)
        let addedMeanwhile = current.accounts.filter { !shown.accounts.contains($0) }
        let answered = answer.accounts.filter { !takenMeanwhile.contains($0) }
        changed.accounts = answered + addedMeanwhile.filter { !answered.contains($0) }
        // Engines the window offered: the allowance it showed and what was asked; the user's answer within that. When
        // Settings changed the allowance meanwhile, that's kept, with the engines the user allowed of those asked.
        let asked = EngineAllowance.only(Set(more.engines))
        if current.engines == shown.engines {
            changed.engines = answer.engines.intersection(shown.engines.union(asked))
        } else {
            changed.engines = current.engines.union(answer.engines.intersection(asked))
        }
        changed.tools = more.tools.rank > current.tools.rank ? more.tools : current.tools
        // Developer access asked for: the user's answer. Otherwise the window showed the mode, and only a change made
        // there (lowering it) is applied; left as shown, Settings' mode stands.
        if more.developer {
            changed.sandbox = answer.sandbox
        } else if answer.sandbox != shown.sandbox {
            changed.sandbox = min(answer.sandbox, current.sandbox)
        }
        let added = more.folders.map { $0.path(percentEncoded: false) }
        let held = current.folders.filter { $0 != workspace }
        changed.folders = held + added.filter { !held.contains($0) } + (workspace.map { [$0] } ?? [])
        return changed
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
        // Taken before anything waits (sending the code), so a second request at once finds this one.
        let requestID = UUID()
        pairing[appID] = requestID
        defer { if pairing[appID] == requestID { pairing[appID] = nil } }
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
            // Gone meanwhile: there's no one to show the window for.
            guard pairing[appID] == requestID else {
                return .failure(RPCError(code: RPCError.internalError, message: "The app disconnected"))
            }
        }
        let peer = grant.verified ? await identify(port, serverPort: serverPort) : nil
        guard pairing[appID] == requestID else {
            return .failure(RPCError(code: RPCError.internalError, message: "The app disconnected"))
        }
        var request = PairingRequest(
            id: requestID, app: grant.app, peer: grant.verified ? peer : nil, code: code, tools: more.tools,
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
        let decision = await approve(request)
        guard let answer = decision, !answer.accounts.isEmpty else {
            return .failure(RPCError(code: -32002, message: "\(grant.app) wasn't given more access"))
        }
        guard !shutDown, pairing[appID] == requestID, apps[appID]?.grant?.id == grant.id else {
            return .failure(RPCError(code: RPCError.internalError, message: "The app disconnected or lost access"))
        }
        // The app's own grant only: its Allow Once grants aren't widened.
        do {
            try await change(grant: grant.id, andItsAllowOnce: false) {
                $0 = Self.granting(answer, more: more, to: $0, shown: grant, workspace: workspace)
            }
        } catch {
            return .failure(
                RPCError(
                    code: RPCError.internalError,
                    message: "Agneta couldn't save \(grant.app)'s access: \(error.localizedDescription)"))
        }
        guard !shutDown, pairing[appID] == requestID, let now = apps[appID]?.grant, now.id == grant.id else {
            return .failure(RPCError(code: RPCError.internalError, message: "The app disconnected or lost access"))
        }
        return .success(["changed": true, "access": access(now), "unmet": .array(unmet(asked, grant: now))])
    }
}
