// Signing in to a plan, one at a time: each provider's own login (Codex for a ChatGPT plan, Claude Code for a Claude
// plan, with the adapter its engines need), shown step by step in the sign-in window, with the code to paste when
// Claude asks for one. Cancelling, closing the window or starting another stops it; one that finishes late never
// touches a newer one's window. What happens to the account once signed in is the app's (AppModel).
import AgnetaKit
import AppKit
import Foundation
import Observation

@MainActor @Observable
final class SignInFlow {
    private struct SetupError: LocalizedError {
        var description: String
        var errorDescription: String? { description }
    }

    /// What the sign-in window shows.
    struct State {
        var kind: AccountKind
        var text: String
        var page: URL?
        var needsCode = false
        var offersCodexInstall = false
        var installingCodex = false
        var finished = false
        var failed: String?
    }

    /// The sign-in on screen, if any.
    private(set) var state: State?
    /// Which attempt is current: a cancelled or replaced one finishing late is ignored.
    private(set) var attempt = UUID()
    private var task: _Concurrency.Task<Void, Never>?
    private var codeAnswer: CheckedContinuation<String?, Never>?
    private var installAnswer: CheckedContinuation<Void, Never>?
    /// Undoes what the attempt under way made (a new provider's folder) if it ends without signing in.
    private var discard: (@MainActor () -> Void)?
    /// Starts the same sign-in afresh, for Try Again after a failure.
    private var again: (@MainActor () -> Void)?
    /// The provider the sign-in under way is for.
    private(set) var account: String?
    private let library: EngineLibrary
    private let log: OperationalLog

    init(library: EngineLibrary, log: OperationalLog) {
        self.library = library
        self.log = log
    }

    /// Signs in with `kind`'s own login into the account folder `home`, then runs `signedIn` (which keeps the account).
    /// `discard` runs if the attempt ends any other way: cancelled, failed, closed or replaced. Returns the attempt, for
    /// the window to name.
    func start(
        _ kind: AccountKind, home: URL, account: String, discard: (@MainActor () -> Void)? = nil,
        again: (@MainActor () -> Void)? = nil, signedIn: @escaping @MainActor () async throws -> Void
    ) -> UUID {
        abandon()
        let attempt = UUID()
        self.attempt = attempt
        self.discard = discard
        self.again = again
        self.account = account
        state = State(kind: kind, text: "Starting…")
        task = _Concurrency.Task { [weak self] in
            guard let self else { return }
            let progress: SignInProgress = { step in
                _Concurrency.Task { @MainActor in self.show(step, attempt: attempt) }
            }
            do {
                try await signIn(kind, home: home, attempt: attempt, progress: progress)
                guard self.attempt == attempt, !_Concurrency.Task.isCancelled else { return }
                try await signedIn()
                guard self.attempt == attempt, !_Concurrency.Task.isCancelled else { return }
                self.discard = nil
                log.log("signed-in", ["account": .string(account), "kind": .string(kind.rawValue)])
                state?.finished = true
                state?.text = "\(kind.provider) is connected."
            } catch {
                if failed(error, attempt: attempt) {
                    log.error(
                        "sign-in-failed",
                        ["kind": .string(kind.rawValue), "reason": .string(String(describing: type(of: error)))])
                }
            }
        }
        return attempt
    }

    /// Each plan's own login, with the user's own program.
    private func signIn(
        _ kind: AccountKind, home: URL, attempt: UUID, progress: @escaping SignInProgress
    ) async throws {
        switch kind {
        case .chatGPT:
            let cli = try await codexForSignIn(attempt: attempt)
            try await CodexSignIn(cli: cli.path, codexHome: CodexAdapter.codexHome(account: home)).run(
                progress: progress)
        case .claude:
            // The user's own Claude Code signs in; the adapter its engines run it through is fetched now too.
            guard let cli = library.program("claude") else {
                throw SetupError(
                    description:
                        "Claude Code isn't on this Mac. Install the Claude app (or Claude Code), then try again.")
            }
            _ = try await library.install("claude-code", progress: progress)
            try await ClaudeCodeSignIn(
                cli: cli.path, configDirectory: home.appending(path: "claude", directoryHint: .isDirectory)
            )
            .run(progress: progress, code: { await self.waitForCode() })
        case .openAIKey, .anthropicKey:
            throw SetupError(description: "An API key is added in Settings, not signed in to.")
        }
    }

    /// Keeps the same account attempt open while the user chooses to install and can retry a failed download.
    private func codexForSignIn(attempt: UUID) async throws -> InstalledCLI {
        guard library.supportsCodex else {
            throw SetupError(
                description:
                    "This copy of Agneta can't sign in to ChatGPT. Download Agneta from its website, then try again.")
        }
        var problem: String?
        while library.program("codex") == nil {
            try _Concurrency.Task.checkCancellation()
            guard self.attempt == attempt else { throw CancellationError() }
            let missing =
                library.availableInstalls("codex").isEmpty
                ? "Signing in to ChatGPT needs Codex, OpenAI's coding tool."
                : "Agneta needs Codex \(CLILocator.codexMinimum) or later."
            guard let size = library.codexInstallSize else {
                throw SetupError(description: "\(missing) Install Codex, then try again.")
            }
            let amount = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            state?.text = "\(missing) Agneta can install it for you (\(amount))."
            state?.failed = problem
            state?.offersCodexInstall = true
            await withCheckedContinuation { installAnswer = $0 }
            try _Concurrency.Task.checkCancellation()
            guard self.attempt == attempt else { throw CancellationError() }
            state?.offersCodexInstall = false
            state?.failed = nil
            state?.text = "Installing Codex…"
            state?.installingCodex = true
            do {
                _ = try await library.install("codex-cli")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                problem = "Codex couldn't be installed: \(error.localizedDescription)."
            }
            if self.attempt == attempt { state?.installingCodex = false }
        }
        guard self.attempt == attempt, let cli = library.program("codex") else { throw CancellationError() }
        try _Concurrency.Task.checkCancellation()
        state?.text = "Starting Codex sign-in…"
        return cli
    }

    func installCodex() {
        let answer = installAnswer
        installAnswer = nil
        answer?.resume()
    }

    /// Shows a sign-in's failure on its own window; a cancelled or replaced one shows nothing. True when shown.
    private func failed(_ error: Error, attempt: UUID) -> Bool {
        guard self.attempt == attempt else { return false }
        discard?()
        discard = nil
        if error is CancellationError || (error as? SignInError) == .cancelled {
            state = nil
            return false
        }
        state?.failed = error.localizedDescription
        return true
    }

    private func show(_ step: SignInStep, attempt: UUID) {
        guard state != nil, self.attempt == attempt else { return }
        switch step {
        case .openBrowser(let url):
            state?.page = url
            NSWorkspace.shared.open(url)
        case .browserOpened(let url):
            state?.page = url
        case .confirmCode(let code, let page, _):
            state?.page = page
            state?.text = "Confirm the code \(code) on the page that opened."
            NSWorkspace.shared.open(page)
        case .pasteCode(let text):
            state?.needsCode = true
            state?.text = text
        case .waiting(let text):
            state?.text = text
        case .signedIn:
            break
        }
    }

    private func waitForCode() async -> String? {
        await withCheckedContinuation { codeAnswer = $0 }
    }

    /// The code the user pasted.
    func submit(_ code: String) {
        state?.needsCode = false
        state?.text = "Checking the code…"
        codeAnswer?.resume(returning: code)
        codeAnswer = nil
    }

    /// Try Again after a failure: the same sign-in, started afresh.
    func tryAgain() {
        guard let again else { return }
        again()
    }

    var canTryAgain: Bool { again != nil && state?.failed != nil }

    /// Cancel or Done: stops it and closes its window.
    func cancel() {
        abandon()
        state = nil
        WindowPresenter.shared.closeSignIn()
    }

    /// The window closed: closing it is cancelling, unless that sign-in finished or another replaced it.
    func windowClosed(_ attempt: UUID) {
        guard self.attempt == attempt, state?.finished != true else { return }
        abandon()
        state = nil
    }

    /// Stops the sign-in under way: its code prompt answered (nobody will type it), its task cancelled, its attempt
    /// retired.
    func abandon() {
        account = nil
        codeAnswer?.resume(returning: nil)
        codeAnswer = nil
        task?.cancel()
        installCodex()
        task = nil
        attempt = UUID()
        discard?()
        discard = nil
    }

    /// Reset: nothing in progress, nothing shown.
    func clear() {
        abandon()
        state = nil
    }

    /// The showcase's sign-in.
    func showSample(_ sample: State) { state = sample }
}
