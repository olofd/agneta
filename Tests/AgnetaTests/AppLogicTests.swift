import AgnetaKit
import CryptoKit
import Foundation
import ServiceManagement
import Testing

@testable import Agneta

/// Apps asking for access: one shown at a time, each answered once, in the app's provider order.
@MainActor @Suite struct ApprovalsTests {
    final class Window {
        var shown: [UUID] = []
        var closed = 0
    }

    func desk(_ window: Window) -> Approvals {
        let approvals = Approvals()
        approvals.present = { window.shown.append($0) }
        approvals.dismiss = { window.closed += 1 }
        approvals.order = { ["a", "b", "c"] }
        approvals.allowance = { $0 == ["goose", "opencode"] ? .all : .only($0) }
        return approvals
    }

    @Test func onlyVerifiedApprovalsWithoutReplacementHaveADefault() {
        var request = Approvals.Request(
            id: UUID(), app: "Example", verified: true, code: "", allowed: ["a"], engines: ["goose"])
        #expect(request.hasDefaultApproval)
        request.replaces = true
        #expect(!request.hasDefaultApproval)
        request.replaces = false
        request.more = ["another folder"]
        #expect(request.hasDefaultApproval)
        request.verified = false
        #expect(!request.hasDefaultApproval)
        request.more = nil
        #expect(!request.hasDefaultApproval)
        request.verified = true
        request.allowed = []
        #expect(!request.hasDefaultApproval)
    }

    @Test func answersInOrderOneAtATime() async throws {
        let window = Window(), approvals = desk(window)
        let first = Router.PairingRequest(app: "First"), second = Router.PairingRequest(app: "Second")
        // One after the other: requests made together reach the queue in either order (on a slow runner the second
        // came first, and the answered request was the wrong one).
        let firstAnswer = Task { await approvals.ask(first, allowed: ["a"], engines: ["goose", "opencode"]) }
        for _ in 0..<100 where approvals.current == nil { try await Task.sleep(for: .milliseconds(10)) }
        let secondAnswer = Task { await approvals.ask(second, allowed: ["a"], engines: ["goose", "opencode"]) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(window.shown == [first.id] && approvals.current?.app == "First")

        // The window's ticks are the answer: providers in the app's order, engines as an allowance.
        approvals.current?.allowed = ["c", "a"]
        approvals.current?.engines = ["goose"]
        approvals.answer(remember: true)
        let answered = await firstAnswer.value
        #expect(answered == Router.PairingAnswer(accounts: ["a", "c"], engines: .only(["goose"]), remember: true))
        try await Task.sleep(for: .milliseconds(50))
        #expect(window.closed == 1 && window.shown == [first.id, second.id] && approvals.current?.app == "Second")

        approvals.answer(remember: nil) // Don't Allow
        let refused = await secondAnswer.value
        #expect(refused == nil)
        #expect(approvals.current == nil)
    }

    /// A provider connected while an app waits with none ticked gets ticked; one with a choice made is left alone.
    @Test func aProviderConnectedMeanwhileIsTicked() async throws {
        let window = Window(), approvals = desk(window)
        async let answer = approvals.ask(
            Router.PairingRequest(app: "Early"), allowed: [], engines: ["goose", "opencode"])
        try await Task.sleep(for: .milliseconds(50))
        approvals.providerAdded("b", kind: .claude)
        approvals.providerAdded("c", kind: .chatGPT)
        #expect(approvals.current?.allowed == ["b"])
        approvals.answer(remember: false)
        let answered = await answer
        #expect(answered == Router.PairingAnswer(accounts: ["b"], engines: .all, remember: false))
    }

    /// An answer meant for a request no longer on screen answers nothing: the next one waits for its own click.
    @Test func anAnswerForAnotherRequestIsIgnored() async throws {
        let window = Window(), approvals = desk(window)
        async let answer = approvals.ask(Router.PairingRequest(app: "Shown"), allowed: ["a"], engines: ["goose"])
        try await Task.sleep(for: .milliseconds(50))
        let shown = try #require(approvals.current?.id)
        approvals.answer(remember: true, for: UUID())
        #expect(approvals.current?.id == shown, "a stale click answered nothing")
        approvals.answer(remember: nil, for: shown)
        #expect(await answer == nil)
    }

    /// Developer tools (Agneta Dev) answer a request as its window would, through the same queue: the answer is what the
    /// window's button gives from what it shows ticked, a request waiting behind the shown one can be answered without
    /// touching the window, and answering the shown one closes it and shows the next.
    @Test func developerToolsAnswerAsTheWindowWould() async throws {
        // The window's Always Allow on a request, and the tools' Allow (remember unsaid) on the same request.
        func ticked(_ approvals: Approvals, _ pairing: Router.PairingRequest) -> Task<Router.PairingAnswer?, Never> {
            Task { await approvals.ask(pairing, allowed: ["c", "a"], engines: ["goose"]) }
        }
        var pairing = Router.PairingRequest(app: "Same", tools: .workspace)
        pairing.sandbox = .contained
        let byWindow = desk(Window()), byTools = desk(Window())
        let windowAnswer = ticked(byWindow, pairing), toolsAnswer = ticked(byTools, pairing)
        for _ in 0..<100 where byWindow.current == nil || byTools.current == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        byWindow.answer(remember: true)
        let given = byTools.answer(pairing.id, allow: true, remember: nil)
        let window = await windowAnswer.value, tools = await toolsAnswer.value
        #expect(
            window
                == Router.PairingAnswer(
                    accounts: ["a", "c"], engines: .only(["goose"]), remember: true, sandbox: .contained))
        #expect(tools == window && (try? given.get()) == window)

        // A request waiting behind the shown one: answered by id, the shown one stays on screen.
        let screen = Window(), approvals = desk(screen)
        let shown = Router.PairingRequest(app: "Shown"), behind = Router.PairingRequest(app: "Behind")
        let shownAnswer = Task { await approvals.ask(shown, allowed: ["a"], engines: ["goose"]) }
        for _ in 0..<100 where approvals.current == nil { try await Task.sleep(for: .milliseconds(10)) }
        let behindAnswer = Task { await approvals.ask(behind, allowed: ["b"], engines: ["goose"]) }
        for _ in 0..<100 where approvals.waiting.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(approvals.waiting.map(\.app) == ["Shown", "Behind"])
        #expect(approvals.answer(behind.id, allow: false, remember: nil).map { $0 == nil } == .success(true))
        #expect(await behindAnswer.value == nil)
        #expect(approvals.current?.id == shown.id && screen.closed == 0)

        // The shown one: its window closes, as when the user clicks.
        _ = approvals.answer(shown.id, allow: true, remember: false)
        #expect(
            await shownAnswer.value == Router.PairingAnswer(accounts: ["a"], engines: .only(["goose"]), remember: false)
        )
        #expect(screen.closed == 1 && approvals.current == nil)

        // Answered already, or never asked: refused, saying so.
        if case .failure(let refusal) = approvals.answer(shown.id, allow: true, remember: nil) {
            #expect(refusal.reason.contains("is waiting"))
        } else {
            Issue.record("an answered request was answered again")
        }
    }

    /// More access: remember defaults to the access's own (the window's one Allow) and can't be changed; a request with
    /// no provider ticked can't be allowed, as the window's Allow is disabled.
    @Test func developerToolsKeepTheWindowsLimits() async throws {
        let approvals = desk(Window())
        var more = Router.PairingRequest(app: "Grown")
        more.current = Router.Grant(app: "Grown", accounts: ["b"], remembered: false)
        more.adds = ["workspace tools"]
        let moreAnswer = Task { await approvals.ask(more, allowed: ["b"], engines: ["goose"]) }
        for _ in 0..<100 where approvals.current == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Approvals.defaultRemember(try #require(approvals.current)) == false)
        if case .success = approvals.answer(more.id, allow: true, remember: true) {
            Issue.record("more access changed what's remembered")
        }
        _ = approvals.answer(more.id, allow: true, remember: nil)
        #expect(await moreAnswer.value?.remember == false)

        let none = Router.PairingRequest(app: "Empty")
        let noneAnswer = Task { await approvals.ask(none, allowed: [], engines: ["goose"]) }
        for _ in 0..<100 where approvals.current == nil { try await Task.sleep(for: .milliseconds(10)) }
        if case .failure(let refusal) = approvals.answer(none.id, allow: true, remember: nil) {
            #expect(refusal.reason.contains("no provider"))
        } else {
            Issue.record("allowed with no provider ticked")
        }
        _ = approvals.answer(none.id, allow: false, remember: nil)
        #expect(await noneAnswer.value == nil)
    }

    /// One connected while an app waits for that kind is ticked, even with a choice made: it's what the app asked for.
    @Test func aProviderOfTheAskedKindIsTicked() async throws {
        let window = Window(), approvals = desk(window)
        var pairing = Router.PairingRequest(app: "Narrow")
        pairing.providers = [.chatGPT]
        async let answer = approvals.ask(pairing, allowed: ["a"], engines: ["goose"])
        try await Task.sleep(for: .milliseconds(50))
        approvals.providerAdded("b", kind: .claude)
        approvals.providerAdded("c", kind: .chatGPT)
        #expect(approvals.current?.allowed == ["a", "c"])
        approvals.answer(remember: nil)
        _ = await answer
    }

    /// A request is refused once its time is up, unless the user is connecting a provider from its window: then it
    /// waits on, and its app hears so each time; a sign-in that ends gives the user the time again to answer.
    @Test func aRequestWaitsWhileTheUserConnectsAProvider() async throws {
        let window = Window(), approvals = desk(window)
        approvals.timeout = .milliseconds(200)
        final class User {
            var busy = false
            var heard: [Int] = []
        }
        let user = User()
        approvals.busy = { user.busy }
        approvals.waits = { _, seconds in user.heard.append(seconds) }

        // Unattended: refused when its time is up.
        let unattended = await approvals.ask(Router.PairingRequest(app: "Left"), allowed: ["a"], engines: [])
        #expect(unattended == nil && user.heard == [0], "shown: its app hears it waits")

        // Busy, but not from this window (Settings open on its own): refused all the same.
        user.heard = []
        user.busy = true
        let elsewhere = await approvals.ask(Router.PairingRequest(app: "Elsewhere"), allowed: ["a"], engines: [])
        #expect(elsewhere == nil)

        // Connecting from its window: it outlasts its time, and the app keeps hearing it waits.
        user.heard = []
        async let answer = approvals.ask(
            Router.PairingRequest(app: "Patient"), allowed: [], engines: ["goose", "opencode"])
        try await Task.sleep(for: .milliseconds(50))
        approvals.connecting()
        try await Task.sleep(for: .milliseconds(600))
        #expect(approvals.current?.app == "Patient", "refused while the user was signing in")
        #expect(user.heard.count >= 3, "\(user.heard)")
        user.busy = false
        // Signed in: its time starts again from here. Long enough that a loaded runner's sleep can't outlast it (0.10.0's
        // CI on Intel overslept 200 ms); without the extension, the deadline that passed while it connected refuses it.
        approvals.timeout = .seconds(10)
        approvals.providerAdded("b", kind: .claude)
        try await Task.sleep(for: .milliseconds(100))
        approvals.answer(remember: false)
        #expect(await answer == Router.PairingAnswer(accounts: ["b"], engines: .all, remember: false))
    }

    /// Reset refuses everything, shown or waiting, and closes the window.
    @Test func resetRefusesAll() async throws {
        let window = Window(), approvals = desk(window)
        async let one = approvals.ask(Router.PairingRequest(app: "One"), allowed: ["a"], engines: [])
        async let two = approvals.ask(Router.PairingRequest(app: "Two"), allowed: ["a"], engines: [])
        try await Task.sleep(for: .milliseconds(50))
        approvals.refuseAll()
        let (first, second) = await (one, two)
        #expect(first == nil && second == nil)
        #expect(approvals.current == nil && window.closed == 1)
    }
}

/// Signing in, one attempt at a time: a failure is shown on its own window, and an old attempt never touches a new one.
@MainActor @Suite struct SignInFlowTests {
    func flow() -> SignInFlow {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "agneta-signin-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let log = OperationalLog(folder: folder)
        return SignInFlow(library: EngineLibrary(runtimes: folder, log: log), log: log)
    }

    @Test func aFailureShowsAndAnOldAttemptIsIgnored() async throws {
        let signIn = flow()
        // An API key isn't signed in to: the flow fails at once, and says so.
        let first = signIn.start(.openAIKey, home: FileManager.default.temporaryDirectory, account: "x") {
            Issue.record("signed in")
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(signIn.state?.failed != nil && signIn.state?.finished == false)

        // A new attempt replaces it; closing the old one's window then changes nothing.
        let second = signIn.start(.anthropicKey, home: FileManager.default.temporaryDirectory, account: "y") {}
        #expect(second != first && signIn.state?.kind == .anthropicKey)
        signIn.windowClosed(first)
        #expect(signIn.state != nil)
        signIn.windowClosed(second)
        #expect(signIn.state == nil)
    }

    /// Something missing on this Mac is said as that, not as the provider refusing; and a failed sign-in can be tried
    /// again from its window, without going back to Settings.
    @Test func aFailedSignInSaysWhatsMissingAndCanBeTriedAgain() async throws {
        let signIn = flow()
        var started = 0
        func start() {
            started += 1
            _ = signIn.start(
                .claude, home: FileManager.default.temporaryDirectory, account: "c", again: { start() }
            ) { Issue.record("signed in") }
        }
        start()
        for _ in 0..<40 where signIn.state?.failed == nil { try await Task.sleep(for: .milliseconds(25)) }
        let failed = try #require(signIn.state?.failed)
        #expect(!failed.contains("refused"), "\(failed)")
        #expect(failed.contains("Claude Code isn't on this Mac"), "\(failed)")
        #expect(signIn.canTryAgain)
        signIn.tryAgain()
        #expect(started == 2)
        signIn.clear()
    }

    /// The flow knows which provider its sign-in is for, so signing that provider out can end it (it would otherwise
    /// finish and sign in to a provider that's gone), and forgets it once the attempt is over.
    @Test func aSignInKnowsItsProviderUntilItEnds() {
        let signIn = flow()
        _ = signIn.start(.claude, home: FileManager.default.temporaryDirectory, account: "p1") {}
        #expect(signIn.account == "p1")
        signIn.clear()
        #expect(signIn.account == nil)
    }

    /// What a new provider's sign-in made is undone when the attempt ends without signing in: once when it fails, once
    /// when it's cancelled or replaced, never twice.
    @Test func anAttemptThatEndsWithoutSigningInDiscardsItsFolder() async throws {
        let signIn = flow()
        var discarded: [String] = []
        _ = signIn.start(
            .openAIKey, home: FileManager.default.temporaryDirectory, account: "failed",
            discard: { discarded.append("failed") }
        ) {}
        try await Task.sleep(for: .milliseconds(100))
        #expect(discarded == ["failed"] && signIn.state?.failed != nil)
        signIn.cancel() // closing the failed window discards nothing more
        #expect(discarded == ["failed"])

        let replaced = signIn.start(
            .claude, home: FileManager.default.temporaryDirectory, account: "replaced",
            discard: { discarded.append("replaced") }
        ) {}
        _ = signIn.start(
            .anthropicKey, home: FileManager.default.temporaryDirectory, account: "next",
            discard: { discarded.append("next") }
        ) {}
        #expect(discarded.prefix(2) == ["failed", "replaced"])
        signIn.windowClosed(replaced) // the replaced attempt's window: already discarded
        #expect(discarded.filter { $0 == "replaced" }.count == 1)
        signIn.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(discarded.filter { $0 == "next" }.count == 1)
    }
}

/// The engine library's answers the windows rely on, with every engine present (the showcase's engines).
@MainActor @Suite struct EngineLibraryTests {
    func library() -> EngineLibrary {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "agneta-library-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        let library = EngineLibrary(runtimes: folder, log: OperationalLog(folder: folder))
        library.useSample()
        return library
    }

    @Test func allowancesAndReasons() {
        let library = library()
        let every = Set(library.catalog.entries.keys)
        #expect(library.allowance(every) == .all && library.ids(.all) == every)
        #expect(library.allowance(["goose"]) == .only(["goose"]))
        let chatGPT = AccountRecord(kind: .chatGPT, label: "ChatGPT")
        #expect(library.cantRun(chatGPT, engines: every) == nil)
        #expect(library.cantRun(chatGPT, engines: ["goose"]) == "ChatGPT can't run on any engine ticked here")
        #expect(library.engines(for: .claude).map(\.id) == ["claude-code", "goose"])
        #expect(library.all.map(\.id) == ["goose", "opencode", "claude-code", "codex"])
    }

    /// The development app is "Agneta Dev.app": a space in the bundle's path. Its bundled Node and codex-acp must still
    /// be found, or a development build can't sign in to ChatGPT or run Codex at all.
    @Test func aBundleWhosePathHasASpaceStillCarriesCodex() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-bundle-\(UUID().uuidString.prefix(8))/Agneta Dev.app/Contents", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent()) }
        let programs = root.appending(path: "MacOS", directoryHint: .isDirectory)
        let resources = root.appending(path: "Resources", directoryHint: .isDirectory)
        let adapter = resources.appending(path: "codex-acp/dist", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: adapter, withIntermediateDirectories: true)
        let node = programs.appending(path: "node")
        try Data("#!/bin/sh\n".utf8).write(to: node)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: node.path(percentEncoded: false))
        try Data().write(to: adapter.appending(path: "index.js"))

        let library = EngineLibrary(
            runtimes: root.appending(path: "Runtimes"), log: OperationalLog(folder: root),
            bundled: Bundled(programs: programs, resources: resources))
        #expect(library.codexBundled)
        #expect(library.supportsCodex)
        #expect(library.codexRuntime != nil)
    }
}

/// The library's download decisions, with a real pinned download from a local archive: what starts by itself, what a
/// failure does to the default, and what putting a failure away means.
@MainActor @Suite struct EngineDownloadTests {
    /// A build's folders with `opencode.lock` pinning a local zip of a tiny `opencode`; `pinned: false` pins the wrong
    /// hash, so the download fails its check. With a server, the zip is downloaded from it.
    func library(pinned: Bool = true, server: SlowServer? = nil) throws -> (EngineLibrary, URL) {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-downloads-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        let payload = root.appending(path: "payload/opencode", directoryHint: .isDirectory)
        let resources = root.appending(path: "Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let program = payload.appending(path: "opencode")
        try "#!/bin/sh\necho ok\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: program.path(percentEncoded: false))
        let zip = root.appending(path: "opencode.zip")
        let ditto = Process()
        ditto.executableURL = URL(filePath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", payload.path(percentEncoded: false), zip.path(percentEncoded: false)]
        try ditto.run()
        ditto.waitUntilExit()
        let digest = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        let sha = pinned ? digest : String(repeating: "0", count: 64)
        server?.body = try Data(contentsOf: zip)
        let asset: JSONValue = ["url": .string(server?.url ?? zip.absoluteString), "sha256": .string(sha), "size": 100]
        try JSONCoding.encode(
            ["engine": "opencode", "version": "1", "assets": .object([RuntimeInstaller.architecture: asset])]
                as JSONValue
        )
        .write(to: resources.appending(path: "opencode.lock"))
        let library = EngineLibrary(
            runtimes: root.appending(path: "Runtimes", directoryHint: .isDirectory), log: OperationalLog(folder: root),
            bundled: Bundled(programs: root.appending(path: "MacOS", directoryHint: .isDirectory), resources: resources)
        )
        library.kindsInUse = { [.openAIKey] }
        library.refresh()
        return (library, root)
    }

    func state(_ library: EngineLibrary) -> String? { library.catalog.entries["opencode"]?.state.name }

    func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
    }

    /// Codex that Agneta installed at a ChatGPT sign-in follows its pin: after an update pins a newer one, the plan
    /// gets it without anyone signing in again (it would otherwise have no Codex at all, and every task fail).
    @Test func codexAgnetaInstalledIsUpdatedWithItsPin() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agneta-codex-pin-\(UUID())").realFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "Resources"), runtimes = root.appending(path: "Runtimes")
        let payload = root.appending(path: "payload/bin")
        let earlier = runtimes.appending(path: "codex-cli/0.172.0/bin")
        let programs = root.appending(path: "MacOS"), adapter = resources.appending(path: "codex-acp/dist")
        for folder in [resources, payload, earlier, programs, adapter] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data().write(to: adapter.appending(path: "index.js"))
        for program in [
            payload.appending(path: "codex"), earlier.appending(path: "codex"), programs.appending(path: "node")
        ] {
            try "#!/bin/sh\n".write(to: program, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: program.path(percentEncoded: false))
        }
        let package = root.appending(path: "codex.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = [
            "-czf", package.path(percentEncoded: false), "-C",
            payload.deletingLastPathComponent().path(percentEncoded: false), "bin"
        ]
        try tar.run()
        tar.waitUntilExit()
        let data = try Data(contentsOf: package)
        let server = try SlowServer(delay: 0)
        defer { server.stop() }
        server.body = data
        let asset: JSONValue = [
            "url": .string("http://127.0.0.1:\(server.port)/codex.tar.gz"),
            "sha256": .string(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()),
            "size": .int(Int64(data.count))
        ]
        try JSONCoding.encode(
            ["engine": "codex-cli", "version": "0.173.0", "assets": .object([RuntimeInstaller.architecture: asset])]
                as JSONValue
        ).write(to: resources.appending(path: "codex-cli.lock"))
        let library = EngineLibrary(
            runtimes: runtimes, log: OperationalLog(folder: root),
            bundled: Bundled(programs: programs, resources: resources))
        library.kindsInUse = { [.chatGPT] }
        library.refresh()
        try await waitUntil { library.program("codex") != nil }
        #expect(library.program("codex")?.path.path(percentEncoded: false).contains("codex-cli/0.173.0") == true)
    }

    /// Agneta's own Codex runs every ChatGPT task unless Settings names another, even when the user's own is newer:
    /// every user then runs the version Agneta's settings and sandbox are checked against.
    @Test func agnetaCodexIsTheDefaultUnlessSettingsChoseAnother() {
        let users = InstalledCLI(
            path: URL(filePath: "/Users/someone/.local/bin/codex"), version: "9.0.0", source: "local", minimum: "0.172")
        let old = InstalledCLI(
            path: URL(filePath: "/opt/homebrew/bin/codex"), version: "0.167.0", source: "path", minimum: "0.172")
        let agneta = InstalledCLI(
            path: URL(filePath: "/Runtimes/codex-cli/0.174.0/bin/codex"), version: "0.174.0", source: "agneta",
            minimum: "0.172")
        #expect(EngineLibrary.preferred([users, agneta], chosen: nil) == agneta)
        #expect(EngineLibrary.preferred([users, agneta], chosen: users.id) == users)
        // A choice too old for Agneta isn't used: Agneta's own is.
        #expect(EngineLibrary.preferred([old, agneta], chosen: old.id) == agneta)
        // Without Agneta's (not downloaded yet), the user's newest supported one.
        #expect(EngineLibrary.preferred([old, users], chosen: nil) == users)
        #expect(EngineLibrary.preferred([old], chosen: nil) == nil)
        #expect(EngineLibrary.chosenExternalCodex([users, old], chosen: users.id))
        #expect(!EngineLibrary.chosenExternalCodex([users, old], chosen: old.id))
        #expect(!EngineLibrary.chosenExternalCodex([users], chosen: nil))
        #expect(!EngineLibrary.chosenExternalCodex([agneta], chosen: agneta.id))
    }

    /// A ChatGPT plan in use fetches Agneta's Codex even when nothing was installed before (not only on a pin change).
    @Test func aChatGPTPlanFetchesAgnetaCodex() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agneta-codex-default-\(UUID())").realFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "Resources"), runtimes = root.appending(path: "Runtimes")
        let payload = root.appending(path: "payload/bin"), programs = root.appending(path: "MacOS")
        let adapter = resources.appending(path: "codex-acp/dist")
        for folder in [resources, payload, programs, adapter] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for program in [payload.appending(path: "codex"), programs.appending(path: "node")] {
            try "#!/bin/sh\n".write(to: program, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: program.path(percentEncoded: false))
        }
        try Data().write(to: adapter.appending(path: "index.js"))
        let package = root.appending(path: "codex.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = [
            "-czf", package.path(percentEncoded: false), "-C",
            payload.deletingLastPathComponent().path(percentEncoded: false), "bin"
        ]
        try tar.run()
        tar.waitUntilExit()
        let data = try Data(contentsOf: package)
        let server = try SlowServer(delay: 1)
        defer { server.stop() }
        server.body = data
        let asset: JSONValue = [
            "url": .string("http://127.0.0.1:\(server.port)/codex.tar.gz"),
            "sha256": .string(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()),
            "size": .int(Int64(data.count))
        ]
        try JSONCoding.encode(
            ["engine": "codex-cli", "version": "0.174.0", "assets": .object([RuntimeInstaller.architecture: asset])]
                as JSONValue
        ).write(to: resources.appending(path: "codex-cli.lock"))
        let library = EngineLibrary(
            runtimes: runtimes, log: OperationalLog(folder: root),
            bundled: Bundled(programs: programs, resources: resources))
        library.refresh()
        #expect(!server.asked, "Nothing is fetched while no ChatGPT plan is in use")
        // With no Codex anywhere, Agneta's is the one to come: never "Install Codex".
        #expect(library.catalog.entries["codex"]?.state == .downloadable(size: Int64(data.count)))
        library.kindsInUse = { [.chatGPT] }
        library.refresh()
        if case .downloading? = library.catalog.entries["codex"]?.state {
        } else {
            Issue.record(
                "Codex shows Agneta's download, not \(String(describing: library.catalog.entries["codex"]?.state))")
        }
        #expect(library.download(for: "codex")?.engine == "codex-cli")
        try await waitUntil { library.program("codex")?.source == "agneta" }
        #expect(library.catalog.entries["codex"]?.state == .ready)
        #expect(library.program("codex")?.path.path(percentEncoded: false).contains("codex-cli/0.174.0") == true)
    }

    @Test func chatGPTSignInWaitsForInstallConsentThenUsesTheInstalledCLI() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agneta-codex-\(UUID())").realFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "Resources")
        let payload = root.appending(path: "payload")
        let bin = payload.appending(path: "bin")
        let accounts = root.appending(path: "Accounts")
        let programs = root.appending(path: "MacOS")
        let adapter = resources.appending(path: "codex-acp/dist")
        for folder in [bin, accounts, programs, adapter] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        let fake = bin.appending(path: "codex")
        try "#!/bin/sh\ntest \"$1\" = login\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: fake.path(percentEncoded: false))
        let package = root.appending(path: "codex.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = ["-czf", package.path(percentEncoded: false), "-C", payload.path(percentEncoded: false), "bin"]
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        let data = try Data(contentsOf: package)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let server = try SlowServer(delay: 0)
        defer { server.stop() }
        server.body = Data("damaged package".utf8)
        let asset: JSONValue = [
            "url": .string("http://127.0.0.1:\(server.port)/codex.tar.gz"), "sha256": .string(hash),
            "size": .int(Int64(data.count))
        ]
        try JSONCoding.encode(
            ["engine": "codex-cli", "version": "0.172.0", "assets": .object([RuntimeInstaller.architecture: asset])]
                as JSONValue
        ).write(to: resources.appending(path: "codex-cli.lock"))

        let log = OperationalLog(folder: root)
        let runtimes = root.appending(path: "Runtimes")
        let library = EngineLibrary(
            runtimes: runtimes, log: log,
            bundled: Bundled(programs: programs, resources: resources))
        let flow = SignInFlow(library: library, log: log)
        defer { flow.abandon() }
        var signedIn = false
        let home = accounts.appending(path: "account")
        _ = flow.start(.chatGPT, home: home, account: "account") { signedIn = true }
        try await waitUntil { flow.state?.failed != nil }
        #expect(flow.state?.failed?.contains("can't sign in to ChatGPT") == true)
        #expect(flow.state?.offersCodexInstall == false)
        #expect(!server.asked)

        // A development bundle needs both Node and the ACP adapter to offer the CLI install.
        try FileManager.default.copyItem(at: fake, to: programs.appending(path: "node"))
        #expect(!library.supportsCodex)
        try Data().write(to: adapter.appending(path: "index.js"))
        #expect(library.supportsCodex)
        var attempt = flow.start(.chatGPT, home: home, account: "account") { signedIn = true }
        try await waitUntil { flow.state?.offersCodexInstall == true }
        try #require(flow.state?.offersCodexInstall == true)
        flow.windowClosed(attempt)
        #expect(flow.state == nil)
        #expect(!FileManager.default.fileExists(atPath: runtimes.path(percentEncoded: false)))
        #expect(!server.asked)
        #expect(!signedIn)

        attempt = flow.start(.chatGPT, home: home, account: "account") { signedIn = true }
        try await waitUntil { flow.state?.offersCodexInstall == true }
        try #require(flow.state?.offersCodexInstall == true)
        flow.installCodex()
        try await waitUntil { flow.state?.failed != nil }
        #expect(flow.state?.failed?.contains("pinned checksum") == true)
        #expect(flow.state?.offersCodexInstall == true)
        #expect(!signedIn)

        server.body = data
        flow.installCodex()
        try await waitUntil { flow.state?.finished == true }
        #expect(flow.state?.finished == true, Comment(rawValue: flow.state?.failed ?? "Sign-in did not finish."))
        #expect(signedIn)
        let installed = try #require(library.program("codex"))
        #expect(installed.path.path(percentEncoded: false).hasSuffix("codex-cli/0.172.0/bin/codex"))
        #expect(flow.attempt == attempt)

        // A successful provider login is not success until the account can be saved.
        var discarded = false
        _ = flow.start(.chatGPT, home: home, account: "unsaved", discard: { discarded = true }) {
            throw AppModel.ProviderError("The provider could not be saved.")
        }
        try await waitUntil { flow.state?.failed != nil }
        #expect(flow.state?.failed == "The provider could not be saved.")
        #expect(flow.state?.finished == false && discarded)

        // Normal Reset stops downloads and clears the cache before rechecking the CLI needed for logout.
        await library.findInstalls()
        #expect(!library.installs.isEmpty)
        await library.reset()
        #expect(library.availableInstalls("codex").allSatisfy { $0.source != "agneta" })
        await library.findInstalls()
        #expect(library.availableInstalls("codex").contains(installed))
    }

    /// A sign-in's install (Claude Code's adapter, for a Claude plan) is a download like any other while it runs, so the
    /// sign-in window and the panel show its progress; once installed it leaves no card, and installing again
    /// downloads nothing.
    @Test func aSignInsInstallIsShownAsADownload() async throws {
        let (library, root) = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        let going = Task { try await library.install("opencode") }
        // The install runs on the main actor up to its download, so one yield finds it listed; a local file arrives
        // faster than any polling.
        await Task.yield()
        #expect(library.downloads["opencode"] != nil) // its total is the pin's, until the server's own arrives
        _ = try await going.value
        #expect(library.downloads.isEmpty && state(library) == "ready")
        _ = try await library.install("opencode")
        #expect(library.downloads.isEmpty)
        let log = try String(contentsOf: root.appending(path: "agneta.jsonl"), encoding: .utf8)
        #expect(log.components(separatedBy: "\"reason\":\"sign-in\"").count == 2) // one download, not two
    }

    /// An engine nobody needs isn't fetched; choosing it as a provider's default fetches it, and it becomes ready.
    @Test func choosingADefaultDownloadsIt() async throws {
        let (library, root) = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(state(library) == "downloadable" && library.downloads.isEmpty)
        #expect(library.engine(for: .openAIKey) == "goose")
        library.select("opencode", for: .openAIKey)
        try await waitUntil { self.state(library) == "ready" }
        #expect(state(library) == "ready" && library.downloads.isEmpty && library.engine(for: .openAIKey) == "opencode")
    }

    /// A default whose download fails: tasks run on another engine meanwhile. Put away, it isn't fetched again by
    /// itself; a task asking for it fetches it again.
    @Test func aFailedDownloadFallsBackAndStaysPutAway() async throws {
        let (library, root) = try library(pinned: false)
        defer { try? FileManager.default.removeItem(at: root) }
        library.select("opencode", for: .openAIKey)
        try await waitUntil { self.state(library) == "failed" }
        #expect(state(library) == "failed" && library.engine(for: .openAIKey) == "goose")
        #expect(library.chosenEngine(for: .openAIKey) == "opencode") // Settings still shows the choice

        library.putAway("opencode")
        try await Task.sleep(for: .milliseconds(300))
        #expect(state(library) == "downloadable" && library.downloads.isEmpty)

        library.download("opencode", reason: "task")
        try await waitUntil { self.state(library) == "failed" }
        #expect(state(library) == "failed")
    }

    @Test func missingCodexCLIFailsOnceAndDoesNotFetchRuntime() async throws {
        let (library, root) = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appending(path: "Resources")
        let bad = root.appending(path: "bad.zip")
        try Data("bad".utf8).write(to: bad)
        let asset: JSONValue = [
            "url": .string(bad.absoluteString), "sha256": .string(String(repeating: "0", count: 64)), "size": 3
        ]
        for name in ["codex-cli", "codex-runtime"] {
            try JSONCoding.encode(
                ["engine": .string(name), "version": "1", "assets": .object([RuntimeInstaller.architecture: asset])]
                    as JSONValue
            ).write(to: resources.appending(path: "\(name).lock"))
        }
        library.refresh()
        library.select("codex", for: .openAIKey)
        try await waitUntil { library.downloads["codex-cli"]?.problem != nil }
        #expect(library.downloads["codex-cli"]?.problem != nil)
        #expect(library.downloads["codex"] == nil)
        for _ in 0..<4 { library.refresh() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(library.downloads["codex-cli"]?.problem != nil)
        library.putAway("codex-cli")
        for _ in 0..<4 { library.refresh() }
        #expect(library.downloads.isEmpty)
        let log = try String(contentsOf: root.appending(path: "agneta.jsonl"), encoding: .utf8)
        #expect(log.components(separatedBy: "\"engine\":\"codex-cli\"").count == 3)
    }

    @Test func showcaseProvidersNeverDownloadRealPrograms() throws {
        let (library, root) = try library()
        defer { try? FileManager.default.removeItem(at: root) }
        let asset: JSONValue = ["url": "file:///missing.zip", "sha256": "unused"]
        try JSONCoding.encode(
            ["engine": "codex-cli", "version": "1", "assets": .object([RuntimeInstaller.architecture: asset])]
                as JSONValue
        ).write(to: root.appending(path: "Resources/codex-cli.lock"))
        library.kindsInUse = { [.chatGPT] }
        library.useSample()
        library.refresh()
        #expect(library.downloads["codex-cli"] == nil)
        library.download("codex-cli", reason: "retry")
        #expect(library.downloads["codex-cli"] == nil)
    }

    /// A failed download says why, in words: here the package didn't match its pin. Not Foundation's generic "The
    /// operation couldn't be completed. (AgnetaKit.SignInError error 3.)".
    @Test func aFailedDownloadSaysWhy() async throws {
        let (library, root) = try library(pinned: false)
        defer { try? FileManager.default.removeItem(at: root) }
        library.download("opencode", reason: "task")
        try await waitUntil { library.downloads["opencode"]?.problem != nil }
        let problem = try #require(library.downloads["opencode"]?.problem)
        #expect(problem.contains("checksum"), "\(problem)")
        #expect(!problem.contains("SignInError"), "\(problem)")
        // The panel's card names the download in its title, and says why below it.
        #expect(library.downloads["opencode"]?.reason == "The download didn't match its pinned checksum.")
    }

    /// Reset stops downloads: one that would finish after it (the server answers late) neither installs anything nor
    /// shows up again, and a sign-in waiting on the same install is told it was cancelled.
    @Test func resetStopsDownloadsForGood() async throws {
        let server = try SlowServer(delay: 1.0)
        defer { server.stop() }
        let (library, root) = try library(server: server)
        defer { try? FileManager.default.removeItem(at: root) }
        library.download("opencode", reason: "task")
        let signIn = Task { try await library.install("opencode") }
        #expect(library.downloads["opencode"] != nil && state(library) == "downloading")
        try await waitUntil { server.asked }

        await library.reset()
        #expect(library.downloads.isEmpty)
        await #expect(throws: (any Error).self) { _ = try await signIn.value }
        try await Task.sleep(for: .milliseconds(1500)) // past when the server answers
        #expect(library.downloads.isEmpty && library.verified("opencode") == nil)
        #expect(
            !FileManager.default.fileExists(
                atPath: root.appending(path: "Runtimes/opencode").path(percentEncoded: false)))
    }
}

/// A loopback HTTP server that answers one request after `delay`, with `body`.
final class SlowServer: @unchecked Sendable {
    private let fd: Int32
    let port: Int
    private let lock = NSLock()
    private var _body = Data()
    private var _asked = false
    var body: Data {
        get { lock.withLock { _body } }
        set { lock.withLock { _body = newValue } }
    }
    /// A request arrived.
    var asked: Bool { lock.withLock { _asked } }
    var url: String { "http://127.0.0.1:\(port)/opencode.zip" }

    init(delay: TimeInterval) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        self.fd = fd
        var address = sockaddr_in(
            sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
            sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        port = Int(UInt16(bigEndian: address.sin_port))
        guard bound, listen(fd, 8) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        let listener = fd
        Thread { [weak self] in
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                var buffer = [UInt8](repeating: 0, count: 4096)
                _ = read(client, &buffer, buffer.count)
                self?.lock.withLock { self?._asked = true }
                Thread.sleep(forTimeInterval: delay)
                let body = self?.body ?? Data()
                let response =
                    Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
                _ = response.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                close(client)
            }
        }.start()
    }

    func stop() {
        shutdown(fd, SHUT_RDWR)
        close(fd)
    }
}

/// An update waits for running tasks only: an app that keeps a task open all day, idle between its turns, must not
/// hold an update back for ever (the task stops with Agneta, and its app resumes it).
@MainActor @Test func anUpdateWaitsOnlyForRunningTasks() {
    func task(running: Bool) -> AppModel.Task {
        AppModel.Task(
            id: UUID().uuidString, app: "App", account: "a", title: "Task", started: Date(), running: running)
    }
    #expect(!Updates.isBusy([]))
    #expect(!Updates.isBusy([task(running: false), task(running: false)]))
    #expect(Updates.isBusy([task(running: false), task(running: true)]))
}

/// While Agneta's data can't be opened, nothing it sets up can be saved: adding a provider is refused, with the
/// reason, before anything reaches the Keychain (a key, or a plan's login, would be left behind with no provider to
/// remove it by), and Welcome isn't offered.
@MainActor @Test func noProviderIsAddedWhileTheDataIsntOpen() async throws {
    let home = FileManager.default.temporaryDirectory.appending(
        path: "agneta-model-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: home) }
    setenv("AGNETA_HOME", home.path(percentEncoded: false), 1)
    defer { unsetenv("AGNETA_HOME") }
    let model = AppModel() // never started: no data open
    #expect(!model.canAddProviders)
    await #expect(throws: AppModel.ProviderError.self) {
        try await model.addAPIKey(.openAIKey, key: "sk-test-key-0123456789")
    }
    #expect(model.accounts.isEmpty)
}

/// "Open Agneta at login" shows what macOS has. A change that fails says why and shows the state as it is, without
/// undoing itself (setting the switch back used to run the opposite change, which could fail too, and flip it back
/// and forth); turned off in System Settings, it says so and offers the way there.
@MainActor @Test func theLoginItemShowsWhatMacOSHas() {
    struct Refused: Error {}
    var status = SMAppService.Status.notRegistered
    var calls: [String] = []
    let item = LoginItem(
        status: { status },
        register: {
            calls.append("register"); throw Refused()
        },
        unregister: { calls.append("unregister") })
    #expect(item.state == .off)
    item.set(true)
    #expect(calls == ["register"])
    #expect(item.state == .off && item.problem != nil)
    status = .requiresApproval
    item.refresh()
    #expect(item.state == .needsApproval)
}

/// A cost reads the same everywhere: on a plan it's what the work would cost on an API key, and says so (a bare
/// "about $0.42" in history read as money charged); on an API key it's what was spent.
@Test func aCostSaysWhatItIs() {
    #expect(CostText.describe(0.42, plan: false) == "about $0.42")
    #expect(CostText.describe(0.42, plan: true) == "about $0.42 at API prices (your plan covers it)")
}

/// Opening Settings while it's open moves that window to the pane asked for: a new window lost what was typed in the
/// old one (an API key half entered) and where the user had put it.
@MainActor @Test func openingSettingsAgainKeepsItsWindow() async throws {
    let home = FileManager.default.temporaryDirectory.appending(
        path: "agneta-settings-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: home) }
    setenv("AGNETA_HOME", home.path(percentEncoded: false), 1)
    defer { unsetenv("AGNETA_HOME") }
    let model = AppModel() // never started: no data open
    let presenter = WindowPresenter.shared
    presenter.showSettings(model, section: .providers, quiet: true)
    let first = try #require(presenter.window("settings"))
    defer { first.close() }
    let asked = presenter.settingsNavigation.asked
    presenter.showSettings(model, section: .apps, key: .openAIKey, quiet: true)
    #expect(presenter.window("settings") === first, "Settings was made again")
    #expect(presenter.settingsNavigation.asked == asked + 1)
    #expect(presenter.settingsNavigation.section == .apps && presenter.settingsNavigation.key == .openAIKey)
}
