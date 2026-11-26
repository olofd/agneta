import Foundation
import Testing

@testable import AgnetaKit

/// A paired app asking for more (`agneta/requestAccess`): the user decides in the approval window, which starts from
/// what the app has; a yes changes the grant in place (the same token), a no changes nothing.
@Suite(.serialized) struct MoreAccessTests {
    typealias Stack = RouterContractTests.Stack

    @Test func nothingNewIsAnsweredWithoutAskingTheUser() async throws {
        let asked = Recorder()
        let stack = try await Stack.start(
            port: 47672,
            approve: { request in
                asked.add(request.current == nil ? "pair" : "more")
                return Router.PairingAnswer(accounts: ["brokered"], remember: true)
            })
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Same")
        let answer = try await app.request("agneta/requestAccess", ["scope": ["tools": "workspace"]])
        #expect(answer["changed"]?.boolValue == false)
        #expect(answer["access"]?["scope"]?["tools"]?.stringValue == "workspace")
        #expect(asked.all == ["pair"])
    }

    @Test func aYesWidensTheGrantInPlace() async throws {
        let asked = LockedValue<Router.PairingRequest?>(nil)
        let stack = try await Stack.start(
            port: 47673,
            approve: { request in
                if request.current == nil {
                    return Router.PairingAnswer(accounts: ["brokered"], remember: true, sandbox: .contained)
                }
                asked.set(request)
                return Router.PairingAnswer(accounts: ["brokered", "native"], remember: true, sandbox: .developer)
            })
        defer { stack.stop() }
        let work = stack.root.appending(path: "work", directoryHint: .isDirectory).path(percentEncoded: false)
        let more = stack.root.appending(path: "more", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: more, withIntermediateDirectories: true)
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Wider", scope: ["tools": "read", "folders": [.string(work)]])
        let token = try #require(app.token)
        let changed = Recorder()
        await stack.router.observe { event in if case .grantChanged = event { changed.add("grant") } }
        let answer = try await app.request(
            "agneta/requestAccess",
            [
                "scope": [
                    "tools": "workspace", "folders": [.string(more.path(percentEncoded: false))],
                    "providers": ["claude"], "sandbox": "developer"
                ]
            ])
        #expect(answer["changed"]?.boolValue == true)
        let scope = try #require(answer["access"]?["scope"])
        #expect(scope["tools"]?.stringValue == "workspace" && scope["sandbox"]?.stringValue == "developer")
        #expect(scope["folders"]?.arrayValue?.count == 2)
        #expect(answer["access"]?["providers"]?.arrayValue?.count == 2)
        // The window started from what the app had, and named what it adds.
        let request = try #require(asked.value)
        #expect(request.current?.accounts == ["brokered"])
        #expect(request.tools == .workspace && request.sandbox == .developer)
        #expect(request.folders.count == 2)
        #expect(request.adds.contains("developer access"))
        #expect(changed.all == ["grant"])
        // The same token, on a new connection, has the wider grant.
        let again = AppClient(port: stack.port)
        defer { again.close() }
        let initialized = try await again.request(
            "initialize",
            ["protocolVersion": 1, "clientCapabilities": [:], "_meta": ["agneta": ["token": .string(token)]]])
        #expect(initialized["_meta"]?["agneta"]?["access"]?["scope"]?["sandbox"]?.stringValue == "developer")
    }

    @Test func aNoChangesNothing() async throws {
        let stack = try await Stack.start(
            port: 47674,
            // The stack reads nil as its default yes: an answer allowing nothing is Don't Allow.
            approve: { request in
                Router.PairingAnswer(accounts: request.current == nil ? ["brokered"] : [], remember: true)
            })
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Refused")
        do {
            _ = try await app.request("agneta/requestAccess", ["scope": ["providers": ["claude"]]])
            Issue.record("a no must fail")
        } catch let error as RPCError {
            #expect(error.code == -32002)
        }
        let access = try await app.request("agneta/access", [:])
        #expect(access["providers"]?.arrayValue?.count == 1)
    }
}

final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
