// agneta-diag's grant commands (docs/DIAGNOSTICS.md): `grants`, `requests` and `answer` as calls to the diagnostics
// server's list_grants, list_requests and answer_request, with Agneta Dev's developer-tools token
// (DeveloperToolsToken), so a shell tool needs no MCP client. Waiting requests live only in the running app, so these
// ask it; an answer obeys the developer's setting there as the tool does.
import Foundation

public enum GrantCommand {
    public struct Call: Equatable, Sendable {
        public var tool: String
        public var arguments: JSONValue
    }

    /// A command line that isn't one of these, said in one sentence.
    public struct Usage: Error, Equatable, CustomStringConvertible {
        public var description: String
    }

    public static let commands: Set<String> = ["grants", "requests", "answer"]

    /// `grants [--json]`, `requests [--json]`, `answer <id> allow|deny [--remember|--once] [--json]`.
    public static func parse(_ command: String, _ arguments: [String]) throws(Usage) -> Call {
        var rest = arguments
        func take(_ flag: String) -> Bool {
            guard let index = rest.firstIndex(of: flag) else { return false }
            rest.remove(at: index)
            return true
        }
        let json = take("--json")
        switch command {
        case "grants", "requests":
            guard rest.isEmpty else { throw Usage(description: "\(command) takes only --json") }
            return Call(tool: command == "grants" ? "list_grants" : "list_requests", arguments: ["json": .bool(json)])
        case "answer":
            let remember = take("--remember"), once = take("--once")
            guard rest.count == 2, !rest[0].hasPrefix("-"), ["allow", "deny"].contains(rest[1]) else {
                throw Usage(description: "usage: answer <request id> allow|deny [--remember|--once] [--json]")
            }
            guard !(remember && once) else { throw Usage(description: "--remember and --once can't both be given") }
            let allow = rest[1] == "allow"
            guard allow || !(remember || once) else {
                throw Usage(description: "--remember and --once go with allow")
            }
            var arguments: [String: JSONValue] = ["id": .string(rest[0]), "allow": .bool(allow), "json": .bool(json)]
            if remember || once { arguments["remember"] = .bool(remember) }
            return Call(tool: "answer_request", arguments: .object(arguments))
        default:
            throw Usage(description: "unknown command \(command)")
        }
    }

    /// Calls the tool on the diagnostics server at `url`: its text, and whether it's an error (a refusal, say).
    public static func call(_ call: Call, url: URL, token: String) async throws -> (text: String, isError: Bool) {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let body: JSONValue = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": .string(call.tool), "arguments": call.arguments]
        ]
        request.httpBody = try JSONCoding.encode(body)
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            return (
                status == 401
                    ? "The diagnostics server refused the token: Agneta Dev may have replaced it; try again."
                    : "The diagnostics server answered HTTP \(status).", true
            )
        }
        let reply = try JSONCoding.decode(data)
        if let error = reply["error"]?["message"]?.stringValue { return (error, true) }
        let result = reply["result"]
        return (
            result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "", result?["isError"]?.boolValue == true
        )
    }
}
