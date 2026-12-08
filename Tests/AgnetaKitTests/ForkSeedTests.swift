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

/// The reviewer's race: while a fork's copy is taken, the source task swaps what it holds for links to the user's
/// secrets, as fast as it can. The copy must never hold the secret's bytes: a file, a folder on the way, or a database's
/// folder swapped mid-copy.
@Suite(.serialized) struct ForkSeedRaceTests {
    /// Swaps two entries atomically, over and over, until stopped.
    final class Swapper: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var finished = false
        init(_ a: URL, _ b: URL) {
            // Without a trailing slash: one would make rename follow a link that's been swapped in.
            func plain(_ url: URL) -> String {
                let path = url.path(percentEncoded: false)
                return path.hasSuffix("/") ? String(path.dropLast()) : path
            }
            let (pa, pb) = (plain(a), plain(b))
            Thread.detachNewThread { [self] in
                while !lock.withLock({ done }) { _ = renamex_np(pa, pb, UInt32(RENAME_SWAP)) }
                lock.withLock { finished = true }
            }
        }
        /// Stops swapping, and waits until the loop has.
        func stop() {
            lock.withLock { done = true }
            while !lock.withLock({ finished }) { usleep(1000) }
        }
    }

    static func secretFolder(_ root: URL) throws -> URL {
        let secret = root.appending(path: "home-secrets", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: secret, withIntermediateDirectories: true)
        try Data("SECRET-KEY-BYTES\n".utf8).write(to: secret.appending(path: "r.jsonl"))
        return secret
    }

    /// The secrets' folder made unwritable, as `~/.ssh` is to a task: the racer reaches it only through its links (an
    /// unsandboxed racer could otherwise move the secret itself into the task's folder, which a task can't).
    static func seal(_ secret: URL, _ on: Bool) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: on ? 0o500 : 0o700], ofItemAtPath: secret.path(percentEncoded: false))
    }

    /// Whether any file of the copy holds `needle`: read as it is, never through a link (the copy has none to follow).
    static func contains(_ folder: URL, _ needle: String) -> String? {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else {
            return nil
        }
        for case let url as URL in walker {
            var info = stat()
            guard lstat(url.path(percentEncoded: false), &info) == 0 else { continue }
            if info.st_mode & S_IFMT == S_IFLNK { return "a link at \(url.path(percentEncoded: false))" }
            if info.st_mode & S_IFMT == S_IFREG, let data = try? Data(contentsOf: url),
                data.range(of: Data(needle.utf8)) != nil
            {
                return url.path(percentEncoded: false)
            }
        }
        return nil
    }

    @Test func aFileOrFolderSwappedForALinkIsNeverFollowed() async throws {
        let (root, supervisor, source) = try ForkSeedTests.setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = try Self.secretFolder(root)
        let sessions = source.appending(path: "codex/sessions", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data("{\"ok\":1}\n".utf8).write(to: sessions.appending(path: "r.jsonl"))
        // The file swapped with a link to the secret file; the folder swapped with a link to the secret folder.
        let fileLink = sessions.appending(path: "swap")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: secret.appending(path: "r.jsonl"))
        let folderLink = source.appending(path: "codex/swap")
        try FileManager.default.createSymbolicLink(at: folderLink, withDestinationURL: secret)
        Self.seal(secret, true)
        defer { Self.seal(secret, false) }
        let files = Swapper(sessions.appending(path: "r.jsonl"), fileLink)
        let folders = Swapper(sessions, folderLink)
        var copies = 0
        var failed: [String] = []
        for _ in 0..<400 {
            let key: String
            do { key = try await supervisor.seed(account: "a", from: "a/one", paths: ["codex"]) } catch {
                failed.append("\(error)")
                continue
            }
            let home = EngineHomes.home(root: root, key: key)
            let found = Self.contains(home, "SECRET")
            #expect(found == nil, "a copy held the secret: \(found ?? "")")
            // The task's own file, wherever the swaps had put it.
            if Self.contains(home, "{\"ok\":1}") != nil { copies += 1 }
            try? FileManager.default.removeItem(at: home)
        }
        files.stop()
        folders.stop()
        #expect(copies > 0, "the race never let a copy through: \(Set(failed).prefix(3))")
    }

    @Test func aDatabasesFolderSwappedForALinkReachesNothing() async throws {
        let (root, supervisor, source) = try ForkSeedTests.setUp()
        defer { try? FileManager.default.removeItem(at: root) }
        let secret = try Self.secretFolder(root)
        // A database of the user's that isn't the task's, in the place a swapped folder would lead.
        let theirs = try DatabaseQueue(path: secret.appending(path: "opencode.db").path(percentEncoded: false))
        try await theirs.write { db in
            try db.execute(sql: "CREATE TABLE t (v TEXT)")
            try db.execute(sql: "INSERT INTO t VALUES ('SECRET-ROW')")
        }
        try theirs.close()
        let folder = source.appending(path: "opencode", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let own = try DatabaseQueue(path: folder.appending(path: "opencode.db").path(percentEncoded: false))
        try await own.write { db in
            try db.execute(sql: "CREATE TABLE t (v TEXT)")
            try db.execute(sql: "INSERT INTO t VALUES ('task-row')")
        }
        try own.close()
        let link = source.appending(path: "swap")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
        Self.seal(secret, true)
        defer { Self.seal(secret, false) }
        let swapper = Swapper(folder, link)
        var copies = 0
        var failures: [String] = []
        for _ in 0..<60 {
            // The database's own folder, swapped for a link: the copy follows the swap into neither, and holds either
            // the task's database or none.
            for path in ["opencode", "opencode/opencode.db"] {
                let key: String
                do { key = try await supervisor.seed(account: "a", from: "a/one", paths: [path]) } catch {
                    failures.append("\(error)")
                    continue
                }
                let home = EngineHomes.home(root: root, key: key)
                let found = Self.contains(home, "SECRET")
                #expect(found == nil, "a copy held the other database: \(found ?? "")")
                if Self.contains(home, "task-row") != nil { copies += 1 }
                try? FileManager.default.removeItem(at: home)
            }
        }
        swapper.stop()
        // A copy refuses any folder that changes under it, so on a fast runner none may get through while the swap
        // runs (on 8 December none of 120 did): that the copy works is shown with the folder back in place.
        func plain(_ url: URL) -> String {
            let path = url.path(percentEncoded: false)
            return path.hasSuffix("/") ? String(path.dropLast()) : path
        }
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: plain(folder))) != nil {
            _ = renamex_np(plain(folder), plain(link), UInt32(RENAME_SWAP))
        }
        for path in ["opencode", "opencode/opencode.db"] {
            let key = try await supervisor.seed(account: "a", from: "a/one", paths: [path])
            let home = EngineHomes.home(root: root, key: key)
            #expect(Self.contains(home, "SECRET") == nil)
            #expect(Self.contains(home, "task-row") != nil, "the copy of \(path) missed the task's database")
            try? FileManager.default.removeItem(at: home)
        }
        print("ForkSeedRaceTests: \(copies) of 120 copies got through the swap; \(Array(Set(failures).prefix(3)))")
    }
}
