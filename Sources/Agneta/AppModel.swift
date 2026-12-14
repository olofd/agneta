// Agneta's state for its UI: providers (accounts), app access, running tasks, history, reset and diagnostics.
// Underneath, the runtime (AgnetaKit's AgnetaRuntime) owns the router, the engines' processes and everything Agneta
// records; this model starts it, tells it which accounts to serve, and keeps what the windows show. Three parts have
// types of their own, which it holds: the engines on this Mac (EngineLibrary), apps asking for access (Approvals) and
// signing in to a plan (SignInFlow). The UI only reads these and calls their methods.
import AgnetaKit
import AppKit
import Foundation
import Observation
import ServiceManagement

@MainActor @Observable
final class AppModel {
    struct Task: Identifiable, Equatable {
        var id: String
        var app: String
        var appIdentifier: String?
        var account: String
        var title: String
        var started: Date
        var running: Bool
        var stopping = false
        var stopWarning: String?
        var cost: Double?
        var lastStopReason: String?
        /// The mode it runs in (Developer access or Contained).
        var sandbox: Sandbox = .contained
    }

    // MARK: State

    private(set) var accounts: [AccountRecord] = []
    private(set) var grants: [String: Router.Grant] = [:]
    private(set) var tasks: [Task] = []
    /// Ended tasks, newest first (Settings → Activity).
    private(set) var history: [TaskRecord] = []
    private(set) var needsSignIn: Set<String> = []
    /// Accounts a provider limit stopped, with when it resets if the provider said.
    private(set) var limited: [String: Date?] = [:]
    /// The plan's own usage per account, when its engine reports it (Codex), e.g. "57% of this week's limit".
    private(set) var planUsage: [String: String] = [:]
    /// Apps a limit the user set stopped, by grant, until the limit resets or the user opens it.
    private(set) var limitReached: [String: AppLimitNotice] = [:]
    /// Each app's usage and where it stands against its limits (Settings → Apps), by grant.
    private(set) var appStatus: [String: AppLimitStatus] = [:]
    /// The most turns Agneta runs at once: the highest "at once" an app may have.
    private(set) var maxAtOnce = Router.Concurrency().global
    /// Days of task history kept; 0 keeps none.
    private(set) var historyDays = 30
    /// Set while Reset Agneta runs, and the failed step if it stopped.
    private(set) var resetting = false
    private(set) var resetProblem: String?
    /// Plan sign-ins Reset or Sign Out couldn't remove from the login Keychain, until the user dismisses them.
    private(set) var leftoverSignIns: [PlanSignOut.Leftover] = []
    /// The database couldn't be opened (for example, made by another build of Agneta).
    private(set) var storeProblem: String?
    /// Every engine: where each comes from, downloads, and each provider's default (EngineLibrary).
    let library: EngineLibrary
    /// What the last launch cleaned up after a crash, for one quiet line in Activity.
    private(set) var recovered: (engines: Int, tasks: Int) = (0, 0)
    /// The pairing request on screen; edits change its allowed accounts.
    /// Apps asking for access, one at a time.
    let approvals = Approvals()
    /// Signing in to a plan.
    let signIn: SignInFlow
    private(set) var serverProblem: String?
    /// Who held the port apps connect to when listening failed (`PortInUse.holder`), for Quit It.
    private(set) var portHolder: PortInUse.Holder?
    /// A task's record couldn't be written (the disk is full, say): tasks run on, but their traces are incomplete.
    private(set) var traceProblem: String?
    /// Conversations of tasks gone from history that a shared engine didn't delete: how many are still queued (asked
    /// for again), and why.
    private(set) var conversationsLeft: (count: Int, problem: String)?
    let port: UInt16
    /// Why an isolated instance has no usable port (AGNETA_PORT missing or unsafe): it then listens on none.
    private var portProblem: String?

    let bundleID = Bundle.main.bundleIdentifier ?? "com.objectivecoder.agneta.dev"
    /// Agneta Dev: a development build's bundle. A binary without a bundle (`swift run`) is neither, and offers nothing
    /// only Agneta Dev offers (developer script grants).
    var isDevelopment: Bool { Bundle.main.bundleIdentifier?.hasSuffix(".dev") == true }

    let store: AgnetaStore
    private let keychain: Keychain
    /// Running under AGNETA_HOME: everything stays inside that folder.
    private let isolated: Bool
    var isIsolated: Bool { isolated }
    /// Sparkle, for release builds (Updates.swift).
    let updates = Updates()
    /// Agneta's own log: events, ids and timing, never content.
    let log: OperationalLog
    /// The runtime: nil while Reset runs, and replaced after it. Whatever waited holds on to the one it began with.
    private var runtime: AgnetaRuntime?
    private var database: AgnetaDatabase? { runtime?.database }
    private var traces: Traces? { runtime?.traces }
    private var diagnostics: DiagnosticsMCP?
    private var diagnosticsGeneration = UUID()
    private var diagnosticsChange: _Concurrency.Task<Void, Never>?
    private var stoppingDiagnostics = false
    private var replaceDeveloperTokenOnStart = false
    /// Agneta Dev's developer checkouts, whose scripts get access without asking, and the script grants live now
    /// (Settings → Developer). Empty in the released Agneta, which never offers them.
    private(set) var developerCheckouts: [DeveloperCheckout] = []
    private(set) var scriptGrants: [ScriptGrant] = []
    /// Why the last checkout or folder couldn't be added, until the next try.
    private(set) var checkoutProblem: String?
    /// Agneta Dev: the developer lets developer tools answer approval requests (Settings → Developer). Turning it on is
    /// their standing approval; off, the diagnostics server's answer_request is refused. Never in the released Agneta.
    private(set) var toolsAnswerRequests = false
    /// The last ten requests developer tools answered, newest first (Settings → Developer).
    private(set) var toolAnswers: [ToolAnswer] = []
    /// The token diagnostic tools use, while they're allowed (Settings → Advanced).
    private(set) var diagnosticsToken: String?
    private(set) var diagnosticsProblem: String?
    /// The diagnostics MCP server's port: two above the apps' port.
    var diagnosticsPort: UInt16 { port + 2 }
    var diagnosticsURL: String { "http://127.0.0.1:\(diagnosticsPort)/mcp" }
    private var supervisor: EngineSupervisor? { runtime?.supervisor }
    private var server: WebSocketServer?

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let id = Bundle.main.bundleIdentifier ?? "com.objectivecoder.agneta.dev"
        let environment = ProcessInfo.processInfo.environment
        // Any build can run isolated (tests, design review, a release's smoke test): its own data root,
        // Keychain service and ports, so nothing touches the user's own Agneta or another instance. Only whoever
        // starts the program can set this; an app opened from Finder never has it.
        if let home = environment["AGNETA_HOME"] {
            let root = URL(filePath: home, directoryHint: .isDirectory)
            store = AgnetaStore(root: root)
            keychain = Keychain(service: IsolatedInstance.keychainService(bundleID: id, home: root))
            do { port = try IsolatedInstance.port(environment["AGNETA_PORT"]) } catch {
                port = 0
                portProblem = "\(error)"
            }
            isolated = true
        } else {
            store = AgnetaStore(root: support.appending(path: id, directoryHint: .isDirectory))
            keychain = Keychain(service: id)
            port = id.hasSuffix(".dev") ? 47331 : 47321
            isolated = false
        }
        let libraryFolder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        log = OperationalLog(
            folder: isolated
                ? store.root.appending(path: "Logs", directoryHint: .isDirectory)
                : libraryFolder.appending(
                    path: "Logs/\(id.hasSuffix(".dev") ? "Agneta Dev" : "Agneta")", directoryHint: .isDirectory))
        library = EngineLibrary(runtimes: store.runtimesFolder, log: log)
        signIn = SignInFlow(library: library, log: log)
        library.kindsInUse = { [weak self] in Set(self?.accounts.map(\.kind) ?? []) }
        approvals.present = { [weak self] id in if let self { WindowPresenter.shared.showApproval(self, request: id) } }
        approvals.dismiss = { WindowPresenter.shared.closeApproval() }
        approvals.order = { [weak self] in self?.accounts.map(\.id) ?? [] }
        approvals.allowance = { [weak self] engines in self?.library.allowance(engines) ?? .all }
        approvals.busy = { [weak self] in
            self?.signIn.state != nil || WindowPresenter.shared.window("settings")?.isVisible == true
        }
        approvals.waits = { [weak self] request, seconds in
            guard let router = self?.runtime?.router else { return }
            _Concurrency.Task { await router.pairingWaits(request, seconds: seconds) }
        }
    }

    var dataFolder: URL { store.root }

    // MARK: Paths inside the app bundle

    private var bundleFolder: URL {
        Bundle.main.bundleURL.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
    }
    var shellToolURL: URL { bundleFolder.appending(path: "agneta-shell") }
    var testClientURL: URL? { Bundle.main.url(forResource: "AgnetaTestClient", withExtension: "app") }

    // MARK: Start and stop

    func start() async {
        // An interrupted reset finishes before anything else starts.
        let reset = makeReset()
        if reset.isInterrupted {
            await finishReset(reset)
            guard resetProblem == nil else { return }
        }
        log.log(
            "start",
            [
                "version": .string(
                    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"),
                "development": .bool(isDevelopment), "isolated": .bool(isolated), "port": .int(Int64(port))
            ])
        let runtime: AgnetaRuntime
        do {
            runtime = try await AgnetaRuntime(
                .init(
                    store: store, shellTool: shellToolURL, appWorkspaces: appWorkspaces,
                    ownPorts: port == 0 ? [] : [Int(port), Int(diagnosticsPort)]),
                log: log
            ) { [weak self] request in await self?.askForApproval(request) }
        } catch let error as StoreError {
            storeProblem = error.description
            log.error("store-unavailable", ["reason": .string(error.description)])
            return
        } catch {
            storeProblem = "Agneta couldn't open its data (\(error.localizedDescription))."
            log.error("store-unavailable", ["reason": .string(error.localizedDescription)])
            return
        }
        self.runtime = runtime
        maxAtOnce = runtime.router.maxAtOnce
        recovered = runtime.recovered
        let database = runtime.database
        let saved = try? database.accounts()
        accounts = saved ?? []
        // Only with the saved providers actually read: a failed read must never look like "no providers".
        grants = (try? database.grants()) ?? [:]
        historyDays = await runtime.historyDays
        await library.start(runtime)
        // After the installs are known: a plan signed in there is signed out with its own program first.
        if let saved { await sweepAbandonedHomes(keeping: saved) }
        await runtime.observe { [weak self] event in _Concurrency.Task { @MainActor in self?.handle(event) } }
        reloadHistory()
        for grant in grants.values { refreshStatus(grant.id) }
        for account in accounts { await configure(account) }
        // Developer script grants are Agneta Dev's alone: the released Agneta answers agneta/scriptGrant as unknown.
        if isDevelopment {
            developerCheckouts = await runtime.developerCheckouts()
            await runtime.offerScriptGrants()
            loadToolAnswers(database)
        }

        // A Reset while this launch waited (on a download, say) shut this runtime down and starts its own: serving
        // apps with this one's router would take the port from it, with a router that answers nothing.
        guard self.runtime === runtime else { return }
        if let portProblem {
            serverProblem = portProblem
            log.error("server-unavailable", ["reason": .string(portProblem)])
        } else {
            await listen(runtime.router)
        }
        guard self.runtime === runtime else { return }
        // The user's token, if they made one; in Agneta Dev the server also runs for developer tools, with its own.
        await configureDiagnostics(keychain.get(Self.diagnosticsAccount)).value
    }

    /// Opens the connection apps use, served by `router`.
    private func listen(_ router: Router) async {
        do {
            let server = try WebSocketServer(port: port)
            try await server.start()
            self.server = server
            _Concurrency.Task.detached {
                for await connection in server.connections { _Concurrency.Task { await router.serve(connection) } }
            }
        } catch {
            log.error("server-unavailable", ["port": .int(Int64(port)), "reason": .string("\(error)")])
            let port = Int(port)
            let holder = await _Concurrency.Task.detached { PortInUse.holder(of: port) }.value
            portHolder = holder
            serverProblem = PortInUse.problem(error, port: port, holder: holder)
        }
    }

    /// Try Again after the port apps connect to was taken: once whatever held it has quit.
    func listenAgain() {
        guard let runtime, server == nil, portProblem == nil else { return }
        serverProblem = nil
        portHolder = nil
        _Concurrency.Task { await listen(runtime.router) }
    }

    /// Quit It, when the port is held by another copy of Agneta: asks that copy to quit, as its own Quit would (it
    /// may ask about running tasks first), then listens once it has, or tries anyway after 10 seconds.
    func quitOtherCopy() {
        guard let holder = portHolder, let other = NSRunningApplication(processIdentifier: holder.pid) else {
            listenAgain()
            return
        }
        log.log(
            "quit-other-copy",
            [
                "pid": .int(Int64(holder.pid)), "version": .string(holder.version ?? "unknown"),
                "folder": .string(holder.folder ?? "unknown")
            ])
        other.terminate()
        _Concurrency.Task {
            for _ in 0..<100 where !other.isTerminated { try? await _Concurrency.Task.sleep(for: .milliseconds(100)) }
            listenAgain()
        }
    }

    /// Reserve the host synchronously, including the time before an asynchronous write or logout starts.
    private(set) var maintenanceCount = 0

    func performMaintenance(_ work: @escaping @MainActor () async -> Void) {
        maintenanceCount += 1
        _Concurrency.Task {
            defer { maintenanceCount -= 1 }
            await work()
        }
    }

    /// Only the launching process can opt in. A URL or a later client cannot change an existing app's lifetime.
    let backgroundLaunch = CommandLine.arguments.dropFirst().contains("--agneta-background")

    /// A departing app can express a preference. Decide once, after its sessions have ended, without interrupting
    /// another client, a window the user is working in, or maintenance. No deferred quit if the host is busy.
    private func considerQuitting(after departure: UUID) {
        guard backgroundLaunch, maintenanceCount == 0, !stoppingDiagnostics, !resetting, tasks.isEmpty,
            approvals.current == nil,
            signIn.state == nil, library.downloads.isEmpty, updates.waitingToInstall == nil,
            NSApp.modalWindow == nil,
            !NSApp.windows.contains(where: {
                ($0.isVisible || $0.isMiniaturized) && ($0 is GlassPanel || $0.styleMask.contains(.titled))
            }), server?.stopIfIdle(after: departure) == true
        else { return }
        log.log("idle-quit")
        NSApp.terminate(nil)
    }

    /// Quitting: stops listening now, and returns the rest (stopping engines and recording their tasks), which needs
    /// nothing from the main actor. AppKit may wait for the quit's answer inside a main-queue job (when terminate
    /// was called from one: a menu action, Sparkle), and there no main-actor work can run until it's answered.
    func beginStopping() -> @Sendable () async -> Void {
        log.log("stop", ["runningTasks": .int(Int64(tasks.count))])
        stoppingDiagnostics = true
        closeDiagnosticsListener()
        server?.stop()
        let runtime = runtime, log = log
        return {
            // Quitting stops running work; the runtime records it.
            await runtime?.stopAll()
            log.flush()
        }
    }

    // MARK: Account settings

    func rename(_ account: AccountRecord, to label: String) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index].label = label
        save(accounts[index])
    }

    /// A paused account starts nothing new; a turn already running finishes (Router.setPaused).
    func setPaused(_ account: AccountRecord, _ isPaused: Bool) {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[index].paused = isPaused
        save(accounts[index])
    }

    // MARK: Default model and effort

    /// A provider's default model and effort for new tasks, chosen in Settings from what its engine offers; nil
    /// leaves it to the engine. Applied when a session opens, the same way on every engine (Router+Settings).
    struct Defaults: Codable, Equatable { var model: String?; var effort: String? }

    func defaults(of account: AccountRecord) -> Defaults {
        guard let text = try? database?.setting("defaults.\(account.id)"), let data = text.data(using: .utf8) else {
            return Defaults()
        }
        return (try? JSONDecoder().decode(Defaults.self, from: data)) ?? Defaults()
    }

    func setDefaults(_ account: AccountRecord, _ chosen: Defaults) {
        let text = (try? JSONEncoder().encode(chosen)).map { String(decoding: $0, as: UTF8.self) }
        try? database?.set(chosen == Defaults() ? nil : text, for: "defaults.\(account.id)")
        log.log(
            "defaults-set",
            ["account": .string(account.id), "model": .bool(chosen.model != nil), "effort": .bool(chosen.effort != nil)]
        )
        guard let runtime else { return }
        performMaintenance {
            await runtime.setDefaults(account: account.id, model: chosen.model, effort: chosen.effort)
        }
    }

    /// The config options an engine last offered on an account (its models and efforts), kept between launches so
    /// Settings can list them before any task runs again.
    func options(account: String, engine: String) -> [JSONValue] {
        if let sample = sampleOptions["\(account).\(engine)"] { return sample }
        guard let text = try? database?.setting("options.\(account).\(engine)"), let data = text.data(using: .utf8),
            let value = try? JSONCoding.decode(data)
        else { return [] }
        return value.arrayValue ?? []
    }

    private func remember(_ options: JSONValue, account: String, engine: String) {
        guard options.arrayValue?.isEmpty == false, let data = try? JSONCoding.encode(options) else { return }
        try? database?.set(String(decoding: data, as: UTF8.self), for: "options.\(account).\(engine)")
        optionsChanged += 1
    }

    /// Bumped when an engine's options arrive, so Settings lists them.
    var optionsChanged = 0

    /// Options shown in design snapshots, by "account.engine", in place of the stored ones.
    private var sampleOptions: [String: [JSONValue]] = [:]

    /// Asks the provider's default engine what it offers, without a prompt; nil when it answered, else why not.
    func loadOptions(_ account: AccountRecord) async -> String? {
        guard let runtime, let engine = library.engine(for: account.kind) else { return "No engine to ask" }
        do {
            _ = try await runtime.router.probeSettings(account: account.id, engine: engine)
            return nil
        } catch let error as RPCError {
            return error.message
        } catch {
            return error.localizedDescription
        }
    }

    private func save(_ account: AccountRecord) {
        try? database?.save(account)
        performMaintenance { [self] in await configure(account) }
    }

    /// Tells the supervisor and router how to serve an account: its engine and its provider.
    /// Reset may replace the router and supervisor while this waits (an adapter download), and the user may sign the
    /// account out: it stops at the first wait after either, so a deleted account is never added back.
    private func configure(_ account: AccountRecord, replacementKey: String? = nil) async {
        guard let runtime else { return }
        func current() -> Bool { self.runtime === runtime && accounts.contains { $0.id == account.id } }
        let home = store.home(of: account)
        let provider: ProviderSetup
        var runner = Router.ToolRunner.brokered
        var billing = "api-key"
        switch account.kind {
        case .chatGPT:
            provider = ProviderSetup(
                kind: .chatGPT, model: account.model, subscription: SubscriptionAccount(route: .chatGPT, home: home))
            billing = "subscription"
        case .claude:
            let adapter = try? await library.install("claude-code")
            guard current() else { return }
            provider = ProviderSetup(
                kind: .claudeCode, model: account.model,
                subscription: SubscriptionAccount(
                    route: .claudeCode, home: home, adapter: adapter,
                    claudeCode: library.program("claude")?.path))
            runner = .native // Claude Code runs its own tools; Agneta gates each call
            billing = "subscription"
        case .anthropicKey:
            provider = ProviderSetup(
                kind: .anthropic, model: account.model, apiKey: replacementKey ?? keychain.get(account.id))
        case .openAIKey:
            provider = ProviderSetup(
                kind: .openAI, model: account.model, apiKey: replacementKey ?? keychain.get(account.id))
        }
        guard current() else { return }
        for secret in provider.secrets { runtime.traces.mask.register(secret) }
        // Claude Code and Codex run their own tools whatever the account; the router decides per session, since each
        // task picks its engine (Router.runner(account:engine:)).
        await runtime.serve(
            account: account.id, label: account.label, provider: provider, runner: runner, kind: account.kind,
            billing: billing, paused: account.paused)
        let wanted = defaults(of: account)
        await runtime.setDefaults(account: account.id, model: wanted.model, effort: wanted.effort)
        // Its default engine downloads now if it isn't here.
        library.refresh()
    }

    // MARK: Events from the router

    /// What the runtime reports, already recorded: this keeps what the windows show.
    private func handle(_ event: AgnetaRuntime.Event) {
        switch event {
        case .historyChanged:
            reloadHistory()
        case .traceProblem(_, let reason):
            traceProblem = reason
        case .conversationsLeft(let count, let problem):
            conversationsLeft = problem.map { (count, $0) }
        case .router(let event):
            handle(event)
        }
    }

    private func handle(_ event: Router.Event) {
        switch event {
        case .paired(let hash, let grant, let replaced):
            log.log(
                "paired",
                [
                    "grant": .string(grant.id), "app": .string(grant.app), "verified": .bool(grant.verified),
                    "accounts": .int(Int64(grant.accounts.count)),
                    "tools": .string(grant.tools.rawValue), "folders": .int(Int64(grant.folders.count)),
                    "remembered": .bool(grant.remembered)
                ])
            // Saved by the router before the token went out; an "Allow Once" grant is never saved or listed. Pairing again
            // replaced the app's earlier token, if it had one.
            if grant.remembered {
                grants = grants.filter { $0.value.id != grant.id && $0.value.id != replaced }
                grants[hash] = grant
            }
        case .grantChanged(let hash, let grant):
            log.log(
                "app-access-changed",
                [
                    "grant": .string(grant.id), "accounts": .int(Int64(grant.accounts.count)),
                    "engines": { if case .only(let some) = grant.engines { .int(Int64(some.count)) } else { "all" } }()
                ])
            if grant.remembered { grants[hash] = grant }
        case .sessionStarted(let info):
            log.log(
                "task-started",
                [
                    "task": .string(info.id), "app": .string(info.app), "account": .string(info.account),
                    "resumed": .bool(info.resumed)
                ])
            tasks.append(
                Task(
                    id: info.id, app: info.app, appIdentifier: info.appIdentifier, account: info.account,
                    title: info.title, started: info.started, running: false, stopWarning: info.stopWarning,
                    sandbox: info.sandbox))
            if info.scriptGrant != nil { refreshScriptGrants() }
        case .turnStarted(let id):
            if let index = tasks.firstIndex(where: { $0.id == id }) { tasks[index].running = true }
        case .turnEnded(let id, let reason):
            if let index = tasks.firstIndex(where: { $0.id == id }) {
                tasks[index].running = false
                // A turn that got through means the account's limit has passed.
                if reason != "error" { limited[tasks[index].account] = nil }
            }
            log.log("turn-ended", ["task": .string(id), "stopReason": .string(reason)])
        case .sessionEnded(let id, let ending):
            tasks.removeAll { $0.id == id }
            log.log("task-ended", ["task": .string(id), "ending": .string(ending.rawValue)])
        case .planUsage(let account, let limits):
            planUsage[account] = PlanUsage.describe(limits)
        case .quitIfIdle(let departure):
            considerQuitting(after: departure)
        case .pairingWithdrawn(let request):
            approvals.settle(request, with: nil)
        case .needsSignIn(let account):
            guard accounts.contains(where: { $0.id == account }) else { return }
            needsSignIn.insert(account)
            log.log("needs-sign-in", ["account": .string(account)])
        case .rateLimited(let account, let resetsAt, _):
            guard accounts.contains(where: { $0.id == account }) else { return }
            limited[account] = resetsAt
            log.log(
                "rate-limited",
                ["account": .string(account), "resetsAt": resetsAt.map { .string(TraceWriter.timestamp($0)) } ?? .null])
        case .usage(let id, _, let cost):
            if let index = tasks.firstIndex(where: { $0.id == id }), let cost { tasks[index].cost = cost }
        case .appUsage(let grant, _, _):
            refreshStatus(grant)
        case .appLimitReached(let notice):
            if limitReached[notice.grant] == nil {
                log.log(
                    "app-limit-reached",
                    [
                        "grant": .string(notice.grant), "limit": .string(notice.limit),
                        "resetsAt": notice.resetsAt.map { .string(TraceWriter.timestamp($0)) } ?? .null
                    ])
            }
            limitReached[notice.grant] = notice
            refreshStatus(notice.grant)
        case .engineWanted(let engine):
            // A task asked for an engine that downloads first: it's told to try again shortly while this runs.
            library.want(engine)
        case .settingsSeen(let account, let engine, let options):
            remember(options, account: account, engine: engine)
        case .setupRequested(let app, let kind):
            showSetup(app: app, kind: kind)
        case .scriptGrantStarted(let grant):
            // One line per grant, at its start and its end; never its token.
            log.log(
                "script-grant-accepted",
                [
                    "grant": .string(grant.id), "name": .string(grant.name), "checkout": .string(grant.checkout),
                    "script": grant.script.map(JSONValue.string) ?? .null, "pid": .int(Int64(grant.pid)),
                    "sandbox": .string(grant.sandbox.rawValue), "folders": .array(grant.folders.map(JSONValue.string)),
                    "expires": .string(TraceWriter.timestamp(grant.expires))
                ])
            refreshScriptGrants()
        case .scriptGrantRefused(let name, let checkout, let pid, let reason):
            log.log(
                "script-grant-refused",
                [
                    "name": .string(name), "checkout": .string(checkout), "pid": .int(Int64(pid)),
                    "reason": .string(reason)
                ])
        case .scriptGrantEnded(let grant, let reason):
            log.log(
                "script-grant-ended",
                [
                    "grant": .string(grant.id), "reason": .string(reason.rawValue), "pid": .int(Int64(grant.pid)),
                    "tasks": .int(Int64(grant.tasks))
                ])
            refreshScriptGrants()
        }
    }

    // MARK: Developer script grants (Agneta Dev)

    func refreshScriptGrants() {
        guard let runtime else { return }
        _Concurrency.Task { scriptGrants = await runtime.scriptGrants() }
    }

    /// Lists a checkout whose scripts get access without asking. Adding it is the approval, so it's checked as a
    /// session's folder is: never the home folder, other apps' storage or Agneta's own data.
    func addCheckout(_ url: URL) {
        switch DeveloperCheckout.folder(url, context: policyContext) {
        case .failure(let rejection):
            checkoutProblem = "\(url.path(percentEncoded: false)) can't be a checkout: \(rejection.reason)."
        case .success(let path):
            checkoutProblem = nil
            guard !developerCheckouts.contains(where: { $0.path == path }) else { return }
            saveCheckouts(developerCheckouts + [DeveloperCheckout(path: path)])
            log.log("checkout-added", ["checkout": .string(path)])
        }
    }

    /// Removes a checkout: its scripts' grants end, and its scripts are asked no more.
    func removeCheckout(_ checkout: DeveloperCheckout) {
        saveCheckouts(developerCheckouts.filter { $0.path != checkout.path })
        log.log("checkout-removed", ["checkout": .string(checkout.path)])
    }

    func setDeveloperAccess(_ checkout: DeveloperCheckout, _ on: Bool) {
        saveCheckouts(
            developerCheckouts.map {
                guard $0.path == checkout.path else { return $0 }
                var changed = $0
                changed.developerAccess = on
                return changed
            })
    }

    /// A folder the checkout's scripts' sessions may name besides the checkout and the toolchains.
    func addFolder(_ url: URL, to checkout: DeveloperCheckout) {
        switch DeveloperCheckout.folder(url, context: policyContext) {
        case .failure(let rejection):
            checkoutProblem = "\(url.path(percentEncoded: false)) can't be added: \(rejection.reason)."
        case .success(let path):
            checkoutProblem = nil
            saveCheckouts(
                developerCheckouts.map {
                    guard $0.path == checkout.path, !$0.folders.contains(path) else { return $0 }
                    var changed = $0
                    changed.folders.append(path)
                    return changed
                })
        }
    }

    func removeFolder(_ path: String, from checkout: DeveloperCheckout) {
        saveCheckouts(
            developerCheckouts.map {
                guard $0.path == checkout.path else { return $0 }
                var changed = $0
                changed.folders.removeAll { $0 == path }
                return changed
            })
    }

    /// Revoke: the grant's token stops working, its tasks stop and its connections close.
    func revokeScriptGrant(_ id: String) {
        guard let runtime else { return }
        performMaintenance { [self] in
            await runtime.revokeScriptGrant(id)
            scriptGrants = await runtime.scriptGrants()
        }
    }

    private func saveCheckouts(_ checkouts: [DeveloperCheckout]) {
        developerCheckouts = checkouts
        guard let runtime else { return }
        performMaintenance { [self] in
            await runtime.setDeveloperCheckouts(checkouts)
            scriptGrants = await runtime.scriptGrants()
        }
    }

    // MARK: Grant control for developer tools (Agneta Dev)

    /// A request developer tools answered, as Settings → Developer lists it.
    struct ToolAnswer: Codable, Equatable, Identifiable {
        var id: UUID
        var when: Date
        var allowed: Bool
        var summary: String
    }

    static let toolsAnswerRequestsKey = "developer.toolsAnswerRequests"
    static let toolAnswersKey = "developer.toolAnswers"

    private func loadToolAnswers(_ database: AgnetaDatabase) {
        toolsAnswerRequests = (try? database.setting(Self.toolsAnswerRequestsKey)) == "on"
        toolAnswers =
            ((try? database.setting(Self.toolAnswersKey)) ?? nil).flatMap {
                try? JSONDecoder().decode([ToolAnswer].self, from: Data($0.utf8))
            } ?? []
    }

    /// Settings → Developer, "Let developer tools answer approval requests".
    func setToolsAnswerRequests(_ on: Bool) {
        guard isDevelopment else { return }
        toolsAnswerRequests = on
        try? database?.set(on ? "on" : nil, for: Self.toolsAnswerRequestsKey)
        log.log("developer-tools-answers", ["on": .bool(on)])
    }

    /// What the diagnostics server's grant tools read and answer through (DiagnosticsMCP, GrantControl): in Agneta Dev
    /// only. An answer goes through the approval queue the window's buttons use, so the window closes and the next
    /// request shows as when the user clicks.
    private func grantControl(generation: UUID) -> GrantControl? {
        guard isDevelopment else { return nil }
        return GrantControl(
            grants: { @MainActor [weak self] in
                guard let self, self.diagnosticsGeneration == generation else { return [] }
                return await self.grantFacts()
            },
            requests: { @MainActor [weak self] in
                guard let self, self.diagnosticsGeneration == generation else { return [] }
                return self.waitingRequests()
            },
            answersAllowed: { @MainActor [weak self] in
                guard let self, self.diagnosticsGeneration == generation else { return false }
                return self.toolsAnswerRequests
            },
            answer: { @MainActor [weak self] id, allow, remember in
                guard let self, self.diagnosticsGeneration == generation else {
                    return .failure(.init("Agneta's diagnostics credentials changed. Try again."))
                }
                return self.answerFromTools(id, allow: allow, remember: remember)
            })
    }

    private func provider(_ id: String) -> ProviderFacts {
        let account = account(id)
        return ProviderFacts(id: id, label: account?.label ?? id, kind: account?.kind.rawValue)
    }

    private func grantFacts() async -> [GrantFacts] {
        guard let runtime else { return [] }
        return await runtime.grantsInForce().map { GrantFacts($0, provider: provider) }
    }

    private func waitingRequests() -> [WaitingRequest] {
        approvals.waiting.map { request in
            var asks: [String]
            if let more = request.more {
                asks = more
            } else {
                asks = ["tools \(request.tools.rawValue)"]
                if !request.folders.isEmpty {
                    asks.append(
                        "folders \(request.folders.map { $0.path(percentEncoded: false) }.joined(separator: ", "))")
                }
                if let kinds = request.kinds {
                    asks.append("providers \(kinds.map(\.rawValue).joined(separator: ", "))")
                }
                if request.namedEngines { asks.append("engines \(request.engines.sorted().joined(separator: ", "))") }
                asks.append(request.sandboxFixed ? "contained only" : "up to \(request.sandbox.title.lowercased())")
            }
            return WaitingRequest(
                id: request.id, kind: request.more == nil ? .pairing : .moreAccess, app: request.app,
                identifier: request.verified ? request.identifier : nil, verified: request.verified,
                code: request.verified ? nil : request.code, asks: asks,
                providers: accounts.map(\.id).filter(request.allowed.contains).map(provider),
                engines: library.allowance(request.engines), sandbox: request.sandbox,
                remember: Approvals.defaultRemember(request), asked: request.asked)
        }
    }

    /// Developer tools answer a waiting request (answer_request): refused while the setting is off; otherwise as its
    /// window would, logged, and listed in Settings → Developer.
    private func answerFromTools(_ id: UUID, allow: Bool, remember: Bool?) -> Result<
        RequestAnswer, GrantControl.Refusal
    > {
        guard isDevelopment, toolsAnswerRequests else { return .failure(GrantControl.off) }
        guard let request = approvals.waiting.first(where: { $0.id == id }) else {
            return .failure(
                .init("No approval request \(id.uuidString) is waiting: it was answered, withdrawn or timed out."))
        }
        let kind: WaitingRequest.Kind = request.more == nil ? .pairing : .moreAccess
        let answered: RequestAnswer
        switch approvals.answer(id, allow: allow, remember: remember) {
        case .failure(let refusal):
            log.log(
                "developer-tools-answer-refused",
                ["request": .string(id.uuidString), "app": .string(request.app), "reason": .string(refusal.reason)])
            return .failure(refusal)
        case .success(nil):
            answered = RequestAnswer(id: id, kind: kind, app: request.app, allowed: false)
        case .success(let answer?):
            answered = RequestAnswer(
                id: id, kind: kind, app: request.app, allowed: true, remember: answer.remember,
                providers: answer.accounts.map(provider), engines: answer.engines, sandbox: answer.sandbox)
        }
        log.log(
            answered.allowed ? "approved-by-developer-tools" : "declined-by-developer-tools",
            [
                "request": .string(id.uuidString), "kind": .string(kind.rawValue), "app": .string(request.app),
                "verified": .bool(request.verified),
                "remember": answered.allowed ? .bool(answered.remember) : .null,
                "accounts": .array(answered.providers.map { .string($0.id) }),
                "engines": answered.allowed ? .string(answered.engines.words) : .null,
                "sandbox": answered.allowed ? .string(answered.sandbox.rawValue) : .null
            ])
        toolAnswers = Array(
            ([ToolAnswer(id: id, when: Date(), allowed: answered.allowed, summary: answered.summary)] + toolAnswers)
                .prefix(10))
        let text = (try? JSONEncoder().encode(toolAnswers)).map { String(decoding: $0, as: UTF8.self) }
        try? database?.set(text, for: Self.toolAnswersKey)
        return .success(answered)
    }

    private var policyContext: PolicyContext {
        PolicyContext(
            userHome: FileManager.default.homeDirectoryForCurrentUser, agnetaRoots: [store.root],
            appWorkspaces: appWorkspaces)
    }

    // MARK: Tasks

    func stop(_ task: Task) {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        tasks[index].stopping = true
        guard let runtime else { return }
        _Concurrency.Task { await runtime.stop(task: task.id) }
    }

    func label(ofAccount id: String) -> String { accounts.first { $0.id == id }?.label ?? id }
    func account(_ id: String) -> AccountRecord? { accounts.first { $0.id == id } }

    // MARK: App access

    /// What the app asked for, ticked: every provider for "all", the first of each kind it named, or (when it named
    /// none) one provider to start with, which the user adds to deliberately. The engines it named, or every one: the
    /// app picks per task.
    private func askForApproval(_ pairing: Router.PairingRequest) async -> Router.PairingAnswer? {
        // More for an app that has access: what it has, ticked, and the first provider of each kind it adds.
        if let current = pairing.current {
            let usable = accounts.filter { !$0.paused }
            let had = Set(current.accounts)
            let kinds = Set(current.accounts.compactMap { account($0)?.kind })
            let added = (pairing.providers ?? []).filter { !kinds.contains($0) }.compactMap { kind in
                usable.first { $0.kind == kind }?.id
            }
            let engines: Set<String> =
                switch current.engines {
                case .all: Set(library.catalog.entries.keys)
                case .only(let some): some.union(pairing.engines ?? [])
                }
            return await approvals.ask(pairing, allowed: had.union(added), engines: engines)
        }
        let usable = accounts.filter { !$0.paused }
        let allowed: [AccountRecord]
        if let kinds = pairing.providers {
            allowed =
                kinds.count == AccountKind.allCases.count
                ? usable : kinds.compactMap { kind in usable.first { $0.kind == kind } }
        } else {
            allowed = Array(usable.prefix(1))
        }
        return await approvals.ask(
            pairing, allowed: Set(allowed.map(\.id)),
            engines: Set(pairing.engines ?? Array(library.catalog.entries.keys)))
    }

    /// An app asked Agneta to help the user connect a provider (`agneta/setup`).
    private func showSetup(app: String, kind: AccountKind?) {
        log.log("setup-requested", ["app": .string(app), "kind": kind.map { .string($0.rawValue) } ?? .null])
        WindowPresenter.shared.showSetup(self, app: app, kind: kind)
    }

    /// Changes which providers and engines an app may use, and the most its tasks may do (Settings → Apps). Its sessions
    /// that no longer fit stop.
    func setAccess(_ grant: Router.Grant, accounts allowed: Set<String>, engines: Set<String>, sandbox: Sandbox) {
        guard let runtime, !allowed.isEmpty else { return }
        let accountIDs = accounts.map(\.id).filter(allowed.contains), allowance = library.allowance(engines)
        // Shown at once; the router's grantChanged confirms it (or Remove Access wins meanwhile).
        for (hash, shown) in grants where shown.id == grant.id {
            grants[hash]?.accounts = accountIDs
            grants[hash]?.engines = allowance
            grants[hash]?.sandbox = sandbox
        }
        let log = log
        performMaintenance {
            do {
                try await runtime.setAccess(grant: grant.id, accounts: accountIDs, engines: allowance, sandbox: sandbox)
            } catch {
                log.error("app-access-not-saved", ["grant": .string(grant.id), "reason": .string("\(error)")])
            }
        }
    }

    /// Sets the limits the user chose for an app (Settings → Apps), shown at once and saved.
    func setLimits(_ grant: Router.Grant, _ limits: AppLimits) {
        guard let runtime else { return }
        for (hash, shown) in grants where shown.id == grant.id { grants[hash]?.limits = limits }
        // A limit raised or removed lets the app go on: the notice goes.
        limitReached[grant.id] = nil
        log.log(
            "app-limits-changed",
            [
                "grant": .string(grant.id), "spend": .bool(limits.spend != nil), "atOnce": .bool(limits.atOnce != nil),
                "newTasks": .bool(limits.newTasks != nil)
            ])
        let log = log
        performMaintenance { [self] in
            do { try await runtime.setLimits(grant: grant.id, limits: limits) } catch {
                log.error("app-limits-not-saved", ["grant": .string(grant.id), "reason": .string("\(error)")])
            }
            refreshStatus(grant.id)
        }
    }

    /// Reads an app's usage and limits again, for Settings.
    func refreshStatus(_ grant: String) {
        guard let runtime else { return }
        _Concurrency.Task { appStatus[grant] = await runtime.appStatus(grant: grant) }
    }

    /// The app limits still in force: one past its reset is gone.
    var reachedLimits: [AppLimitNotice] {
        limitReached.values.filter { ($0.resetsAt ?? .distantFuture) > Date() }.sorted { $0.app < $1.app }
    }

    /// Remove Access: the app is cut off at once. If its saved access can't be deleted, it stays listed (it would work
    /// again at the next launch) and the user is told, so they can try again.
    func removeAccess(_ grantID: String) {
        let removed = grants.filter { $0.value.id == grantID }
        grants = grants.filter { $0.value.id != grantID }
        guard let runtime else { return }
        let log = log
        performMaintenance { [self] in
            do { try await runtime.revoke(grant: grantID) } catch {
                log.error("revoke-not-saved", ["grant": .string(grantID), "reason": .string("\(error)")])
                grants.merge(removed) { current, _ in current }
                let alert = NSAlert()
                alert.messageText = "Agneta couldn't remove \(removed.first?.value.app ?? "the app")'s access"
                alert.informativeText =
                    "It can't connect until Agneta quits, but its access would come back after that. Try Remove Access again.\n\n\(error.localizedDescription)"
                // It comes after the click, once saving failed: in front, not behind whatever the user went on to.
                alert.runInFront()
            }
        }
    }

    // MARK: Accounts

    /// Signs in a new account, or `again` signs an existing one in again (same account, folder and settings).
    func startSignIn(_ kind: AccountKind, again existing: AccountRecord? = nil) {
        guard canAddProviders else {
            let alert = NSAlert()
            alert.messageText = "Agneta can't add a provider now"
            alert.informativeText =
                (storeProblem ?? "Agneta's data isn't open.") + " Reset Agneta in Settings → Privacy, then try again."
            alert.runInFront()
            return
        }
        var record = existing ?? AccountRecord(kind: kind, label: kind.provider)
        if existing == nil, accounts.contains(where: { $0.kind == kind }) {
            record.label = "\(kind.provider) \(accounts.filter { $0.kind.provider == kind.provider }.count + 1)"
        }
        // A new provider's folder is made by its sign-in; one cancelled, failed or replaced removes it again, so nothing
        // is left of a provider that never was. Signing in again keeps the existing provider's folder.
        let home = store.home(of: record)
        var discard: (@MainActor () -> Void)?
        if existing == nil {
            let id = record.id
            discard = { [weak self] in
                guard let self, !accounts.contains(where: { $0.id == id }) else { return }
                // A login it saved before it ended (Codex's, then a failed status check) goes with the provider's own
                // logout, which needs the folder: then the folder.
                performMaintenance { [self] in
                    let leftovers = await self.signOutOfPlans(homes: [home])
                    self.leftoverSignIns += leftovers.filter { $0.reason == .logoutFailed }
                    try? FileManager.default.removeItem(at: home)
                }
            }
        }
        let attempt = signIn.start(
            kind, home: home, account: record.id, discard: discard,
            again: { [weak self] in self?.startSignIn(kind, again: existing) }
        ) { [weak self] in
            guard let self else { return }
            if existing != nil {
                // Signing in again: the provider as it is now (renamed or paused meanwhile, say), and only if it's still
                // here (Sign Out abandons the sign-in, but one may finish first).
                guard let current = accounts.first(where: { $0.id == record.id }) else { return }
                needsSignIn.remove(current.id)
                await configure(current)
                return
            }
            guard let database else { throw ProviderError("Agneta's data isn't open. Try again.") }
            do { try database.save(record) } catch {
                throw ProviderError("Agneta couldn't save the provider (\(error.localizedDescription)). Try again.")
            }
            added(record)
            needsSignIn.remove(record.id)
            await configure(record)
        }
        WindowPresenter.shared.showSignIn(self, attempt: attempt)
    }

    /// Account folders no saved provider owns: left by a sign-in that never finished (the app quit, or crashed, midway).
    /// Removed at launch, before anything could start a new one.
    private func sweepAbandonedHomes(keeping saved: [AccountRecord]) async {
        let owned = Set(saved.map(\.id))
        let abandoned = accountHomes.filter { !owned.contains($0.lastPathComponent) }
        guard !abandoned.isEmpty else { return }
        // A sign-in may have saved its login (in the Keychain, keyed by the folder) before it was cut off: only the
        // provider's own logout removes it, and only while the folder is there.
        leftoverSignIns += await signOutOfPlans(homes: abandoned).filter { $0.reason == .logoutFailed }
        for folder in abandoned { try? FileManager.default.removeItem(at: folder) }
        if !abandoned.isEmpty { log.log("abandoned-homes-removed", ["count": .int(Int64(abandoned.count))]) }
    }

    /// Keep the account ID, app grants and model choices when rotating a key.
    func replaceAPIKey(for id: String, key: String) async throws {
        guard let runtime else { throw ProviderError("Agneta isn't ready. Try again shortly.") }
        guard await runtime.supervisor.beginKeyReplacement(account: id) else {
            throw ProviderError("Close this provider’s open sessions before replacing its API key.")
        }
        guard self.runtime === runtime, let record = accounts.first(where: { $0.id == id }),
            record.kind == .openAIKey || record.kind == .anthropicKey
        else {
            await runtime.supervisor.endKeyReplacement(account: id)
            throw ProviderError("This API provider is no longer available.")
        }
        do { try keychain.set(key, for: id) } catch {
            await runtime.supervisor.endKeyReplacement(account: id)
            throw ProviderError("The key couldn't be updated in your Keychain (\(error.localizedDescription)).")
        }
        needsSignIn.remove(id)
        limited[id] = nil
        await configure(record, replacementKey: key)
        await runtime.supervisor.endKeyReplacement(account: id)
    }

    /// Adds an API-key account. It names no engine: it runs on its provider's (Settings → Engines).
    func addAPIKey(_ kind: AccountKind, key: String) async throws {
        guard let database else { throw ProviderError(storeProblem ?? "Agneta's data isn't open.") }
        let record = AccountRecord(kind: kind, label: kind == .anthropicKey ? "Claude API" : "OpenAI API")
        do { try keychain.set(key, for: record.id) } catch {
            throw ProviderError("The key couldn't be kept in your Keychain (\(error.localizedDescription)).")
        }
        // Saved before it's shown: a provider that isn't saved would be gone at the next launch, its key left behind.
        do { try database.save(record) } catch {
            keychain.delete(record.id)
            throw ProviderError("Agneta couldn't save the provider (\(error.localizedDescription)).")
        }
        added(record)
        await configure(record)
    }

    /// Why a provider couldn't be added, as the person adding it reads it.
    struct ProviderError: LocalizedError {
        let reason: String
        init(_ reason: String) { self.reason = reason }
        var errorDescription: String? { reason }
    }

    /// Whether a provider can be added now: not while Agneta's data can't be opened, since nothing could be saved (a
    /// plan signed in then would leave its login behind, with no provider to sign out of).
    var canAddProviders: Bool { database != nil }

    /// A new provider. An app asking for access while there was none to offer gets it ticked.
    private func added(_ record: AccountRecord) {
        accounts.append(record)
        approvals.providerAdded(record.id, kind: record.kind)
        // An app asked Agneta to set up a provider: it's done.
        WindowPresenter.shared.closeSetup()
    }

    func signOut(_ account: AccountRecord) {
        log.log("signed-out", ["account": .string(account.id), "kind": .string(account.kind.rawValue)])
        // A sign-in again under way for it ends: it would sign in to a provider that's gone.
        if signIn.account == account.id { signIn.cancel() }
        accounts.removeAll { $0.id == account.id }
        needsSignIn.remove(account.id)
        limited[account.id] = nil
        planUsage[account.id] = nil
        try? database?.deleteAccount(account.id)
        keychain.delete(account.id)
        guard let runtime else { return }
        let home = store.home(of: account)
        performMaintenance { [self] in
            await runtime.remove(account: account.id)
            let leftovers = await self.signOutOfPlans(homes: [home])
            self.leftoverSignIns += leftovers
            try? FileManager.default.removeItem(at: home)
        }
    }

    // MARK: History

    private func reloadHistory() {
        guard let runtime else { return }
        _Concurrency.Task { history = await runtime.history() }
    }

    func clearHistory() {
        guard let runtime else { return }
        performMaintenance { await runtime.clearHistory() }
    }

    func retryForgetting() {
        conversationsLeft = nil
        guard let runtime else { return }
        performMaintenance { await runtime.retryForgetting() }
    }

    func setHistoryDays(_ days: Int) {
        historyDays = days
        guard let runtime else { return }
        performMaintenance { await runtime.setHistoryDays(days) }
    }

    // MARK: Diagnostics for tools

    static let diagnosticsAccount = "diagnostics-token"

    /// Where Agneta Dev keeps the token developer tools on this Mac read (DeveloperToolsToken); nil in the released
    /// Agneta, which never writes one.
    var developerToolsTokenFile: URL? { isDevelopment ? DeveloperToolsToken.tokenFile(root: store.root) : nil }

    /// Lets diagnostic tools (Claude Code, scripts) read task traces over MCP with a new token. In Agneta Dev, the
    /// developer tools' token is replaced with it.
    func allowDiagnostics() async {
        guard !resetting, !stoppingDiagnostics else { return }
        let token = "agd_" + SecureRandom.token().replacingOccurrences(of: "=", with: "")
        do { try keychain.set(token, for: Self.diagnosticsAccount) } catch {
            diagnosticsProblem = "Agneta couldn't store the token in the Keychain."
            return
        }
        await configureDiagnostics(token, replacingDeveloperToolsToken: true).value
    }

    /// Revokes the user's token. Agneta Dev keeps serving developer tools, with a new token of their own.
    func stopDiagnostics() {
        guard !resetting, !stoppingDiagnostics else { return }
        log.log("diagnostics-off")
        keychain.delete(Self.diagnosticsAccount)
        configureDiagnostics(nil, replacingDeveloperToolsToken: true)
    }

    /// Agneta Dev: a new token for developer tools on this Mac; the old one stops working.
    func replaceDeveloperToolsToken() {
        guard isDevelopment, !resetting, !stoppingDiagnostics else { return }
        configureDiagnostics(diagnosticsToken, replacingDeveloperToolsToken: true)
    }

    /// Invalidates requests immediately, including ones whose answer is already queued on the main actor.
    @discardableResult
    private func closeDiagnosticsListener() -> _Concurrency.Task<Void, Never> {
        diagnosticsGeneration = UUID()
        let retiring = diagnostics, previous = diagnosticsChange
        retiring?.stop()
        diagnostics = nil
        let drain = _Concurrency.Task {
            await previous?.value
            await retiring?.waitUntilStopped()
        }
        diagnosticsChange = drain
        return drain
    }

    @discardableResult
    private func configureDiagnostics(_ token: String?, replacingDeveloperToolsToken replace: Bool = false)
        -> _Concurrency.Task<Void, Never>
    {
        let drain = closeDiagnosticsListener()
        let generation = diagnosticsGeneration
        replaceDeveloperTokenOnStart = replaceDeveloperTokenOnStart || replace
        diagnosticsToken = token
        diagnosticsProblem = nil
        let change = _Concurrency.Task {
            await drain.value
            guard diagnosticsGeneration == generation, !resetting, !stoppingDiagnostics else { return }
            await startDiagnostics(token, generation: generation)
        }
        diagnosticsChange = change
        return change
    }

    private func startDiagnostics(_ token: String?, generation: UUID) async {
        guard let traces, portProblem == nil else { return }
        let developer: String?
        do {
            let replace = replaceDeveloperTokenOnStart
            developer = try DeveloperToolsToken.prepare(
                root: store.root, url: diagnosticsURL, development: isDevelopment, replace: replace)
            replaceDeveloperTokenOnStart = false
            if developer != nil, replace { log.log("developer-tools-token-replaced") }
        } catch {
            developer = nil
            log.error("developer-tools-token-not-written", ["reason": .string("\(error)")])
        }
        guard token != nil || developer != nil else { return }
        let server = DiagnosticsMCP(
            traces: traces, root: store.root, tokens: token.map { [$0] } ?? [], log: log,
            grantControl: grantControl(generation: generation), developerToolsToken: developer)
        diagnostics = server
        do {
            try await server.start(port: diagnosticsPort)
            guard diagnosticsGeneration == generation else { return }
            log.log(
                "diagnostics-on",
                [
                    "port": .int(Int64(diagnosticsPort)), "user": .bool(token != nil),
                    "developerTools": .bool(developer != nil)
                ])
        } catch {
            guard diagnosticsGeneration == generation else { return }
            diagnosticsProblem = "Port \(diagnosticsPort) is in use, so diagnostic tools can't connect."
        }
    }

    // MARK: Reset

    private var logsFolder: URL { log.folder }

    private func makeReset() -> Reset {
        if isolated { return Reset(root: store.root, folders: [store.root, appWorkspaces], keychain: keychain) }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(
            path: bundleID, directoryHint: .isDirectory)
        return Reset(root: store.root, folders: [store.root, appWorkspaces, caches, logsFolder], keychain: keychain)
    }

    /// Each paired app's own workspace (`<this>/<grant id>`), beside Agneta's data rather than in it: sessions may
    /// never reach Agneta's data, but an app's workspace is where its sessions work.
    var appWorkspaces: URL {
        store.root.deletingLastPathComponent().appending(
            path: store.root.lastPathComponent + " Workspaces", directoryHint: .isDirectory)
    }

    /// Reset Agneta: refuse new tasks, stop every engine, delete Agneta's
    /// Keychain items, data, caches, logs, preferences and login item, then show first run.
    func resetAgneta() async {
        let reset = makeReset()
        log.log("reset-started")
        log.flush()
        resetting = true
        resetProblem = nil
        do { try reset.begin() } catch {
            resetProblem = "Agneta couldn't start the reset (\(error.localizedDescription))."
            resetting = false
            return
        }
        let diagnosticsStopped = closeDiagnosticsListener()
        diagnosticsToken = nil
        replaceDeveloperTokenOnStart = false
        server?.stop()
        server = nil
        await runtime?.shutdown()
        await diagnosticsStopped.value
        runtime = nil
        accounts = []; grants = [:]; tasks = []; history = []; needsSignIn = []; conversationsLeft = nil
        approvals.refuseAll()
        signIn.clear()
        // Downloads stop before anything is deleted, so none finishes afterwards and puts files back.
        await library.reset()
        serverProblem = nil; storeProblem = nil
        await finishReset(reset)
        guard resetProblem == nil else { return }
        await start()
        WindowPresenter.shared.showWelcome(self)
        if let explanation = PlanSignOut.explanation(leftoverSignIns) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Some sign-ins may still be in your Keychain"
            alert.informativeText = "Agneta reset everything else.\n\n" + explanation
            alert.addButton(withTitle: "OK")
            alert.runInFront()
        }
    }

    /// The steps after engines are stopped; also resumes an interrupted reset at launch.
    private func finishReset(_ reset: Reset) async {
        resetting = true
        defer { resetting = false }
        // A reset interrupted at launch may have left engines from that run.
        if database == nil, let leftover = try? AgnetaDatabase(file: store.databaseFile) {
            let recorded = (try? leftover.recordedEngines()) ?? []
            _ = await EngineReaper.reap(recorded)
            try? leftover.close()
        }
        // Reset clears the runtime cache. Rediscover the CLIs, including managed Codex, before their own logout.
        await library.findInstalls()
        let leftovers = await signOutOfPlans(homes: accountHomes)
        do {
            try reset.wipe()
        } catch {
            resetProblem = error.description
            log.error("reset-failed", ["step": .string(error.description)])
            return
        }
        leftoverSignIns += leftovers
        if !isolated {
            UserDefaults.standard.removePersistentDomain(forName: bundleID)
            if SMAppService.mainApp.status == .enabled { try? await SMAppService.mainApp.unregister() }
        }
        reset.finish()
        resetProblem = nil
        log.log("reset-finished")
    }

    /// Claude Code and Codex keep each plan account's sign-in in the login Keychain, keyed by the account's folder,
    /// and only their own logout removes it (PlanSignOut). Returns the sign-ins that may remain.
    private func signOutOfPlans(homes: [URL]) async -> [PlanSignOut.Leftover] {
        let leftovers = await PlanSignOut.signOut(
            homes: homes, claudeCode: library.program("claude")?.path, codex: library.program("codex")?.path)
        for leftover in leftovers {
            log.error(
                "sign-out-incomplete",
                [
                    "program": .string(leftover.program),
                    "reason": .string(leftover.reason == .noProgram ? "no supported install" : "logout failed")
                ])
        }
        return leftovers
    }

    func dismissLeftoverSignIns() { leftoverSignIns = [] }

    /// Every account folder on disk (Reset, including one resumed after an interruption).
    private var accountHomes: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: store.accountsFolder, includingPropertiesForKeys: nil)) ?? [])
            .filter(\.hasDirectoryPath)
    }

    /// Asks before Reset Agneta: Cancel is the default, resetting takes a deliberate click.
    func confirmReset() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Reset Agneta?"
        alert.informativeText = """
            Running tasks stop. Agneta deletes, on this Mac: your providers' sign-ins and API keys, every app's access, task history, logs, downloaded components and preferences.

            It doesn't cancel subscriptions or delete anything your AI providers keep. Apps will ask to connect again.
            """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reset Agneta")
        alert.buttons.last?.hasDestructiveAction = true
        if alert.runInFront() == .alertSecondButtonReturn { _Concurrency.Task { await resetAgneta() } }
    }

    func retryReset() {
        _Concurrency.Task { await resetAgneta() }
    }

    // MARK: Status

    var status: String {
        if resetting { return "Resetting…" }
        if resetProblem != nil { return "Reset didn't finish" }
        if storeProblem != nil { return "Agneta needs a reset" }
        if let problem = serverProblem { return problem.isEmpty ? "Something needs you" : "Apps can't connect" }
        if let first = accounts.first(where: { needsSignIn.contains($0.id) }) { return "\(first.label) needs you" }
        let running = tasks.filter(\.running).count
        if running > 0 { return running == 1 ? "1 task running" : "\(running) tasks running" }
        if !tasks.isEmpty { return tasks.count == 1 ? "1 task open" : "\(tasks.count) tasks open" }
        return accounts.isEmpty ? "Connect a provider" : "All set"
    }

    var subtitle: String {
        let apps = Set(grants.values.map(\.app)).count
        let accountsText = accounts.count == 1 ? "1 provider" : "\(accounts.count) providers"
        return apps == 0 ? accountsText : "\(accountsText) · \(apps == 1 ? "1 app" : "\(apps) apps")"
    }

    var needsAttention: Bool {
        serverProblem != nil || !needsSignIn.isEmpty || resetProblem != nil || storeProblem != nil
            || !leftoverSignIns.isEmpty
            || conversationsLeft != nil || !reachedLimits.isEmpty
    }

    /// The one thing that needs the user, as a title, a sentence and one action.
    var attentionMessage: (title: String, detail: String, action: String, run: () -> Void)? {
        if let problem = resetProblem {
            return ("Reset didn't finish", problem, "Try Again", { self.retryReset() })
        }
        if let problem = storeProblem {
            // Before 1.0 no build reads another's data: Reset starts fresh.
            return (
                "Agneta needs a reset",
                "\(problem) Reset Agneta to start fresh; you'll connect your providers and allow your apps again.",
                "Reset…",
                { self.confirmReset() }
            )
        }
        if let explanation = PlanSignOut.explanation(leftoverSignIns) {
            return ("Sign-ins may remain in your Keychain", explanation, "Dismiss", { self.dismissLeftoverSignIns() })
        }
        if let problem = serverProblem {
            // A port set for an isolated instance is fixed where it's started; one that was taken can be tried again.
            if portProblem != nil {
                return (
                    "Apps can't connect", problem, "Settings",
                    { WindowPresenter.shared.showSettings(self, section: .general) }
                )
            }
            if portHolder?.isCopy(of: Bundle.main.bundleIdentifier) == true {
                return ("Apps can't connect", problem, "Quit It", { self.quitOtherCopy() })
            }
            return ("Apps can't connect", problem, "Try Again", { self.listenAgain() })
        }
        if let problem = traceProblem {
            return (
                "Task records are incomplete",
                "Agneta couldn't save a task's record (\(problem)). Tasks keep running; check that the disk has space.",
                "Dismiss", { self.traceProblem = nil }
            )
        }
        if let left = conversationsLeft {
            if left.count == 0 {
                return (
                    "Some conversations weren't deleted",
                    "Clearing history couldn't delete every conversation from its engine's storage (\(left.problem)).",
                    "Dismiss", { self.conversationsLeft = nil }
                )
            }
            let count = left.count == 1 ? "1 conversation" : "\(left.count) conversations"
            return (
                "Some conversations aren't deleted yet",
                "\(count) from cleared history are still in an engine's storage (\(left.problem)). Agneta tries again "
                    + "each time it starts and whenever history is cleared.",
                "Try Again", { self.retryForgetting() }
            )
        }
        if let notice = reachedLimits.first {
            return (
                Self.limitTitle(notice), Self.limitDetail(notice), "Change Limit…",
                {
                    self.limitReached[notice.grant] = nil
                    WindowPresenter.shared.showSettings(self, section: .apps)
                }
            )
        }
        if let account = accounts.first(where: { needsSignIn.contains($0.id) }) {
            let kind = account.kind
            if kind == .openAIKey || kind == .anthropicKey {
                return (
                    "Check the key for \(account.label)",
                    "In Settings, open the provider’s options and choose Replace API Key.",
                    "Settings", { WindowPresenter.shared.showSettings(self, section: .providers) }
                )
            }
            // The engine's own sign-in when the account runs on Codex; Agneta's otherwise.
            let action: () -> Void = { self.startSignIn(kind, again: account) }
            return (
                "Sign in to \(account.label) again", "Its sign-in expired. Tasks on it wait until you sign in.",
                "Sign In", action
            )
        }
        return nil
    }

    /// The attention card for an app a limit stopped: "Example App reached its limit".
    static func limitTitle(_ notice: AppLimitNotice) -> String { "\(notice.app) reached its limit" }

    /// "$5.04 today, of $5 a day · resets at midnight"; for new tasks, "10 in the last hour, of 10 new tasks an hour".
    static func limitDetail(_ notice: AppLimitNotice) -> String {
        "\(notice.used), of \(notice.summary)"
            + (notice.resets.map {
                " · \(notice.limit == "newTasks" && notice.summary.hasSuffix("an hour") ? "frees up" : "resets") \($0)"
            } ?? "")
    }

    // MARK: Developer

    /// Sample data for design snapshots (AGNETA_SHOWCASE).
    func loadSample() {
        library.useSample()
        accounts = [
            AccountRecord(id: "a", kind: .claude, label: "Claude", email: "work@example.com"),
            AccountRecord(id: "b", kind: .chatGPT, label: "ChatGPT", email: "me@example.com"),
            AccountRecord(id: "c", kind: .openAIKey, label: "OpenAI API")
        ]
        tasks = [
            Task(
                id: "1", app: "Example App", appIdentifier: nil, account: "a", title: "Summarizing meeting notes",
                started: Date().addingTimeInterval(-840), running: true, sandbox: .developer),
            Task(
                id: "2", app: "Example App", appIdentifier: nil, account: "b", title: "Naming a project",
                started: Date(), running: true)
        ]
        grants = [
            "h": Router.Grant(
                app: "Example App", identifier: "com.example.app", verified: true, accounts: ["a", "b", "c"],
                limits: AppLimits(spend: .init(max: 5, period: .day), atOnce: 2))
        ]
        if let grant = grants["h"] {
            appStatus[grant.id] = AppLimitStatus(
                today: .init(cost: 1.2, turns: 9, tasks: 4), running: 1, spent: 1.2, spendResets: "at midnight")
            // AGNETA_SHOWCASE_LIMIT shows the panel's card for an app that reached its limit.
            if ProcessInfo.processInfo.environment["AGNETA_SHOWCASE_LIMIT"] != nil {
                limitReached[grant.id] = AppLimitNotice(
                    grant: grant.id, app: grant.app, limit: "spend", summary: "$5 a day", used: "$5.04 today",
                    resetsAt: Date().addingTimeInterval(3600), resets: "at midnight")
            }
        }
        let sample = UUID()
        // AGNETA_SHOWCASE_UNVERIFIED shows the busiest request: an app Agneta can't verify, asking for several folders.
        // AGNETA_SHOWCASE_REQUEST shows a narrowed one: "narrow" (a Claude plan, Claude Code, contained), "missing" (a
        // kind not connected, beside one that is) or "none" (no provider connected at all).
        let environment = ProcessInfo.processInfo.environment
        let unverified = environment["AGNETA_SHOWCASE_UNVERIFIED"] != nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        var request = Approvals.Request(
            id: sample, app: "Example App", identifier: "com.example.app", verified: !unverified, code: "123456",
            allowed: ["a", "c"], engines: Set(library.catalog.entries.keys), tools: .workspace,
            folders: unverified
                ? ["Documents/Example Project", ".rustup", ".cargo/bin"].map { home.appending(path: $0) }
                : [home.appending(path: "Documents/Example Project")])
        switch environment["AGNETA_SHOWCASE_REQUEST"] {
        case "narrow"?:
            (request.kinds, request.allowed, request.engines, request.namedEngines) = (
                [.claude], ["a"], ["claude-code"], true
            )
            (request.sandbox, request.sandboxFixed) = (.contained, true)
        case "missing"?:
            (request.kinds, request.allowed, request.engines, request.namedEngines) = (
                [.claude, .anthropicKey], ["a"], ["claude-code"], true
            )
        case "none"?:
            accounts = []
            request.allowed = []
        default: break
        }
        approvals.addSample(request)
        if let engine = library.engine(for: .chatGPT) {
            func option(_ id: String, _ category: String, _ current: String, _ values: [(String, String)]) -> JSONValue
            {
                [
                    "id": .string(id), "category": .string(category), "type": "select",
                    "currentValue": .string(current),
                    "options": .array(values.map { ["value": .string($0.0), "name": .string($0.1)] })
                ]
            }
            sampleOptions["b.\(engine)"] = [
                option(
                    "model", "model", "frontier",
                    [("frontier", "Frontier"), ("frontier-mini", "Frontier Mini"), ("coder", "Coder")]),
                option(
                    "reasoning_effort", "thought_level", "medium",
                    [("low", "Low"), ("medium", "Medium"), ("high", "High"), ("xhigh", "Extra High")])
            ]
        }
        signIn.showSample(
            SignInFlow.State(
                kind: .claude, text: "When Claude shows you a code, paste it here.",
                page: URL(string: "https://claude.com"), needsCode: true))
        history = [
            TaskRecord(
                id: "3", app: "Example App", account: "a", title: "Drafting release notes",
                started: Date().addingTimeInterval(-7_200),
                ended: Date().addingTimeInterval(-6_100), outcome: .finished, turns: 6, cost: 0.42),
            TaskRecord(
                id: "4", app: "Example App", account: "b", title: "Naming a folder",
                started: Date().addingTimeInterval(-90_000),
                ended: Date().addingTimeInterval(-89_970), outcome: .finished, turns: 1),
            TaskRecord(
                id: "5", app: "Example App", account: "a", title: "Checking a spreadsheet",
                started: Date().addingTimeInterval(-200_000),
                ended: Date().addingTimeInterval(-199_000), outcome: .stopped, turns: 3, cost: 0.18)
        ]
    }

    /// Starts the bundled sandboxed test client, which pairs and runs one small task.
    func runTestTask() {
        guard let client = testClientURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        // No folder of the user's: the test app works in the workspace Agneta gives it when it pairs.
        configuration.arguments = ["--port", String(port), "--prompt", "Reply with a friendly five-word greeting."]
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: client, configuration: configuration)
    }
}
