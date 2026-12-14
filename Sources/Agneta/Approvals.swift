// Apps asking for access, as the approval window shows them: one at a time, each answered exactly once (by the user,
// by closing its window, by its app going away, after five minutes, or by Reset), in AgnetaKit's ApprovalQueue. The
// five minutes start again, and the app hears so, while the user connects a provider from the window. In Agneta Dev,
// developer tools may answer too (`answer(_:allow:remember:)`), through the same settle as the window's buttons.
import AgnetaKit
import Foundation
import Observation

@MainActor @Observable
final class Approvals {
    /// An app asking, with what the user has ticked so far.
    struct Request: Identifiable, Sendable {
        /// The router's pairing request id.
        let id: UUID
        var app: String
        var identifier: String?
        var verified: Bool
        var code: String
        /// The providers ticked: one to start with, which the user adds to deliberately.
        var allowed: Set<String>
        /// The engines ticked (Advanced): every one to start with, since the app picks per task.
        var engines: Set<String>
        /// What the app asks to do: the most built-in tools, and folders of the user's beyond its own workspace.
        var tools: SessionPolicy.Tools = .appOnly
        var folders: [URL] = []
        /// The app has remembered access already, which Always Allow replaces (Router.sameApp).
        var replaces = false
        /// Return must never replace a remembered grant or approve an unverified caller.
        var hasDefaultApproval: Bool { verified && !replaces && !allowed.isEmpty }
        /// The most its tasks may do: where the app's own ask starts it (full power unless it asks for less).
        var sandbox: Sandbox = .default
        /// What the app asked for, which narrows the window: the provider kinds it named (nil: the user picks among
        /// all), whether it named its engines, and whether it asked for contained (then fixed: it asked for no more).
        var kinds: [AccountKind]?
        var namedEngines = false
        var sandboxFixed = false
        /// An app that has access asking for more (`agneta/requestAccess`): what it adds, in words, and whether its
        /// access is kept across launches (the answer keeps that as it is).
        var more: [String]? = nil
        var remembered = false
        /// When the app asked.
        var asked = Date()
    }

    /// A request nobody answers is refused after this long: a window nobody saw shouldn't keep its app waiting. It
    /// starts when the request is shown, and again while the user connects a provider from it.
    var timeout: Duration = .seconds(300)
    /// When each request shown is refused unless the user is busy with it.
    private var deadlines: [UUID: ContinuousClock.Instant] = [:]
    /// The request whose window the user chose to connect a provider from.
    private var connectingFrom: UUID?

    /// The request on screen; the window's edits change what it allows.
    var current: Request? {
        get { queue.current }
        set { queue.current = newValue }
    }

    private var queue = ApprovalQueue<Request, Router.PairingAnswer>()
    /// Shows and closes the approval window (WindowPresenter), set by the app.
    var present: @MainActor (UUID) -> Void = { _ in }
    var dismiss: @MainActor () -> Void = {}
    /// The providers in the order the app lists them, so "the first allowed" (a session's default) stays stable.
    var order: @MainActor () -> [String] = { [] }
    /// What a set of ticked engines allows (EngineLibrary.allowance).
    var allowance: @MainActor (Set<String>) -> EngineAllowance = { _ in .all }
    /// Whether the user is connecting a provider (a sign-in under way, or Settings open for a key), which keeps the
    /// request on screen waiting.
    var busy: @MainActor () -> Bool = { false }
    /// Tells a request's app it waits up to this many seconds more (Router.pairingWaits), so it keeps waiting too.
    var waits: @MainActor (UUID, Int) -> Void = { _, _ in }

    /// Asks the user, and waits for the answer: nil for Don't Allow.
    func ask(_ pairing: Router.PairingRequest, allowed: Set<String>, engines: Set<String>, replaces: Bool = false) async
        -> Router.PairingAnswer?
    {
        await withCheckedContinuation { continuation in
            let request = Request(
                id: pairing.id, app: pairing.app, identifier: pairing.peer?.identifier, verified: pairing.code == nil,
                code: pairing.code ?? "", allowed: allowed, engines: engines, tools: pairing.tools,
                folders: pairing.folders,
                replaces: replaces, sandbox: pairing.sandbox, kinds: pairing.providers,
                namedEngines: pairing.engines != nil,
                sandboxFixed: pairing.sandboxAsked == .contained,
                more: pairing.current == nil ? nil : pairing.adds, remembered: pairing.current?.remembered ?? false)
            if queue.add(id: pairing.id, request, answer: { continuation.resume(returning: $0) }) { show(pairing.id) }
        }
    }

    /// Shows a request, and gives it its five minutes from now: one waiting behind another isn't refused unseen, and
    /// its app, whose own wait started when it asked, hears that it waits on.
    private func show(_ id: UUID) {
        present(id)
        extend(id, from: true)
        _Concurrency.Task { [weak self] in await self?.expire(id) }
    }

    /// Refuses a request once its time is up, unless the user is connecting a provider: then it waits on.
    private func expire(_ id: UUID) async {
        while let deadline = deadlines[id] {
            try? await _Concurrency.Task.sleep(until: deadline, clock: .continuous)
            guard let now = deadlines[id] else { return }
            if now > deadline { continue }
            if connectingFrom == id && busy() { extend(id) } else { settle(id, with: nil) }
        }
    }

    /// Gives a request shown its five minutes again from now, and tells its app.
    private func extend(_ id: UUID, from start: Bool = false) {
        guard start || deadlines[id] != nil else { return }
        deadlines[id] = .now + timeout
        waits(id, Int(timeout.components.seconds))
    }

    /// The user chose to connect a provider from the window: the request waits on while they do.
    func connecting() {
        guard let id = current?.id else { return }
        connectingFrom = id
        extend(id)
    }

    /// The user's answer to the request on screen: nil for Don't Allow, else Allow Once (`remember` false) or Always
    /// Allow. `id` is the request the window showed: a click landing just as another took its place answers nothing.
    func answer(remember: Bool?, for id: UUID? = nil) {
        guard let pending = current, id == nil || pending.id == id else { return }
        settle(pending.id, with: remember.map { pairingAnswer(pending, remember: $0) })
    }

    /// What Allow gives for a request: what its window has ticked.
    private func pairingAnswer(_ request: Request, remember: Bool) -> Router.PairingAnswer {
        Router.PairingAnswer(
            accounts: order().filter(request.allowed.contains), engines: allowance(request.engines), remember: remember,
            sandbox: request.sandbox)
    }

    /// Every request waiting, oldest first (the one shown first), as its window shows it or will.
    var waiting: [Request] { queue.all.map(\.request) }

    /// What `remember` is when nobody says: Always Allow for an app asking to pair, and for one asking for more, its
    /// access as remembered as it was (its window's one Allow).
    static func defaultRemember(_ request: Request) -> Bool { request.more == nil ? true : request.remembered }

    /// Developer tools' answer (Agneta Dev, with the developer's setting on; the caller checks it): request `id`, shown
    /// or waiting, answered as its window's buttons would, from what it shows ticked. The answer given (nil for Don't
    /// Allow), or why there was none.
    func answer(_ id: UUID, allow: Bool, remember: Bool?) -> Result<Router.PairingAnswer?, GrantControl.Refusal> {
        guard let request = queue.request(id) else {
            return .failure(
                .init("No approval request \(id.uuidString) is waiting: it was answered, withdrawn or timed out."))
        }
        guard allow else {
            settle(id, with: nil)
            return .success(nil)
        }
        if request.more != nil, let remember, remember != request.remembered {
            return .failure(
                .init(
                    "More access keeps \(request.app)'s access \(request.remembered ? "remembered" : "for this connection only") as it is, so remember can't change it."
                ))
        }
        let answer = pairingAnswer(request, remember: remember ?? Self.defaultRemember(request))
        guard !answer.accounts.isEmpty else {
            return .failure(
                .init(
                    "The window for \(request.app) has no provider ticked, so it can't be allowed: connect one first."))
        }
        settle(id, with: answer)
        return .success(answer)
    }

    /// Answers a request, shown or waiting; nil is Don't Allow. Answering one already answered does nothing.
    func settle(_ id: UUID, with answer: Router.PairingAnswer?) {
        deadlines[id] = nil
        if connectingFrom == id { connectingFrom = nil }
        guard queue.answer(id, with: answer) else { return }
        dismiss()
        if let next = current?.id {
            DispatchQueue.main.async { self.show(next) }
        }
    }

    /// A provider just connected: a request with none ticked (there was none to offer) gets it, and so does one that
    /// asked for its kind.
    func providerAdded(_ id: String, kind: AccountKind) {
        if current?.allowed.isEmpty == true || current?.kinds?.contains(kind) == true { current?.allowed.insert(id) }
        // Signed in: the user has five minutes from now to answer.
        if let request = current?.id { extend(request) }
    }

    /// Refuses every request (Reset).
    func refuseAll() {
        deadlines = [:]
        connectingFrom = nil
        queue.refuseAll()
        dismiss()
    }

    /// The showcase's request.
    func addSample(_ request: Request) {
        _ = queue.add(id: request.id, request, answer: { _ in })
    }
}
