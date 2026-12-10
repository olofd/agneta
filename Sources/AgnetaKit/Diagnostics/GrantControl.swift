// Grant control for developer tools, in Agneta Dev only (docs/DIAGNOSTICS.md, "Grants and approval requests"): what
// the diagnostics server's list_grants, list_requests and answer_request read and do. The host owns the facts and the
// one way of answering a request (its approval queue, as the window's buttons answer it); the server only formats them,
// and refuses every answer while the developer's setting is off. A release build passes no control: the tools aren't
// offered there at all.
import Foundation

public struct GrantControl: Sendable {
    /// Why an answer was refused, in one sentence.
    public struct Refusal: Error, Sendable, Equatable {
        public var reason: String
        public init(_ reason: String) { self.reason = reason }
    }

    /// The refusal while the developer's setting is off.
    public static let off = Refusal(
        "Developer tools may not answer approval requests until you turn on \"Let developer tools answer approval requests\" in Agneta Dev's Settings → Developer."
    )

    /// Every grant in force.
    public var grants: @Sendable () async -> [GrantFacts]
    /// The approval requests waiting, oldest first.
    public var requests: @Sendable () async -> [WaitingRequest]
    /// Whether the developer lets tools answer (Settings → Developer). Reads work either way.
    public var answersAllowed: @Sendable () async -> Bool
    /// Answers a waiting request as its window would, from what the window shows ticked; `remember` nil is the window's
    /// own choice.
    public var answer: @Sendable (_ id: UUID, _ allow: Bool, _ remember: Bool?) async -> Result<RequestAnswer, Refusal>

    public init(
        grants: @escaping @Sendable () async -> [GrantFacts],
        requests: @escaping @Sendable () async -> [WaitingRequest],
        answersAllowed: @escaping @Sendable () async -> Bool,
        answer: @escaping @Sendable (UUID, Bool, Bool?) async -> Result<RequestAnswer, Refusal>
    ) {
        self.grants = grants
        self.requests = requests
        self.answersAllowed = answersAllowed
        self.answer = answer
    }
}

/// A provider as developer tools see it: the account's id, its label and kind.
public struct ProviderFacts: Sendable, Equatable {
    public var id: String
    public var label: String
    public var kind: String?
    public init(id: String, label: String, kind: String?) {
        self.id = id
        self.label = label
        self.kind = kind
    }

    var json: JSONValue {
        ["id": .string(id), "label": .string(label), "kind": kind.map(JSONValue.string) ?? .null]
    }
}

/// A grant in force, as `list_grants` reports it. Never its token.
public struct GrantFacts: Sendable, Equatable {
    public var id: String
    public var app: String
    public var identifier: String?
    public var verified: Bool
    public var remembered: Bool
    public var tools: SessionPolicy.Tools
    public var sandbox: Sandbox
    public var folders: [String]
    public var providers: [ProviderFacts]
    public var engines: EngineAllowance
    /// App connections holding it now.
    public var connections: Int
    /// A developer script's grant: its checkout and process.
    public var script: ScriptGrant?

    public init(_ live: Router.GrantInForce, provider: (String) -> ProviderFacts) {
        let grant = live.grant
        id = grant.id
        app = grant.app
        identifier = grant.identifier
        verified = grant.verified
        remembered = grant.remembered
        tools = grant.tools
        sandbox = grant.sandbox
        folders = grant.folders
        providers = grant.accounts.map(provider)
        engines = grant.engines
        connections = live.connections
        script = grant.script
    }

    var json: JSONValue {
        [
            "id": .string(id), "app": .string(app), "identifier": identifier.map(JSONValue.string) ?? .null,
            "verified": .bool(verified), "remembered": .bool(remembered), "tools": .string(tools.rawValue),
            "sandbox": .string(sandbox.rawValue), "folders": .array(folders.map(JSONValue.string)),
            "providers": .array(providers.map(\.json)), "engines": engines.namesJSON,
            "connections": .int(Int64(connections)),
            "script": script.map { script in
                [
                    "id": .string(script.id), "name": .string(script.name), "checkout": .string(script.checkout),
                    "script": script.script.map(JSONValue.string) ?? .null, "pid": .int(Int64(script.pid)),
                    "expires": .string(TraceWriter.timestamp(script.expires)), "tasks": .int(Int64(script.tasks))
                ]
            } ?? .null
        ]
    }

    var text: String {
        var lines = [
            "\(app)  \(verified ? "verified" : "not verified")  \(script != nil ? "script grant" : remembered ? "Always Allow" : "Allow Once")  grant \(id)",
            "  tools \(tools.rawValue), \(sandbox.title.lowercased()), \(connections) \(connections == 1 ? "connection" : "connections")",
            "  providers \(GrantWords.providers(providers)); engines \(engines.words)"
        ]
        if !folders.isEmpty { lines.append("  folders \(folders.joined(separator: ", "))") }
        if let script {
            lines.append(
                "  script \(script.id): checkout \(script.checkout), pid \(script.pid), expires \(TraceWriter.timestamp(script.expires))"
            )
        }
        return lines.joined(separator: "\n")
    }
}

/// An approval request waiting for an answer, as `list_requests` reports it.
public struct WaitingRequest: Sendable, Equatable {
    public enum Kind: String, Sendable { case pairing, moreAccess = "more-access" }

    public var id: UUID
    public var kind: Kind
    public var app: String
    public var identifier: String?
    public var verified: Bool
    /// The code the window shows when Agneta can't verify the app, for the developer to compare.
    public var code: String?
    /// What the app asks for, in words; for more access, what it adds.
    public var asks: [String]
    /// What the window starts from, which an answer gives: the providers and engines ticked, the mode shown, and what
    /// `remember` defaults to.
    public var providers: [ProviderFacts]
    public var engines: EngineAllowance
    public var sandbox: Sandbox
    public var remember: Bool
    public var asked: Date

    public init(
        id: UUID, kind: Kind, app: String, identifier: String?, verified: Bool, code: String?, asks: [String],
        providers: [ProviderFacts], engines: EngineAllowance, sandbox: Sandbox, remember: Bool, asked: Date
    ) {
        self.id = id
        self.kind = kind
        self.app = app
        self.identifier = identifier
        self.verified = verified
        self.code = code
        self.asks = asks
        self.providers = providers
        self.engines = engines
        self.sandbox = sandbox
        self.remember = remember
        self.asked = asked
    }

    func waited(_ now: Date) -> Int { max(0, Int(now.timeIntervalSince(asked))) }

    func json(_ now: Date) -> JSONValue {
        [
            "id": .string(id.uuidString), "kind": .string(kind.rawValue), "app": .string(app),
            "identifier": identifier.map(JSONValue.string) ?? .null, "verified": .bool(verified),
            "code": code.map(JSONValue.string) ?? .null, "asks": .array(asks.map(JSONValue.string)),
            "ticked": [
                "providers": .array(providers.map(\.json)), "engines": engines.namesJSON,
                "sandbox": .string(sandbox.rawValue), "remember": .bool(remember)
            ],
            "waitedSeconds": .int(Int64(waited(now)))
        ]
    }

    func text(_ now: Date) -> String {
        [
            "\(id.uuidString)  \(kind == .pairing ? "pairing" : "more access")  \(app)  \(verified ? "verified" : "not verified, code \(code ?? "?")")  waited \(waited(now)) s",
            "  \(kind == .pairing ? "asks for" : "adds") \(asks.isEmpty ? "nothing named" : asks.joined(separator: "; "))",
            "  ticked: providers \(GrantWords.providers(providers)); engines \(engines.words); \(sandbox.title.lowercased()); \(remember ? "remembered" : "this connection only")"
        ].joined(separator: "\n")
    }
}

/// A request developer tools answered: what the app got.
public struct RequestAnswer: Sendable, Equatable {
    public var id: UUID
    public var kind: WaitingRequest.Kind
    public var app: String
    public var allowed: Bool
    /// When allowed: the decision's Remember choice, providers, engines and sandbox, as sent to the router.
    public var remember: Bool
    public var providers: [ProviderFacts]
    public var engines: EngineAllowance
    public var sandbox: Sandbox

    public init(
        id: UUID, kind: WaitingRequest.Kind, app: String, allowed: Bool, remember: Bool = false,
        providers: [ProviderFacts] = [], engines: EngineAllowance = .all, sandbox: Sandbox = .default
    ) {
        self.id = id
        self.kind = kind
        self.app = app
        self.allowed = allowed
        self.remember = remember
        self.providers = providers
        self.engines = engines
        self.sandbox = sandbox
    }

    /// One line for the approval history. The router still needs to apply the decision to the current grant.
    public var summary: String {
        guard allowed else { return "Developer tools declined the request from \(app)." }
        let how = kind == .moreAccess ? "more access" : remember ? "Always Allow" : "Allow Once"
        return
            "Developer tools approved the request from \(app) (\(how), providers \(GrantWords.providers(providers)), engines \(engines.words), \(sandbox.title.lowercased()))."
    }

    var json: JSONValue {
        [
            "id": .string(id.uuidString), "kind": .string(kind.rawValue), "app": .string(app),
            "allowed": .bool(allowed), "decisionRecorded": true,
            "remember": allowed ? .bool(remember) : .null,
            "providers": .array(providers.map(\.json)), "engines": allowed ? engines.namesJSON : .null,
            "sandbox": allowed ? .string(sandbox.rawValue) : .null, "summary": .string(summary)
        ]
    }
}

/// How grants and requests put providers in words.
enum GrantWords {
    static func providers(_ providers: [ProviderFacts]) -> String {
        providers.isEmpty ? "none" : providers.map { "\($0.label) (\($0.id))" }.joined(separator: ", ")
    }
}

extension EngineAllowance {
    /// "all", or the engines' names, comma-separated ("none" for none).
    public var words: String {
        switch self {
        case .all: "all"
        case .only(let some): some.isEmpty ? "none" : some.sorted().joined(separator: ", ")
        }
    }

    /// "all", or the engines' names.
    var namesJSON: JSONValue {
        switch self {
        case .all: "all"
        case .only(let some): .array(some.sorted().map(JSONValue.string))
        }
    }
}
