// Codex's per-call usage and plan limits from its session file (shapes measured on Codex 0.167.0).
import Foundation
import Testing

@testable import AgnetaKit

@Suite struct CodexLedgerTests {
    @Test func readsCallsModelsAndPlanIncrementally() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "agneta-codex-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appending(path: "sessions/2026/11/17", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "rollout-2026-11-17T17-56-07-thread-1.jsonl")
        func line(_ value: JSONValue) -> String { var t = ""; TraceJSON.encode(value, into: &t); return t + "\n" }
        let limits: JSONValue = [
            "primary": ["used_percent": 57.0, "window_minutes": 10080, "resets_at": 1795282848],
            "secondary": ["used_percent": 12.0, "window_minutes": 300]
        ]
        try
            (line(["type": "turn_context", "payload": ["turn_id": "t1", "model": "gpt-6-luna"]])
            + line([
                "type": "token_usage_record", "timestamp": "2026-11-17T16:56:10Z",
                "payload": [
                    "turn_id": "t1", "response_id": "resp_1",
                    "usage": [
                        "input_tokens": 14685, "cached_input_tokens": 11520, "cache_write_input_tokens": 0,
                        "output_tokens": 7
                    ]
                ]
            ])
            + line(["type": "event_msg", "payload": ["type": "token_count", "rate_limits": limits]])
            + "{\"type\":\"token_usage").write(to: file, atomically: true, encoding: .utf8) // a line still being written
        // The person's words are promised only from a rollout found: none is, before the first read (cold review L4).
        let ledger = CodexRolloutLedger(codexHome: home, session: "thread-1")
        #expect(!ledger.readsUserWords)
        #expect(!CodexRolloutLedger(codexHome: home, session: "thread-elsewhere").readsUserWords)
        let first = ledger.read().usage
        #expect(ledger.readsUserWords)
        #expect(first.count == 1)
        #expect(first[0]["model"]?.stringValue == "gpt-6-luna" && first[0]["id"]?.stringValue == "resp_1")
        #expect(first[0]["input_tokens"]?.intValue == 3165 && first[0]["cache_read_tokens"]?.intValue == 11520) // uncached input
        #expect(first[0]["plan"]?["primary"]?["used_percent"] != nil)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(
            contentsOf: Data(
                (#"_record","payload":{"turn_id":"t1","response_id":"resp_2","usage":{"input_tokens":100,"cached_input_tokens":0,"output_tokens":5}}}"#
                    + "\n").utf8))
        try handle.close()
        let second = ledger.read().usage
        #expect(second.map { $0["id"]?.stringValue } == ["resp_2"]) // only the new call, the half line completed
        // The person's words as the session took them in (`steer.read`): its text, never a picture.
        let words = FileHandle(forWritingAtPath: file.path(percentEncoded: false))!
        try words.seekToEnd()
        try words.write(
            contentsOf: Data(
                line([
                    "type": "response_item", "timestamp": "2026-11-17T16:56:12Z",
                    "payload": [
                        "type": "message", "id": "msg_9", "role": "user",
                        "content": [
                            ["type": "input_text", "text": "Also the knee"],
                            ["type": "input_image", "image_url": "data:…"]
                        ]
                    ]
                ]).utf8))
        try words.close()
        let took = ledger.read().messages
        #expect(took.map { $0["content"]?.stringValue } == ["Also the knee"])
        #expect(took.first?["messageId"]?.stringValue == "msg_9")
        #expect(ledger.read().usage.isEmpty)

        #expect(PlanUsage.describe(limits) == "57% of this week's limit used")
        #expect(
            PlanUsage.describe(["primary": ["used_percent": 80, "window_minutes": 300]])
                == "80% of the 5-hour limit used")
        #expect(PlanUsage.describe(.null) == nil)
    }

    @Test func ignoresInconsistentTokenCountsAndKeepsReading() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "agneta-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appending(path: "sessions/2026/11/17", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = """
            {"type":"token_usage_record","payload":{"response_id":"negative","usage":{"output_tokens":-1}}}
            {"type":"token_usage_record","payload":{"response_id":"inconsistent","usage":{"input_tokens":1,"cached_input_tokens":2}}}
            {"type":"token_usage_record","payload":{"response_id":"valid","usage":{"input_tokens":3,"cached_input_tokens":2}}}
            """ + "\n"
        try lines.write(to: folder.appending(path: "rollout-1-counts.jsonl"), atomically: true, encoding: .utf8)
        let usage = CodexRolloutLedger(codexHome: home, session: "counts").read().usage
        #expect(usage.map { $0["id"]?.stringValue } == ["valid"])
        #expect(usage.first?["input_tokens"]?.intValue == 1)
    }

    /// Every Codex engine on an account writes its CODEX_HOME, so a task can plant what Agneta reads there: a link to
    /// another task's rollout (its usage, counted as this one's; a symbolic or hard link), a FIFO (which would block the read for ever), or a
    /// line without end (all of it held in memory). None of them is followed, waited on or kept.
    @Test func aRolloutIsReadAsUntrusted() throws {
        let home = FileManager.default.temporaryDirectory.appending(
            path: "agneta-codex-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appending(path: "sessions/2026/11/17", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let call =
            #"{"type":"token_usage_record","payload":{"response_id":"r","usage":{"input_tokens":1,"output_tokens":1}}}"#

        let elsewhere = home.appending(path: "other-task.jsonl")
        try (call + "\n").write(to: elsewhere, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "rollout-1-linked.jsonl"), withDestinationURL: elsewhere)
        #expect(CodexRolloutLedger(codexHome: home, session: "linked").read().usage.isEmpty)
        // A hard link is the other task's file itself, under this task's name.
        try FileManager.default.linkItem(at: elsewhere, to: folder.appending(path: "rollout-1-hard.jsonl"))
        #expect(CodexRolloutLedger(codexHome: home, session: "hard").read().usage.isEmpty, "a hard link was read")

        #expect(mkfifo(folder.appending(path: "rollout-1-fifo.jsonl").path(percentEncoded: false), 0o600) == 0)
        let done = DispatchSemaphore(value: 0)
        Thread {
            _ = CodexRolloutLedger(codexHome: home, session: "fifo").read(); done.signal()
        }.start()
        #expect(done.wait(timeout: .now() + 2) == .success, "a FIFO in place of the rollout blocked the read")

        let long = folder.appending(path: "rollout-1-long.jsonl")
        try Data(repeating: UInt8(ascii: "x"), count: CodexRolloutLedger.maxLine + 1).write(to: long)
        let ledger = CodexRolloutLedger(codexHome: home, session: "long")
        for _ in 0..<6 { #expect(ledger.read().usage.isEmpty) }
        let handle = try FileHandle(forWritingTo: long)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(("\n" + call + "\n").utf8))
        try handle.close()
        var usage: [[String: JSONValue]] = []
        for _ in 0..<3 { usage += ledger.read().usage }
        #expect(usage.map { $0["id"]?.stringValue } == ["r"], "the line after the dropped one is read")
    }
}
