import Foundation
import Testing

@testable import AgnetaFakes
@testable import AgnetaKit

@Suite(.serialized, .enabled(if: GooseHarness.available && BuiltTools.shellBuilt))
struct MediaTests {
    @Test(arguments: AppScenarioTests.engines)
    func mediaReachesTheModelButBytesStayOutOfTraces(account: String) async throws {
        // Network.framework can still hold the previous listener's port while stop completes.
        let port: UInt16 = account == "dev" ? 48261 : 48263
        let stack = try await RouterIntegrationTests.Stack.start(port: port, modelPort: Int(port) + 1)
        do {
            let client = AppClient(port: stack.port)
            defer { client.close() }
            try await client.pairAndInitialize("Example")
            let session = try await client.newSession(
                cwd: stack.workspace("Media"), tools: "app-only", account: account)
            func send(_ prompt: JSONValue) async throws -> JSONValue {
                try await client.request("session/prompt", ["sessionId": .string(session), "prompt": prompt])
            }
            let png = FakeServer.swatchPNG.base64EncodedString()
            let image: JSONValue = [
                "type": "image", "mimeType": "image/png", "data": .string(png), "uri": "https://example.invalid/ignore"
            ]
            let frame = image.setting(
                "_meta", to: ["agneta/media": ["source": "video", "representation": "frame", "atMs": 450]])
            let transcript: JSONValue = [
                "type": "text", "text": "Hello from the fjord",
                "_meta": ["agneta/media": ["source": "audio", "representation": "transcript"]]
            ]
            for (block, reason) in [
                (
                    [
                        "type": "resource",
                        "resource": ["uri": "data:audio/wav;base64,privateBytes", "blob": "privateBlob"]
                    ], "unsupported"
                ),
                (image.setting("type", to: "audio"), "unsupported"),
                (image.setting("type", to: "video"), "unsupported"),
                (image.setting("data", to: "not base64"), "invalidImage"),
                (image.setting("mimeType", to: "image/jpeg"), "invalidImage"),
                (transcript.setting("text", to: " "), "invalidTranscript"),
                (frame.setting("type", to: "text"), "invalidMarker")
            ] {
                do {
                    _ = try await send([["type": "text", "text": "never sent"], block])
                    Issue.record("Accepted \(reason)")
                } catch let error as RPCError {
                    #expect(error.data?["agneta"]?["media"]?["reason"]?.stringValue == reason)
                    #expect(error.data?["agneta"]?["media"]?["index"] == 1)
                }
            }
            let answer = try await send([["type": "text", "text": "Compare"], image, transcript, frame])
            let report = try #require(answer["_meta"]?["agneta/media"]?.arrayValue)
            #expect(report.map { $0["representation"] } == ["image", "transcript", "frame"])
            #expect(report.last?["atMs"] == 450)
            _ = try await client.request("session/close", ["sessionId": .string(session)])
            _ = try await stack.outcome(of: session)
            let model = try String(contentsOf: stack.root.appending(path: "model.log"), encoding: .utf8)
                .replacingOccurrences(of: "\\/", with: "/")
            #expect(model.contains(png) && model.contains("image_url"))
            #expect(
                model.contains("Audio transcript") && model.contains("Hello from the fjord") && model.contains("450 ms")
            )
            #expect(!model.contains("never sent") && !model.contains("example.invalid"))
            let trace = try stack.traces.text(of: session)
            #expect(!trace.contains("privateBytes") && !trace.contains("privateBlob"))
            #expect(trace.contains("[media omitted]") && !trace.contains(String(png.prefix(20))))
        } catch { await stack.stop(); throw error }
        await stack.stop()
    }
}

@Suite struct MediaContractTests {
    @Test func boundariesAndUnsupportedInput() throws {
        let image: JSONValue = [
            "type": "image", "mimeType": "image/png", "data": .string(FakeServer.swatchPNG.base64EncodedString())
        ]
        func rejection(
            _ input: [JSONValue], images: Bool = true, steering: Bool = false, steersImages: Bool = false
        ) -> String? {
            do {
                _ = try PromptMedia(
                    .array(input), engine: "example", acceptsImages: images, steering: steering,
                    steersImages: steersImages)
                return nil
            } catch { return error.data?["agneta"]?["media"]?["reason"]?.stringValue }
        }
        #expect(rejection([image], images: false) == "unsupported")
        #expect(rejection([image], steering: true) == "steering")
        // An engine whose steering takes a prompt's input takes its pictures too, within the same limits.
        #expect(rejection([image], steering: true, steersImages: true) == nil)
        #expect(rejection(Array(repeating: image, count: 9), steering: true, steersImages: true) == "tooManyImages")
        #expect(rejection([image], images: false, steering: true, steersImages: true) == "unsupported")
        #expect(rejection(Array(repeating: image, count: 8)) == nil)
        #expect(rejection(Array(repeating: image, count: 9)) == "tooManyImages")
        let transcript: JSONValue = [
            "type": "text", "text": .string(String(repeating: "a", count: 8 << 20)),
            "_meta": ["agneta/media": ["source": "video", "representation": "transcript"]]
        ]
        #expect(rejection([image, transcript]) == "tooLarge")
        // A file link names a file in the session's folders; with none given, no file link goes.
        #expect(
            rejection([["type": "resource_link", "mimeType": "video/mp4", "uri": "file:///movie"]]) == "outsideFolders")
    }

    /// A file link (a picture, a recording, any file) goes as a link the engine opens with its own tools, never its
    /// bytes: only to a file that is there, inside the session's folders and outside its denied ones, through links too.
    @Test func fileLinksNameOnlyTheSessionsOwnFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agneta-links-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appending(path: "work"), outside = root.appending(path: "elsewhere")
        let secret = workspace.appending(path: "secret")
        for folder in [workspace, outside, secret] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let clip = workspace.appending(path: "take.wav"), hidden = secret.appending(path: "key.txt")
        let away = outside.appending(path: "other.wav")
        for file in [clip, hidden, away] { try Data("x".utf8).write(to: file) }
        // A link inside the workspace that points out of it.
        try FileManager.default.createSymbolicLink(
            at: workspace.appending(path: "door.wav"), withDestinationURL: away)
        var policy = SessionPolicy.fallback(workspace: workspace)
        policy.denied = [secret]
        // The session's own folders are allowed back inside its denied patterns, as the sandbox has them.
        policy.deniedPatterns = [#"\.wav$"#]
        func sent(_ file: URL, mime: String = "audio/wav") -> (reason: String?, report: [JSONValue]) {
            let link: JSONValue = [
                "type": "resource_link", "uri": .string(file.absoluteString), "name": .string(file.lastPathComponent),
                "mimeType": .string(mime)
            ]
            do {
                let media = try PromptMedia(
                    [["type": "text", "text": "Listen:"], link], engine: "example", acceptsImages: true,
                    steering: false, links: { policy.allowsLink($0) })
                #expect(media.blocks.last == link)
                return (nil, media.report)
            } catch { return (error.data?["agneta"]?["media"]?["reason"]?.stringValue, []) }
        }
        let ok = sent(clip)
        #expect(ok.reason == nil)
        #expect(ok.report == [["index": 1, "source": "file", "representation": "link"]])
        #expect(sent(clip, mime: "image/png").reason == nil)
        #expect(sent(away).reason == "outsideFolders")
        #expect(sent(hidden, mime: "text/plain").reason == "outsideFolders")
        #expect(sent(workspace.appending(path: "door.wav")).reason == "outsideFolders")
        #expect(sent(workspace.appending(path: "gone.wav")).reason == "notFound")
        #expect(sent(workspace).reason == "notFound")
    }

    @Test func mediaResourceURIsCannotHideBehindOptionalMIME() {
        for mime: JSONValue? in [nil, .null, "text/plain"] {
            let resource: JSONValue = ["uri": "DaTa:AuDiO/wav;base64,privateBytes", "blob": "privateBlob"]
            let payload = resource.setting("mimeType", to: mime)
            for block: JSONValue in [
                payload.setting("type", to: "resource_link"), ["type": "resource", "resource": payload]
            ] {
                do {
                    _ = try PromptMedia([block], engine: "example", acceptsImages: true, steering: false)
                    Issue.record("Accepted a media data URL")
                } catch { #expect(error.data?["agneta"]?["media"]?["reason"] == "unsupported") }
                let masked = SecretMask.mask(block, exact: [])
                let value = masked["resource"] ?? masked
                #expect(value["uri"] == "[media omitted]" && value["blob"] == "[media omitted]")
            }
        }
    }

    @Test func codexToolImagesBecomeInlineArtworkOnce() {
        let png = FakeServer.swatchPNG.base64EncodedString()
        let block: JSONValue = ["type": "image", "data": .string(png), "mimeType": "image/png"]
        let event: JSONValue = [
            "sessionUpdate": "tool_call_update", "toolCallId": "t", "rawOutput": ["result": ["content": [block]]]
        ]
        let stub = URL(filePath: "/unused")
        let adapter = CodexAdapter(
            node: stub, script: stub, cli: InstalledCLI(path: stub, version: nil, source: "path"))
        let exposed = adapter.presentingArtwork(in: event)
        #expect(exposed["content"]?.arrayValue?.first?["content"] == block)
        #expect(adapter.presentingArtwork(in: exposed) == exposed)
        let generated: JSONValue = ["revisedPrompt": "design", "result": .string(png), "savedPath": "private"]
        let masked = SecretMask.mask(generated, exact: [])
        #expect(masked["result"] == "[media omitted]" && masked["savedPath"] == "[media omitted]")
    }
}
