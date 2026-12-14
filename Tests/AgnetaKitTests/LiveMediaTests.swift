// Manual check against one existing ChatGPT account home, with an isolated workspace and a synthetic image.
import Foundation
import Testing

@testable import AgnetaFakes
@testable import AgnetaKit

@Test(.enabled(if: ProcessInfo.processInfo.environment["AGNETA_MEDIA_ACCOUNT_HOME"] != nil))
func liveMediaRoundTrip() async throws {
    let accountHome = URL(filePath: try #require(ProcessInfo.processInfo.environment["AGNETA_MEDIA_ACCOUNT_HOME"]))
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-real-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory
    ).realFileURL
    try FileManager.default.createDirectory(at: root.appending(path: "work"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let bearer = Router.newToken()
    let mcp = try await FakeServer.mcp(
        port: 47489, bearer: bearer, log: root.appending(path: "mcp.log"))
    defer { mcp.stop() }
    let traces = Traces(folder: root.appending(path: "agneta/Traces", directoryHint: .isDirectory))

    let account = "codex"
    let bin = GooseHarness.repo.appending(path: "Engines/bin/\(GooseHarness.arch)")
    let installer = RuntimeInstaller(
        lockFile: GooseHarness.repo.appending(path: "Engines/codex-cli.lock"),
        runtimes: accountHome.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Runtimes"))
    let cli = try #require(installer.verified("codex-cli", executable: "bin/codex"))
    let codex = CodexAdapter(
        node: bin.appending(path: "node-runtime/bin/node"), script: bin.appending(path: "codex-acp/dist/index.js"),
        cli: InstalledCLI(path: cli, version: try installer.asset("codex-cli").version, source: "agneta"))
    let supervisor = EngineSupervisor(
        .init(shellTool: BuiltTools.shell, root: root.appending(path: "agneta"), traces: traces),
        accounts: [
            account: ProviderSetup(
                kind: .chatGPT, subscription: SubscriptionAccount(route: .chatGPT, home: accountHome))
        ])
    let router = Router(
        context: PolicyContext(
            userHome: FileManager.default.homeDirectoryForCurrentUser,
            agnetaRoots: [
                root.appending(path: "agneta"),
                accountHome.deletingLastPathComponent().deletingLastPathComponent().realFileURL
            ]),
        engines: supervisor, traces: traces
    ) { _ in nil }
    // Only the in-process test client knows this temporary grant. Never approve a loopback caller.
    let token = Router.newToken()
    let workspace = root.appending(path: "work").realFileURL.path(percentEncoded: false)
    await router.restore([
        Router.hash(token): Router.Grant(
            app: "Media probe", accounts: [account],
            engines: .only(["codex"]), tools: .appOnly, folders: [workspace], sandbox: .contained)
    ])
    await router.setCatalog(EngineCatalog(ready: [codex]))
    await router.add(account: account, label: "ChatGPT", runner: .native, kind: .chatGPT, billing: "subscription")
    let server = try WebSocketServer(port: 47488)
    try await server.start()
    defer { server.stop() }
    Task { for await connection in server.connections { Task { await router.serve(connection) } } }
    let app = AppClient(port: 47488)
    defer { app.close() }
    do {
        let other = AppClient(port: 47488)
        defer { other.close() }
        for (method, params, code): (String, JSONValue, Int64) in [
            ("agneta/pair", ["name": "Media probe"], -32002),
            ("session/new", ["cwd": .string(workspace)], Router.notPaired.code)
        ] {
            do {
                _ = try await other.request(method, params)
                throw ProbeError.otherClientAccepted
            } catch let refusal as RPCError { try #require(refusal.code == code) }
        }
        _ = try await app.request(
            "initialize",
            [
                "protocolVersion": 1, "clientCapabilities": [:],
                "_meta": ["agneta": ["token": .string(token)]]
            ])
        do {
            _ = try await app.request(
                "session/new",
                [
                    "cwd": .string(accountHome.path(percentEncoded: false)),
                    "_meta": [SessionPolicy.key: ["tools": "app-only", "sandbox": "contained"]]
                ])
            throw ProbeError.outsideWorkspaceAccepted
        } catch let refusal as RPCError { try #require(refusal.code == RPCError.invalidParams) }
        let created = try await app.request(
            "session/new",
            [
                "cwd": .string(root.appending(path: "work").path(percentEncoded: false)),
                "mcpServers": [
                    [
                        "type": "http", "name": "app", "url": "http://127.0.0.1:47489/mcp",
                        "headers": [["name": "Authorization", "value": .string("Bearer \(bearer)")]]
                    ]
                ],
                "_meta": [
                    "agneta": [
                        "account": .string(account), "engine": "codex"
                    ],
                    SessionPolicy.key: [
                        "tools": "app-only", "approval": "never-ask", "sandbox": "contained", "network": "none"
                    ],
                    "agneta/instructions": ["text": "You are testing a tool connection. Be very brief."],
                    "agneta/trace": ["live": true]
                ]
            ])
        let session = try #require(created["sessionId"]?.stringValue)
        let options =
            created["configOptions"]?.arrayValue?.first { $0["id"]?.stringValue == "model" }?["options"]?.arrayValue
            ?? []

        let model = try #require(
            options.compactMap { $0["value"]?.stringValue }.first { $0.lowercased().contains("luna") })
        _ = try await app.request(
            "session/set_config_option", ["sessionId": .string(session), "configId": "model", "value": .string(model)])
        let png = FakeServer.swatchPNG.base64EncodedString()
        let reply = try await app.request(
            "session/prompt",
            [
                "sessionId": .string(session),
                "prompt": [
                    [
                        "type": "text",
                        "text":
                            "Which primary color is strongest in the attached image? Reply with only that color. Do not use tools."
                    ],
                    ["type": "image", "mimeType": "image/png", "data": .string(png)]
                ]
            ])
        print("Media check", model, app.text(session).prefix(80))
        #expect(app.text(session).lowercased().contains("blue"))
        #expect(reply["_meta"]?["agneta/media"]?.arrayValue?.count == 1)
        _ = try await app.prompt(session, "Call the app swatch tool exactly once and tell me the color returned.")
        let returned = app.updates(session).flatMap { $0["content"]?.arrayValue ?? [] }.contains {
            $0["content"]?["data"]?.stringValue == png
        }
        if !returned {
            for event in app.updates(session) where event["toolCallId"] != nil {
                print(
                    "Tool update", event["status"]?.stringValue ?? "-",
                    event["rawOutput"]?.objectValue?.keys.sorted() ?? [],
                    event["content"]?.arrayValue?.map { $0["content"]?["type"]?.stringValue ?? "-" } ?? [])
            }
        }
        #expect(returned)
        _ = try await app.request("session/close", ["sessionId": .string(session)])
    } catch {
        server.stop()
        await router.shutdown()
        await supervisor.stopAll()
        throw error
    }
    server.stop()
    await router.shutdown()
    await supervisor.stopAll()
}

private enum ProbeError: Error { case otherClientAccepted, outsideWorkspaceAccepted }
