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

    /// Developer access is for workspace tools. An app with fewer asking for it alone gets no window (a yes would
    /// change nothing): the answer says it isn't given, and why.
    @Test func developerAccessWithoutWorkspaceToolsIsntAskedFor() async throws {
        let asked = Recorder()
        let stack = try await Stack.start(
            port: 47906,
            approve: { request in
                asked.add(request.current == nil ? "pair" : "more")
                return Router.PairingAnswer(accounts: ["brokered"], remember: true, sandbox: .developer)
            })
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Tools", scope: ["tools": "app-only"])
        let answer = try await app.request("agneta/requestAccess", ["scope": ["sandbox": "developer"]])
        #expect(answer["changed"]?.boolValue == false)
        #expect(asked.all == ["pair"])
        let unmet = answer["unmet"]?.arrayValue ?? []
        #expect(unmet.contains { $0["sandbox"]?.stringValue == "developer" }, "\(unmet)")
    }

    /// The window shows the grant as it was when the app asked. What the user changes in Settings while it's open (a
    /// provider taken away, Contained chosen) stays changed when they allow what was asked: Allow adds what was asked
    /// for, and doesn't put back what the window still showed.
    @Test func aSettingsChangeWhileTheWindowIsOpenStays() async throws {
        let router = LockedValue<Router?>(nil)
        let stack = try await Stack.start(
            port: 47900,
            approve: { request in
                guard let current = request.current else {
                    return Router.PairingAnswer(
                        accounts: ["brokered", "native"], remember: true, sandbox: .developer)
                }
                try? await router.value?.setAccess(
                    grant: current.id, accounts: ["brokered"], engines: .all, sandbox: .contained)
                // As the window answers: everything it showed ticked, the mode it showed.
                return Router.PairingAnswer(
                    accounts: current.accounts, remember: true, sandbox: request.sandbox)
            })
        defer { stack.stop() }
        router.set(stack.router)
        let more = stack.root.appending(path: "more", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: more, withIntermediateDirectories: true)
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Changed")
        let folder = JSONValue.string(more.path(percentEncoded: false))
        let answer = try await app.request(
            "agneta/requestAccess", ["scope": ["tools": "workspace", "folders": [folder]]])
        #expect(answer["changed"]?.boolValue == true)
        #expect(answer["access"]?["providers"]?.arrayValue?.count == 1, "a provider taken away in Settings came back")
        #expect(answer["access"]?["scope"]?["sandbox"]?.stringValue == "contained", "developer access came back")
        let folders = answer["access"]?["scope"]?["folders"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(folders.contains(more.realFileURL.path(percentEncoded: false)))
    }

    /// Settings widening the grant while the window is open stays too: a provider added, every engine allowed,
    /// developer access chosen. The window still shows the grant as it was; an answer that leaves all of it as shown
    /// takes none of that back.
    @Test func aSettingsWideningWhileTheWindowIsOpenStays() {
        var shown = Router.Grant(app: "Example App", accounts: ["a1"])
        shown.engines = .only(["goose"]); shown.sandbox = .contained; shown.tools = .workspace
        var current = shown
        current.accounts = ["a1", "a2"]; current.engines = .all; current.sandbox = .developer
        let more = Router.MoreAccess(
            tools: .workspace, folders: [URL(filePath: "/tmp/more")], kinds: [], engines: [], developer: false)
        let answer = Router.PairingAnswer(
            accounts: shown.accounts, engines: shown.engines, remember: true, sandbox: shown.sandbox)
        let changed = Router.granting(answer, more: more, to: current, shown: shown, workspace: nil)
        #expect(changed.accounts == ["a1", "a2"], "a provider added in Settings was dropped")
        #expect(changed.engines == .all, "engines allowed in Settings were cut back")
        #expect(changed.sandbox == .developer, "developer access chosen in Settings was taken back")
        #expect(changed.folders.contains("/tmp/more"))
        // What the user changes in the window still applies: unticking a provider it showed, lowering the mode, and
        // the engines asked for that they allow.
        let narrowed = Router.granting(
            Router.PairingAnswer(accounts: [], engines: .only(["codex"]), remember: true, sandbox: .contained),
            more: Router.MoreAccess(tools: .workspace, folders: [], kinds: [], engines: ["codex"], developer: false),
            to: current, shown: Router.Grant(app: "Example App", accounts: ["a1"], sandbox: .developer), workspace: nil)
        #expect(narrowed.accounts == ["a2"]); #expect(narrowed.sandbox == .contained)
    }

    /// Settings changes made during the more-access write stay in the grant, including fields the request also edits.
    @Test func settingsChangesWhileMoreAccessIsSavedStay() async throws {
        let router = LockedValue<Router?>(nil)
        let stack = try await Stack.start(
            port: 47914,
            commit: { _, grant, _ in
                // While the first write of the approval is suspended, Settings changes the existing grant.
                if grant.accounts.count == 2, grant.limits == .none, grant.engines == .all {
                    try await router.value?.setAccess(
                        grant: grant.id, accounts: ["brokered"], engines: .only(["goose"]), sandbox: .contained)
                    try await router.value?.setLimits(grant: grant.id, limits: AppLimits(atOnce: 1))
                }
            },
            approve: { request in
                Router.PairingAnswer(
                    accounts: request.current == nil ? ["brokered"] : ["brokered", "native"], remember: true)
            })
        router.set(stack.router)
        defer { router.set(nil); stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Busy")
        let grant = try #require(await stack.router.tokens.values.first { $0.app == "Busy" }?.id)
        _ = try await app.request("agneta/requestAccess", ["scope": ["providers": ["claude"]]])
        let now = try #require(await stack.router.tokens.values.first { $0.id == grant })
        #expect(now.accounts == ["brokered", "native"], "the more-access answer was lost")
        #expect(now.limits == AppLimits(atOnce: 1), "the limit set meanwhile was undone")
        #expect(now.engines == .only(["goose"]), "the engines removed meanwhile came back")
    }

    /// One request waits for the user at a time, also when two arrive at once (an app Agneta can't verify is sent a
    /// code first, which is a wait): the second is refused, not shown as a second window.
    @Test func twoRequestsAtOnceAskTheUserOnce() async throws {
        let asked = Recorder()
        let stack = try await Stack.start(
            port: 47901,
            approve: { request in
                guard request.current != nil else {
                    return Router.PairingAnswer(accounts: ["brokered"], remember: true)
                }
                asked.add("more")
                try? await Task.sleep(for: .milliseconds(300))
                return Router.PairingAnswer(accounts: ["brokered", "native"], remember: true)
            })
        defer { stack.stop() }
        let app = AppClient(port: stack.port)
        defer { app.close() }
        try await app.pairAndInitialize("Twice")
        async let first: JSONValue? = try? app.request("agneta/requestAccess", ["scope": ["providers": ["claude"]]])
        async let second: JSONValue? = try? app.request("agneta/requestAccess", ["scope": ["providers": ["claude"]]])
        let answers = await [first, second]
        #expect(asked.all.count == 1, "\(asked.all)")
        #expect(answers.compactMap { $0 }.count == 1)
    }
}

/// Saving a grant and removing it are ordered: a save that lands first is deleted with the grant; one that comes after
/// finds it removed and saves nothing (Remove Access while Settings, the app or a pairing changes the grant).
@Test func aRemovedGrantIsNeverSavedAgain() throws {
    let removed = RemovedGrants()
    var saved: [String] = []
    removed.unlessRemoved("g") { saved.append("before") }
    removed.remove("g") { saved.removeAll() }
    removed.unlessRemoved("g") { saved.append("after") }
    removed.unlessRemoved("other") { saved.append("other") }
    #expect(saved == ["other"])
}

final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
