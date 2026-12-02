// When Agneta can't open the port apps connect to: who holds it, said in words with a way forward (quit that
// program, then Try Again), rather than "may be in use" and a pointer to Settings, where nothing changes it.
import AgnetaKit
import Darwin
import Foundation
import Network

enum PortInUse {
    /// What the panel says when listening on `port` failed with `error`.
    static func problem(_ error: any Error, port: Int, holder: String?) -> String {
        guard case NWError.posix(.EADDRINUSE) = error else {
            return "Agneta couldn't open port \(port), which apps connect to it on (\(error.localizedDescription))."
        }
        let who = holder.map { "\($0) is using" } ?? "Another program is using"
        return "\(who) port \(port), which apps connect to Agneta on. Quit it, then choose Try Again."
    }

    /// The program listening on `port` other than Agneta, by name: nil when none can be seen (another user's or
    /// root's can't). It scans every process's sockets, so run it off the main thread.
    static func holder(of port: Int) -> String? {
        let pids = PeerIdentity.listeners(on: [.port(port)])[.port(port)] ?? []
        guard let pid = pids.first(where: { $0 != getpid() }) else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return name(
            ofProgramAt: String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    /// A program's name as the user knows it: its outermost app bundle's ("Docker" for a helper inside Docker.app),
    /// or the program's own file name.
    static func name(ofProgramAt path: String) -> String {
        if let app = path.split(separator: "/").first(where: { $0.hasSuffix(".app") }) {
            return String(app.dropLast(4))
        }
        return (path as NSString).lastPathComponent
    }
}
