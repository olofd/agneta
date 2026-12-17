// Codex's per-call usage, from its own session file
// `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-<time>-<session id>.jsonl` (measured on
// Codex 0.167.0): one `token_usage_record` per model call, with its response id
// and usage; the turn's model in `turn_context`. Codex counts cached tokens
// inside input_tokens, so input here is the uncached part, as other engines report it.
// Read incrementally from where the last read stopped.
//
// CODEX_HOME is the account's, and every Codex engine on the account writes it: the file is read as untrusted
// (EngineFiles), at most `chunk` bytes per read, and a line longer than `maxLine` is dropped.
import Darwin
import Foundation
import os

final class CodexRolloutLedger: UsageLedger, @unchecked Sendable {
    /// Its rollout keeps the person's words (`response_item` messages of role user), once it is found. Asked by the
    /// router while it answers a steer: a flag of its own, never the read's lock, which a poll holds for a whole read.
    var readsUserWords: Bool { found.withLock { $0 } }
    private let found = OSAllocatedUnfairLock(initialState: false)
    let codexHome: URL
    let session: String
    /// Bytes read in one read, and the longest line kept.
    static let chunk = 4 << 20
    static let maxLine = 16 << 20
    /// Entries looked at in each folder of `sessions/YYYY/MM/DD` while finding the session's file.
    static let maxNames = 4096
    private let lock = NSLock()
    private var file: (folders: [String], name: String)? // below `sessions`, once found
    private var offset: Int64 = 0
    private var partial = Data()
    private var discarding = false // inside a line too long to keep
    private var models: [String: String] = [:] // turn id → model
    private var plan: JSONValue? // the plan's limits, from the latest token_count

    init(codexHome: URL, session: String) {
        self.codexHome = codexHome
        self.session = session
    }

    /// The session's file: newest day first, each folder level opened without following links.
    private func locate(_ sessions: Int32, device: dev_t) -> (folders: [String], name: String)? {
        func folders(in fd: Int32) -> [String] {
            EngineFiles.names(in: fd, limit: Self.maxNames) { $0.allSatisfy(\.isNumber) }.names.reversed()
        }
        let suffix = "-\(session).jsonl"
        for year in folders(in: sessions) {
            guard let y = EngineFiles.openFolder(year, in: sessions, device: device) else { continue }
            defer { close(y) }
            for month in folders(in: y) {
                guard let m = EngineFiles.openFolder(month, in: y, device: device) else { continue }
                defer { close(m) }
                for day in folders(in: m) {
                    guard let d = EngineFiles.openFolder(day, in: m, device: device) else { continue }
                    defer { close(d) }
                    let found = EngineFiles.names(in: d, limit: Self.maxNames) {
                        $0.hasPrefix("rollout-") && $0.hasSuffix(suffix)
                    }.names
                    if let name = found.first(where: { EngineFiles.regularSize($0, in: d, device: device) != nil }) {
                        return ([year, month, day], name)
                    }
                }
            }
        }
        return nil
    }

    /// New bytes of the session's file, if it's (still) a regular file where it was found.
    private func readNew() -> Data? {
        guard let (sessions, device) = EngineFiles.openRoot(codexHome.appending(path: "sessions")) else { return nil }
        defer { close(sessions) }
        if file == nil {
            file = locate(sessions, device: device)
            if file != nil { found.withLock { $0 = true } }
        }
        guard let file else { return nil }
        var folder = dup(sessions)
        for name in file.folders {
            guard let next = EngineFiles.openFolder(name, in: folder, device: device) else {
                close(folder)
                return nil
            }
            close(folder)
            folder = next
        }
        defer { close(folder) }
        return EngineFiles.readNew(file.name, in: folder, device: device, from: offset, count: Self.chunk)
    }

    func read() -> (messages: [[String: JSONValue]], usage: [[String: JSONValue]], problem: String?) {
        lock.withLock {
            guard var data = readNew(), !data.isEmpty else { return ([], [], nil) }
            offset += Int64(data.count)
            if discarding { // only what follows the end of the line too long to keep
                guard let newline = data.firstIndex(of: UInt8(ascii: "\n")) else { return ([], [], nil) }
                data = data[data.index(after: newline)...]
                discarding = false
            }
            partial.append(data)
            var usage: [[String: JSONValue]] = []
            var messages: [[String: JSONValue]] = []
            while let newline = partial.firstIndex(of: UInt8(ascii: "\n")) {
                let line = partial[partial.startIndex..<newline]
                partial.removeSubrange(partial.startIndex...newline)
                guard let record = try? JSONCoding.decode(Data(line)), let payload = record["payload"] else { continue }
                switch record["type"]?.stringValue {
                case "event_msg" where payload["type"]?.stringValue == "token_count":
                    // The plan's own limits (ChatGPT): used percent, window and reset per limit.
                    if let limits = payload["rate_limits"], limits != .null {
                        plan = limits
                        if !usage.isEmpty { usage[usage.count - 1]["plan"] = limits }
                    }
                case "response_item"
                where payload["type"]?.stringValue == "message"
                    && payload["role"]?.stringValue == "user":
                    // The person's words as the session took them in (a prompt's, a steer's): text only.
                    let text = (payload["content"]?.arrayValue ?? [])
                        .compactMap { $0["type"]?.stringValue == "input_text" ? $0["text"]?.stringValue : nil }
                        .joined(separator: "\n")
                    guard !text.isEmpty else { continue }
                    messages.append([
                        "role": "user",
                        "content": .string(String(text.prefix(ClaudeCodeTranscriptLedger.maxUserText))),
                        "messageId": payload["id"] ?? .null, "created": record["timestamp"] ?? .null,
                        "row": .null, "meta": .null
                    ])
                case "turn_context":
                    if let turn = payload["turn_id"]?.stringValue, let model = payload["model"]?.stringValue {
                        models[turn] = model
                    }
                case "token_usage_record":
                    guard let tokens = payload["usage"]?.objectValue else { continue }
                    let countFields = [
                        "input_tokens", "cached_input_tokens", "output_tokens", "cache_write_input_tokens",
                        "reasoning_output_tokens"
                    ]
                    guard
                        countFields.allSatisfy({ field in
                            guard let value = tokens[field], value != .null else { return true }
                            return value.intValue.map { $0 >= 0 } ?? false
                        })
                    else { continue }
                    let input = tokens["input_tokens"]?.intValue, cached = tokens["cached_input_tokens"]?.intValue ?? 0
                    guard input.map({ cached <= $0 }) ?? true else { continue }
                    usage.append([
                        "id": payload["response_id"] ?? .null,
                        "model": payload["turn_id"]?.stringValue.flatMap { models[$0] }.map(JSONValue.string) ?? .null,
                        "input_tokens": input.map { .int($0 - cached) } ?? .null,
                        "output_tokens": tokens["output_tokens"] ?? .null,
                        "cache_read_tokens": .int(cached),
                        "cache_write_tokens": tokens["cache_write_input_tokens"] ?? .null,
                        "reasoning_tokens": tokens["reasoning_output_tokens"] ?? .null,
                        "cost": .null, "cost_source": "codex", "created": record["timestamp"] ?? .null,
                        "plan": plan ?? .null
                    ])
                default: break
                }
            }
            if partial.count > Self.maxLine {
                partial = Data()
                discarding = true
            }
            return (messages, usage, nil)
        }
    }
}
