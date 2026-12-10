import Darwin
import Foundation
import Testing

@testable import AgnetaKit

@Suite struct PeerIdentityTests {
    @Test func findsTheProcessBehindALoopbackPort() throws {
        // The client opens its own socket so unrelated children started by parallel tests cannot inherit it.
        let server = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(server) }
        var address = sockaddr_in(
            sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
            sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        try withUnsafeMutablePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard bind(server, $0, size) == 0, listen(server, 1) == 0, getsockname(server, $0, &size) == 0 else {
                    throw POSIXError(.EADDRINUSE)
                }
            }
        }
        let serverPort = Int(UInt16(bigEndian: address.sin_port))
        let client = try ChildProcess(
            executable: "/usr/bin/nc", arguments: ["127.0.0.1", String(serverPort)], environment: [:])
        defer { Task { await client.stop(grace: .milliseconds(100)) } }
        var waiting = pollfd(fd: server, events: Int16(POLLIN), revents: 0)
        try #require(poll(&waiting, 1, 10_000) == 1)
        var remote = sockaddr_in()
        var remoteSize = socklen_t(MemoryLayout<sockaddr_in>.size)
        let accepted = withUnsafeMutablePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(server, $0, &remoteSize) }
        }
        try #require(accepted >= 0)
        defer { close(accepted) }
        let clientPort = Int(UInt16(bigEndian: remote.sin_port))
        #expect(PeerIdentity.owners(ofLoopbackPort: clientPort, serverPort: serverPort) == [client.pid])
        // Both ends must match: the same client port towards another server isn't this connection.
        #expect(PeerIdentity.owners(ofLoopbackPort: clientPort, serverPort: serverPort == 1 ? 2 : 1).isEmpty)
        let identity = PeerIdentity.of(pid: getpid())
        #expect(identity.path?.isEmpty == false)
        // The test runner is signed ad hoc: valid, but nothing proves who made it.
        #expect(!identity.trusted)
    }

    @Test func readsASystemBinarysSignature() throws {
        let child = try ChildProcess(executable: "/bin/sleep", arguments: ["5"], environment: [:])
        let identity = PeerIdentity.of(pid: child.pid)
        #expect(identity.identifier == "com.apple.sleep")
        #expect(identity.valid)
        Task { await child.stop(grace: .milliseconds(10)) }
    }
}
