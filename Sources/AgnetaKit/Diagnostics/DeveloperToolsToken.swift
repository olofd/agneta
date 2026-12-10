// Agneta Dev's token for developer tools on this Mac (docs/DIAGNOSTICS.md, "Developer tools on this Mac"): a
// diagnostics token Agneta Dev makes itself and writes owner-only into its own data folder, beside the token the user
// creates in Settings, so a coding agent or script running as this user reaches the diagnostics server (and
// agneta-diag's grant commands) without anyone copying a token. Threat model: whoever runs as this user can already
// read Agneta Dev's data folder, traces and database included; tasks never can (Agneta's data is outside every
// session's reach, and its ports closed to engines); the released Agneta never writes it.
import Darwin
import Foundation

public enum DeveloperToolsToken {
    /// `<data root>/developer-tools`, owner-only.
    public static func folder(root: URL) -> URL { root.appending(path: "developer-tools", directoryHint: .isDirectory) }
    /// The token alone, one line.
    public static func tokenFile(root: URL) -> URL { folder(root: root).appending(path: "diagnostics-token") }
    /// The diagnostics server's address, one line (an isolated instance listens on a port of its own).
    public static func urlFile(root: URL) -> URL { folder(root: root).appending(path: "diagnostics-url") }

    /// The token for this launch: in a development build, the one written before, or a new one when there is none,
    /// it can't be read or `replace` is set, written with the server's address; in a release build, none, and any
    /// left in `root` is removed.
    public static func prepare(root: URL, url: String, development: Bool, replace: Bool = false) throws -> String? {
        guard development else {
            remove(root: root)
            return nil
        }
        let existing = replace ? nil : read(root: root)?.token
        let token = existing ?? "agd_dev_" + SecureRandom.token().replacingOccurrences(of: "=", with: "")
        try write(token: token, url: url, root: root)
        return token
    }

    /// What a developer tool reads: the token and the server's address, or nil when there is none.
    public static func read(root: URL) -> (token: String, url: String?)? {
        var attributes = stat()
        let directory = folder(root: root).path(percentEncoded: false)
        guard lstat(directory, &attributes) == 0, attributes.st_uid == geteuid(),
            attributes.st_mode & S_IFMT == S_IFDIR, attributes.st_mode & 0o077 == 0
        else { return nil }
        guard
            let token = readOwnerFile(tokenFile(root: root)), token.hasPrefix("agd_dev_"), token.utf8.count == 51,
            token.utf8.dropFirst(8).allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            })
        else { return nil }
        let url = readOwnerFile(urlFile(root: root))
        return (token, url?.isEmpty == false ? url : nil)
    }

    private static func readOwnerFile(_ url: URL) -> String? {
        let fd = open(url.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_uid == geteuid(),
            attributes.st_mode & S_IFMT == S_IFREG, attributes.st_mode & 0o077 == 0,
            let data = try? file.read(upToCount: 513), data.count <= 512
        else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func remove(root: URL) {
        try? FileManager.default.removeItem(at: folder(root: root))
    }

    /// Writes both files owner-only (0600) in an owner-only folder (0700), each replaced in one rename, so a reader
    /// never sees half a token. A folder that isn't a real directory of ours (a link) is replaced.
    static func write(token: String, url: String, root: URL) throws {
        let manager = FileManager.default
        let folder = folder(root: root)
        let path = folder.path(percentEncoded: false)
        if (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            try manager.removeItem(at: folder)
        }
        try manager.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        for (file, text) in [(tokenFile(root: root), token), (urlFile(root: root), url)] {
            let temporary = folder.appending(path: ".\(file.lastPathComponent).\(UUID().uuidString)")
            let temporaryPath = temporary.path(percentEncoded: false)
            guard manager.createFile(atPath: temporaryPath, contents: nil, attributes: [.posixPermissions: 0o600])
            else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: temporaryPath])
            }
            do {
                try Data((text + "\n").utf8).write(to: temporary)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporaryPath)
                guard rename(temporaryPath, file.path(percentEncoded: false)) == 0 else {
                    throw CocoaError(
                        .fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path(percentEncoded: false)])
                }
            } catch {
                try? manager.removeItem(at: temporary)
                throw error
            }
        }
    }
}
