import Foundation

/// The session updates beyond ACP v1's core that an engine sends only to a client declaring it shows them
/// (`clientCapabilities.session.compaction` and `.notices`): a context compaction's progress and summary, and a notice
/// (a warning, a model rerouted, a hook that stopped the turn). Without the declaration the adapters fall back, and
/// not alike: codex-acp writes a notice or "Context compacted" into the agent's own reply, so an app shows it as if
/// the agent had said it; claude-agent-acp shows a compaction as a "think" tool call.
///
/// An engine may serve several apps (a shared engine), so it can't be told per app. Agneta declares both to every
/// engine, forwards them as they are to an app that declared them at `initialize`, and gives any other app the
/// fallback here: a notice as a line of the reply, a compaction as a tool call. An app that knows nothing of them
/// still sees what happened, and one that declared them gets them typed.
enum SessionPresentation {
    static let kinds: [String] = ["compaction", "notices"]

    /// What Agneta tells an engine it shows.
    static var engineCapabilities: JSONValue {
        .object(["session": .object(Dictionary(uniqueKeysWithValues: kinds.map { ($0, JSONValue.object([:])) }))])
    }

    /// What an app's `clientCapabilities` declare it shows: an object at `session.<kind>`, as ACP has it.
    static func declared(_ capabilities: JSONValue?) -> Set<String> {
        Set(kinds.filter { capabilities?["session"]?[$0]?.objectValue != nil })
    }

    /// `update` as an app that shows `presents` gets it; nil when it gets nothing. `compactions` holds the compactions
    /// already shown as tool calls, so the first is a `tool_call` and the rest update it.
    static func present(_ update: JSONValue, to presents: Set<String>, compactions: inout Set<String>) -> JSONValue? {
        switch update["sessionUpdate"]?.stringValue {
        case "notice"?:
            guard !presents.contains("notices") else { return update }
            let title = update["title"]?.stringValue ?? "Notice"
            let description = update["description"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let text = description.map { "\(title): \($0)\n\n" } ?? "\(title).\n\n"
            return ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": .string(text)]]
        case "compaction_summary_chunk"?:
            return presents.contains("compaction") ? update : nil
        case "compaction_update"?:
            guard !presents.contains("compaction") else { return update }
            guard let id = update["compactionId"]?.stringValue else { return nil }
            let status: String =
                switch update["status"]?.stringValue {
                case "completed"?: "completed"
                case "failed"?, "cancelled"?: "failed"
                default: "in_progress"
                }
            var call: JSONValue = [
                "sessionUpdate": compactions.contains(id) ? "tool_call_update" : "tool_call",
                "toolCallId": .string(id), "status": .string(status)
            ]
            if !compactions.contains(id) {
                call = call.setting("title", to: "Compact conversation").setting("kind", to: "think")
            }
            if let error = update["error"]?.stringValue, status == "failed" {
                call = call.setting(
                    "content", to: [["type": "content", "content": ["type": "text", "text": .string(error)]]])
            }
            compactions.insert(id)
            return call
        default:
            return update
        }
    }
}
