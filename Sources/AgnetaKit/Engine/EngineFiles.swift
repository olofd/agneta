// Reading files an engine can write (its transcripts and session logs, for usage): as untrusted. Every component is
// opened without following links and only on the device of the folder the reading starts from (a mount could block a
// read), only regular files with one name are read (never a FIFO, which would block, nor a device, nor a hard link to
// another task's file), and reads are bounded.
import Darwin
import Foundation

enum EngineFiles {
    /// A folder Agneta names, and the device it's on; nil when it isn't a real folder.
    static func openRoot(_ url: URL) -> (fd: Int32, device: dev_t)? {
        let fd = open(url.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            close(fd)
            return nil
        }
        return (fd, info.st_dev)
    }

    /// A folder inside `parent`, not through a link and on the same device.
    static func openFolder(_ name: String, in parent: Int32, device: dev_t) -> Int32? {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device else {
            close(fd)
            return nil
        }
        return fd
    }

    /// The size of a regular file in a folder, without following a link; nil for anything else, a hard link included.
    static func regularSize(_ name: String, in folder: Int32, device: dev_t) -> Int64? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_dev == device, info.st_nlink == 1
        else { return nil }
        return Int64(info.st_size)
    }

    /// The entries that pass `keep` among a folder's first `limit`, sorted, and how many were looked at.
    static func names(in folder: Int32, limit: Int, keep: (String) -> Bool = { _ in true }) -> (
        names: [String], examined: Int
    ) {
        let copy = dup(folder)
        guard copy >= 0 else { return ([], 0) }
        guard let directory = fdopendir(copy) else {
            close(copy)
            return ([], 0)
        }
        defer { closedir(directory) }
        var names: [String] = []
        var examined = 0
        while examined < limit, let entry = readdir(directory) {
            examined += 1
            let name = Self.name(of: entry)
            if name != "." && name != ".." && keep(name) { names.append(name) }
        }
        return (names.sorted(), examined)
    }

    /// A directory entry's name: its `d_namlen` bytes, read where they are. `readdir` packs entries at their own
    /// length, so the last in its buffer can end well before `d_name`'s 1024 bytes would: copying the field
    /// (`entry.pointee.d_name`) read past the buffer (AddressSanitizer: heap-buffer-overflow, 0.10.0).
    static func name(of entry: UnsafePointer<dirent>) -> String {
        let raw = UnsafeRawPointer(entry)
        let length = raw.loadUnaligned(fromByteOffset: MemoryLayout<dirent>.offset(of: \.d_namlen)!, as: UInt16.self)
        let start = raw + MemoryLayout<dirent>.offset(of: \.d_name)!
        return String(decoding: UnsafeRawBufferPointer(start: start, count: Int(length)), as: UTF8.self)
    }

    /// Up to `count` new bytes of a regular file from `offset`; nil when it's no longer one. Never blocks: the file
    /// is checked again once open, and opened non-blocking in case it was swapped for a FIFO in between.
    static func readNew(_ name: String, in folder: Int32, device: dev_t, from offset: Int64, count: Int) -> Data? {
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_dev == device, info.st_nlink == 1 else {
            return nil
        }
        let count = Int(min(Int64(info.st_size) - offset, Int64(count)))
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        return read > 0 ? data.prefix(read) : Data()
    }
}
