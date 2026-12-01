// A native fork's fresh engine home starts with a copy of what its source's home holds of the conversation
// (EngineSupervisor.seed), taken while the source's engine, which a session's agent drives, may still be writing it,
// or swapping things in it. So the copy is made by descriptor, never by path: each folder and file is opened inside
// the folder already opened (`openat`, never following a link), checked by what was opened (`fstat`), and read from
// that descriptor, so a link swapped in at any moment is never followed (the reviewer's race: a file swapped for a
// link to a key in the home folder). An SQLite database, whose snapshot only SQLite can take whole while it's written,
// is copied by SQLite's backup in a process sandboxed to read only the source's home: a parent swapped for a link
// reaches nothing. A JSON Lines file ends at its last complete line, and a JSON file is read until it parses.
import Darwin
import Foundation

enum HomeCopy {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    /// Copies `path` (relative, inside the source home) to the same place in `target`. Anything that isn't a plain
    /// folder or file of the source home's own (a link, a socket, a device) is left out.
    static func copy(source: URL, path: String, to target: URL) throws {
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(".."), !parts.contains(".") else { return }
        // The home's own folder is Agneta's, made real before every start (OwnFolder): opened by path, never a link.
        var folder = open(source.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return }
        defer { close(folder) }
        for part in parts.dropLast() {
            let next = openat(folder, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { return }
            close(folder)
            folder = next
        }
        let base = parts.dropLast().reduce(source) { $0.appending(path: $1) }
        try entry(parts.last!, in: folder, at: base, to: target.appending(path: path))
    }

    private static func entry(_ name: String, in folder: Int32, at base: URL, to target: URL) throws {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        // A link (ELOOP) or something gone is left out; anything else unreadable fails the copy, never half of it.
        guard fd >= 0 else {
            if errno == ELOOP || errno == ENOENT { return }
            throw Failure(description: "can't read \(name): \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            try FileManager.default.createDirectory(
                at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let names = list(fd)
            let databases = Set(
                names.filter { name in
                    let child = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    defer { if child >= 0 { close(child) } }
                    return child >= 0 && isDatabase(child)
                })
            for child in names {
                // A database's own companions come with its snapshot, never as files of their own.
                if databases.contains(where: {
                    child == $0 + "-wal" || child == $0 + "-shm" || child == $0 + "-journal"
                }) {
                    continue
                }
                try entry(child, in: fd, at: base.appending(path: name), to: target.appending(path: child))
            }
        case S_IFREG:
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            if isDatabase(fd) {
                try backup(base.appending(path: name), readable: base, to: target)
            } else {
                try write(contents(fd, kind: target.pathExtension), to: target)
            }
        default:
            return
        }
    }

    /// The names in an open folder (its own descriptor is left open).
    private static func list(_ fd: Int32) -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let stream = fdopendir(copy) else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let item = readdir(stream) {
            let name = withUnsafeBytes(of: item.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    private static func isDatabase(_ fd: Int32) -> Bool {
        var header = [UInt8](repeating: 0, count: 16)
        return pread(fd, &header, 16, 0) == 16 && header == Array("SQLite format 3\0".utf8)
    }

    /// A file's bytes from its descriptor: a JSON Lines file to its last complete line; a JSON file read again until it
    /// parses (a writer rewriting it in place), at most a few times.
    private static func contents(_ fd: Int32, kind: String) throws -> Data {
        var data = try read(fd)
        if kind == "jsonl" {
            let end = data.lastIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.startIndex
            data = data[data.startIndex..<end]
        } else if kind == "json" {
            for _ in 0..<5 where !data.isEmpty && (try? JSONSerialization.jsonObject(with: data)) == nil {
                usleep(20_000)
                data = try read(fd)
            }
        }
        return data
    }

    private static func read(_ fd: Int32) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        var offset: off_t = 0
        while true {
            let got = pread(fd, &buffer, buffer.count, offset)
            if got < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                throw Failure(description: "read failed: \(String(cString: strerror(errno)))")
            }
            if got == 0 { return data }
            data.append(buffer, count: got)
            offset += off_t(got)
        }
    }

    /// Into the fresh home (Agneta's own, which nothing else writes), never through a link.
    private static func write(_ data: Data, to target: URL) throws {
        let fd = open(target.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure(description: "can't create \(target.lastPathComponent)") }
        defer { close(fd) }
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let wrote = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw Failure(description: "write failed: \(String(cString: strerror(errno)))")
                }
                done += wrote
            }
        }
    }

    /// SQLite's backup of a database that may be being written, run by `/usr/bin/sqlite3` under a sandbox that reads
    /// only the folder it's in (and the system) and writes only its own write-ahead index there and the copy.
    static func backup(_ database: URL, readable folder: URL, to target: URL) throws {
        let source = database.path(percentEncoded: false)
        let destination = target.path(percentEncoded: false)
        guard !destination.contains("'"), !source.contains("\""), !destination.contains("\"") else {
            throw Failure(description: "a database path Agneta can't quote")
        }
        func quote(_ path: String) -> String { "\"" + path.replacingOccurrences(of: "\\", with: "\\\\") + "\"" }
        let reads =
            [folder.path(percentEncoded: false), target.deletingLastPathComponent().path(percentEncoded: false)]
            + ["/usr", "/System", "/Library/Apple", "/private/var/db", "/dev"]
        let profile = [
            "(version 1)", "(allow default)", "(deny network*)",
            "(deny file-read-data (require-not (require-any (literal \"/\") "
                + reads.map { "(subpath \(quote($0)))" }.joined(separator: " ") + ")))",
            "(deny file-write* (require-not (require-any (literal \"/dev/null\") (literal \(quote(source + "-shm"))) "
                + "(subpath \(quote(target.deletingLastPathComponent().path(percentEncoded: false)))))))"
        ].joined(separator: "\n")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = [
            "-p", profile, "/usr/bin/sqlite3", "-bail", "file:\(source)?mode=ro", ".backup '\(destination)'"
        ]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": "/var/empty"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw Failure(description: "SQLite couldn't copy \(database.lastPathComponent): \(said)")
        }
    }
}
