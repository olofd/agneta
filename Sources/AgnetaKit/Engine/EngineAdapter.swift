// The engine boundary. Agneta speaks plain ACP to every engine;
// everything an engine does its own way lives behind one adapter per engine:
// how it starts and what its sandbox must allow, the shape of session/new and
// session/load, how instructions and steering are sent, where a turn's run id
// and a tool's identity are found, how a conversation is exported and imported,
// and where its per-call usage is recorded. Goose and OpenCode each implement it.
import Foundation

/// A request in an engine's own terms.
public struct EngineRequest: Sendable, Equatable {
    public var method: String
    public var params: JSONValue
    public init(_ method: String, _ params: JSONValue) {
        self.method = method
        self.params = params
    }
}

/// When an engine's turn cost becomes known to Agneta, which decides how a spending limit can hold it (AppLimits).
public enum CostReporting: String, Sendable, Equatable {
    /// Per model call (or step), from the engine's records, while the turn runs.
    case live
    /// Only when the turn ends, in the engine's totals for it.
    case turnEnd = "turn-end"
    /// Never: the engine reports tokens, not cost.
    case none
}

public struct EngineCapabilities: Sendable, Equatable {
    /// Steering adds input to a running turn.
    public var steer: Bool
    /// The engine can export a conversation and import it as a new session (fork).
    public var fork: Bool
    /// Instructions can change between turns.
    public var instructionsBetweenTurns: Bool
    /// The engine's configuration is per process, so every session gets its own, configured at launch.
    public var processPerSession: Bool
    /// Expected support for ACP image input. Each session also checks its actual handshake.
    public var images: Bool
    /// When a turn's cost is known (CostReporting): as it runs, at its end, or never.
    public var cost: CostReporting
    /// Each model call's cost is known while the turn runs, so a cost limit can be enforced (`maxCostUSD`).
    public var reportsCost: Bool { cost == .live }
    /// The engine runs its built-in tools itself, inside its sandbox, rather than through Agneta's broker: Agneta
    /// checks each call from its permission requests instead (Router.runner).
    public var runsOwnTools: Bool

    public init(
        steer: Bool, fork: Bool, instructionsBetweenTurns: Bool, processPerSession: Bool, images: Bool = false,
        cost: CostReporting = .live,
        runsOwnTools: Bool = false
    ) {
        self.steer = steer
        self.fork = fork
        self.instructionsBetweenTurns = instructionsBetweenTurns
        self.processPerSession = processPerSession
        self.images = images
        self.cost = cost
        self.runsOwnTools = runsOwnTools
    }
}

/// A provider, in Agneta's terms; each adapter maps it onto its engine's own configuration.
public struct ProviderSetup: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case openAI = "openai", anthropic, chatGPT = "chatgpt", claudeCode = "claude-code"
    }

    public var kind: Kind
    /// The model new sessions start with; nil means the provider's default.
    public var model: String?
    public var apiKey: String?
    /// An OpenAI-compatible endpoint instead of the provider's own (local models, tests).
    public var baseURL: String?
    /// For ChatGPT and Claude plans: where the account's sign-in lives.
    public var subscription: SubscriptionAccount?

    public init(
        kind: Kind, model: String? = nil, apiKey: String? = nil, baseURL: String? = nil,
        subscription: SubscriptionAccount? = nil
    ) {
        self.kind = kind
        self.model = model
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.subscription = subscription
    }

    /// Secrets in this setup, for masking in traces and logs.
    public var secrets: [String] { [apiKey].compactMap { $0 } }
}

/// What a session brings when its engine is configured at launch (process-per-session engines).
public struct EngineSessionSpec: Sendable {
    public var policy: SessionPolicy
    /// The app's MCP servers, as ACP `mcpServers` entries.
    public var servers: [JSONValue]
    public var instructions: String?
    public init(policy: SessionPolicy, servers: [JSONValue], instructions: String?) {
        self.policy = policy
        self.servers = servers
        self.instructions = instructions
    }
}

/// Everything an adapter needs to start its engine.
public struct EngineLaunchContext: Sendable {
    /// This engine process's home: all of its state lives under it.
    public var home: URL
    public var provider: ProviderSetup
    /// Agneta's shell for built-in shell tools (forwards to the tool broker), when the session may run commands.
    public var shell: URL?
    /// The session, for engines configured per process.
    public var session: EngineSessionSpec?
    /// Loopback ports the engine may reach (the app's tool servers, a local model).
    public var loopbackPorts: [Int]

    public init(home: URL, provider: ProviderSetup, shell: URL?, session: EngineSessionSpec?, loopbackPorts: [Int]) {
        self.home = home
        self.provider = provider
        self.shell = shell
        self.session = session
        self.loopbackPorts = loopbackPorts
    }
}

/// How to start an engine process, and what its sandbox must allow beyond its home.
public struct EngineLaunch: Sendable {
    public var executable: URL
    public var arguments: [String]
    /// The complete environment; nothing else is inherited.
    public var environment: [String: String]
    /// Folders the engine writes besides its home (rotating credentials).
    public var writable: [URL]
    /// Folders the engine reads besides its home (its own binary, runtimes).
    public var readable: [URL]
    /// The engine's state folder, where its sessions and per-call usage are kept.
    public var stateRoot: URL
    /// The engine runs a private server on loopback and must listen there.
    public var ownLoopbackServer = false
    /// Folders the engine may not read or write, and parts of them it may (a session's own share of an account folder).
    public var denied: [URL] = []
    public var exceptions: [URL] = []
    /// Readable, never written, even inside a writable folder: files a shell would read on start (an engine home's
    /// dotfiles), and Claude Code's managed settings.
    public var readOnly: [URL] = []
    /// Folders the session's shell commands, run by Agneta's broker, write besides the policy's: an engine's own
    /// bookkeeping that its commands keep (Claude Code's current-folder file and background output).
    public var toolWritable: [URL] = []
    /// Folders made for this engine outside its home (a short temp folder), removed when it ends.
    public var temporary: [URL] = []
    /// The engine's own programs (its binary, runtime and adapter, the user's CLI it drives), each a program's own
    /// folder (`programFolder`): readable whatever the session's policy or developer access denies, since the engine
    /// can't run without them. Measured: an app that denied `~/.codex` hid the Codex installed there, and every HTTPS
    /// request it made failed as a connection error.
    public var programs: [URL] = []

    /// `programs` without any folder that is or holds a protected one (`protectedFolders` and the session's own:
    /// Agneta's data, the folders the session denies): allowed back, such a folder would undo the denials inside it. A
    /// program's folder inside a denied one stays; that's what it's for.
    public func programs(clearOf protected: [URL]) -> [URL] {
        let protected = protected.map(\.realFileURL)
        return programs.filter { folder in
            let folder = folder.realFileURL
            return folder.pathComponents.count > 1 && !protected.contains { $0.isInside(folder) }
        }
    }

    /// What no program's folder may hold, whatever the session: the home folder, its Library and the secrets
    /// developer access denies (a program kept straight in the home folder or `~/.codex` stays hidden).
    public static func protectedFolders(home: URL) -> [URL] {
        [home, home.appending(path: "Library", directoryHint: .isDirectory)] + DeveloperAccess.secrets(home: home)
    }

    /// The folder a program comes in: its package's, when it's one (Codex's standalone install keeps `bin/codex` beside
    /// `codex-package.json`, its helpers and resources), else the binary's own folder.
    public static func programFolder(_ executable: URL) -> URL {
        let folder = executable.deletingLastPathComponent()
        let package = folder.deletingLastPathComponent()
        let marker = package.appending(path: "codex-package.json").path(percentEncoded: false)
        return FileManager.default.fileExists(atPath: marker) ? package : folder
    }
}

/// One engine's per-call usage, read from its own records. Rows use these keys: `row`, `created`,
/// `model`, `input_tokens`, `output_tokens`, `total_tokens`, `cache_read_tokens`, `cache_write_tokens`,
/// `cost`, `cost_source`, `is_compaction`, `output_partial` (true: the output count is the stream's opening one;
/// false: it's final), `basis` (where the row comes from, default `engine-ledger`), `parent` (the agent thread a
/// streamed call belongs to: a subagent's tool call id, nil for the session's own); messages: `row`, `role`,
/// `content`, `meta`, `messageId`, `created`. A row with `session_totals` (per model: `input`, `output`, `cacheRead`,
/// `cacheWrite`, `cost`, running totals for the session) gives the turn's ledger instead of the calls' sums.
public protocol UsageLedger: Sendable {
    /// Rows newer than those already read. `problem` is set once when the records can't be read.
    func read() -> (messages: [[String: JSONValue]], usage: [[String: JSONValue]], problem: String?)
    /// Whether these records later give the final row for a call the stream reported partial (same `id`): the
    /// trace then holds a partial row back until its final one is read (Claude Code's transcript).
    var completesStreamRows: Bool { get }
    /// On resume, starts after what's already recorded without reading it (cheaply, as on the router); false when
    /// the reader can't, and the trace reads it all once to skip it.
    func startAfterExisting() -> Bool
    /// Something worth a trace record, given once (a reader that hit one of its limits).
    func takeNotice() -> String?
    /// Whether these records hold the person's words as the engine took them in (`role` user messages whose
    /// `content` is the text): what a steered message's read receipt (`steer.read`) is known by. True only once the
    /// records are found: a receipt is promised where it will come, never by the engine's kind alone.
    var readsUserWords: Bool { get }
}

extension UsageLedger {
    public var completesStreamRows: Bool { false }
    public func startAfterExisting() -> Bool { false }
    public func takeNotice() -> String? { nil }
    public var readsUserWords: Bool { false }
}

extension EngineAdapter {
    public func presentingArtwork(in update: JSONValue) -> JSONValue { update }
    public var steersImages: Bool { false }

    public func prepareSession(_ engineSession: String) -> [EngineRequest] { [] }
    public func forkSession(
        _ engineSession: String, cwd: URL, servers: [JSONValue], policy: SessionPolicy, instructions: String?
    ) -> EngineRequest? { nil }
    public func forkSeed(kind: AccountKind, session: String, cwd: URL) -> [String]? { nil }
    public func forkRefusal(source: URL?, cwd: URL) -> String? { nil }
    public func loadSession(
        _ engineSession: String, cwd: URL, servers: [JSONValue], policy: SessionPolicy, instructions: String?
    ) -> JSONValue {
        loadSession(engineSession, cwd: cwd, servers: servers, policy: policy)
    }
    public func modelCall(fromNotification method: String, params: JSONValue?) -> [String: JSONValue]? { nil }
    public func ledger(stateRoot: URL, engineSession: String, workspace: URL?) -> (any UsageLedger)? {
        ledger(stateRoot: stateRoot, engineSession: engineSession)
    }
    public func permitsMode(_ mode: String) -> Bool { true }
    public var stateFormat: String { "\(id)/1" }
    public func permissionServer(_ params: JSONValue?, calls: [String: String]) -> String? {
        toolIdentity(in: params?["toolCall"] ?? .null).server
            ?? params?["toolCall"]?["toolCallId"]?.stringValue.flatMap { calls[$0] }
    }
    public var reservedToolServers: Set<String> { [] }
    public func brokersShell(_ policy: SessionPolicy) -> Bool { false }
    public func sessionsDeleted(stateRoot: URL) -> String? { nil }
    public func appToolsUpfront(_ policy: SessionPolicy, kind: AccountKind?) -> Bool? { nil }
    public func sessionsStored(stateRoot: URL, sessions: [String]) -> Set<String>? { nil }
    public func builtinGroups(_ policy: SessionPolicy, kind: AccountKind?) -> Set<BuiltinGroup>? { nil }
    public func vouchedToolName(in update: JSONValue) -> String? { toolIdentity(in: update).tool }
    /// An engine that doesn't say how to narrow its tools can't: a narrowed session on it is refused.
    public func builtinsRefusal(_ policy: SessionPolicy, kind: AccountKind?) -> String? {
        policy.builtins == nil ? nil : "\(displayName) can't narrow its own tools"
    }
}

public protocol EngineAdapter: Sendable {
    /// Short and stable: "goose", "opencode".
    var id: String { get }
    /// How the engine keeps its sessions on disk, as this adapter resumes them (default `<id>/1`). Saved with every
    /// task; an adapter changes it when an engine upgrade leaves saved sessions unreadable, so older tasks are
    /// refused instead of resumed wrong.
    var stateFormat: String { get }
    var displayName: String { get }
    var capabilities: EngineCapabilities { get }

    /// Prepares the home (credentials, configuration) and describes the process.
    func launch(_ context: EngineLaunchContext) throws -> EngineLaunch

    /// `session/new` parameters. Engines that take instructions only here (Claude Code) use `instructions`.
    func newSession(cwd: URL, servers: [JSONValue], policy: SessionPolicy, title: JSONValue?, instructions: String?)
        -> JSONValue
    /// `session/load` parameters, resuming `engineSession`.
    func loadSession(_ engineSession: String, cwd: URL, servers: [JSONValue], policy: SessionPolicy) -> JSONValue
    /// The same, with the session's instructions, for engines that take their options again on every load.
    func loadSession(
        _ engineSession: String, cwd: URL, servers: [JSONValue], policy: SessionPolicy, instructions: String?
    ) -> JSONValue

    /// Sets a session's instructions (`appendKey` nil: replace them). Nil when the engine can't.
    func setInstructions(_ engineSession: String, text: String, appendKey: String?) -> EngineRequest?
    /// Requests right after a session opens or loads (e.g. selecting the session's agent).
    func prepareSession(_ engineSession: String) -> [EngineRequest]
    /// Adds input to the running turn. `run` is the engine's id for it, when the engine reports one
    /// (`activeRun(in:)`). Nil when the engine can't steer this turn.
    func steer(_ engineSession: String, run: String?, prompt: JSONValue) -> EngineRequest?
    /// Whether the engine took the steering input, and the turn it went to.
    func steerResult(_ result: JSONValue) -> (accepted: Bool, run: String?)
    /// Whether a steering message may carry pictures: true when the adapter hands steering input to the model as it
    /// does a prompt's (read in its source, not assumed).
    var steersImages: Bool { get }
    /// The running turn's id from an update: `.some(id)` while a turn runs, `.some(nil)` when the update
    /// says none runs, nil when the update doesn't say.
    func activeRun(in update: JSONValue) -> String??
    /// Expose inline tool images as ACP content for both live and replayed updates.
    func presentingArtwork(in update: JSONValue) -> JSONValue

    /// The tool behind a tool_call update: its name, its server (as the app named it), the model response.
    func toolIdentity(in update: JSONValue) -> (tool: String?, server: String?, message: String?)

    /// Fork, natively: the engine's own `session/fork`, sent to a fresh engine started with the fork's policy, which
    /// creates a new session with a copy of `engineSession`'s conversation (Claude Code, Codex, OpenCode). Nil: the
    /// engine forks by export and import instead (below).
    func forkSession(
        _ engineSession: String, cwd: URL, servers: [JSONValue], policy: SessionPolicy, instructions: String?
    ) -> EngineRequest?
    /// What of the source's engine home (relative paths) a native fork's fresh home starts with, where the engine keeps
    /// a task's conversation in its own home on this kind of account: `session` (the engine's id) worked in `cwd`. Nil
    /// where the account's folder holds it.
    func forkSeed(kind: AccountKind, session: String, cwd: URL) -> [String]?
    /// Why the engine can't fork a task saved in `source` (its folder) into `cwd`, or nil.
    func forkRefusal(source: URL?, cwd: URL) -> String?
    /// Fork: export a session's conversation, import it as a new session, and read the new id.
    func exportSession(_ engineSession: String) -> EngineRequest?
    func importSession(_ exported: JSONValue) -> EngineRequest?
    func importedSession(_ result: JSONValue) -> String?

    /// The engine's own per-call usage records for a session, under its state root.
    func ledger(stateRoot: URL, engineSession: String) -> (any UsageLedger)?
    /// The same, knowing the session's workspace (where an engine names its records after it).
    func ledger(stateRoot: URL, engineSession: String, workspace: URL?) -> (any UsageLedger)?
    /// After the engine deleted sessions (`session/delete`): clears what its storage under the state root still holds
    /// of them. Nil when done, else why not.
    func sessionsDeleted(stateRoot: URL) -> String?
    /// Which of these sessions the engine's storage under the state root still has rows of, read without writing: one
    /// not among them is certainly gone, so `session/delete` has nothing left to do. Nil when it can't tell.
    func sessionsStored(stateRoot: URL, sessions: [String]) -> Set<String>?
    /// Whether a session may switch to this mode: false for modes that skip permission requests.
    /// The MCP server a permission request's tool belongs to: from the request, or from `calls` (each call's server,
    /// from the engine's earlier updates) when it names only the call. Nil for the engine's own tools. Only what the
    /// adapter itself vouches for counts, never text the model wrote.
    func permissionServer(_ params: JSONValue?, calls: [String: String]) -> String?
    /// MCP server names the engine uses for its own tools. An app's server can't take one: its tools would pass for
    /// the app's.
    var reservedToolServers: Set<String> { get }
    /// Whether this engine's own shell commands run through Agneta's broker under the policy, so a native runner's
    /// `execute` request is for a brokered command (Claude Code's Bash behind its shell prefix).
    func brokersShell(_ policy: SessionPolicy) -> Bool
    /// Whether the app's MCP tools (their descriptions and schemas) are in the model's first request under the policy's
    /// `appTools` on this kind of account, as measured on the versions docs/ENGINES.md names; nil when not known.
    func appToolsUpfront(_ policy: SessionPolicy, kind: AccountKind?) -> Bool?
    /// A built-in tool's name as the engine's own fields give it, never text the model writes (a command's title), for
    /// answering permission requests by name (BuiltinTools). Default: `toolIdentity`'s.
    func vouchedToolName(in update: JSONValue) -> String?
    /// The groups of its own tools the engine offers a session under the policy (`builtins` applied) on this kind of
    /// account, as measured on the versions docs/ENGINES.md names; nil when not known.
    func builtinGroups(_ policy: SessionPolicy, kind: AccountKind?) -> Set<BuiltinGroup>?
    /// Why the engine can't honour the policy's `builtins` on this kind of account (it would still offer a tool they
    /// leave out), or nil. Such a session is refused, never run with more.
    func builtinsRefusal(_ policy: SessionPolicy, kind: AccountKind?) -> String?
    func permitsMode(_ mode: String) -> Bool
    /// A model call reported in the stream instead (a notification), as a usage row (keys as `UsageLedger`,
    /// plus `id` to recognize repeats), or nil.
    func modelCall(fromNotification method: String, params: JSONValue?) -> [String: JSONValue]?
}
