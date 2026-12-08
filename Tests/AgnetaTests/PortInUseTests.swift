import AgnetaKit
import Foundation
import Network
import Testing

@testable import Agneta

/// When the port apps connect to is taken, the panel names who holds it and says what to do, instead of "may be in use".
@Suite struct PortInUseTests {
    @Test func aTakenPortNamesItsHolderAndTheWayForward() async throws {
        let port = try Self.freePort()
        let holder = Process()
        holder.executableURL = URL(filePath: "/usr/bin/nc")
        holder.arguments = ["-l", "127.0.0.1", "\(port)"]
        holder.standardInput = Pipe()
        holder.standardOutput = FileHandle.nullDevice
        try holder.run()
        defer { holder.terminate() }
        // Until nc listens.
        var seen: PortInUse.Holder?
        for _ in 0..<100 where seen == nil {
            seen = PortInUse.holder(of: port)
            if seen == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(seen?.name == "nc")
        #expect(seen?.pid == holder.processIdentifier)
        #expect(seen?.bundleID == nil)

        let server = try WebSocketServer(port: UInt16(port))
        defer { server.stop() }
        do {
            try await server.start()
            Issue.record("listened on a port nc holds")
        } catch {
            let problem = PortInUse.problem(error, port: port, holder: seen)
            #expect(
                problem == "nc is using port \(port), which apps connect to Agneta on. Quit it, then choose Try Again.")
        }
    }

    @Test func wordsForEveryCase() {
        #expect(
            PortInUse.problem(NWError.posix(.EADDRINUSE), port: 47321, holder: nil)
                == "Another program is using port 47321, which apps connect to Agneta on. Quit it, then choose Try Again."
        )
        #expect(
            PortInUse.problem(NWError.posix(.EACCES), port: 47321, holder: nil)
                .hasPrefix("Agneta couldn't open port 47321, which apps connect to it on ("))
        #expect(PortInUse.name(ofProgramAt: "/Applications/Docker.app/Contents/MacOS/com.docker.backend") == "Docker")
        #expect(
            PortInUse.name(ofProgramAt: "/Applications/Agneta Dev.app/Contents/Helpers/x.app/Contents/MacOS/x")
                == "Agneta Dev")
        #expect(PortInUse.name(ofProgramAt: "/opt/homebrew/bin/node") == "node")
    }

    /// Another copy of Agneta on the port (an older one a login item started): named with its version and folder, and
    /// the way forward is to quit it. Agneta Dev, a different app, is named like any other program.
    @Test func anotherCopyOfAgnetaIsNamedWithItsVersionAndFolder() {
        let copy = PortInUse.Holder(
            pid: 794, name: "Agneta", bundleID: "com.objectivecoder.agneta", version: "0.8.0",
            folder: "/Users/someone/git/agneta/build")
        #expect(copy.isCopy(of: "com.objectivecoder.agneta"))
        #expect(!copy.isCopy(of: "com.objectivecoder.agneta.dev"))
        #expect(!copy.isCopy(of: nil))
        #expect(
            PortInUse.problem(
                NWError.posix(.EADDRINUSE), port: 47321, holder: copy, ownBundleID: "com.objectivecoder.agneta")
                == "Another copy of Agneta (0.8.0, in /Users/someone/git/agneta/build) is running and has port 47321, which apps connect to Agneta on. Quit it to use this one."
        )
        #expect(
            PortInUse.problem(
                NWError.posix(.EADDRINUSE), port: 47321, holder: copy, ownBundleID: "com.objectivecoder.agneta.dev")
                == "Agneta is using port 47321, which apps connect to Agneta on. Quit it, then choose Try Again.")
        #expect(PortInUse.abbreviated("/Users/someone/git", home: "/Users/someone") == "~/git")
        #expect(PortInUse.abbreviated("/Users/someoneelse", home: "/Users/someone") == "/Users/someoneelse")
    }

    /// The details come from the outermost app bundle around the program.
    @Test func anAppHoldersDetailsComeFromItsBundle() throws {
        let app = FileManager.default.temporaryDirectory.appending(path: "PortInUse-\(UUID().uuidString)/Holder.app")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.holder", "CFBundleShortVersionString": "1.2.3",
            "CFBundleExecutable": "Holder", "CFBundlePackageType": "APPL"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        let holder = PortInUse.holder(pid: 42, programAt: app.appending(path: "Contents/MacOS/Holder").path)
        #expect(holder.name == "Holder")
        #expect(holder.bundleID == "com.example.holder")
        #expect(holder.version == "1.2.3")
        #expect(holder.folder == app.deletingLastPathComponent().path)
    }

    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        try #require(bound)
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
