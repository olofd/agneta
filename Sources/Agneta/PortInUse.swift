// When Agneta can't open the port apps connect to: who holds it, said in words with a way forward (quit that
// program, then Try Again), rather than "may be in use" and a pointer to Settings, where nothing changes it. When the
// holder is another copy of Agneta itself (an older one a login item started, a build left running), it says which
// and offers to quit it: two copies of one app can't both serve its port, while Agneta and Agneta Dev, on ports of
// their own, run side by side.
import AgnetaKit
import Darwin
import Foundation
import Network

enum PortInUse {
    /// The program holding the port: its process and name, and for an app, its bundle identifier, version and folder.
    struct Holder: Equatable, Sendable {
        var pid: pid_t
        var name: String
        var bundleID: String? = nil
        var version: String? = nil
        var folder: String? = nil

        /// Another copy of the app with `bundleID`: the same identifier, in another process.
        func isCopy(of bundleID: String?) -> Bool { bundleID != nil && self.bundleID == bundleID }
    }

    /// What the panel says when listening on `port` failed with `error`.
    static func problem(
        _ error: any Error, port: Int, holder: Holder?, ownBundleID: String? = Bundle.main.bundleIdentifier
    ) -> String {
        guard case NWError.posix(.EADDRINUSE) = error else {
            return "Agneta couldn't open port \(port), which apps connect to it on (\(error.localizedDescription))."
        }
        if let holder, holder.isCopy(of: ownBundleID) {
            let details = [holder.version, holder.folder.map { "in \(abbreviated($0))" }].compactMap { $0 }
            let which = details.isEmpty ? "" : " (\(details.joined(separator: ", ")))"
            return
                "Another copy of \(holder.name)\(which) is running and has port \(port), which apps connect to Agneta on. Quit it to use this one."
        }
        let who = holder.map { "\($0.name) is using" } ?? "Another program is using"
        return "\(who) port \(port), which apps connect to Agneta on. Quit it, then choose Try Again."
    }

    /// The program listening on `port` other than Agneta: nil when none can be seen (another user's or root's
    /// can't). It scans every process's sockets, so run it off the main thread.
    static func holder(of port: Int) -> Holder? {
        let pids = PeerIdentity.listeners(on: [.port(port)])[.port(port)] ?? []
        guard let pid = pids.first(where: { $0 != getpid() }) else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return holder(
            pid: pid,
            programAt: String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    /// The holder running the program at `path`: for one inside an app bundle, the outermost bundle's details.
    static func holder(pid: pid_t, programAt path: String) -> Holder {
        var holder = Holder(pid: pid, name: name(ofProgramAt: path))
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        if let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) {
            let app = parts[...index].joined(separator: "/")
            let bundle = Bundle(path: app)
            holder.bundleID = bundle?.bundleIdentifier
            holder.version = bundle?.infoDictionary?["CFBundleShortVersionString"] as? String
            holder.folder = (app as NSString).deletingLastPathComponent
        }
        return holder
    }

    /// A program's name as the user knows it: its outermost app bundle's ("Docker" for a helper inside Docker.app),
    /// or the program's own file name.
    static func name(ofProgramAt path: String) -> String {
        if let app = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(app.dropLast(4))
        }
        return (path as NSString).lastPathComponent
    }

    /// A folder as the user reads it: the home folder as `~`.
    static func abbreviated(_ folder: String, home: String = NSHomeDirectory()) -> String {
        folder == home || folder.hasPrefix(home + "/") ? "~" + folder.dropFirst(home.count) : folder
    }
}
