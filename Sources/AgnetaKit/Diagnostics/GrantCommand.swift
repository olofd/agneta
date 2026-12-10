// agneta-diag's grant commands (docs/DIAGNOSTICS.md): `grants`, `requests` and `answer` as calls to the diagnostics
// server's list_grants, list_requests and answer_request, with Agneta Dev's developer-tools token
// (DeveloperToolsToken), so a shell tool needs no MCP client. Waiting requests live only in the running app, so these
// ask it; an answer obeys the developer's setting there as the tool does.
import CryptoKit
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

    public static func endpoint(_ address: String) -> URL? {
        guard let parts = URLComponents(string: address), let port = parts.port, (1...65535).contains(port),
            address == "http://127.0.0.1:\(port)/mcp"
        else { return nil }
        return parts.url
    }

    /// Calls a grant tool without sending the persistent bearer to whoever is listening on the port.
    public static func call(_ call: Call, url: URL, token: String) async throws -> (text: String, isError: Bool) {
        guard endpoint(url.absoluteString) != nil else {
            throw Usage(description: "Invalid Agneta Dev diagnostics address. Restart Agneta Dev.")
        }
        let key = GrantCommandAuth.key(token)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let clientNonce = UUID().uuidString
        request.setValue(clientNonce, forHTTPHeaderField: GrantCommandAuth.challenge)
        request.setValue(
            GrantCommandAuth.sign("challenge", clientNonce, key: key), forHTTPHeaderField: GrantCommandAuth.proof)
        let (_, greeting) = try await session.data(for: request)
        guard let greeting = greeting as? HTTPURLResponse, greeting.statusCode == 200,
            let nonce = greeting.value(forHTTPHeaderField: GrantCommandAuth.challenge), UUID(uuidString: nonce) != nil,
            GrantCommandAuth.valid(
                greeting.value(forHTTPHeaderField: GrantCommandAuth.proof), "hello", clientNonce,
                body: Data(nonce.utf8), key: key)
        else { return ("Could not verify Agneta Dev. Check that it is running and try again.", true) }

        let body: JSONValue = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": .string(call.tool), "arguments": call.arguments]
        ]
        let payload = try JSONCoding.encode(body)
        request.httpBody = payload
        request.setValue(nonce, forHTTPHeaderField: GrantCommandAuth.challenge)
        request.setValue(
            GrantCommandAuth.sign("call", nonce, body: payload, key: key), forHTTPHeaderField: GrantCommandAuth.proof)
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
            GrantCommandAuth.valid(
                response.value(forHTTPHeaderField: GrantCommandAuth.proof), "reply", nonce, body: data, key: key)
        else {
            return ("Could not verify the reply from Agneta Dev. Check its current requests before retrying.", true)
        }
        let reply = try JSONCoding.decode(data)
        if let error = reply["error"]?["message"]?.stringValue { return (error, true) }
        let result = reply["result"]
        return (
            result?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "", result?["isError"]?.boolValue == true
        )
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
}

/// Authenticates each CLI call and its reply with a short-lived, single-use server nonce. MCP clients continue to
/// use their configured bearer. The CLI can authenticate the listener even when an old address is taken over.
final class GrantCommandAuth: @unchecked Sendable {
    static let challenge = "x-agneta-challenge"
    static let proof = "x-agneta-proof"
    let key: SymmetricKey
    private let lock = NSLock()
    private var issued: [String: ContinuousClock.Instant] = [:]

    init(token: String) { key = Self.key(token) }

    static func key(_ token: String) -> SymmetricKey { SymmetricKey(data: Data(token.utf8)) }

    private static func message(_ purpose: String, _ nonce: String, body: Data) -> Data {
        Data("agneta-diag/1\n\(purpose)\n\(nonce)\n".utf8) + body
    }

    static func sign(_ purpose: String, _ nonce: String, body: Data = Data(), key: SymmetricKey) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: message(purpose, nonce, body: body), using: key))
            .base64EncodedString()
    }

    static func valid(_ proof: String?, _ purpose: String, _ nonce: String, body: Data = Data(), key: SymmetricKey)
        -> Bool
    {
        guard let proof, let mac = Data(base64Encoded: proof), mac.count == SHA256.byteCount else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            mac, authenticating: message(purpose, nonce, body: body), using: key)
    }

    func issue() -> String? {
        lock.withLock {
            let now = ContinuousClock.now
            issued = issued.filter { $0.value > now }
            guard issued.count < LocalHTTPServer.maxConnections else { return nil }
            let nonce = UUID().uuidString
            issued[nonce] = now + .seconds(15)
            return nonce
        }
    }

    func consume(_ nonce: String, proof: String?, body: Data) -> Bool {
        guard Self.valid(proof, "call", nonce, body: body, key: key) else { return false }
        return lock.withLock { issued.removeValue(forKey: nonce).map { $0 > .now } ?? false }
    }
}
