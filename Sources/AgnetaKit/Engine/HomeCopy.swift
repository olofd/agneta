// A native fork's fresh engine home starts with a copy of what its source's home holds of the conversation
// (EngineSupervisor.seed), taken while the source's engine may still be writing it. So the copy is never torn: an
// SQLite database goes through SQLite's backup API (one consistent snapshot, its write-ahead log included), never
// with its -wal, -shm or -journal beside it; a JSON Lines file ends at its last complete line; and a link (which a
// session may have planted in its engine's home) is never followed or copied.
import Foundation
import GRDB

enum HomeCopy {
    static func copy(_ item: URL, to target: URL) throws {
        var info = stat()
        guard lstat(item.path(percentEncoded: false), &info) == 0 else { return }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            try FileManager.default.createDirectory(
                at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let names = try FileManager.default.contentsOfDirectory(atPath: item.path(percentEncoded: false))
            let databases = Set(names.filter { isDatabase(item.appending(path: $0)) })
            for name in names {
                // A database's own companions come with its snapshot, never as files of their own.
                if databases.contains(where: { name == $0 + "-wal" || name == $0 + "-shm" || name == $0 + "-journal" }) {
                    continue
                }
                try copy(item.appending(path: name), to: target.appending(path: name))
            }
        case S_IFREG:
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            if isDatabase(item) {
                try backup(item, to: target)
            } else if item.pathExtension == "jsonl" {
                try wholeLines(item, to: target)
            } else {
                try FileManager.default.copyItem(at: item, to: target)
            }
        default:
            return // links, sockets, devices: nothing of a conversation
        }
    }

    static func isDatabase(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            let handle = FileHandle(forReadingAtPath: url.path(percentEncoded: false))
        else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
    }

    static func backup(_ source: URL, to target: URL) throws {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(5)
        let from = try DatabaseQueue(path: source.path(percentEncoded: false), configuration: configuration)
        let to = try DatabaseQueue(path: target.path(percentEncoded: false))
        try from.backup(to: to)
        try from.close()
        try to.close()
    }

    static func wholeLines(_ source: URL, to target: URL) throws {
        let data = try Data(contentsOf: source)
        let end = data.lastIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.startIndex
        try data[data.startIndex..<end].write(to: target)
    }
}
