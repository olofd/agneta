import Foundation
import GRDB
import Testing

@testable import AgnetaKit

/// A native fork's fresh engine home starts with a copy of what its source's home holds of the conversation: a copy
/// that diverges from the source, never torn by an engine writing as it's taken, never through a link a session
/// planted, and never half made.
@Suite struct ForkSeedTests {
    static func setUp() throws -> (root: URL, supervisor: EngineSupervisor, source: URL) {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-seed-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        let supervisor = EngineSupervisor(.init(shellTool: URL(filePath: "/usr/bin/true"), root: root))
        let source = EngineHomes.home(root: root, key: "a/one")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        return (root, supervisor, source)
    }

    @Test func aSeededHomeIsACopyThatNeverFollowsALink() async throws {
        let (root, supervisor, source) = try Self.setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: outside.appending(path: "x.jsonl"))
        try FileManager.default.createDirectory(
            at: source.appending(path: "codex/sessions"), withIntermediateDirectories: true)
        // A rollout being written: its last line isn't finished.
        try Data("{\"a\":1}\n{\"b\":".utf8).write(to: source.appending(path: "codex/sessions/r.jsonl"))
        try FileManager.default.createSymbolicLink(at: source.appending(path: "data"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: source.appending(path: "codex/linked"), withDestinationURL: outside)
        let key = try await supervisor.seed(
            account: "a", from: "a/one", paths: ["codex", "data", "data/x.jsonl", "../escape"])
        #expect(key.hasPrefix("a/") && key != "a/one")
        let home = EngineHomes.home(root: root, key: key)
        let copied = home.appending(path: "codex/sessions/r.jsonl")
        #expect(try String(contentsOf: copied, encoding: .utf8) == "{\"a\":1}\n")
        try Data("fork".utf8).write(to: copied)
        #expect(
            try String(contentsOf: source.appending(path: "codex/sessions/r.jsonl"), encoding: .utf8).hasPrefix(
                "{\"a\""))
        for gone in ["data", "data/x.jsonl", "codex/linked"] {
            var info = stat()
            #expect(lstat(home.appending(path: gone).path(percentEncoded: false), &info) != 0, "\(gone)")
        }
        await #expect(throws: RPCError.self) {
            _ = try await supervisor.seed(account: "b", from: "a/one", paths: ["codex"])
        }
        await supervisor.discard(account: "a", key: key)
        #expect(!FileManager.default.fileExists(atPath: home.path(percentEncoded: false)))
    }

    @Test func aDatabaseBeingWrittenIsCopiedWhole() async throws {
        let (root, supervisor, source) = try Self.setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = source.appending(path: "opencode", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A writer with its write-ahead log open and unmerged, as a running engine's.
        let writer = try DatabaseQueue(path: folder.appending(path: "opencode.db").path(percentEncoded: false))
        try await writer.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA journal_mode = WAL") }
        try await writer.write { db in
            try db.execute(sql: "CREATE TABLE message (id INTEGER PRIMARY KEY, text TEXT)")
            for n in 0..<200 { try db.execute(sql: "INSERT INTO message (text) VALUES (?)", arguments: ["m\(n)"]) }
        }
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appending(path: "opencode.db-wal").path(percentEncoded: false)))
        let key = try await supervisor.seed(account: "a", from: "a/one", paths: ["opencode"])
        let copy = EngineHomes.home(root: root, key: key).appending(path: "opencode")
        #expect(
            !FileManager.default.fileExists(atPath: copy.appending(path: "opencode.db-wal").path(percentEncoded: false))
        )
        // The copy keeps the source's journal mode (WAL), so it's opened as the fork's engine opens it: read-write.
        let reader = try DatabaseQueue(path: copy.appending(path: "opencode.db").path(percentEncoded: false))
        #expect(try await reader.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM message") } == 200)
        try reader.close()
        try writer.close()
    }

    @Test func aCopyThatFailsLeavesNothing() async throws {
        let (root, supervisor, source) = try Self.setUp()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: source.appending(path: "state/b").path(percentEncoded: false))
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: source.appending(path: "state"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: source.appending(path: "state/a"))
        try Data("b".utf8).write(to: source.appending(path: "state/b"))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0], ofItemAtPath: source.appending(path: "state/b").path(percentEncoded: false))
        await #expect(throws: (any Error).self) {
            _ = try await supervisor.seed(account: "a", from: "a/one", paths: ["state"])
        }
        let homes = try FileManager.default.contentsOfDirectory(
            atPath: EngineHomes.folder(root: root).path(percentEncoded: false))
        #expect(homes == ["a-one"])
    }
}
