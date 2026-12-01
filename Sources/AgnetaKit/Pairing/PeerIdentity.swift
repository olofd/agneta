// Who is on the other end of a loopback connection? At pairing time Agneta
// finds the process that owns the client's TCP port and reads its code
// signature, so the approval window can say "Verified: Example App, signed by its
// developer" instead of trusting a name the app sent. This identifies the
// peer at that moment; afterwards the pairing token is the credential.
import Darwin
import Foundation
import Security

public struct PeerIdentity: Sendable, Equatable {
    public var pid: pid_t
    public var path: String?
    /// The signing identifier, e.g. com.example.app.
    public var identifier: String?
    /// The Apple team ID, nil for ad hoc or unsigned code.
    public var team: String?
    /// True when the running code's signature is valid.
    public var valid: Bool
    /// Signed with an Apple-issued certificate (Developer ID, App Store) and a team: who it claims to be is
    /// checkable. Ad hoc and self-signed code is valid but not trusted (anyone can sign ad hoc
    /// with any app's identifier).
    public var trusted: Bool = false

    /// Every local process holding the established TCP connection from `port` to Agneta's `serverPort` (both ends
    /// must match: the local port alone could pick an unrelated socket). Usually one; more when the socket was
    /// passed on, to a child that inherited it or by descriptor passing.
    public static func owners(ofLoopbackPort port: Int, serverPort: Int, excluding: pid_t = getpid()) -> [pid_t] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        let holders = pids.prefix(Int(max(count, 0))).filter {
            $0 > 0 && $0 != excluding && owns(pid: $0, port: port, serverPort: serverPort)
        }
        // The test process connects to itself; accept it when nothing else matches.
        if holders.isEmpty, owns(pid: excluding, port: port, serverPort: serverPort) { return [excluding] }
        return holders
    }

    static func owns(pid: pid_t, port: Int, serverPort: Int) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard used > 0 else { return false }
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let got = proc_pidfdinfo(
                pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size))
            guard got == Int32(MemoryLayout<socket_fdinfo>.size), info.psi.soi_kind == Int32(SOCKINFO_TCP) else {
                continue
            }
            let tcp = info.psi.soi_proto.pri_tcp
            let local = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)))
            let foreign = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_fport)))
            if local == port, foreign == serverPort, tcp.tcpsi_state == TSI_S_ESTABLISHED { return true }
        }
        return false
    }

    /// Reads the code signature of a running process.
    public static func of(pid: pid_t) -> PeerIdentity {
        of(pid: pid, attributes: [kSecGuestAttributePid: NSNumber(value: pid)])
    }

    /// Reads the code signature of the process `attributes` name (its pid, or its audit token, which names one
    /// process instance only).
    static func of(pid: pid_t, attributes: [CFString: Any]) -> PeerIdentity {
        var identity = PeerIdentity(pid: pid, path: nil, identifier: nil, team: nil, valid: false)
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        if length > 0 {
            identity.path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess, let code
        else {
            return identity
        }
        identity.valid = SecCodeCheckValidity(code, [], nil) == errSecSuccess
        var requirement: SecRequirement?
        if SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess,
            let requirement
        {
            identity.trusted = SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return identity }
        var info: CFDictionary?
        guard
            SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let fields = info as? [String: Any]
        else { return identity }
        identity.identifier = fields[kSecCodeInfoIdentifier as String] as? String
        identity.team = fields[kSecCodeInfoTeamIdentifier as String] as? String
        identity.trusted = identity.trusted && identity.team != nil
        return identity
    }

    /// The identity of whoever owns `port`, if it can be found.
    /// Who is on the other end. Verified only when every process holding the connection is the same signed app:
    /// a program could otherwise pass its socket to a signed app it launches and be shown as that app.
    public static func forLoopbackPort(_ port: Int, serverPort: Int) -> PeerIdentity? {
        let identities = owners(ofLoopbackPort: port, serverPort: serverPort).map(of(pid:))
        guard var first = identities.first else { return nil }
        if identities.contains(where: { !$0.trusted || $0.identifier != first.identifier || $0.team != first.team }) {
            first.trusted = false
        }
        if !Self.isAnApp(identifier: first.identifier, path: first.path) { first.trusted = false }
        return first
    }

    /// Whether a signature names one app: the main program of an app bundle, and not a runtime that runs whatever
    /// script or page it's given. A signed `node` (nodejs.org's, Developer ID), Python.app (python.org's) or
    /// Electron.app (an Electron app in development) is the same signed program for every script it runs, so their
    /// signature tells two apps apart no better than a name: they pair as apps Agneta can't verify.
    static func isAnApp(identifier: String?, path: String?) -> Bool {
        guard let identifier, let path, path.contains(".app/Contents/MacOS/") else { return false }
        return !sharedRuntimes.contains(identifier)
    }

    /// Signed runtimes that live in an app bundle (outside one, a program isn't verified at all).
    static let sharedRuntimes: Set<String> = ["com.github.Electron", "org.python.python"]
}
