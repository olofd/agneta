// The router's contract with apps, against an in-memory fake engine that
// follows a script: permission decisions and how they're traced, per-turn usage
// in prompt results, live and read trace access with per-app scoping,
// Agneta's own steering and instructions methods, and disconnect reasons. Fast
// and exact; the real-engine paths are in RouterIntegrationTests and
// AppScenarioTests.
import Foundation
import Testing
import os

@testable import AgnetaKit

/// Codes the approval closure saw (nil for a verified app).
final class PairingCodes: @unchecked Sendable {
    static let shared = PairingCodes()
    private let lock = NSLock()
    private var codes: [String?] = []
    func add(_ code: String?) { lock.withLock { codes.append(code) } }
    var all: [String?] { lock.withLock { codes } }
}

/// Holds writes while closed, as a full pipe to an engine that stopped reading would.
actor Gate {
    private var closed = false
    func close() { closed = true }
    func pass() async { while closed { try? await Task.sleep(for: .seconds(3600)) } }
}

/// Two RPC peers wired back to back in memory. With a gate, the first one's writes wait at it.
func peerPair(gate: Gate? = nil) -> (RPCPeer, RPCPeer) {
    let (a, b, _) = endablePeerPair(gate: gate)
    return (a, b)
}

/// The same, with a way to end the first peer's input, as an engine process exiting would.
func endablePeerPair(gate: Gate? = nil) -> (RPCPeer, RPCPeer, @Sendable () -> Void) {
    let (toA, intoA) = AsyncThrowingStream<Data, Error>.makeStream()
    let (toB, intoB) = AsyncThrowingStream<Data, Error>.makeStream()
    let a = RPCPeer { data in
        await gate?.pass()
        intoB.yield(data)
    }
    let b = RPCPeer { data in intoA.yield(data) }
    Task { await a.run(toA) }
    Task { await b.run(toB) }
    return (a, b, { intoA.finish() })
}

/// An engine that follows its prompts: "permission <kind>" asks Agneta about a tool of that
/// kind, "slow" runs until steered (or 3 s), "stream" streams one long reply (3 s, or until cancelled), anything else
/// replies with text.
/// An engine with only plain ACP: no steering, fork or instructions between turns.
/// A plain engine, standing in for one of Agneta's (Goose by default) so a provider supports it.
struct PlainAdapter: EngineAdapter {
    let base = GooseAdapter(executable: URL(filePath: "/usr/bin/false"))
    var stateFormat = "plain/1"
    var id = "goose"
    var displayName: String { "Plain" }
    var capabilities: EngineCapabilities {
        EngineCapabilities(steer: false, fork: false, instructionsBetweenTurns: false, processPerSession: true)
    }
    func launch(_ context: EngineLaunchContext) throws -> EngineLaunch { try base.launch(context) }
    func newSession(cwd: URL, servers: [JSONValue], policy: SessionPolicy, title: JSONValue?, instructions: String?)
        -> JSONValue
    { ["cwd": .string(cwd.path(percentEncoded: false)), "mcpServers": .array(servers)] }
    func loadSession(_ engineSession: String, cwd: URL, servers: [JSONValue], policy: SessionPolicy) -> JSONValue {
        ["sessionId": .string(engineSession)]
    }
    func setInstructions(_ engineSession: String, text: String, appendKey: String?) -> EngineRequest? { nil }
    func steer(_ engineSession: String, run: String?, prompt: JSONValue) -> EngineRequest? { nil }
    func steerResult(_ result: JSONValue) -> (accepted: Bool, run: String?) { (false, nil) }
    func activeRun(in update: JSONValue) -> String?? { base.activeRun(in: update) }
    func toolIdentity(in update: JSONValue) -> (tool: String?, server: String?, message: String?) { (nil, nil, nil) }
    func exportSession(_ engineSession: String) -> EngineRequest? { nil }
    func importSession(_ exported: JSONValue) -> EngineRequest? { nil }
    func importedSession(_ result: JSONValue) -> String? { nil }
    func ledger(stateRoot: URL, engineSession: String) -> (any UsageLedger)? { nil }
}

actor FakeEngines: EngineSource {
    private(set) var permissionAnswers: [String: JSONValue] = [:]
    private(set) var steers: [JSONValue] = []
    private(set) var instructions: [JSONValue] = []
    /// Every notification the engines received, by method.
    private(set) var notifications: [String] = []
    /// A "tooling" turn's moments in order: its tool call's end, and the cancel it got.
    private(set) var tooling: [String] = []
    /// How engines answer `session/close`: normally, with an error, or never.
    enum Close { case answer, fail, hang }
    private(set) var closeRequests = 0
    var close = Close.answer
    func closing(_ mode: Close) { close = mode }
    private var gates: [Gate] = []
    private var ends: [@Sendable () -> Void] = []
    /// Every engine exits: Agneta's connections to them end.
    func crash() { ends.forEach { $0() } }
    /// How long `session/load` takes.
    var loadDelay: Duration = .zero
    /// The updates `session/load` replays before it answers, as engines replay a loaded conversation's history.
    private var history: [JSONValue] = []
    func replaying(_ updates: [JSONValue]) { history = updates }
    /// How long an engine takes to start.
    var openDelay: Duration = .zero
    func starting(takes delay: Duration) { openDelay = delay }
    /// Engines started, and leases let go of: equal once nothing holds an engine.
    private(set) var opened = 0
    private(set) var released = 0
    func loading(takes delay: Duration) { loadDelay = delay }
    /// A result turn can stay open while a test sends concurrent HTTP submissions.
    private var onResult: (@Sendable () async -> Void)?
    func beforeResultReply(_ action: @escaping @Sendable () async -> Void) { onResult = action }
    private var onOpen: (@Sendable () async -> Void)?
    func beforeOpeningReply(_ action: @escaping @Sendable () async -> Void) { onOpen = action }
    /// Runs with a steer's words before the engine answers it (an engine that records them at once).
    private var onSteer: (@Sendable (String) async -> Void)?
    func beforeSteerReply(_ action: @escaping @Sendable (String) async -> Void) { onSteer = action }
    /// Whether engines export and import conversations (Goose's fork). Off by default: tests that need a fork to fail
    /// (one that isn't counted, AppLimitsContractTests) rely on an engine that can't export.
    private var exports = false
    func exporting(_ on: Bool) { exports = on }
    /// Engine homes a native fork asked to start from a copy of: (source key, folders).
    private(set) var seeds: [(from: String, paths: [String])] = []
    func seed(account: String, from key: String, paths: [String]) async throws -> String {
        seeds.append((key, paths))
        return "\(account)/seeded-\(seeds.count)"
    }
    /// Seeded homes given back because their fork didn't open.
    private(set) var discarded: [String] = []
    func discard(account: String, key: String) async { discarded.append(key) }
    /// Native forks fail, as an engine that couldn't read the source would.
    private var forkFails = false
    func failingForks(_ on: Bool) { forkFails = on }
    /// Every engine stops reading: Agneta's writes to it wait forever.
    func wedge() async { for gate in gates { await gate.close() } }
    /// Slow turns waiting to be steered or cancelled, by engine session, each also woken after 3 s.
    private var steerWaiters: [UUID: (session: String, continuation: CheckedContinuation<Void, Never>)] = [:]
    /// Engine sessions whose running turn was cancelled. Per session, as in a real engine: a cancel for one session
    /// never ends another's turn.
    private var cancelled: Set<String> = []

    /// The engine each open was for.
    private(set) var askedEngines: [String] = []
    /// The policy each open was for.
    private(set) var askedPolicies: [SessionPolicy] = []
    /// The params of every `session/new` and `session/load` the engines got, in order.
    private(set) var opening: [(method: String, params: JSONValue)] = []
    /// Each engine session's MCP servers, from its latest `session/new` or `session/load`.
    private(set) var servers: [String: [JSONValue]] = [:]
    /// Every prompt's content blocks as the engine got them, in order.
    private(set) var prompts: [[JSONValue]] = []
    /// The last `session/prompt`'s params as the engine got them.
    private(set) var lastPromptParams: JSONValue?
    /// What the result tool answered each `result` script's calls, in order: (text, isError), or nil when unreachable.
    private(set) var resultAnswers: [(text: String, isError: Bool)?] = []
    /// What the engine was asked to set (`session/set_config_option`): config id = value, in order.
    private(set) var configSets: [String] = []
    /// The model and effort it offers, and what's current, as a real engine lists them (Router+Settings).
    private var current = ["model": "m1", "effort": "low"]
    func configOptions() -> JSONValue {
        [
            [
                "id": "model", "category": "model", "type": "select", "currentValue": .string(current["model"]!),
                "options": [["value": "m1", "name": "Model One"], ["value": "m2", "name": "Model Two"]]
            ],
            [
                "id": "effort", "category": "thought_level", "type": "select",
                "currentValue": .string(current["effort"]!),
                "options": [
                    ["group": "levels", "options": [["value": "low", "name": "Low"], ["value": "high", "name": "High"]]]
                ]
            ]
        ]
    }

    func open(
        account: String, engine adapter: any EngineAdapter, policy: SessionPolicy, mcpPorts: [Int], key: String?,
        session: EngineSessionSpec?
    ) async throws -> EngineLease {
        opened += 1
        askedEngines.append(adapter.id)
        askedPolicies.append(policy)
        if openDelay > .zero { try? await Task.sleep(for: openDelay) }
        let gate = Gate()
        gates.append(gate)
        let (agneta, engine, end) = endablePeerPair(gate: gate)
        ends.append(end)
        let n = opened
        await engine.handle(requests: { [weak self] method, params in
            guard let self else { return .failure(RPCError(code: RPCError.internalError, message: "gone")) }
            return await self.answer(engine, n: n, method: method, params: params)
        })
        await engine.handle(notifications: { [weak self] method, params in
            await self?.noted(method)
            if method == "session/cancel", let session = params?["sessionId"]?.stringValue {
                await self?.cancel(session)
            }
        })
        // Speaks Goose's dialect, so Goose's adapter describes it.
        // App-only sessions get the shared key, as the real supervisor gives them.
        return EngineLease(
            key: key
                ?? (policy.tools == .appOnly
                    ? EngineKeys.shared(account: account, engine: adapter.id) : "\(account)/fake-\(n)"),
            peer: agneta, pid: getpid(), dedicated: true, engine: adapter, startMs: 12.5,
            engineInfo: ["name": "fake", "version": "1"])
    }

    func release(_ lease: EngineLease) async { released += 1 }

    private func answer(_ engine: RPCPeer, n: Int, method: String, params: JSONValue?) async -> Result<
        JSONValue, RPCError
    > {
        let session = params?["sessionId"] ?? .string("e\(n)")
        func update(_ update: JSONValue) async {
            try? await engine.notify("session/update", ["sessionId": session, "update": update])
        }
        if method == "session/new" || method == "session/load" || method == "session/fork" {
            opening.append((method, params ?? .null))
            await onOpen?()
        }
        if method == "session/new" { servers["e\(n)"] = params?["mcpServers"]?.arrayValue ?? [] }
        if method == "session/load", let id = params?["sessionId"]?.stringValue {
            servers[id] = params?["mcpServers"]?.arrayValue ?? []
        }
        switch method {
        case "session/new":
            // As real engines may: an update for the new session before the answer that names it.
            try? await engine.notify(
                "session/update",
                [
                    "sessionId": .string("e\(n)"),
                    "update": ["sessionUpdate": "available_commands_update", "availableCommands": [["name": "review"]]]
                ])
            current = ["model": "m1", "effort": "low"]
            return .success([
                "sessionId": .string("e\(n)"), "models": ["currentModelId": "fake-model"],
                "configOptions": configOptions()
            ])
        case "_goose/unstable/session/system-prompt/set":
            instructions.append(params ?? .null)
            return .success([:])
        case "_goose/unstable/session/steer":
            steers.append(params ?? .null)
            await onSteer?(params?["prompt"]?.arrayValue?.first?["text"]?.stringValue ?? "")
            if let session = params?["sessionId"]?.stringValue { wakeAll(session) }
            return .success(["runId": params?["expectedRunId"] ?? .null])
        case "session/prompt":
            let text = params?["prompt"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            prompts.append(params?["prompt"]?.arrayValue ?? [])
            lastPromptParams = params
            cancelled.remove(session.stringValue ?? "") // a cancel belongs to the turn it arrived in
            if text.hasPrefix("result ") {
                // "result <json>": {"calls": [{"tool": "submit_x", "arguments": {…}, "ask": true}], "stopReason": "…"}.
                // Each call is announced as Goose does, its permission asked when "ask", then made over real HTTP to
                // the agneta-result server this session was given, as an engine's MCP client would.
                let script = (try? JSONCoding.decode(Data(text.dropFirst("result ".count).utf8))) ?? [:]
                for (i, call) in (script["calls"]?.arrayValue ?? []).enumerated() {
                    let tool = call["tool"]?.stringValue ?? ""
                    let callID = JSONValue.string("result-\(prompts.count)-\(i)")
                    let goose: JSONValue = [
                        "toolCall": ["extensionName": "agneta-result", "toolName": .string("agneta-result__" + tool)]
                    ]
                    await update([
                        "sessionUpdate": "tool_call", "toolCallId": callID, "title": .string(tool), "kind": "other",
                        "status": "pending", "_meta": ["goose": goose]
                    ])
                    if call["ask"] == true {
                        permissionAnswers[tool] =
                            (try? await engine.request(
                                "session/request_permission",
                                [
                                    "sessionId": session,
                                    "toolCall": ["toolCallId": callID, "kind": "other", "title": .string(tool)],
                                    "options": [
                                        ["kind": "allow_once", "optionId": "allow", "name": "Allow"],
                                        ["kind": "reject_once", "optionId": "reject", "name": "Reject"]
                                    ]
                                ])) ?? .null
                    }
                    let server = servers[session.stringValue ?? ""]?.first { $0["name"] == "agneta-result" }
                    resultAnswers.append(
                        await Self.callResultTool(server, tool: tool, arguments: call["arguments"] ?? [:]))
                    await update(["sessionUpdate": "tool_call_update", "toolCallId": callID, "status": "completed"])
                }
                await onResult?()
                // What the engine does after the calls: never finish ("deaf"), take a while ("wait"), or fail ("error").
                switch script["then"]?.stringValue {
                case "deaf"?: try? await Task.sleep(for: .seconds(60))
                case "wait"?: try? await Task.sleep(for: .milliseconds(1500))
                case "error"?: return .failure(RPCError(code: RPCError.internalError, message: "boom"))
                default: break
                }
                let stop = script["stopReason"]?.stringValue ?? "end_turn"
                return .success([
                    "stopReason": .string(cancelled.contains(session.stringValue ?? "") ? "cancelled" : stop),
                    "usage": ["inputTokens": 5, "outputTokens": 1]
                ])
            }
            if text == "health" {
                await update([
                    "sessionUpdate": "notice", "severity": "warning", "title": "Model rerouted",
                    "description": "Switched to a smaller model."
                ])
                await update(["sessionUpdate": "compaction_update", "compactionId": "c1", "status": "in_progress"])
                await update([
                    "sessionUpdate": "compaction_summary_chunk", "compactionId": "c1",
                    "content": ["type": "text", "text": "The work so far."]
                ])
                await update(["sessionUpdate": "compaction_update", "compactionId": "c1", "status": "completed"])
            }
            if text.hasPrefix("permission ") {
                let kind = String(text.dropFirst("permission ".count))
                await update([
                    "sessionUpdate": "tool_call", "toolCallId": .string("call-\(kind)"),
                    "title": .string("\(kind) tool"), "kind": .string(kind), "status": "pending"
                ])
                let answer = try? await engine.request(
                    "session/request_permission",
                    [
                        "sessionId": session,
                        "toolCall": [
                            "toolCallId": .string("call-\(kind)"), "kind": .string(kind),
                            "title": .string("\(kind) tool")
                        ],
                        "options": [
                            ["kind": "allow_once", "optionId": "allow", "name": "Allow"],
                            ["kind": "reject_once", "optionId": "reject", "name": "Reject"]
                        ]
                    ])
                permissionAnswers[kind] = answer ?? .null
                await update([
                    "sessionUpdate": "tool_call_update", "toolCallId": .string("call-\(kind)"), "status": "completed"
                ])
            } else if text.hasPrefix("ask ") {
                // "ask <label> <json>": a permission request with this tool call (and request _meta, under "_meta"),
                // after a tool_call update for the same call when the JSON has "announce".
                let rest = text.dropFirst("ask ".count)
                let label = String(rest.prefix { $0 != " " })
                let spec = (try? JSONCoding.decode(Data(rest.drop { $0 != " " }.utf8))) ?? [:]
                if let announced = spec["announce"] { await update(announced) }
                var request: JSONValue = [
                    "sessionId": session, "toolCall": spec["toolCall"] ?? [:],
                    "options": [
                        ["kind": "allow_once", "optionId": "allow", "name": "Allow"],
                        ["kind": "reject_once", "optionId": "reject", "name": "Reject"]
                    ]
                ]
                if let meta = spec["_meta"] { request = request.setting("_meta", to: meta) }
                permissionAnswers[label] = (try? await engine.request("session/request_permission", request)) ?? .null
            } else if text == "tooling" {
                // A tool call that runs its course whatever is cancelled (a build), then words until cancelled.
                await update([
                    "sessionUpdate": "tool_call", "toolCallId": "call-build", "title": "Build", "kind": "execute",
                    "status": "in_progress"
                ])
                try? await Task.sleep(for: .milliseconds(600))
                tooling.append("tool done")
                await update(["sessionUpdate": "tool_call_update", "toolCallId": "call-build", "status": "completed"])
                for _ in 0..<60 where !cancelled.contains(session.stringValue ?? "") {
                    await update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "and "]])
                    try? await Task.sleep(for: .milliseconds(50))
                }
            } else if text == "hung tool" {
                // A tool call that never ends (no final status ever comes), words meanwhile, until cancelled (or 3 s).
                await update([
                    "sessionUpdate": "tool_call", "toolCallId": "call-hung", "title": "Hung", "kind": "execute",
                    "status": "in_progress"
                ])
                for _ in 0..<60 where !cancelled.contains(session.stringValue ?? "") {
                    await update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "and "]])
                    try? await Task.sleep(for: .milliseconds(50))
                }
            } else if text == "deaf tool" {
                // A tool call that ends, then an engine deaf to the cancel that follows (as if it were lost).
                await update([
                    "sessionUpdate": "tool_call", "toolCallId": "call-deaf", "title": "Deaf", "kind": "execute",
                    "status": "in_progress"
                ])
                try? await Task.sleep(for: .milliseconds(300))
                await update(["sessionUpdate": "tool_call_update", "toolCallId": "call-deaf", "status": "completed"])
                try? await Task.sleep(for: .seconds(60))
            } else if text == "deaf" {
                // Ignores cancel and never finishes on its own: stuck in a tool, as far as Agneta can tell.
                try? await Task.sleep(for: .seconds(60))
            } else if text == "stubborn" {
                // Ignores cancel: finishes on its own after a while.
                try? await Task.sleep(for: .milliseconds(1500))
            } else if text == "auth" {
                return .failure(RPCError(code: -32000, message: "Authentication required"))
            } else if text == "ratelimit" {
                return .failure(
                    RPCError(
                        code: RPCError.internalError, message: RateLimitTests.goose, data: ["reason": "turn_failed"]))
            } else if text == "slow" {
                await update(["sessionUpdate": "session_info_update", "_meta": ["goose": ["activeRunId": "run-7"]]])
                await waitForSteer(session.stringValue ?? "", upTo: .seconds(3))
            } else if text == "stream" {
                // One model call's reply, 100 bytes every 50 ms: its token count is recorded only when it ends.
                for _ in 0..<60 {
                    if cancelled.contains(session.stringValue ?? "") { break }
                    let chunk = JSONValue.string(String(repeating: "word ", count: 20))
                    await update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": chunk]])
                    try? await Task.sleep(for: .milliseconds(50))
                }
            } else {
                await update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "hi"]])
            }
            return .success([
                "stopReason": cancelled.contains(session.stringValue ?? "") ? "cancelled" : "end_turn",
                "usage": ["inputTokens": 5, "outputTokens": 1]
            ])
        case "session/set_config_option":
            if let id = params?["configId"]?.stringValue, let value = params?["value"]?.stringValue {
                configSets.append("\(id)=\(value)")
                current[id] = value
            }
            return .success(["configOptions": configOptions()])
        case "session/set_mode":
            return .success([:])
        case "session/load":
            for replayed in history { await update(replayed) }
            try? await Task.sleep(for: loadDelay)
            return .success(["models": ["currentModelId": "fake-model"], "configOptions": []])
        case "session/fork":
            // A native fork: a new session, here in a fresh engine.
            if forkFails { return .failure(RPCError(code: RPCError.internalError, message: "no such session")) }
            return .success(["sessionId": .string("e\(n)-fork"), "configOptions": []])
        case "_goose/unstable/session/export" where exports:
            return .success(["data": ["copied": session]])
        case "_goose/unstable/session/import" where exports:
            return .success(["sessionId": .string("e\(n)-imported"), "messageCount": 2])
        case "session/close":
            closeRequests += 1
            switch close {
            case .answer: return .success([:])
            case .fail: return .failure(RPCError(code: RPCError.internalError, message: "close failed"))
            case .hang:
                try? await Task.sleep(for: .seconds(3600))
                return .success([:])
            }
        default:
            return .failure(RPCError(code: RPCError.methodNotFound, message: method))
        }
    }

    private func noted(_ method: String) { notifications.append(method) }

    /// A `tools/call` to a result server entry (ACP's HTTP form), as an engine's MCP client sends it.
    static func callResultTool(_ server: JSONValue?, tool: String, arguments: JSONValue) async -> (
        text: String, isError: Bool
    )? {
        guard let server, let url = server["url"]?.stringValue.flatMap(URL.init(string:)) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for header in server["headers"]?.arrayValue ?? [] {
            if let name = header["name"]?.stringValue, let value = header["value"]?.stringValue {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        let message: JSONValue = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": .string(tool), "arguments": arguments]
        ]
        request.httpBody = try? JSONCoding.encode(message)
        guard let (data, _) = try? await URLSession(configuration: .ephemeral).data(for: request),
            let reply = try? JSONCoding.decode(data), let result = reply["result"]
        else { return nil }
        return (result["content"]?.arrayValue?.first?["text"]?.stringValue ?? "", result["isError"] == true)
    }

    private func cancel(_ session: String) {
        tooling.append("cancel")
        cancelled.insert(session)
        wakeAll(session)
    }

    /// Waits until this session's turn is steered or cancelled, or `upTo` has passed, whichever comes first. (A task
    /// group would wait for the steer it can't cancel.)
    private func waitForSteer(_ session: String, upTo limit: Duration) async {
        let id = UUID()
        await withCheckedContinuation { continuation in
            steerWaiters[id] = (session, continuation)
            Task { [weak self] in
                try? await Task.sleep(for: limit)
                await self?.wake(id)
            }
        }
    }

    private func wake(_ id: UUID) { steerWaiters.removeValue(forKey: id)?.continuation.resume() }

    /// Wakes the session's waiting turns, and no other session's.
    private func wakeAll(_ session: String) {
        for (id, waiter) in steerWaiters where waiter.session == session {
            steerWaiters[id] = nil
            waiter.continuation.resume()
        }
    }
}

/// Ports: 474xx belong to the integration and scenario suites (some computed, e.g. 47452 + 5 for OpenCode);
/// contract tests added later take 476xx, the sandbox tests 477xx (ScriptGrantTests 47740–47752).
@Suite(.serialized) struct RouterContractTests {
    struct Stack {
        let root: URL
        let engines: FakeEngines
        let traces: Traces
        let router: Router
        let server: WebSocketServer
        let port: UInt16
        let completed = OSAllocatedUnfairLock(initialState: 0)

        /// `approve` replaces the default (allow both accounts at once).
        /// `appWorkspaces`: give each paired app a workspace of its own, as the app does. `commit` saves grants.
        static func start(
            port: UInt16, concurrency: Router.Concurrency = .init(), appWorkspaces: Bool = false,
            commit: Router.Commit? = nil,
            clock: TestClock? = nil, calendar: Calendar = .autoupdatingCurrent, reach: ToolReach.Lookup = .system,
            approve: Router.Approve? = nil,
            identity: @escaping @Sendable (Int, Int) -> PeerIdentity? = PeerIdentity.forLoopbackPort
        ) async throws -> Stack {
            let root = FileManager.default.temporaryDirectory.appending(
                path: "agneta-contract-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
            ).realFileURL
            try FileManager.default.createDirectory(at: root.appending(path: "work"), withIntermediateDirectories: true)
            let traces = Traces(folder: root.appending(path: "Traces", directoryHint: .isDirectory))
            let engines = FakeEngines()
            let router = Router(
                context: PolicyContext(
                    userHome: FileManager.default.homeDirectoryForCurrentUser,
                    agnetaRoots: [root.appending(path: "agneta")],
                    appWorkspaces: appWorkspaces ? root.appending(path: "apps", directoryHint: .isDirectory) : nil),
                engines: engines, traces: traces, concurrency: concurrency, commit: commit,
                now: { clock?.now ?? Date() }, calendar: calendar, reach: reach, identity: identity
            ) { request in
                PairingCodes.shared.add(request.code)
                return await approve?(request) ?? Router.PairingAnswer(accounts: ["brokered", "native"], remember: true)
            }
            await router.add(account: "brokered", label: "API", kind: .openAIKey, billing: "api-key")
            await router.add(
                account: "native", label: "Claude", runner: .native, kind: .claude, billing: "subscription")
            // Goose only, as a fresh Agneta has; the fake engine speaks its dialect.
            await router.setCatalog(EngineCatalog(ready: [GooseAdapter(executable: URL(filePath: "/usr/bin/false"))]))
            let server = try WebSocketServer(port: port)
            try await server.start()
            let stack = Stack(root: root, engines: engines, traces: traces, router: router, server: server, port: port)
            Task { [completed = stack.completed] in
                for await connection in server.connections {
                    Task {
                        await router.serve(connection)
                        completed.withLock { $0 += 1 }
                    }
                }
            }
            AppClient.register(scope: root.appending(path: "work", directoryHint: .isDirectory), port: port)
            return stack
        }

        /// `sandbox`: the app's ask, or nil for the grant's (full power by default).
        func session(
            _ app: AppClient, account: String, approval: String = "never-ask", tools: String = "app-only",
            network: String = "none",
            sandbox: String? = nil, meta: [String: JSONValue] = [:]
        ) async throws -> String {
            var policy: JSONValue = [
                "tools": .string(tools), "network": .string(network), "approval": .string(approval)
            ]
            if let sandbox { policy = policy.setting("sandbox", to: .string(sandbox)) }
            var fullMeta: [String: JSONValue] = [SessionPolicy.key: policy, "agneta": ["account": .string(account)]]
            fullMeta.merge(meta) { _, new in new }
            let result = try await app.request(
                "session/new",
                [
                    "cwd": .string(root.appending(path: "work").path(percentEncoded: false)), "mcpServers": [],
                    "_meta": .object(fullMeta)
                ])
            return try #require(result["sessionId"]?.stringValue)
        }

        /// The task's meta record, once the trace writer (which writes off the caller's thread) has put it on disk.
        func meta(_ task: String) async throws -> JSONValue {
            for _ in 0..<250 {
                if let meta = traces.meta(task: task) { return meta }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw RPCError(code: RPCError.internalError, message: "no meta record for \(task) after 5 s")
        }

        func records(_ task: String) throws -> [JSONValue] {
            try traces.text(of: task).split(separator: "\n").map { try JSONCoding.decode(Data($0.utf8)) }
        }

        func stop() {
            server.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func permissionDecisionsFollowThePolicyAndAreTraced() async throws {
        // A native runner on a provider whose engine can be contained (an Anthropic key here; Goose on a Claude plan
        // can't be), so a contained session's built-in tools are judged by the policy.
        let stack = try await Stack.start(
            port: 47441,
            approve: { _ in Router.PairingAnswer(accounts: ["brokered", "native", "nativeKey"], remember: true) })
        defer { stack.stop() }
        await stack.router.add(
            account: "nativeKey", label: "Key", runner: Router.ToolRunner.native, kind: AccountKind.anthropicKey,
            billing: "api-key")
        let app = AppClient(port: stack.port)
        defer { app.close() }
        app.answerPermissions(with: "allow")
        try await app.pairAndInitialize("Contract")

        // A contained session's engine runs its own tools: with no network, its shell is refused before it runs.
        let native = try await stack.session(app, account: "nativeKey", tools: "workspace", sandbox: "contained")
        _ = try await app.prompt(native, "permission execute")
        // The policy is the permission for everything else.
        _ = try await app.prompt(native, "permission edit")
        // An app that wants to decide is asked.
        let asking = try await stack.session(app, account: "brokered", approval: "ask-app")
        _ = try await app.prompt(asking, "permission read")

        #expect(await stack.engines.permissionAnswers["execute"]?["outcome"]?["optionId"]?.stringValue == "reject")
        #expect(await stack.engines.permissionAnswers["edit"]?["outcome"]?["optionId"]?.stringValue == "allow")
        #expect(await stack.engines.permissionAnswers["read"]?["outcome"]?["optionId"]?.stringValue == "allow")
        #expect(app.permissionRequests == 1)

        let decisions = try stack.records(native).filter { $0["type"]?.stringValue == "permission" }.map {
            $0["decision"]?.stringValue
        }
        #expect(decisions == ["refused-by-policy", "allowed-by-policy"])
        let asked = try #require(try stack.records(asking).first { $0["type"]?.stringValue == "permission" })
        #expect(asked["decision"]?.stringValue == "asked-app" && asked["toolKind"]?.stringValue == "read")
    }

    static let goose = GooseAdapter(executable: URL(filePath: "/usr/bin/false"))
    static let opencode = OpenCodeAdapter(executable: URL(filePath: "/usr/bin/false"))

    /// An app picks the provider and engine of each task, among what its grant allows and the provider supports; one
    /// that names no engine runs on the provider's default. `agneta/access` (and `initialize`) says what it may use;
    /// anything else is refused with that. A task from a shared engine resumes there only without built-in tools.
    @Test func aTaskRunsOnAnEngineItsProviderSupports() async throws {
        let stack = try await Stack.start(port: 47645)
        defer { stack.stop() }
        await stack.router.setCatalog(
            EngineCatalog([
                .init(ready: Self.goose), .init(ready: Self.opencode),
                .init(id: "codex", name: "Codex", state: .unavailable("Install Codex"))
            ]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Contract")
        // Read as the typed report, so what the router sends is what Swift clients decode.
        let access = try AccessReport(json: try await app.request("agneta/access", [:]))
        let brokered = try #require(access.providers.first { $0.id == "brokered" })
        #expect(
            brokered.engines == ["goose", "opencode"] && brokered.defaultEngine == "goose"
                && brokered.kind == "openai-key") // Codex isn't here
        #expect(
            Dictionary(uniqueKeysWithValues: access.engines.map { ($0.id, $0.state) }) == [
                "goose": "ready", "opencode": "ready", "codex": "unavailable"
            ])
        #expect(
            access.engines.first { $0.id == "codex" }?.reason == "Install Codex"
                && access.engines.first { $0.id == "goose" }?.capabilities?.fork == true)
        #expect(access.allowedEngines == .all)

        func meta(_ account: String, _ engine: String) -> [String: JSONValue] {
            ["agneta": ["account": .string(account), "engine": .string(engine)]]
        }
        _ = try await stack.session(app, account: "brokered", meta: meta("brokered", "opencode"))
        #expect(await stack.engines.askedEngines.last == "opencode")
        _ = try await stack.session(app, account: "brokered")
        #expect(await stack.engines.askedEngines.last == "goose") // the provider's default
        for (account, engine) in [
            ("native", "opencode"), ("brokered", "codex"), ("brokered", "claude-code"), ("brokered", "nonsense")
        ] {
            do {
                _ = try await stack.session(app, account: account, meta: meta(account, engine))
                Issue.record("\(account) ran on \(engine)")
            } catch let error as RPCError {
                #expect(
                    error.code == RPCError.invalidParams && error.data?["agneta"]?["access"]?["providers"] != nil,
                    "\(error.message)")
            }
        }

        // A task from a shared engine resumes only without built-in tools, like any shared task: built-ins there would
        // run outside the broker's confinement.
        let shared = try await stack.session(app, account: "brokered")
        _ = try await app.request("session/close", ["sessionId": .string(shared)])
        do {
            _ = try await app.request(
                "session/load",
                [
                    "sessionId": .string(shared),
                    "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)),
                    "mcpServers": [],
                    "_meta": [SessionPolicy.key: ["tools": "workspace", "network": "none", "approval": "never-ask"]]
                ])
            Issue.record("a shared task resumed with built-in tools")
        } catch let error as RPCError {
            #expect(error.message.contains("without built-in tools"), "\(error.message)")
        }
    }

    /// The grant's engines are a list the user may narrow (Advanced): a task may run only on those, its default is the
    /// provider's when allowed, else the first allowed; resuming needs the saving engine still allowed. Narrowing the
    /// grant stops what no longer fits and tells the app; Remove Access while the change is saved wins.
    @Test func theGrantLimitsTheEnginesAnAppMayPick() async throws {
        let saved = SavedGrants()
        let stack = try await Stack.start(
            port: 47652, commit: { hash, grant, replacing in await saved.commit(hash, grant, replacing: replacing) }
        ) { _ in
            Router.PairingAnswer(accounts: ["brokered"], engines: .only(["opencode"]), remember: true)
        }
        defer { stack.stop() }
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, Self.opencode]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Picky")
        let grant = try #require(await saved.last)
        #expect(grant.engines == .only(["opencode"]) && grant.accounts == ["brokered"])

        let initialize = try await app.request(
            "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(app.token ?? "")]]])
        let access = initialize["_meta"]?["agneta"]?["access"]
        #expect(access?["providers"]?.arrayValue?.first?["engines"]?.arrayValue == ["opencode"])
        #expect(access?["engines"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["opencode"])

        let task = try await stack.session(app, account: "brokered")
        #expect(await stack.engines.askedEngines.last == "opencode") // the provider's default (Goose) isn't allowed
        do {
            _ = try await stack.session(
                app, account: "brokered", meta: ["agneta": ["account": "brokered", "engine": "goose"]])
            Issue.record("ran on an engine the grant doesn't allow")
        } catch let error as RPCError {
            #expect(error.code == RPCError.invalidParams && error.message.contains("isn't allowed"), "\(error.message)")
        }

        // Narrowed to Goose: the OpenCode task stops, the app hears its access changed, and the grant is saved.
        try await stack.router.setAccess(
            grant: grant.id, accounts: ["brokered"], engines: .only(["goose"]), sandbox: .default)
        #expect(await saved.last?.engines == .only(["goose"]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(app.notifications("agneta/sessionStopped").contains { $0["sessionId"]?.stringValue == task })
        let changed = app.notifications("agneta/accessChanged").last
        #expect(changed?["access"]?["providers"]?.arrayValue?.first?["engines"]?.arrayValue == ["goose"])
        do {
            _ = try await app.request(
                "session/load",
                [
                    "sessionId": .string(task),
                    "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": []
                ])
            Issue.record("resumed on an engine the grant no longer allows")
        } catch let error as RPCError {
            #expect(error.message.contains("isn't allowed"), "\(error.message)")
        }

        // Remove Access while the change is being saved: the grant stays removed.
        await saved.revoking(stack.router, grant.id)
        try await stack.router.setAccess(grant: grant.id, accounts: ["brokered"], engines: .all, sandbox: .default)
        #expect(await !stack.router.hasGrant(grant.id))
    }

    /// An app that pairs again with Always Allow replaces its earlier access: the old token stops working, and a
    /// connection still on it is cut off. An unverified app is only a name, so its new grant is a fresh one (its own
    /// workspace, none of the earlier tasks) and the earlier one is removed with the saving. (A verified app keeps its
    /// grant id; what it was just allowed reaches its other connections as a Settings change does.) Allow Once leaves
    /// it alone, and the app learns from pairing whether to keep its token.
    @Test func pairingAgainReplacesAnAppsAccess() async throws {
        let saved = SavedGrants()
        let answers = Answers([
            Router.PairingAnswer(accounts: ["brokered"], remember: true),
            Router.PairingAnswer(accounts: ["brokered", "native"], remember: true),
            Router.PairingAnswer(accounts: ["native"], remember: false)
        ])
        let stack = try await Stack.start(
            port: 47655, commit: { hash, grant, replacing in await saved.commit(hash, grant, replacing: replacing) }
        ) { _ in await answers.next() }
        defer { stack.stop() }
        func pair() async throws -> (token: String, result: JSONValue) {
            let app = AppClient(port: stack.port)
            defer { app.close() }
            let result = try await app.request("agneta/pair", ["name": "Again"])
            return (try #require(result["token"]?.stringValue), result)
        }
        let first = try await pair()
        let grant = try #require(await saved.last)
        #expect(first.result["remembered"]?.boolValue == true)
        let still = AppClient(port: stack.port)
        defer { still.close() }
        _ = try await still.request(
            "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(first.token)]]])

        let second = try await pair()
        let renewed = try #require(await saved.last)
        #expect(renewed.id != grant.id && renewed.accounts == ["brokered", "native"] && renewed.app == grant.app)
        #expect(await saved.replaced == grant.id)
        #expect(!(await stack.router.hasGrant(grant.id)))
        do {
            _ = try await still.request(
                "session/new", ["cwd": "/tmp", "mcpServers": [], "_meta": ["agneta": ["account": "brokered"]]])
            Issue.record("a connection on the replaced grant kept working")
        } catch {}
        let app = AppClient(port: stack.port)
        defer { app.close() }
        do {
            _ = try await app.request(
                "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(first.token)]]])
            Issue.record("the replaced token still works")
        } catch let error as RPCError {
            #expect(error.code == -32001)
        }
        _ = try await app.request(
            "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(second.token)]]])
        // What developer tools list (list_grants): the renewed grant once, held by this connection alone (the one that
        // paired has closed), and never the replaced one.
        var inForce = await stack.router.grantsInForce()
        for _ in 0..<100 where inForce.first?.connections != 1 {
            try await Task.sleep(for: .milliseconds(10))
            inForce = await stack.router.grantsInForce()
        }
        #expect(inForce.map(\.grant.id) == [renewed.id] && inForce.first?.connections == 1)

        // Allow Once is a grant of its own, for that connection, and says so.
        let once = try await pair()
        #expect(once.result["remembered"]?.boolValue == false)
        #expect(await saved.last?.id == renewed.id) // the remembered one wasn't touched
    }

    /// A session belongs to the grant it opened under. Pairing again on the same connection (here Allow Once, with
    /// fewer providers) moves the connection to the new grant, but must not carry the earlier grant's sessions out of
    /// its reach: removing the earlier grant stops them, as Remove Access promises.
    @Test func removingAccessStopsSessionsOfAConnectionThatPairedAgain() async throws {
        let saved = SavedGrants()
        let answers = Answers([
            Router.PairingAnswer(accounts: ["brokered", "native"], remember: true),
            Router.PairingAnswer(accounts: ["native"], remember: false)
        ])
        let stack = try await Stack.start(
            port: 47695, commit: { hash, grant, replacing in await saved.commit(hash, grant, replacing: replacing) }
        ) { _ in await answers.next() }
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Twice")
        let first = try #require(await saved.last)
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.request("agneta/pair", ["name": "Twice"])

        await stack.router.revoke(grant: first.id)
        do {
            _ = try await app.prompt(session, "hello")
            Issue.record("a session on the removed grant still answers after its connection paired again")
        } catch {}
    }

    /// Settings lists an app once, by its remembered grant; its Allow Once connections are the same app. Removing the
    /// app's access, or narrowing it, reaches them too: nothing of the app keeps running past it.
    @Test func removingOrNarrowingAccessReachesTheAppsAllowOnceConnections() async throws {
        for narrowing in [false, true] {
            let saved = SavedGrants()
            let answers = Answers([
                Router.PairingAnswer(accounts: ["brokered", "native"], remember: true),
                Router.PairingAnswer(accounts: ["brokered", "native"], remember: false)
            ])
            let stack = try await Stack.start(
                port: narrowing ? 47699 : 47698,
                commit: { hash, grant, replacing in await saved.commit(hash, grant, replacing: replacing) }
            ) { _ in await answers.next() }
            defer { stack.stop() }
            let remembered = AppClient(port: stack.port), once = AppClient(port: stack.port)
            defer { remembered.close(); once.close() }
            try await remembered.pairAndInitialize("Twice")
            let grant = try #require(await saved.last)
            try await once.pairAndInitialize("Twice")
            let session = try await stack.session(once, account: "brokered")
            let other = try await stack.session(remembered, account: "brokered")
            await stack.engines.closing(.hang)
            let changing = Task {
                if narrowing {
                    try await stack.router.setAccess(
                        grant: grant.id, accounts: ["native"], engines: .all, sandbox: grant.sandbox)
                } else {
                    await stack.router.revoke(grant: grant.id)
                }
            }
            for _ in 0..<100 where await stack.engines.closeRequests == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(await stack.engines.closeRequests > 0)
            // Both grants must be updated while the first engine's close still waits for an answer.
            if narrowing {
                for (client, id) in [(once, session), (remembered, other)] {
                    let access = try await client.request("agneta/access", nil)
                    #expect(access["providers"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["native"])
                    await #expect(throws: RPCError.self) { _ = try await client.prompt(id, "hello") }
                }
            } else {
                #expect(!(await stack.router.hasGrant(grant.id)))
                await #expect(throws: RPCError.self) { _ = try await remembered.request("agneta/access", nil) }
            }
            try await changing.value
            do {
                _ = try await once.prompt(session, "hello")
                let change = narrowing ? "narrowing" : "removing"
                Issue.record("an Allow Once session kept running past \(change) the app's access")
            } catch {}
        }
    }

    /// The same for a connection that initializes again with another grant's token: the sessions it opened under the
    /// first one stop, as they belong to it.
    @Test func initializingWithAnotherGrantStopsTheEarlierGrantsSessions() async throws {
        let stack = try await Stack.start(port: 47697)
        defer { stack.stop() }
        let app = AppClient(port: stack.port), other = AppClient(port: stack.port)
        defer { app.close(); other.close() }
        try await app.pairAndInitialize("First")
        let session = try await stack.session(app, account: "brokered")
        let paired = try await other.request("agneta/pair", ["name": "Second"])
        let token = try #require(paired["token"]?.stringValue)
        _ = try await app.request(
            "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(token)]]])
        do {
            _ = try await app.prompt(session, "hello")
            Issue.record("a session of the earlier grant still answers on a connection that moved to another")
        } catch {}
    }

    /// A connection without a grant is anything on this Mac, so it gets little: a few at a time, small messages, and
    /// not for ever. A refused one is closed, which the app sees as its requests failing.
    @Test func connectionsWithoutAGrantAreBounded() async throws {
        let stack = try await Stack.start(
            port: 47671, concurrency: .init(unpaired: 2, unpairedFrame: 1024, unpairedFor: .milliseconds(500)))
        defer { stack.stop() }
        func refused(_ app: AppClient, _ params: JSONValue = ["protocolVersion": 1]) async -> Bool {
            do { _ = try await app.request("initialize", params); return false } catch let error as RPCError {
                return error.code != -32001
            } catch { return true }
        }
        let big = AppClient(port: stack.port)
        defer { big.close() }
        #expect(await refused(big, ["protocolVersion": 1, "padding": .string(String(repeating: "x", count: 4096))]))
        // The closed one counts until its connection has wound down.
        big.close()
        try await Task.sleep(for: .milliseconds(200))

        // One at a time: connections made together are accepted in any order.
        let first = AppClient(port: stack.port)
        defer { first.close() }
        #expect(!(await refused(first)))
        let second = AppClient(port: stack.port)
        defer { second.close() }
        #expect(!(await refused(second)))
        let third = AppClient(port: stack.port)
        defer { third.close() }
        #expect(await refused(third))

        try await Task.sleep(for: .milliseconds(800))
        #expect(await refused(first)) // never paired: closed once its time was up
    }

    /// A provider's default model and effort are set on each new session, by category, before the app sees it, and
    /// the app sees them as current; a value the engine doesn't offer is left alone, other providers aren't touched,
    /// and asking an engine what it offers sends no prompt and reports what it saw.
    @Test func aProvidersDefaultsApplyToNewSessions() async throws {
        let stack = try await Stack.start(port: 47694)
        defer { stack.stop() }
        let seen = SeenOptions()
        await stack.router.observe {
            if case .settingsSeen(let account, _, let options) = $0 { Task { await seen.add(account, options) } }
        }
        await stack.router.setDefaults(account: "brokered", model: "m2", effort: "high")
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Defaults")
        let result = try await app.request(
            "session/new",
            [
                "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": [],
                "_meta": [
                    SessionPolicy.key: ["tools": "app-only", "network": "none", "approval": "never-ask"],
                    "agneta": ["account": "brokered"]
                ]
            ])
        #expect(await stack.engines.configSets == ["model=m2", "effort=high"])
        let current = result["configOptions"]?.arrayValue?.map { $0["currentValue"]?.stringValue ?? "" }
        #expect(current == ["m2", "high"])

        // Nothing the engine doesn't offer, and nothing already current, is set.
        await stack.router.setDefaults(account: "brokered", model: "gone", effort: "low")
        _ = try await stack.session(app, account: "brokered")
        #expect(await stack.engines.configSets == ["model=m2", "effort=high"])

        let probed = try await stack.router.probeSettings(account: "brokered", engine: "goose")
        #expect(probed.arrayValue?.count == 2)
        try await Task.sleep(for: .milliseconds(50))
        let reported = await seen.accounts
        #expect(reported.count >= 3 && reported.allSatisfy { $0 == "brokered" })
        // Reported as the engine set them, before the defaults: Settings names the engine's own choice.
        #expect(await seen.current.first == ["m1", "low"])
    }

    /// While the engine a session needs is downloading, the app hears that, with the progress, instead of that
    /// Agneta lacks the engine; one that downloads but hasn't started is asked for (`engineWanted`); once it's ready,
    /// the session opens. A new catalog that changes what the app may do reaches it as `agneta/accessChanged`.
    @Test func aSessionWaitingOnADownloadSaysSo() async throws {
        let wanted = Wanted()
        let stack = try await Stack.start(port: 47648)
        defer { stack.stop() }
        await stack.router.observe { if case .engineWanted(let engine) = $0 { Task { await wanted.add(engine) } } }
        await stack.router.setCatalog(
            EngineCatalog([
                .init(ready: Self.goose), .init(id: "opencode", name: "OpenCode", state: .downloadable(size: 40))
            ]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Patient")
        let asking: [String: JSONValue] = ["agneta": ["account": "brokered", "engine": "opencode"]]
        do {
            _ = try await stack.session(app, account: "brokered", meta: asking)
            Issue.record("a session opened before its engine was downloaded")
        } catch let error as RPCError {
            #expect(
                error.code == -32015
                    && error.data?["agneta"]?["engineDownloading"]?["engine"]?.stringValue == "opencode")
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await wanted.engines == ["opencode"])

        await stack.router.setCatalog(
            EngineCatalog([
                .init(ready: Self.goose),
                .init(id: "opencode", name: "OpenCode", state: .downloading(received: 10, total: 40))
            ]))
        do {
            _ = try await stack.session(app, account: "brokered", meta: asking)
            Issue.record("a session opened while its engine was downloading")
        } catch let error as RPCError {
            #expect(error.code == -32015 && error.data?["agneta"]?["engineDownloading"]?["received"]?.intValue == 10)
        }
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, Self.opencode]))
        _ = try await stack.session(app, account: "brokered", meta: asking)
        try await Task.sleep(for: .milliseconds(50))
        let states = app.notifications("agneta/accessChanged").compactMap {
            $0["access"]?["engines"]?.arrayValue?.first { $0["id"]?.stringValue == "opencode" }?["state"]?.stringValue
        }
        #expect(states == ["downloading", "ready"])
    }

    @Test func promptResultsCarryTheTurnsUsage() async throws {
        let stack = try await Stack.start(port: 47442)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Contract")
        let initialize = try await app.request(
            "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(app.token ?? "")]]])
        let extensions = Set(initialize["_meta"]?["agneta"]?["extensions"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        #expect(
            extensions.isSuperset(of: [
                "agneta/usage", "agneta/trace", "agneta/steer", "agneta/instructions", "agneta/result"
            ]))
        // What structured results can do here, before a client sends what would be refused.
        #expect(
            initialize["_meta"]?["agneta"]?["results"] == ["mechanisms": ["tool"], "followUps": false, "adHoc": false])

        let session = try await stack.session(app, account: "native")
        let result = try await app.prompt(session, "hello")
        let usage = try #require(result["_meta"]?["agneta/usage"])
        #expect(usage["billing"]?.stringValue == "subscription" && usage["costKind"]?.stringValue == "plan-equivalent")
        #expect(usage["modelCalls"]?.intValue == 0) // the fake engine has no ledger: zero calls seen, not a guess
        #expect(usage["cost"] == .null && usage["basis"]?.stringValue == "engine-ledger")
        #expect(usage["msToFirstToken"] != .null)
        #expect(result["usage"]?["inputTokens"]?.intValue == 5) // the engine's own turn usage is untouched
    }

    @Test func appsReadTheirOwnTracesLiveAndAfterwards() async throws {
        let stack = try await Stack.start(port: 47443)
        defer { stack.stop() }
        let app = AppClient(port: stack.port), other = AppClient(port: stack.port)
        defer { app.close(); other.close() }
        try await app.pairAndInitialize("Owner")
        try await other.pairAndInitialize("Other")
        let session = try await stack.session(app, account: "brokered", meta: ["agneta/trace": ["live": true]])
        _ = try await app.prompt(session, "hello")
        _ = try await app.prompt(session, "permission read")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        try await Task.sleep(for: .milliseconds(400))

        let live = app.traceRecords(session)
        #expect(live.first?["type"]?.stringValue == "meta" && live.last?["type"]?.stringValue == "end")
        #expect(!live.contains { $0["type"]?.stringValue == "acp" }) // raw frames only when asked
        let seqs = live.compactMap { $0["seq"]?.intValue }
        #expect(seqs == seqs.sorted() && Set(seqs).count == seqs.count)

        // Read afterwards, in pages, gives the same records.
        var read: [JSONValue] = []
        var after: Int64 = 0
        var pages = 0
        while true {
            let page = try await app.request(
                "agneta/trace/read", ["sessionId": .string(session), "after": .int(after), "limit": 5])
            read += page["records"]?.arrayValue ?? []
            pages += 1
            if page["complete"]?.boolValue == true { break }
            after = try #require(page["next"]?.intValue)
        }
        #expect(pages > 1)
        #expect(read == live)
        // The trace's own delivery isn't recorded in it.
        #expect(
            try !stack.records(session).contains {
                $0["msg"]?["method"]?.stringValue?.hasPrefix("agneta/trace") == true
            })
        // Raw frames on request.
        let raw = try await app.request(
            "agneta/trace/read", ["sessionId": .string(session), "types": ["acp"], "limit": 1000])
        #expect((raw["records"]?.arrayValue ?? []).count > 0)
        // Another app can't read it, nor can anyone escape the folder.
        await #expect(throws: RPCError.self) {
            _ = try await other.request("agneta/trace/read", ["sessionId": .string(session)])
        }
        await #expect(throws: RPCError.self) {
            _ = try await app.request("agneta/trace/read", ["sessionId": "../agneta"])
        }
    }

    @Test func steeringAndInstructionsUseAgnetasOwnMethods() async throws {
        let stack = try await Stack.start(port: 47444)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Contract")
        let session = try await stack.session(app, account: "brokered")

        // Nothing to steer between turns.
        await #expect(throws: RPCError.self) {
            _ = try await app.request(
                "agneta/steer", ["sessionId": .string(session), "prompt": [["type": "text", "text": "x"]]])
        }
        let turn = Task { try await app.prompt(session, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        let steered = try await app.request(
            "agneta/steer", ["sessionId": .string(session), "prompt": [["type": "text", "text": "also fjords"]]])
        #expect(steered["delivery"]?.stringValue == "accepted" && steered["runId"]?.stringValue == "run-7")
        _ = try await turn.value
        let steer = try #require(await stack.engines.steers.first)
        #expect(steer["expectedRunId"]?.stringValue == "run-7")

        _ = try await app.request(
            "agneta/instructions/set", ["sessionId": .string(session), "text": "Be brief.", "mode": "append"])
        #expect(await stack.engines.instructions.last?["text"]?.stringValue == "Be brief.")
        #expect(await stack.engines.instructions.last?["mode"]?.stringValue == "append")
        #expect(await stack.engines.instructions.last?["key"]?.stringValue == "app")
        _ = try await app.request("agneta/instructions/set", ["sessionId": .string(session), "text": "All new."])
        #expect(await stack.engines.instructions.last?["mode"]?.stringValue == "set")

        let records = try stack.records(session)
        let steers = records.filter { $0["event"]?.stringValue == "steer" }.map { $0["delivery"]?.stringValue }
        #expect(steers == ["rejected", "accepted"])
        #expect(
            records.contains {
                $0["type"]?.stringValue == "config" && $0["method"]?.stringValue == "agneta/instructions/set"
            })
    }

    /// `agneta/stop` after the current tool call: the turn's call runs its course and the turn is cancelled once it has
    /// ended; with no call in progress it stops at once; with no turn there's nothing to stop.
    @Test func aStopAfterTheToolCallLetsTheCallFinish() async throws {
        let stack = try await Stack.start(port: 47400)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Contract")
        let session = try await stack.session(app, account: "brokered", meta: ["agneta/trace": ["live": true]])

        await #expect(throws: RPCError.self) {
            _ = try await app.request("agneta/stop", ["sessionId": .string(session), "after": "tool"])
        }
        let turn = Task { try await app.prompt(session, "tooling") }
        try await Task.sleep(for: .milliseconds(200))
        let stop = try await app.request("agneta/stop", ["sessionId": .string(session), "after": "tool"])
        #expect(stop["stopping"]?.stringValue == "afterTool")
        #expect(stop["toolCalls"] == ["call-build"])
        let ended = try await turn.value
        #expect(ended["stopReason"]?.stringValue == "cancelled")
        #expect(await stack.engines.tooling == ["tool done", "cancel"])
        // The finished call's result reached the app live before the turn's cancelled reply did (an app shows the
        // call as done, not stopped): the trace is flushed before the cancel.
        #expect(
            app.traceRecords(session).contains {
                $0["kind"]?.stringValue == "tool-result" && $0["call"]?.stringValue == "c1"
            })

        // Between calls (the agent writing), it stops now.
        let words = Task { try await app.prompt(session, "stream") }
        try await Task.sleep(for: .milliseconds(200))
        let now = try await app.request("agneta/stop", ["sessionId": .string(session), "after": "tool"])
        #expect(now["stopping"]?.stringValue == "now")
        #expect(try await words.value["stopReason"]?.stringValue == "cancelled")
        await #expect(throws: RPCError.self) {
            _ = try await app.request("agneta/stop", ["sessionId": .string(session), "after": "later"])
        }
        let records = try stack.records(session)
        #expect(records.contains { $0["event"]?.stringValue == "stop-after-tool" })
    }

    /// A stop after the tool call is bounded: a call that never ends (no final status comes) doesn't keep the turn
    /// running; at `withinMs` it stops anyway, and says so in the trace.
    @Test func aStopAfterTheToolCallHasADeadline() async throws {
        let stack = try await Stack.start(port: 47401)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Contract")
        let session = try await stack.session(app, account: "brokered")
        let turn = Task { try await app.prompt(session, "hung tool") }
        try await Task.sleep(for: .milliseconds(200))
        let stop = try await app.request(
            "agneta/stop", ["sessionId": .string(session), "after": "tool", "withinMs": 300])
        #expect(stop["stopping"]?.stringValue == "afterTool")
        let started = ContinuousClock.now
        // The same stop asked again (an app that re-sends it) keeps the first one's deadline: it never moves it on.
        let again = try await app.request(
            "agneta/stop", ["sessionId": .string(session), "after": "tool", "withinMs": 60_000])
        #expect(again["stopping"]?.stringValue == "afterTool")
        #expect(again["toolCalls"] == stop["toolCalls"])
        #expect(try await turn.value["stopReason"]?.stringValue == "cancelled")
        #expect(ContinuousClock.now - started < .seconds(2))
        let records = try stack.records(session)
        #expect(
            records.contains {
                $0["event"]?.stringValue == "stop" && $0["reason"]?.stringValue == "after-tool-deadline"
            })
        await #expect(throws: RPCError.self) {
            _ = try await app.request(
                "agneta/stop", ["sessionId": .string(session), "after": "tool", "withinMs": -1])
        }
    }

    /// A stop whose cancel went out but didn't end the turn (an engine deaf to it, a cancel lost) is spent: a stop
    /// asked again acts anew, never joins it and waits for nothing.
    @Test func aStopAfterTheToolCallsActsAnewOnceItsCancelWentOut() async throws {
        let stack = try await Stack.start(port: 47405)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Contract")
        let session = try await stack.session(app, account: "brokered")
        _ = Task { try await app.prompt(session, "deaf tool") }
        try await Task.sleep(for: .milliseconds(150))
        let first = try await app.request("agneta/stop", ["sessionId": .string(session), "after": "tool"])
        #expect(first["stopping"]?.stringValue == "afterTool")
        try await Task.sleep(for: .milliseconds(700)) // the call ended, its cancel went out, the engine runs on
        let again = try await app.request("agneta/stop", ["sessionId": .string(session), "after": "tool"])
        #expect(again["stopping"]?.stringValue == "now")
        #expect(await stack.engines.notifications.filter { $0 == "session/cancel" }.count == 2)
    }

    /// A stop after the tool calls cancels the turn it was asked of only: if that turn ended by itself while the trace
    /// was flushed and the session's next one began, the next one runs on.
    @Test func aStopAfterTheToolCallsNeverCancelsTheNextTurn() async throws {
        let stack = try await Stack.start(port: 47404)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Contract")
        let session = try await stack.session(app, account: "brokered")
        let opened = try #require(await stack.router.sessions[session])
        let turn = Task { try await app.prompt(session, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        // The cancel deferred for an earlier turn of this session: this one isn't stopped by it.
        await stack.router.cancelAfterTools(session, turn: UUID(), session: opened, trace: nil)
        _ = try await app.request(
            "agneta/steer", ["sessionId": .string(session), "prompt": [["type": "text", "text": "done"]]])
        #expect(try await turn.value["stopReason"]?.stringValue == "end_turn")
        #expect(await !stack.engines.notifications.contains("session/cancel"))
        // For this turn: it is.
        let next = Task { try await app.prompt(session, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        let serial = try #require(await stack.router.runningTurns[session]?.serial)
        await stack.router.cancelAfterTools(session, turn: serial, session: opened, trace: nil)
        #expect(try await next.value["stopReason"]?.stringValue == "cancelled")
    }

    /// A stop of a turn still waiting in the queue takes it out of the queue, as `session/cancel` does: the turn
    /// answers cancelled and never reaches the engine.
    @Test func aStopOfAQueuedTurnTakesItOutOfTheQueue() async throws {
        let stack = try await Stack.start(port: 47402, concurrency: .init(global: 8, perAccount: 1, queue: 8))
        defer { stack.stop() }
        let app = AppClient(port: stack.port), other = AppClient(port: stack.port)
        defer { app.close(); other.close() }
        try await app.pairAndInitialize("Busy")
        try await other.pairAndInitialize("Waiting")
        let running = try await stack.session(app, account: "brokered")
        let waiting = try await stack.session(other, account: "brokered")
        let first = Task { try await app.prompt(running, "slow") } // brokered: 1 of 1
        try await Task.sleep(for: .milliseconds(150))
        let queued = Task { try await other.prompt(waiting, "queued words") }
        try await Task.sleep(for: .milliseconds(150))
        let stop = try await other.request("agneta/stop", ["sessionId": .string(waiting)])
        #expect(stop["stopping"]?.stringValue == "now")
        #expect(try await queued.value["stopReason"]?.stringValue == "cancelled")
        _ = try await app.request(
            "agneta/steer", ["sessionId": .string(running), "prompt": [["type": "text", "text": "done"]]])
        _ = try await first.value
        let texts = await stack.engines.prompts.flatMap { $0.compactMap { $0["text"]?.stringValue } }
        #expect(!texts.contains("queued words"), "\(texts)")
    }

    /// A named steering message is known as read once the engine's records show its words, said to the app
    /// (`agneta/steerRead`) even when the engine records them before it has answered the steer; the steer's reply
    /// promises that receipt (`receipt`) only for a session whose engine's records Agneta reads the person's words in.
    @Test func aSteeredMessagesReceiptIsPromisedOnlyWhereItComes() async throws {
        let stack = try await Stack.start(port: 47403)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Receipts")
        func steer(_ session: String, _ id: String) async throws -> JSONValue {
            try await app.request(
                "agneta/steer",
                [
                    "sessionId": .string(session), "prompt": [["type": "text", "text": "Keep the air."]],
                    "messageId": .string(id)
                ])
        }
        // An engine whose records Agneta can't read the person's words in: no receipt promised, none sent.
        let deaf = try await stack.session(app, account: "brokered")
        let first = Task { try await app.prompt(deaf, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await steer(deaf, "m-0")["receipt"] == nil)
        _ = try await first.value

        let hearing = try await stack.session(app, account: "brokered")
        let heard = HeardWords()
        let trace = try #require(stack.traces.session(hearing))
        trace.follow(heard)
        // The engine records the words and Agneta reads them before the engine answers the steer.
        await stack.engines.beforeSteerReply { words in
            heard.say(words)
            await trace.pollLedger()
        }
        let turn = Task { try await app.prompt(hearing, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await steer(hearing, "m-1")["receipt"] == true)
        _ = try await turn.value
        for _ in 0..<200 where app.notifications("agneta/steerRead").isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(app.notifications("agneta/steerRead").map { $0["messageId"]?.stringValue } == ["m-1"])
        #expect(try stack.records(hearing).contains { $0["event"]?.stringValue == "steer-read" })
    }

    /// A gateway names each steering message: the reply and the trace carry its id; a retry while the first is in
    /// flight waits for its outcome; one delivered is never delivered again, after its turn too; one that wasn't
    /// (no turn, the turn ended) says why and may be sent again.
    @Test func steeringMessagesAreNamedAndTakenOnce() async throws {
        let stack = try await Stack.start(port: 47786)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Gateway")
        let session = try await stack.session(app, account: "brokered")
        func steer(_ id: String) async throws -> JSONValue {
            try await app.request(
                "agneta/steer",
                [
                    "sessionId": .string(session), "prompt": [["type": "text", "text": "note"]],
                    "messageId": .string(id)
                ])
        }
        // Not delivered: no turn. The same id is free to go again.
        do {
            _ = try await steer("m-1")
            Issue.record("no turn runs")
        } catch let error as RPCError {
            #expect(error.code == -32010)
            #expect(error.data?["agneta"]?["steer"]?["reason"]?.stringValue == "no-turn")
            #expect(error.data?["agneta"]?["steer"]?["messageId"]?.stringValue == "m-1")
        }
        let turn = Task { try await app.prompt(session, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        // Sent twice at once (the fake's slow turn ends when steered): the retry waits for the first, one delivery.
        async let one = steer("m-1")
        async let two = steer("m-1")
        let answers = try await [one, two]
        #expect(answers.compactMap { $0["delivery"]?.stringValue }.sorted() == ["accepted", "duplicate"])
        #expect(answers.allSatisfy { $0["messageId"]?.stringValue == "m-1" })
        _ = try await turn.value
        #expect(await stack.engines.steers.count == 1)
        // After its turn ended, a late retry is still a duplicate, never a second delivery or a -32010.
        #expect(try await steer("m-1")["delivery"]?.stringValue == "duplicate")
        #expect(await stack.engines.steers.count == 1)
        let records = try stack.records(session).filter { $0["event"]?.stringValue == "steer" }
        #expect(
            records.compactMap { $0["delivery"]?.stringValue } == ["rejected", "accepted", "duplicate", "duplicate"])
        await #expect(throws: RPCError.self) {
            _ = try await app.request(
                "agneta/steer", ["sessionId": .string(session), "prompt": [], "messageId": .int(5)])
        }
    }

    /// A per-turn cap on the model's output: the turn's calls summed as the engine records them; past it the turn
    /// stops as ACP's `max_tokens`, and `agneta/limit` says which limit. The next turn counts afresh.
    @Test func anOutputCapStopsTheTurn() async throws {
        let limits = SessionPolicy.Limits(maxTurns: 10, maxSeconds: 60, maxCostUSD: nil, maxOutputTokens: 100)
        #expect(limits.breached(seconds: 1, modelCalls: 1, cost: 0, outputTokens: 100) == nil)
        #expect(limits.breached(seconds: 1, modelCalls: 1, cost: 0, outputTokens: 101)?.limit == "maxOutputTokens")
        let context = PolicyContext(userHome: FileManager.default.homeDirectoryForCurrentUser, agnetaRoots: [])
        for bad: JSONValue in [0, -5, 1.5, "100"] {
            #expect(throws: PolicyRejection.self) {
                _ = try SessionPolicy.parse(["limits": ["maxOutputTokens": bad]], cwd: "/tmp", context: context)
            }
        }

        let stack = try await Stack.start(port: 47787)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Capped")
        let created = try await app.request(
            "session/new",
            [
                "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": [],
                "_meta": [
                    SessionPolicy.key: [
                        "tools": "app-only", "approval": "never-ask", "limits": ["maxOutputTokens": 100]
                    ],
                    "agneta": ["account": "brokered"]
                ]
            ])
        let capped = try #require(created["sessionId"]?.stringValue)
        let turn = Task { try await app.prompt(capped, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        // A streamed call's opening count, recorded at once, then its final count from the engine's records, which the
        // trace skips as a repeat: the cap counts the final one.
        stack.traces.session(capped)?.ingest(modelCall: ["id": "c1", "output_tokens": 5, "output_partial": true])
        stack.traces.session(capped)?.ingest(modelCall: ["id": "c2", "output_tokens": 40])
        try await Task.sleep(for: .milliseconds(700))
        stack.traces.session(capped)?.ingest(modelCall: ["id": "c1", "output_tokens": 70, "output_partial": false])
        let started = ContinuousClock.now
        let result = try await turn.value
        #expect(ContinuousClock.now - started < .milliseconds(1_500))
        #expect(result["stopReason"]?.stringValue == "max_tokens")
        #expect(result["_meta"]?["agneta/limit"]?["limit"]?.stringValue == "maxOutputTokens")
        #expect(result["_meta"]?["agneta/limit"]?["value"]?.intValue == 100)
        let next = try await app.prompt(capped, "hello")
        #expect(next["_meta"]?["agneta/limit"] == nil)
    }

    /// One long reply past the cap stops while it streams: an engine records a call's count only when the call ends,
    /// so the cap also counts the streamed text, at four bytes a token.
    @Test func anOutputCapStopsOneLongReply() async throws {
        let stack = try await Stack.start(port: 47788)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Capped reply")
        let created = try await app.request(
            "session/new",
            [
                "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": [],
                "_meta": [
                    SessionPolicy.key: [
                        "tools": "app-only", "approval": "never-ask", "limits": ["maxOutputTokens": 100]
                    ],
                    "agneta": ["account": "brokered"]
                ]
            ])
        let capped = try #require(created["sessionId"]?.stringValue)
        let started = ContinuousClock.now
        let result = try await app.prompt(capped, "stream")
        // The reply would take 3 s; 100 tokens' worth (400 bytes) streams in 200 ms, and limits are checked twice a
        // second.
        #expect(ContinuousClock.now - started < .milliseconds(1_500))
        #expect(result["stopReason"]?.stringValue == "max_tokens")
        #expect(result["_meta"]?["agneta/limit"]?["limit"]?.stringValue == "maxOutputTokens")
        let next = try await app.prompt(capped, "hello")
        #expect(next["_meta"]?["agneta/limit"] == nil)
    }

    /// A limit holds even when the engine ignores the cancel: after the grace the session ends, which stops a
    /// dedicated engine, and the prompt comes back stopped by that limit, marked as having ended the session.
    @Test func aLimitTheEngineIgnoresEndsTheSession() async throws {
        let stack = try await Stack.start(port: 47647, concurrency: .init(limitGrace: .milliseconds(300)))
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Deaf")
        let created = try await app.request(
            "session/new",
            [
                "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": [],
                "_meta": [
                    SessionPolicy.key: ["tools": "app-only", "approval": "never-ask", "limits": ["maxSeconds": 1]],
                    "agneta": ["account": "brokered"]
                ]
            ])
        let session = try #require(created["sessionId"]?.stringValue)
        let started = ContinuousClock.now
        let result = try await app.prompt(session, "deaf")
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(result["stopReason"]?.stringValue == "cancelled")
        #expect(result["_meta"]?["agneta/limit"]?["limit"]?.stringValue == "maxSeconds")
        #expect(result["_meta"]?["agneta/limit"]?["sessionEnded"]?.boolValue == true)
        await #expect(throws: RPCError.self) { _ = try await app.prompt(session, "hello") }
    }

    /// A session ended at any moment around its prompt's answer leaves nothing for the next turn: reopened, it ends
    /// as its engine ends it, not cancelled. The fault this guards (Klang's exit survey after a round's stop, 26
    /// November 2026) was a session ending while the router recorded an already answered turn, which then looked in
    /// flight and was marked cut off for good; `answered` now clears it first. That window is a few awaits wide and
    /// this test doesn't force it: it holds the contract around it.
    @Test func aSessionEndedAroundAnAnswerLeavesNothingForTheNextTurn() async throws {
        let stack = try await Stack.start(port: 47810)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Race")
        let work = stack.root.appending(path: "work").path(percentEncoded: false)
        for delay in 0..<12 {
            let session = try await stack.session(app, account: "brokered")
            async let answered = app.prompt(session, "hello")
            try await Task.sleep(for: .microseconds(delay * 500))
            await stack.router.stop(session)
            _ = try? await answered
            _ = try await app.request(
                "session/load", ["sessionId": .string(session), "cwd": .string(work), "mcpServers": []])
            let next = try await app.prompt(session, "hello")
            #expect(next["stopReason"]?.stringValue == "end_turn", "ended \(delay * 500) µs in")
        }
    }

    /// A turn that waited is admitted only to a session still there, of an app still connected with the grant it
    /// opened under. Stopping an app's sessions (it disconnected, or lost its access) waits on each engine in turn, and
    /// a turn admitted meanwhile, its app already gone, must not reach its engine.
    @Test func aTurnAdmittedAfterItsAppWentNeverReachesTheEngine() async throws {
        let stack = try await Stack.start(port: 47902, concurrency: .init(global: 8, perAccount: 1, queue: 8))
        defer { stack.stop() }
        let busy = AppClient(port: stack.port), leaving = AppClient(port: stack.port)
        defer { busy.close(); leaving.close() }
        try await busy.pairAndInitialize("Busy")
        try await leaving.pairAndInitialize("Leaving")
        let running = try await stack.session(busy, account: "brokered")
        let waiting = try await stack.session(leaving, account: "brokered")
        let first = Task { try await busy.prompt(running, "slow") } // brokered: 1 of 1
        try await Task.sleep(for: .milliseconds(150))
        let queued = Task { try? await leaving.prompt(waiting, "from the app that left") }
        try await Task.sleep(for: .milliseconds(150))
        await stack.router.forgetConnection(of: waiting) // as disconnect does first, before ending its sessions
        _ = try await busy.request(
            "agneta/steer", ["sessionId": .string(running), "prompt": [["type": "text", "text": "done"]]])
        _ = try await first.value
        _ = await queued.value
        let texts = await stack.engines.prompts.flatMap { $0.compactMap { $0["text"]?.stringValue } }
        #expect(!texts.contains("from the app that left"), "\(texts)")
    }

    /// Stop waits for the engine to close the session, for seconds when it doesn't answer. Meanwhile the session may
    /// end another way and the app resume it under the same id: that resumed session is the app's, and Stop's end,
    /// when its wait is over, leaves it alone.
    @Test func aStopThatWaitedLeavesTheResumedSessionAlone() async throws {
        let stack = try await Stack.start(port: 47904)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Resumes")
        let session = try await stack.session(app, account: "brokered")
        await stack.engines.closing(.hang)
        let stopping = Task { await stack.router.stop(session) }
        try await Task.sleep(for: .milliseconds(200))
        await stack.router.end(session, .closed) // as its engine going does, while Stop still waits
        await stack.engines.closing(.answer)
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        _ = try await app.request("session/load", ["sessionId": .string(session), "cwd": cwd, "mcpServers": []])
        await stopping.value
        let answer = try await app.prompt(session, "hello")
        #expect(answer["stopReason"]?.stringValue == "end_turn")
    }

    /// turns beyond the limits wait in order, the app is told, cancel takes a waiting
    /// turn out, and a full queue is a clear error.
    @Test func turnsBeyondTheLimitsWaitInOrder() async throws {
        let stack = try await Stack.start(port: 47447, concurrency: .init(global: 2, perAccount: 1, queue: 1))
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Busy")
        let a1 = try await stack.session(app, account: "brokered")
        let a2 = try await stack.session(app, account: "brokered")
        let a3 = try await stack.session(app, account: "brokered")
        let b1 = try await stack.session(app, account: "native")

        let first = Task { try await app.prompt(a1, "slow") } // runs: brokered 1/1
        try await Task.sleep(for: .milliseconds(150))
        let second = Task { try await app.prompt(a2, "hello") } // waits: brokered is full
        try await Task.sleep(for: .milliseconds(150))
        #expect(app.notifications("agneta/queued").map { $0["sessionId"]?.stringValue } == [a2])
        // Another account still has room.
        let other = try await app.prompt(b1, "hello")
        #expect(other["stopReason"]?.stringValue == "end_turn")
        // The queue holds one: a third waiting turn is refused.
        await #expect(throws: RPCError.self) { _ = try await app.prompt(a3, "hello") }
        // Cancel takes the waiting turn out at once; the running one is untouched.
        app.notify("session/cancel", ["sessionId": .string(a2)])
        #expect(try await second.value["stopReason"]?.stringValue == "cancelled")
        // When the running turn ends, the next waiting one runs.
        let third = Task { try await app.prompt(a3, "hello") }
        try await Task.sleep(for: .milliseconds(150))
        _ = try await app.request(
            "agneta/steer", ["sessionId": .string(a1), "prompt": [["type": "text", "text": "finish"]]])
        #expect(try await first.value["stopReason"]?.stringValue == "end_turn")
        #expect(try await third.value["stopReason"]?.stringValue == "end_turn")

        let queued = try stack.records(a2).compactMap { $0["event"]?.stringValue }.filter {
            $0.hasPrefix("queue") || $0 == "dequeued"
        }
        #expect(queued == ["queued", "queue-cancelled"])
        #expect(try stack.records(a3).contains { $0["event"]?.stringValue == "dequeued" })
    }

    @Test func providerLimitsReachTheAppWithTheirResetTime() async throws {
        let stack = try await Stack.start(port: 47448)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Limited")
        let session = try await stack.session(app, account: "brokered")
        do {
            _ = try await app.prompt(session, "ratelimit")
            Issue.record("expected the turn to fail")
        } catch let error as RPCError {
            let limited = try #require(error.data?["agneta"]?["rateLimited"])
            #expect(limited["account"]?.stringValue == "brokered")
            #expect(limited["resetsAt"]?.stringValue != nil)
            #expect(error.data?["reason"]?.stringValue == "turn_failed") // the engine's own data is kept
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(app.notifications("agneta/rateLimited").first?["sessionId"]?.stringValue == session)
        #expect(
            try stack.records(session).contains { $0["kind"]?.stringValue == "rate-limited" && $0["resetsAt"] != .null }
        )
    }

    @Test func pausingDuringAnOpeningReplyPreventsPublication() async throws {
        let stack = try await Stack.start(port: 47685)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Pause during open")
        let source = try await stack.session(app, account: "brokered", tools: "workspace")
        _ = try await app.request("session/close", ["sessionId": .string(source)])
        let params: JSONValue = ["sessionId": .string(source), "mcpServers": []]
        await stack.engines.exporting(true)
        await stack.engines.beforeOpeningReply { [weak router = stack.router] in
            await router?.setPaused("brokered", true)
        }
        for method in ["session/new", "session/load", "agneta/fork"] {
            await stack.router.setPaused("brokered", false)
            do {
                if method == "session/new" {
                    _ = try await stack.session(app, account: "brokered")
                } else {
                    _ = try await app.request(method, params)
                }
                Issue.record("\(method) finished opening after Pause")
            } catch let error as RPCError {
                #expect(error.code == -32013)
                #expect(error.data?["agneta"]?["paused"] == "brokered")
            }
            #expect(await stack.router.infos.isEmpty)
            #expect(await stack.router.sessions.isEmpty)
        }
        let opened = await stack.engines.opened
        #expect(await stack.engines.released == opened)
        #expect(await stack.engines.closeRequests == 4) // the original and all three refused sessions
    }

    /// Pausing starts nothing new on the account: no session opens by any path, no turn begins, and a turn waiting
    /// in the queue is refused. The turn already running finishes, and idle sessions stay open for later.
    @Test func aPausedAccountStartsNothingNew() async throws {
        let stack = try await Stack.start(port: 47449, concurrency: .init(global: 8, perAccount: 1, queue: 32))
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Paused")
        let running = try await stack.session(app, account: "brokered")
        let idle = try await stack.session(app, account: "brokered")
        let closed = try await stack.session(app, account: "brokered")
        _ = try await app.request("session/close", ["sessionId": .string(closed)])
        let turn = Task { try await app.prompt(running, "stubborn") }
        try await Task.sleep(for: .milliseconds(200))
        let queued = Task { try await app.prompt(idle, "hello") }
        try await Task.sleep(for: .milliseconds(200))
        await stack.router.setPaused("brokered", true)

        let initialize = try await app.request(
            "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(app.token ?? "")]]])
        let listed = initialize["_meta"]?["agneta"]?["access"]?["providers"]?.arrayValue?.first {
            $0["id"]?.stringValue == "brokered"
        }
        #expect(listed?["paused"]?.boolValue == true)
        func expectPaused(_ what: String, _ work: () async throws -> Void) async {
            do {
                try await work()
                Issue.record("\(what) went ahead on a paused account")
            } catch let error as RPCError {
                #expect(
                    error.code == -32013 && error.data?["agneta"]?["paused"]?.stringValue == "brokered",
                    "\(what): \(error.message)")
            } catch {
                Issue.record("\(what): \(error)")
            }
        }
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        await expectPaused("the queued turn") { _ = try await queued.value }
        await expectPaused("a new turn") { _ = try await app.prompt(idle, "hello") }
        await expectPaused("a new session") { _ = try await stack.session(app, account: "brokered") }
        await expectPaused("a load") {
            _ = try await app.request("session/load", ["sessionId": .string(closed), "cwd": cwd, "mcpServers": []])
        }
        await expectPaused("a fork") {
            _ = try await app.request("agneta/fork", ["sessionId": .string(closed), "mcpServers": []])
        }
        #expect(try await turn.value["stopReason"]?.stringValue == "end_turn")
        #expect(try stack.records(idle).contains { $0["event"]?.stringValue == "queue-paused" })

        await stack.router.setPaused("brokered", false)
        #expect(try await app.prompt(idle, "hello")["stopReason"]?.stringValue == "end_turn")
        _ = try await stack.session(app, account: "brokered")
    }

    /// A saved task continues on the engine that saved it, in a format that engine still reads. When its provider's
    /// engine changes, it still resumes there; when that engine stores sessions differently now, load and fork are
    /// refused, naming the engine that saved it.
    @Test func aTaskContinuesOnlyOnTheEngineThatSavedIt() async throws {
        let stack = try await Stack.start(port: 47615)
        defer { stack.stop() }
        await stack.router.setCatalog(EngineCatalog(ready: [PlainAdapter(), Self.opencode]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Mover")
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        let params: JSONValue = [
            "sessionId": .string(session),
            "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": []
        ]
        // The provider's default is now OpenCode: the task still resumes, on the engine that saved it.
        await stack.router.setCatalog(
            EngineCatalog(
                ready: [PlainAdapter(), Self.opencode], defaults: ProviderEngines(selected: [.openAIKey: "opencode"])))
        #expect(try await app.request("session/load", params)["_meta"]?["agneta"]?["resumed"]?.boolValue == true)
        #expect(await stack.engines.askedEngines.last == "goose")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        // That engine stores sessions differently now: refused, naming it.
        await stack.router.setCatalog(EngineCatalog(ready: [PlainAdapter(stateFormat: "plain/2"), Self.opencode]))
        for method in ["session/load", "agneta/fork"] {
            do {
                _ = try await app.request(method, params)
                Issue.record("\(method) went ahead on plain/2")
            } catch let error as RPCError {
                #expect(
                    error.code == RPCError.invalidParams
                        && error.data?["agneta"]?["stateChanged"]?["saved"]?.stringValue == "plain/1",
                    "\(method): \(error.message)")
            }
        }
        await stack.router.setCatalog(EngineCatalog(ready: [PlainAdapter(), Self.opencode]))
        #expect(try await app.request("session/load", params)["_meta"]?["agneta"]?["resumed"]?.boolValue == true)
    }

    /// An app Agneta can't verify is sent a code before the user is asked, and the approval sees the same one.
    @Test func unverifiedAppsGetTheCodeTheUserCompares() async throws {
        let stack = try await Stack.start(port: 47450)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Coded")
        let sent = app.notifications("agneta/pairingCode").first?["code"]?.stringValue
        if let sent {
            #expect(sent.count == 6 && sent.allSatisfy(\.isNumber))
            #expect(PairingCodes.shared.all.contains(sent))
        } else {
            // A verified test runner gets no code, and the approval none either.
            #expect(PairingCodes.shared.all.contains(nil))
        }
    }

    /// Features are per engine: a session says what its engine can do, and asking for more is a clear error.
    @Test func sessionsAdvertiseTheirEnginesFeatures() async throws {
        let stack = try await Stack.start(port: 47440)
        defer { stack.stop() }
        // The Claude plan ("native") runs on a plain engine standing in for Claude Code; the API key on Goose.
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, PlainAdapter(id: "claude-code")]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Features")
        let initialize = try await app.request(
            "initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(app.token ?? "")]]])
        let access = initialize["_meta"]?["agneta"]?["access"]
        let listed = access?["engines"]?.arrayValue?.first { $0["id"]?.stringValue == "claude-code" }
        #expect(
            listed?["capabilities"]?["engine"]?.stringValue == "claude-code"
                && listed?["capabilities"]?["steer"]?.boolValue == false)

        let rich = try await app.request(
            "session/new",
            [
                "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": [],
                "_meta": ["agneta": ["account": "brokered"]]
            ])
        #expect(rich["_meta"]?["agneta"]?["capabilities"]?["steer"]?.boolValue == true)
        let plain = try await app.request(
            "session/new",
            [
                "cwd": .string(stack.root.appending(path: "work").path(percentEncoded: false)), "mcpServers": [],
                "_meta": ["agneta": ["account": "native"], "agneta/instructions": ["text": "set at launch"]]
            ])
        let session = try #require(plain["sessionId"]?.stringValue)
        #expect(plain["_meta"]?["agneta"]?["capabilities"]?["fork"]?.boolValue == false)
        for (method, params) in [
            ("agneta/steer", ["prompt": [["type": "text", "text": "x"]]]), ("agneta/instructions/set", ["text": "new"]),
            ("agneta/fork", ["mcpServers": []])
        ] as [(String, JSONValue)] {
            do {
                _ = try await app.request(method, params.setting("sessionId", to: .string(session)))
                Issue.record("\(method) should be refused")
            } catch let error as RPCError {
                #expect(error.code == -32014, "\(method)")
                #expect(error.message.hasPrefix("Plain can't"), "\(method)")
            }
        }
        // The plain engine's instructions went in at launch, not as a request.
        #expect(await stack.engines.instructions.isEmpty)
    }

    /// An engine's "sign in first" becomes Agneta's: the app learns which account, in words and in data.
    @Test func engineSignInErrorsPointToAgneta() async throws {
        #expect(Router.isAuthRequired(RPCError(code: -32000, message: "Authentication required")))
        #expect(Router.isAuthRequired(RPCError(code: -32603, message: "You are not logged in. Please log in.")))
        #expect(!Router.isAuthRequired(RPCError(code: -32603, message: "The engine stopped")))
        let stack = try await Stack.start(port: 47439)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Signed out")
        let session = try await stack.session(app, account: "brokered")
        do {
            _ = try await app.prompt(session, "auth")
            Issue.record("expected the turn to fail")
        } catch let error as RPCError {
            #expect(error.data?["agneta"]?["needsSignIn"]?.stringValue == "brokered")
            #expect(error.message == "API needs you to sign in again in Agneta")
        }
        // The next turn is unaffected once the engine is happy again.
        #expect(try await app.prompt(session, "hello")["stopReason"]?.stringValue == "end_turn")
    }

    /// An app reaches only Agneta's methods. An engine's own method (here Goose's steering, which the fake
    /// engine answers) is refused before it reaches the engine, and so is any notification but cancel:
    /// engine methods would bypass the checks made when the session started.
    @Test func enginesOwnMethodsAreRefused() async throws {
        let stack = try await Stack.start(port: 47601)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Reacher")
        let session = try await stack.session(app, account: "brokered")
        for method in [
            "_goose/unstable/session/steer", "_goose/unstable/session/extensions/add", "session/list", "session/fork"
        ] {
            do {
                _ = try await app.request(method, ["sessionId": .string(session), "prompt": [], "mcpServers": []])
                Issue.record("\(method) reached the engine")
            } catch let error as RPCError {
                #expect(error.code == RPCError.methodNotFound && error.message.hasPrefix("Agneta"), "\(method)")
            }
        }
        #expect(await stack.engines.steers.isEmpty)
        app.notify("session/update", ["sessionId": .string(session), "update": ["sessionUpdate": "plan"]])
        app.notify("_goose/unstable/anything", ["sessionId": .string(session)])
        app.notify("session/cancel", ["sessionId": .string(session)])
        try await Task.sleep(for: .milliseconds(200))
        #expect(await stack.engines.notifications == ["session/cancel"])
        // Agneta's own steering still reaches the engine through its adapter.
        let turn = Task { try await app.prompt(session, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        _ = try await app.request(
            "agneta/steer", ["sessionId": .string(session), "prompt": [["type": "text", "text": "go on"]]])
        _ = try await turn.value
        #expect(await stack.engines.steers.count == 1)
    }

    /// Remove Access ends the app's sessions and closes its connection: nothing more runs on it, and its
    /// token no longer pairs a new connection.
    @Test func removingAccessCutsOffTheConnectedApp() async throws {
        let stack = try await Stack.start(port: 47602)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Revoked")
        let session = try await stack.session(app, account: "brokered")
        let grant = try #require(try await stack.meta(session)["app"]?["grant"]?.stringValue)
        await stack.router.revoke(grant: grant)
        await #expect(throws: (any Error).self) { _ = try await stack.session(app, account: "brokered") }
        await #expect(throws: (any Error).self) { _ = try await app.prompt(session, "hello") }
        // The token is gone too: a new connection can't initialize with it.
        let again = AppClient(port: stack.port)
        defer { again.close() }
        do {
            _ = try await again.request(
                "initialize",
                [
                    "protocolVersion": 1, "clientCapabilities": [:],
                    "_meta": ["agneta": ["token": .string(try #require(app.token))]]
                ])
            Issue.record("a removed token initialized")
        } catch let error as RPCError {
            #expect(error.code == -32001)
        }
    }

    @Test func leaveIsAdvisoryAndOnlyForTheLastPairedConnection() async throws {
        let stack = try await Stack.start(port: 47689)
        defer { stack.stop() }
        let requests = OSAllocatedUnfairLock(initialState: 0)
        await stack.router.observe { event in
            if case .quitIfIdle = event { requests.withLock { $0 += 1 } }
        }
        let first = AppClient(port: stack.port), last = AppClient(port: stack.port)
        defer { first.close(); last.close() }
        await #expect(throws: RPCError.self) {
            _ = try await first.request("agneta/leave", ["ifIdle": "quit"])
        }
        try await first.pairAndInitialize("First")
        try await last.pairAndInitialize("Last")
        await #expect(throws: RPCError.self) {
            _ = try await first.request("agneta/leave", ["ifIdle": "force"])
        }
        _ = try await first.request("agneta/leave", ["ifIdle": "quit"])
        first.close()
        for _ in 0..<200 {
            if await stack.router.apps.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await stack.router.apps.count == 1)
        _ = try await last.request("agneta/leave", ["ifIdle": "quit"])
        #expect(requests.withLock { $0 } == 0)
        last.close()
        for _ in 0..<200 {
            if requests.withLock({ $0 }) > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(requests.withLock { $0 } == 1)
    }

    @Test func ordinaryDepartureDuringAnotherAppsCleanupDoesNotQuit() async throws {
        let stack = try await Stack.start(port: 47688)
        defer { stack.stop() }
        let requests = OSAllocatedUnfairLock(initialState: 0)
        await stack.router.observe { event in
            if case .quitIfIdle = event { requests.withLock { $0 += 1 } }
        }
        let first = AppClient(port: stack.port), last = AppClient(port: stack.port)
        defer { first.close(); last.close() }
        try await first.pairAndInitialize("First")
        try await last.pairAndInitialize("Last")
        _ = try await stack.session(first, account: "brokered")
        await stack.engines.closing(.hang)
        _ = try await first.request("agneta/leave", ["ifIdle": "quit"])
        first.close()
        for _ in 0..<200 {
            if await stack.engines.closeRequests > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await stack.engines.closeRequests > 0)
        last.close()
        for _ in 0..<200 {
            if await stack.router.apps.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await stack.router.apps.isEmpty)
        await stack.engines.crash()
        // The last session disappears before cleanup finishes and the router decides whether to request a quit.
        for _ in 0..<800 {
            if stack.completed.withLock({ $0 }) == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(stack.completed.withLock { $0 } == 2)
        #expect(await stack.router.sessions.isEmpty)
        #expect(requests.withLock { $0 } == 0)
    }

    /// Reset's shutdown closes every app connection, paired or not, and the router answers nothing more.
    @Test func shutdownClosesEveryConnection() async throws {
        let stack = try await Stack.start(port: 47603)
        defer { stack.stop() }
        let paired = AppClient(port: stack.port)
        defer { paired.close() }
        try await paired.pairAndInitialize("Paired")
        _ = try await stack.session(paired, account: "brokered")
        let unpaired = AppClient(port: stack.port)
        defer { unpaired.close() }
        await #expect(throws: (any Error).self) {
            _ = try await unpaired.request("session/new", ["cwd": "/tmp", "mcpServers": []])
        } // not paired: refused, still connected
        await stack.router.shutdown()
        await #expect(throws: (any Error).self) { _ = try await stack.session(paired, account: "brokered") }
        await #expect(throws: (any Error).self) { _ = try await unpaired.request("agneta/pair", ["name": "Late"]) }
        let late = AppClient(port: stack.port)
        defer { late.close() }
        await #expect(throws: (any Error).self) { _ = try await late.request("agneta/pair", ["name": "Later"]) }
    }

    /// Runs `work`, giving up after `seconds`: true if it finished in time.
    static func within(_ seconds: Double, _ work: @escaping @Sendable () async -> Void) async -> Bool {
        let once = OnceFlag()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            Task {
                await work(); if once.take() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds)); if once.take() { continuation.resume(returning: false) }
            }
        }
    }

    /// Close ends the session whatever the engine does: answers with an error, or never answers.
    @Test func closeEndsTheSessionEvenWhenTheEngineFailsOrHangs() async throws {
        let stack = try await Stack.start(port: 47604)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Closer")
        for mode in [FakeEngines.Close.fail, .hang] {
            await stack.engines.closing(mode)
            let session = try await stack.session(app, account: "brokered")
            let started = ContinuousClock.now
            _ = try await app.request("session/close", ["sessionId": .string(session)])
            #expect(ContinuousClock.now - started < .seconds(8), "\(mode)")
            do {
                _ = try await app.prompt(session, "hello")
                Issue.record("the session outlived close (\(mode))")
            } catch let error as RPCError {
                #expect(error.code == RPCError.invalidParams)
            }
        }
    }

    /// Stop and a disconnect finish within the bound even when the engine has stopped reading.
    @Test func stopAndDisconnectAreBoundedWithAWedgedEngine() async throws {
        let stack = try await Stack.start(port: 47605)
        defer { stack.stop() }
        let ended = Recorder()
        await stack.router.observe { event in if case .sessionEnded(let id, _) = event { ended.add(id) } }
        let app = AppClient(port: stack.port)
        try await app.pairAndInitialize("Wedged")
        let stopped = try await stack.session(app, account: "brokered", tools: "workspace")
        let dropped = try await stack.session(app, account: "brokered", tools: "workspace")
        await stack.engines.wedge()
        let router = stack.router
        #expect(await Self.within(8) { await router.stop(stopped) }, "Stop waited on a wedged engine")
        app.close()
        for _ in 0..<80 where !ended.all.contains(dropped) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(ended.all.contains(stopped) && ended.all.contains(dropped), "a disconnect waited on a wedged engine")
    }

    /// Removing an app's access stops all its sessions about as fast as one: each waits on its engine at once, not one
    /// after another (four stuck engines took four waits, 20 s, while every race these stops guard against stayed
    /// open).
    @Test func manyStuckSessionsStopTogether() async throws {
        let stack = try await Stack.start(port: 47908)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Many")
        for _ in 0..<4 { _ = try await stack.session(app, account: "brokered", tools: "workspace") }
        await stack.engines.wedge()
        let grant = try #require(await stack.router.tokens.values.first { $0.app == "Many" }?.id)
        let router = stack.router
        #expect(await Self.within(9) { await router.revoke(grant: grant) }, "the stops waited one after another")
        #expect(await stack.router.sessions.isEmpty)
    }

    /// A load cut short (here by the app disconnecting while the engine replays) leaves no task behind: nothing
    /// announces it as started after it ended.
    @Test func aLoadCutShortLeavesNoTask() async throws {
        let stack = try await Stack.start(port: 47606)
        defer { stack.stop() }
        let events = Recorder()
        await stack.router.observe { event in
            switch event {
            case .sessionStarted(let info): events.add("started \(info.id)")
            case .sessionEnded(let id, _): events.add("ended \(id)")
            default: break
            }
        }
        let app = AppClient(port: stack.port)
        try await app.pairAndInitialize("Loader")
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        await stack.engines.loading(takes: .seconds(1))
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        let load = Task {
            try? await app.request("session/load", ["sessionId": .string(session), "cwd": cwd, "mcpServers": []])
        }
        try await Task.sleep(for: .milliseconds(300))
        app.close()
        _ = await load.value
        try await Task.sleep(for: .milliseconds(1500))
        #expect(events.all == ["started \(session)", "ended \(session)"], "\(events.all)")
    }

    /// A prompt sent while its task resumes runs on the engine already. If the resume then fails (here: the user paused
    /// the account meanwhile), the session is taken back, and the prompt's turn must go with it: otherwise the account
    /// keeps one of its slots until Agneta restarts, and with them all gone nothing more runs on it.
    @Test func aFailedResumeLetsGoOfAPromptSentDuringIt() async throws {
        let stack = try await Stack.start(port: 47696)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Resumer")
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        await stack.engines.loading(takes: .seconds(1))
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        let load = Task {
            try? await app.request("session/load", ["sessionId": .string(session), "cwd": cwd, "mcpServers": []])
        }
        try await Task.sleep(for: .milliseconds(300))
        let early = Task { try? await app.prompt(session, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        await stack.router.setPaused("brokered", true)
        _ = await load.value
        _ = await early.value
        try await Task.sleep(for: .milliseconds(300))
        let leftover = await stack.router.runningTurns.keys.sorted()
        #expect(leftover.isEmpty, "turns still holding a slot: \(leftover)")
    }

    /// A notice and a compaction (sent by an engine only to a client that declared it shows them: Agneta declares both
    /// to every engine) reach an app that declared them as they are, and an app that didn't as the engine's own
    /// fallback: the notice a line of the reply, the compaction a "think" tool call, its summary not at all.
    @Test func noticesAndCompactionsAsEachAppShowsThem() async throws {
        #expect(SessionPresentation.engineCapabilities["session"]?["compaction"]?.objectValue == [:])
        #expect(SessionPresentation.engineCapabilities["session"]?["notices"]?.objectValue == [:])
        let stack = try await Stack.start(port: 47714)
        defer { stack.stop() }
        let typed = AppClient(port: stack.port)
        defer { typed.close() }
        try await typed.pairAndInitialize(
            "Typed", capabilities: ["session": ["compaction": [:], "notices": [:]]])
        let plain = AppClient(port: stack.port)
        defer { plain.close() }
        try await plain.pairAndInitialize("Plain")
        let a = try await stack.session(typed, account: "brokered")
        let b = try await stack.session(plain, account: "brokered")
        _ = try await typed.prompt(a, "health")
        _ = try await plain.prompt(b, "health")
        try await Task.sleep(for: .milliseconds(200))
        func kinds(_ updates: [JSONValue]) -> [String] {
            updates.compactMap { $0["sessionUpdate"]?.stringValue }.filter {
                !["available_commands_update", "usage_update", "agent_message_chunk"].contains($0)
            }
        }
        #expect(
            kinds(typed.updates(a))
                == ["notice", "compaction_update", "compaction_summary_chunk", "compaction_update"])
        let shown = plain.updates(b)
        #expect(kinds(shown) == ["tool_call", "tool_call_update"])
        let call = try #require(shown.first { $0["sessionUpdate"]?.stringValue == "tool_call" })
        #expect(call["title"]?.stringValue == "Compact conversation" && call["kind"]?.stringValue == "think")
        #expect(call["toolCallId"]?.stringValue == "c1" && call["status"]?.stringValue == "in_progress")
        #expect(shown.last { $0["sessionUpdate"]?.stringValue == "tool_call_update" }?["status"] == "completed")
        let said = shown.compactMap {
            $0["sessionUpdate"]?.stringValue == "agent_message_chunk" ? $0["content"]?["text"]?.stringValue : nil
        }
        #expect(said.contains("Model rerouted: Switched to a smaller model.\n\n"))
    }

    /// A resumed task's stream holds only what its new turns do. The engine replays the loaded conversation's history
    /// (here 3 tool calls with their results, and a message) before it answers `session/load`: the app still gets
    /// that as `session/update`s before the result (ACP's replay), but neither the trace nor its live delivery
    /// records it as the resumed turn's events, so a turn that runs no tool shows no tool call or result.
    @Test func aResumedTaskStreamsOnlyItsNewTurns() async throws {
        let stack = try await Stack.start(port: 47628)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Resumer")
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.prompt(session, "hello")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        let calls = 3
        var history: [JSONValue] = [
            ["sessionUpdate": "user_message_chunk", "content": ["type": "text", "text": "measure it"]]
        ]
        for n in 1...calls {
            history.append([
                "sessionUpdate": "tool_call", "toolCallId": .string("old-\(n)"), "title": "app: echo",
                "kind": "other", "status": "pending", "rawInput": ["n": .int(Int64(n))]
            ])
            history.append([
                "sessionUpdate": "tool_call_update", "toolCallId": .string("old-\(n)"), "status": "completed",
                "rawOutput": ["text": "done"],
                "content": [["type": "content", "content": ["type": "text", "text": "done"]]]
            ])
        }
        history.append(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "measured"]])
        await stack.engines.replaying(history)
        let replayedBefore = app.updates(session).count

        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        _ = try await app.request(
            "session/load",
            ["sessionId": .string(session), "cwd": cwd, "mcpServers": [], "_meta": ["agneta/trace": ["live": true]]])
        // ACP's replay still reaches the app, before the load's result, for a client that shows the history.
        #expect(app.updates(session).count - replayedBefore == history.count)
        let answer = try await app.prompt(session, "hello")
        #expect(answer["stopReason"]?.stringValue == "end_turn")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        try await Task.sleep(for: .milliseconds(400))

        func toolEvents(_ records: [JSONValue]) -> [JSONValue] {
            records.filter {
                $0["type"]?.stringValue == "event"
                    && ["tool-call", "tool-input", "tool-result"].contains($0["kind"]?.stringValue ?? "")
            }
        }
        let live = app.traceRecords(session)
        #expect(live.contains { $0["kind"]?.stringValue == "text-delta" && $0["delta"]?.stringValue == "hi" })
        #expect(toolEvents(live).isEmpty, "the live trace replayed \(toolEvents(live).count) tool events")
        #expect(!live.contains { $0["delta"]?.stringValue == "measured" }, "the live trace replayed a message")
        let resumed = try stack.records(session).drop { $0["event"]?.stringValue != "resumed" }
        #expect(!resumed.isEmpty)
        #expect(toolEvents(Array(resumed)).isEmpty, "the trace recorded the replay as the resumed turn's events")
        // The raw frames still show what the engine sent.
        #expect(resumed.contains { $0["msg"]?["params"]?["update"]?["toolCallId"]?.stringValue == "old-1" })
    }

    /// A prompt sent while the task resumes runs on the engine already: its turn is the task's own work, traced as it
    /// happens, though the engine hasn't answered the load yet. The replay sent before it still isn't.
    @Test func aPromptDuringAResumeIsTracedAndTheReplayIsnt() async throws {
        let stack = try await Stack.start(port: 47620)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Eager")
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        await stack.engines.replaying([
            ["sessionUpdate": "tool_call", "toolCallId": "old-1", "title": "app: echo", "status": "pending"],
            ["sessionUpdate": "tool_call_update", "toolCallId": "old-1", "status": "completed"],
            ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "measured"]]
        ])
        await stack.engines.loading(takes: .seconds(1))
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        let load = Task {
            try await app.request(
                "session/load",
                [
                    "sessionId": .string(session), "cwd": cwd, "mcpServers": [],
                    "_meta": ["agneta/trace": ["live": true]]
                ])
        }
        try await Task.sleep(for: .milliseconds(300))
        let answer = try await app.prompt(session, "hello")
        #expect(answer["stopReason"]?.stringValue == "end_turn")
        _ = try await load.value
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        try await Task.sleep(for: .milliseconds(400))

        for records in [app.traceRecords(session), try stack.records(session)] {
            let events = records.filter { $0["type"]?.stringValue == "event" }
            #expect(events.contains { $0["kind"]?.stringValue == "text-delta" && $0["delta"]?.stringValue == "hi" })
            #expect(!events.contains { $0["delta"]?.stringValue == "measured" })
            #expect(!events.contains { $0["engineCall"]?.stringValue == "old-1" })
        }
    }

    /// A prompt that outlives its session (closed, then reopened under the same id) doesn't free the new
    /// session's turn slot when it finally returns.
    @Test func aStalePromptDoesntFreeTheReopenedSessionsTurn() async throws {
        let stack = try await Stack.start(port: 47607)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Reopener")
        let session = try await stack.session(app, account: "brokered")
        let stale = Task { try? await app.prompt(session, "stubborn") }
        try await Task.sleep(for: .milliseconds(200))
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        _ = try await app.request("session/load", ["sessionId": .string(session), "cwd": cwd, "mcpServers": []])
        let running = Task { try await app.prompt(session, "slow") }
        _ = await stale.value
        try await Task.sleep(for: .milliseconds(100))
        do {
            _ = try await app.prompt(session, "hello")
            Issue.record("the stale prompt freed the running turn's slot")
        } catch let error as RPCError {
            #expect(error.code == -32011)
        }
        _ = try await app.request(
            "agneta/steer", ["sessionId": .string(session), "prompt": [["type": "text", "text": "done"]]])
        _ = try await running.value
    }

    /// An engine that exits on its own ends its sessions: the app hears why, and the session is gone rather than
    /// failing every later prompt.
    @Test func aDeadEngineEndsItsSessions() async throws {
        let stack = try await Stack.start(port: 47608)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Crashed")
        let session = try await stack.session(app, account: "brokered")
        await stack.engines.crash()
        for _ in 0..<40 where app.notifications("agneta/sessionStopped").isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let stopped = app.notifications("agneta/sessionStopped")
        #expect(
            stopped.count == 1 && stopped.first?["stoppedBy"]?.stringValue == "engine"
                && stopped.first?["sessionId"]?.stringValue == session)
        do {
            _ = try await app.prompt(session, "hello")
            Issue.record("the session outlived its engine")
        } catch let error as RPCError {
            #expect(error.code == RPCError.invalidParams)
        }
    }

    /// An app that goes away while the user is still deciding withdraws its request, so the approval window
    /// stops asking about it.
    @Test func aDisconnectWithdrawsAWaitingPairingRequest() async throws {
        let asked = Recorder()
        let stack = try await Stack.start(
            port: 47609,
            approve: { request in
                asked.add(request.id.uuidString)
                try? await Task.sleep(for: .seconds(3600)) // the user never answers
                return nil
            })
        defer { stack.stop() }
        let withdrawn = Recorder()
        await stack.router.observe { event in if case .pairingWithdrawn(let id) = event { withdrawn.add(id.uuidString) }
        }
        let app = AppClient(port: stack.port)
        let pairing = Task { try? await app.request("agneta/pair", ["name": "Impatient"]) }
        for _ in 0..<40 where asked.all.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        app.close()
        _ = await pairing.value
        for _ in 0..<40 where withdrawn.all.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        #expect(asked.all.count == 1 && withdrawn.all == asked.all)
    }

    /// While the user connects a provider from the approval window, the request outlasts the time an unpaired connection
    /// gets, and its app hears how much longer it waits (`agneta/pairingWait`), so it doesn't give up meanwhile.
    @Test func aPairingRequestTheUserIsBusyWithWaitsOn() async throws {
        let asked = Recorder()
        let stack = try await Stack.start(
            port: 47911, concurrency: .init(unpairedFor: .milliseconds(300)),
            approve: { request in
                asked.add(request.id.uuidString)
                try? await Task.sleep(for: .milliseconds(1200)) // the user signs in, then allows it
                return Router.PairingAnswer(accounts: ["brokered"], remember: false)
            })
        defer { stack.stop() }
        let app = AppClient(port: stack.port), other = AppClient(port: stack.port)
        defer { app.close(); other.close() }
        let pairing = Task { try await app.request("agneta/pair", ["name": "Patient"]) }
        for _ in 0..<40 where asked.all.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        let request = try #require(UUID(uuidString: asked.all.first ?? ""))
        let bystander = Task { try? await other.request("agneta/pair", ["name": "Bystander"]) }
        for _ in 0..<40 where asked.all.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        await stack.router.pairingWaits(request, seconds: 300)
        let paired = try await pairing.value
        #expect(paired["token"]?.stringValue != nil, "closed while the user was still deciding")
        _ = await bystander.value
        let heard = app.notifications("agneta/pairingWait") + other.notifications("agneta/pairingWait")
        #expect(heard == [["seconds": 300]], "\(heard)")
    }

    /// Reading who is on the other end of a connection (every process's sockets, then a signature) takes a while, and
    /// runs off the router: another app is answered meanwhile.
    @Test func readingAnAppsIdentityHoldsUpNoOneElse() async throws {
        let stack = try await Stack.start(
            port: 47912, approve: { _ in Router.PairingAnswer(accounts: ["brokered"], remember: false) },
            identity: { port, serverPort in
                Thread.sleep(forTimeInterval: 1)
                return PeerIdentity.forLoopbackPort(port, serverPort: serverPort)
            })
        defer { stack.stop() }
        let slow = AppClient(port: stack.port), other = AppClient(port: stack.port)
        defer { slow.close(); other.close() }
        async let paired = slow.request("agneta/pair", ["name": "Slow"])
        try await Task.sleep(for: .milliseconds(200))
        let started = ContinuousClock.now
        _ = try await other.request("agneta/catalog", [:])
        let took = ContinuousClock.now - started
        #expect(took < .milliseconds(500), "another app waited \(took) for an identity check")
        #expect(try await paired["token"]?.stringValue != nil)
    }

    /// An app's build caches go with its access: when the user removes it, and when an Allow Once connection ends.
    @Test func buildCachesGoWithTheirGrant() async throws {
        let stack = try await Stack.start(
            port: 47913, appWorkspaces: true,
            approve: { request in Router.PairingAnswer(accounts: ["brokered"], remember: request.app != "Once") })
        defer { stack.stop() }
        let context = await stack.router.context
        func caches(of grant: String) throws -> URL {
            let folder = Router.buildCaches(of: grant, in: context)
            try FileManager.default.createDirectory(
                at: folder.appending(path: "npm"), withIntermediateDirectories: true)
            try Data("cached".utf8).write(to: folder.appending(path: "npm/package.tgz"))
            return folder
        }
        func gone(_ folder: URL) async throws -> Bool {
            for _ in 0..<40 where FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) {
                try await Task.sleep(for: .milliseconds(25))
            }
            return !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false))
        }
        // Always Allow, then Remove Access.
        let kept = AppClient(port: stack.port)
        defer { kept.close() }
        try await kept.pairAndInitialize("Kept")
        let grant = try #require(await stack.router.tokens.values.first { $0.app == "Kept" }?.id)
        let keptCaches = try caches(of: grant)
        let other = try caches(of: "another-app")
        await stack.router.revoke(grant: grant)
        #expect(try await gone(keptCaches), "Remove Access left the app's build caches")

        // Allow Once: they go when its connection does.
        let once = AppClient(port: stack.port)
        let paired = try await once.request("agneta/pair", ["name": "Once"])
        let token = try #require(paired["token"]?.stringValue)
        _ = try await once.request("initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(token)]]])
        let onceGrant = try #require(await stack.router.tokens.values.first { $0.app == "Once" }?.id)
        let onceCaches = try caches(of: onceGrant)
        once.close()
        #expect(try await gone(onceCaches), "an Allow Once connection's build caches outlived it")
        #expect(FileManager.default.fileExists(atPath: other.path(percentEncoded: false)), "another app's went too")
    }

    @Test func verifiedPairingIsExclusiveThroughCommitPerSigningIdentity() async throws {
        let asked = Recorder(), saving = Recorder(), teams = Recorder()
        let (resume, gate) = AsyncStream<Void>.makeStream()
        let stack = try await Stack.start(
            port: 47999,
            commit: { _, grant, _ in
                if grant.app == "First" {
                    saving.add(grant.app)
                    for await _ in resume {}
                }
            },
            approve: { request in
                asked.add("\(request.app):\(request.replaces)")
                return Router.PairingAnswer(accounts: ["brokered"], remember: true)
            },
            identity: { _, _ in
                PeerIdentity(
                    pid: 1, path: nil, identifier: "com.example.app", team: teams.all.last ?? "TEAM1",
                    valid: true, trusted: true)
            })
        defer { stack.stop() }
        let app = AppClient(port: stack.port), other = AppClient(port: stack.port)
        defer { app.close(); other.close() }
        async let first = app.request("agneta/pair", ["name": "First"])
        defer { gate.finish() }
        for _ in 0..<500 where saving.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!saving.all.isEmpty)
        do {
            _ = try await other.request("agneta/pair", ["name": "Renamed"])
            Issue.record("Two first-time approvals for one signing identity")
        } catch let error as RPCError {
            #expect(error.code == RPCError.invalidRequest)
        }
        teams.add("TEAM2")
        _ = try await other.request("agneta/pair", ["name": "Other"])
        gate.finish()
        _ = try await first
        teams.add("TEAM1")
        _ = try await app.request("agneta/pair", ["name": "Again"])
        #expect(asked.all == ["First:false", "Other:false", "Again:true"])
    }

    /// One pairing request waits for the user per connection: a second sent at once is refused, so a connection can't
    /// pile windows up on the user, and its disconnect withdraws the one there is. A connection that pairs Allow Once
    /// twice keeps only the second grant: the first isn't kept on, unseen, with its usage.
    @Test func aConnectionAsksToPairOnceAtATime() async throws {
        let asked = Recorder()
        let stack = try await Stack.start(
            port: 47903,
            approve: { request in
                asked.add(request.id.uuidString)
                try? await Task.sleep(for: .milliseconds(300))
                return Router.PairingAnswer(accounts: ["brokered"], remember: false)
            })
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        async let first: JSONValue? = try? app.request("agneta/pair", ["name": "Eager"])
        async let second: JSONValue? = try? app.request("agneta/pair", ["name": "Eager"])
        let answers = await [first, second].compactMap { $0 }
        #expect(asked.all.count == 1, "\(asked.all)")
        #expect(answers.count == 1)

        let again = try await app.request("agneta/pair", ["name": "Eager"])
        let later = try #require(again["token"]?.stringValue)
        let once = await stack.router.tokens.values.filter { !$0.remembered }.count
        #expect(once == 1, "the earlier Allow Once grant was kept: \(once) held")
        _ = try await app.request("initialize", ["protocolVersion": 1, "_meta": ["agneta": ["token": .string(later)]]])
    }

    /// A prompt while one runs is refused, not run alongside.
    @Test func aSecondPromptWhileATurnRunsIsRefused() async throws {
        let stack = try await Stack.start(port: 47438)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Busy")
        let session = try await stack.session(app, account: "brokered")
        let first = Task { try await app.prompt(session, "slow") }
        try await Task.sleep(for: .milliseconds(200))
        do {
            _ = try await app.prompt(session, "hello")
            Issue.record("a second prompt ran alongside")
        } catch let error as RPCError {
            #expect(error.code == -32011)
        }
        _ = try await app.request(
            "agneta/steer", ["sessionId": .string(session), "prompt": [["type": "text", "text": "finish"]]])
        #expect(try await first.value["stopReason"]?.stringValue == "end_turn")
        #expect(try await app.prompt(session, "hello")["stopReason"]?.stringValue == "end_turn")
    }

    /// `agneta/appTools` reaches the engine as its own configuration (Claude Code: tool search off, no ToolSearch) and
    /// is reported in the reply; a load or fork that sends none keeps the original's, and a fork's own load keeps the
    /// fork's. Without it nothing changes, and anything but `{"load": "always" | "engine"}` is refused.
    @Test func appToolsLoadUpFrontWhenAsked() async throws {
        let stack = try await Stack.start(port: 47640)
        defer { stack.stop() }
        await stack.engines.exporting(true)
        let claude = ClaudeCodeAdapter(
            executable: URL(filePath: "/usr/bin/false"),
            cli: InstalledCLI(path: URL(filePath: "/usr/bin/false"), version: "2", source: "path"))
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, claude]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Tools")
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        let always: JSONValue = ["load": "always"]
        func open(_ account: String, _ appTools: JSONValue?) async throws -> JSONValue {
            var meta: JSONValue = [
                SessionPolicy.key: ["tools": "app-only", "approval": "never-ask"],
                "agneta": ["account": .string(account)]
            ]
            if let appTools { meta = meta.setting(AppToolsLoad.key, to: appTools) }
            return try await app.request("session/new", ["cwd": cwd, "mcpServers": [], "_meta": meta])
        }
        func lastOptions() async -> JSONValue? {
            await stack.engines.opening.last?.params["_meta"]?["claudeCode"]?["options"]
        }

        // Claude Code's own behaviour unless asked: deferred behind ToolSearch.
        let plain = try await open("native", nil)
        #expect(plain["_meta"]?["agneta"]?["appTools"] == ["load": "engine", "upfront": false])
        var options = await lastOptions()
        #expect(options?["tools"] == ["ToolSearch"] && options?["env"] == nil)

        // Asked for: tool search off, ToolSearch gone, and the same on a load that sends no `_meta`.
        let upfront = try await open("native", always)
        let session = try #require(upfront["sessionId"]?.stringValue)
        #expect(upfront["_meta"]?["agneta"]?["appTools"] == ["load": "always", "upfront": true])
        options = await lastOptions()
        #expect(options?["tools"] == [] && options?["env"] == ["ENABLE_TOOL_SEARCH": "false"])
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        let loaded = try await app.request(
            "session/load", ["sessionId": .string(session), "cwd": cwd, "mcpServers": []])
        #expect(loaded["_meta"]?["agneta"]?["appTools"]?["load"] == "always")
        #expect(await stack.engines.opening.last?.method == "session/load")
        #expect(await lastOptions()?["env"] == ["ENABLE_TOOL_SEARCH": "false"])
        // A load's own `_meta` wins, and an explicit null is the engine's default.
        for value: JSONValue in [["load": "engine"], .null] {
            _ = try await app.request("session/close", ["sessionId": .string(session)])
            let reloaded = try await app.request(
                "session/load",
                ["sessionId": .string(session), "cwd": cwd, "mcpServers": [], "_meta": [AppToolsLoad.key: value]])
            #expect(reloaded["_meta"]?["agneta"]?["appTools"] == ["load": "engine", "upfront": false], "\(value)")
            options = await lastOptions()
            #expect(options?["tools"] == ["ToolSearch"] && options?["env"] == nil, "\(value)")
        }

        // A fork keeps the original's, and so does a later load of the fork; Goose has its tools up front anyway.
        let original = try #require(try await open("brokered", always)["sessionId"]?.stringValue)
        let fork = try await app.request("agneta/fork", ["sessionId": .string(original), "mcpServers": []])
        let forked = try #require(fork["sessionId"]?.stringValue)
        #expect(fork["_meta"]?["agneta"]?["appTools"] == ["load": "always", "upfront": true])
        #expect(await stack.engines.askedPolicies.last?.appTools == .always)
        _ = try await app.request("session/close", ["sessionId": .string(forked)])
        _ = try await app.request("session/load", ["sessionId": .string(forked), "cwd": cwd, "mcpServers": []])
        #expect(await stack.engines.askedPolicies.last?.appTools == .always)
        // Its own `_meta` wins.
        let own = try await app.request(
            "agneta/fork",
            ["sessionId": .string(original), "mcpServers": [], "_meta": [AppToolsLoad.key: ["load": "engine"]]])
        #expect(own["_meta"]?["agneta"]?["appTools"]?["load"] == "engine")

        // Refused on every path, naming the extension.
        for value: JSONValue in ["always", ["load": "sometimes"], ["load": 1], ["load": "always", "defer": false]] {
            for (method, params) in [
                ("session/new", ["cwd": cwd, "mcpServers": [], "_meta": ["agneta": ["account": "native"]]]),
                ("session/load", ["sessionId": .string(session), "cwd": cwd, "mcpServers": []]),
                ("agneta/fork", ["sessionId": .string(original), "mcpServers": []])
            ] as [(String, JSONValue)] {
                _ = try? await app.request("session/close", ["sessionId": .string(session)])
                let sent = params.setting("_meta", to: (params["_meta"] ?? [:]).setting(AppToolsLoad.key, to: value))
                do {
                    _ = try await app.request(method, sent)
                    Issue.record("\(method) took \(value)")
                } catch let error as RPCError {
                    #expect(
                        error.code == RPCError.invalidParams
                            && error.data?["agneta"]?["unenforceable"] == [.string(AppToolsLoad.key)],
                        "\(method) \(value): \(error.message)")
                }
            }
        }
    }

    /// A task's `meta` record is on disk when `session/new` replies, so a fork or load sent at once finds the task
    /// (it was written on the trace's queue, and a slow CI runner answered "Unknown session", 2026-11-21).
    @Test func aNewTasksRecordIsThereWhenItsReplyIs() async throws {
        let stack = try await Stack.start(port: 47731)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("At once")
        for _ in 0..<5 {
            let session = try await stack.session(app, account: "brokered")
            #expect(stack.traces.meta(task: session) != nil, "no meta record for \(session) when its reply came")
        }
    }

    /// `builtins` in the policy narrow the engine's own tools: Claude Code gets exactly the kept groups' tools, the reply
    /// and the trace say what the session has, and a load or fork keeps the narrowing with the policy. An engine that
    /// can't honour it (Goose without skills, Codex without edit under workspace tools) and an unknown group are refused,
    /// naming the field; without it nothing changes.
    @Test func builtinsNarrowTheEnginesOwnTools() async throws {
        let stack = try await Stack.start(port: 47730)
        defer { stack.stop() }
        let cli = InstalledCLI(path: URL(filePath: "/usr/bin/false"), version: "2", source: "path")
        let claude = ClaudeCodeAdapter(executable: URL(filePath: "/usr/bin/false"), cli: cli)
        let codex = CodexAdapter(node: URL(filePath: "/usr/bin/false"), script: URL(filePath: "/x/index.js"), cli: cli)
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, claude, codex]))
        await stack.engines.exporting(true)
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Narrow")
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        func open(_ account: String, _ builtins: JSONValue?, engine: String? = nil) async throws -> JSONValue {
            var policy: JSONValue = ["tools": "workspace", "approval": "never-ask", "sandbox": "contained"]
            if let builtins { policy = policy.setting("builtins", to: builtins) }
            var agneta: JSONValue = ["account": .string(account)]
            if let engine { agneta = agneta.setting("engine", to: .string(engine)) }
            return try await app.request(
                "session/new", ["cwd": cwd, "mcpServers": [], "_meta": [SessionPolicy.key: policy, "agneta": agneta]])
        }
        func lastOptions() async -> JSONValue? {
            await stack.engines.opening.last?.params["_meta"]?["claudeCode"]?["options"]
        }
        func refused(_ account: String, _ builtins: JSONValue, engine: String? = nil) async -> RPCError? {
            do {
                _ = try await open(account, builtins, engine: engine)
                return nil
            } catch let error as RPCError { return error } catch { return nil }
        }

        // Without it: Claude Code's contained set, reported.
        let plain = try await open("native", nil)
        #expect(plain["_meta"]?["agneta"]?["builtins"] == ["read", "edit", "execute", "subagents"])
        #expect(await lastOptions()?["tools"]?.arrayValue?.contains("Agent") == true)

        // The clean-room set: no subagents, the same on a load that sends no policy, and in the trace.
        let narrowed = try await open("native", ["read", "edit", "execute"])
        let session = try #require(narrowed["sessionId"]?.stringValue)
        #expect(narrowed["_meta"]?["agneta"]?["builtins"] == ["read", "edit", "execute"])
        #expect(
            await lastOptions()?["tools"]
                == ["Read", "Glob", "Grep", "Edit", "Write", "NotebookEdit", "ToolSearch", "Bash", "TaskStop"])
        #expect(await lastOptions()?["disallowedTools"]?.arrayValue?.contains("Agent") == true)
        let meta = try await stack.meta(session)
        #expect(meta["policy"]?["builtins"] == ["read", "edit", "execute"])
        #expect(meta["policy"]?["builtinsOffered"] == ["read", "edit", "execute"])
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        let loaded = try await app.request(
            "session/load", ["sessionId": .string(session), "cwd": cwd, "mcpServers": []])
        #expect(loaded["_meta"]?["agneta"]?["builtins"] == ["read", "edit", "execute"])
        #expect(await stack.engines.askedPolicies.last?.builtins == [.read, .edit, .execute])
        #expect(await lastOptions()?["tools"]?.arrayValue?.contains("Agent") == false)

        // A fork reads (its policy is the original's with read tools), still narrowed.
        let goose = try #require(try await open("brokered", ["read", "execute", "skills"])["sessionId"]?.stringValue)
        let fork = try await app.request("agneta/fork", ["sessionId": .string(goose), "mcpServers": []])
        #expect(fork["_meta"]?["agneta"]?["builtins"] == ["read", "execute", "skills"])
        #expect(await stack.engines.askedPolicies.last?.builtins == [.read, .execute, .skills])
        #expect(await stack.engines.askedPolicies.last?.tools == .read)

        // Refused where the engine would still offer a tool left out, and for anything but known groups.
        for (account, builtins, engine) in [
            ("brokered", ["read", "edit", "execute"] as JSONValue, nil as String?),
            ("brokered", ["read", "execute"], "codex"), ("native", ["web", "network"], nil), ("native", "read", nil)
        ] {
            let error = await refused(account, builtins, engine: engine)
            #expect(error?.code == RPCError.invalidParams, "\(builtins) on \(engine ?? account)")
            #expect(
                error?.data?["agneta"]?["unenforceable"] == ["builtins"], "\(builtins): \(error?.message ?? "taken")")
        }
        let onCodex = try await open("brokered", ["read", "edit", "execute"], engine: "codex")
        #expect(onCodex["_meta"]?["agneta"]?["builtins"] == ["read", "edit", "execute"])
    }

    /// Claude Code forks natively (`session/fork` in a fresh engine with the fork's policy), and the fork's engine gets
    /// Claude Code's options for the fork's `agneta/appTools`: the original's, or its own.
    @Test func aForkOfAClaudeCodeTaskKeepsItsAppToolsOptions() async throws {
        let stack = try await Stack.start(port: 47642)
        defer { stack.stop() }
        let claude = ClaudeCodeAdapter(
            executable: URL(filePath: "/usr/bin/false"),
            cli: InstalledCLI(path: URL(filePath: "/usr/bin/false"), version: "2", source: "path"))
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, claude]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Forks")
        let original = try await stack.session(
            app, account: "native", meta: [AppToolsLoad.key: ["load": "always"]])
        let source = try await stack.meta(original)["engine"]?["session"]
        func lastOptions() async -> JSONValue? {
            await stack.engines.opening.last?.params["_meta"]?["claudeCode"]?["options"]
        }
        let fork = try await app.request("agneta/fork", ["sessionId": .string(original), "mcpServers": []])
        #expect(await stack.engines.opening.last?.method == "session/fork")
        #expect(await stack.engines.opening.last?.params["sessionId"] == source)
        #expect(fork["_meta"]?["agneta"]?["forkOf"]?.stringValue == original)
        #expect(fork["_meta"]?["agneta"]?["capabilities"]?["fork"]?.boolValue == true)
        let id = try #require(fork["sessionId"]?.stringValue)
        #expect(id != original && id.hasPrefix("s_"))
        // A Claude plan keeps its transcripts in the account's folder: nothing to copy.
        #expect(await stack.engines.seeds.isEmpty)
        // The fork answers prompts as a task of its own.
        _ = try await app.prompt(id, "hello")
        // Claude Code reads only its own folder's transcripts: a fork elsewhere is refused, saying why.
        let elsewhere = stack.root.appending(path: "work/other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        do {
            _ = try await app.request(
                "agneta/fork",
                [
                    "sessionId": .string(original), "mcpServers": [],
                    "cwd": .string(elsewhere.path(percentEncoded: false))
                ])
            Issue.record("a fork elsewhere must be refused")
        } catch let error as RPCError {
            #expect(error.code == RPCError.invalidParams && error.message.contains("folder it worked in"))
        }
        #expect(await lastOptions()?["env"] == ["ENABLE_TOOL_SEARCH": "false"])
        #expect(await lastOptions()?["tools"]?.arrayValue?.contains("ToolSearch") == false)
        _ = try await app.request(
            "agneta/fork",
            ["sessionId": .string(original), "mcpServers": [], "_meta": [AppToolsLoad.key: ["load": "engine"]]])
        #expect(await lastOptions()?["env"] == nil)
        #expect(await lastOptions()?["tools"]?.arrayValue?.contains("ToolSearch") == true)
    }

    /// Codex forks natively too; on an OpenAI key its conversations are in the engine's own home, so the fork's fresh
    /// home starts with a copy of the source's Codex folder.
    @Test func aForkOfACodexTaskOnAKeyStartsFromACopyOfItsHome() async throws {
        let stack = try await Stack.start(port: 47643)
        defer { stack.stop() }
        let codex = CodexAdapter(
            node: URL(filePath: "/usr/bin/false"), script: URL(filePath: "/usr/bin/false"),
            cli: InstalledCLI(path: URL(filePath: "/usr/bin/false"), version: "0.166.0", source: "path"))
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, codex]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Forks")
        let original = try await stack.session(
            app, account: "brokered", tools: "read", meta: ["agneta": ["account": "brokered", "engine": "codex"]])
        let sourceKey = try await stack.meta(original)["engine"]?["key"]?.stringValue
        let fork = try await app.request("agneta/fork", ["sessionId": .string(original), "mcpServers": []])
        #expect(await stack.engines.opening.last?.method == "session/fork")
        let seeds = await stack.engines.seeds
        #expect(seeds.count == 1 && seeds.first?.from == sourceKey && seeds.first?.paths == ["codex"])
        let id = try #require(fork["sessionId"]?.stringValue)
        #expect(try await stack.meta(id)["engine"]?["key"]?.stringValue == "brokered/seeded-1")
        let records = try stack.records(id)
        #expect(records.contains { $0["event"]?.stringValue == "forked" && $0["native"]?.boolValue == true })
        #expect(await stack.engines.discarded.isEmpty)
        // A fork that fails takes its seeded copy away.
        await stack.engines.failingForks(true)
        await #expect(throws: RPCError.self) {
            _ = try await app.request("agneta/fork", ["sessionId": .string(original), "mcpServers": []])
        }
        for _ in 0..<50 where await stack.engines.discarded.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await stack.engines.discarded == ["brokered/seeded-2"])
    }

    /// Modes that stop asking are refused where Agneta gates calls from the questions.
    @Test func modesThatSkipPermissionsAreRefused() async throws {
        let stack = try await Stack.start(port: 47437)
        defer { stack.stop() }
        let claude = ClaudeCodeAdapter(
            executable: URL(filePath: "/usr/bin/false"),
            cli: InstalledCLI(path: URL(filePath: "/usr/bin/false"), version: "2", source: "path"))
        await stack.router.setCatalog(EngineCatalog(ready: [Self.goose, claude]))
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Modes")
        let session = try await stack.session(app, account: "native")
        for (method, params) in [
            ("session/set_mode", ["modeId": "bypassPermissions"]),
            ("session/set_config_option", ["configId": "mode", "value": "acceptEdits"])
        ] as [(String, JSONValue)] {
            do {
                _ = try await app.request(method, params.setting("sessionId", to: .string(session)))
                Issue.record("\(method) was let through")
            } catch let error as RPCError {
                #expect(
                    error.code == RPCError.invalidParams && error.data?["agneta"]?["unenforceable"] != nil, "\(method)")
            }
        }
        // Model changes and safe modes still reach the engine (the fake one doesn't know them: methodNotFound).
        do {
            _ = try await app.request(
                "session/set_config_option", ["sessionId": .string(session), "configId": "mode", "value": "plan"])
        } catch let error as RPCError {
            #expect(error.code != RPCError.invalidParams)
        }
    }

    /// A task that ran on the shared engine can't come back with built-in tools.
    @Test func sharedEngineTasksResumeWithoutBuiltIns() async throws {
        let stack = try await Stack.start(port: 47436)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Resumer")
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.request("session/close", ["sessionId": .string(session)])
        try await Task.sleep(for: .milliseconds(200))
        let cwd = JSONValue.string(stack.root.appending(path: "work").path(percentEncoded: false))
        do {
            _ = try await app.request(
                "session/load",
                [
                    "sessionId": .string(session), "cwd": cwd, "mcpServers": [],
                    "_meta": [SessionPolicy.key: ["tools": "workspace", "approval": "never-ask"]]
                ])
            Issue.record("built-ins were enabled on the shared engine")
        } catch let error as RPCError {
            #expect(error.data?["agneta"]?["unenforceable"]?.arrayValue?.first?.stringValue == "tools")
        }
    }

    @Test func aDisconnectEndsTheTraceWithItsReason() async throws {
        let stack = try await Stack.start(port: 47445)
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        try await app.pairAndInitialize("Leaver")
        let session = try await stack.session(app, account: "brokered")
        _ = try await app.prompt(session, "hello")
        app.close()
        try await Task.sleep(for: .milliseconds(400))
        let records = try stack.records(session)
        #expect(
            records.contains {
                $0["event"]?.stringValue == "stop" && $0["by"]?.stringValue == "app"
                    && $0["reason"]?.stringValue == "disconnected"
            })
        #expect(records.last?["type"]?.stringValue == "end")
        #expect(records.first?["engine"]?["startMs"] != nil)
    }
}

/// Strings collected from callbacks on any thread.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

/// Every check of a shared engine goes through one test of the key, old key shape included.
@Suite struct EngineKeyTests {
    @Test func sharedKeysAreRecognisedInEveryShape() {
        #expect(EngineKeys.shared(account: "acct", engine: "goose") == "acct/shared-goose")
        #expect(
            EngineKeys.isShared("acct/shared-goose") && EngineKeys.isShared("acct/shared-opencode")
                && !EngineKeys.isShared("acct/shared"))
        #expect(
            !EngineKeys.isShared("acct/1f0c-shared") && !EngineKeys.isShared("acct/0e9b2c")
                && !EngineKeys.isShared("shared-acct/abc"))
    }
}

/// Grants the router saves, in order; `revoking` removes the grant while the next one is being saved.
actor SavedGrants {
    private(set) var last: Router.Grant?
    /// The earlier grant the last save removed, if any.
    private(set) var replaced: String?
    private var revoke: (Router, String)?
    func commit(_ hash: String, _ grant: Router.Grant, replacing: String? = nil) async {
        last = grant
        replaced = replacing
        if let (router, id) = revoke {
            revoke = nil
            await router.revoke(grant: id)
        }
    }
    func revoking(_ router: Router, _ id: String) { revoke = (router, id) }
}

/// What the router reported engines offering, by account.
actor SeenOptions {
    private(set) var accounts: [String] = []
    /// Each report's current values, in order.
    private(set) var current: [[String]] = []
    func add(_ account: String, _ options: JSONValue) {
        accounts.append(account)
        current.append(options.arrayValue?.map { $0["currentValue"]?.stringValue ?? "" } ?? [])
    }
}

/// Engines the router asked the host for.
actor Wanted {
    private(set) var engines: [String] = []
    func add(_ engine: String) { engines.append(engine) }
}

/// Pairing answers given in turn.
actor Answers {
    private var answers: [Router.PairingAnswer]
    init(_ answers: [Router.PairingAnswer]) { self.answers = answers }
    func next() -> Router.PairingAnswer? { answers.isEmpty ? nil : answers.removeFirst() }
}

extension Router {
    /// What `disconnect` does first: the app's connection is gone, its sessions not ended yet.
    func forgetConnection(of session: String) {
        if let app = sessions[session]?.app { apps.removeValue(forKey: app) }
    }
}

/// An engine's records that hold the person's words (as Claude Code's transcript and Codex's rollout do), said to them
/// by the test as the engine would write them.
final class HeardWords: UsageLedger, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [[String: JSONValue]] = []
    func say(_ words: String) { lock.withLock { waiting.append(["role": "user", "content": .string(words)]) } }
    var readsUserWords: Bool { true }
    func read() -> (messages: [[String: JSONValue]], usage: [[String: JSONValue]], problem: String?) {
        lock.withLock {
            defer { waiting = [] }
            return (waiting, [], nil)
        }
    }
}
