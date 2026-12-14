import AVFoundation
import Foundation
import Testing

@testable import AgnetaClient

@Suite @MainActor struct MediaTests {
    let png = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=")!

    @Test func localMovieSamplesAreTimestampedImages() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.jpeg, AVVideoWidthKey: 64, AVVideoHeightKey: 64
            ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for i in 0..<4 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixel = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            memset(CVPixelBufferGetBaseAddress(pixel)!, Int32(i * 60), CVPixelBufferGetDataSize(pixel))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            for _ in 0..<500 where !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(input.isReadyForMoreMediaData)
            try #require(frames.append(pixel, withPresentationTime: CMTime(value: Int64(i), timescale: 2)))
        }
        writer.endSession(atSourceTime: CMTime(seconds: 2, preferredTimescale: 2))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
        let samples = try await MediaPreparation.frames(from: url, count: 2)
        #expect(samples.count == 2)
        #expect(samples.allSatisfy { $0.raw["mimeType"] == "image/jpeg" })
        #expect(samples[0].raw["_meta"]?[mediaExtension]?["atMs"] == 500)
        #expect(samples[1].raw["_meta"]?[mediaExtension]?["atMs"] == 1500)
    }

    @Test func preparationAndArtworkValidation() async throws {
        let image = try ContentBlock.image(png)
        #expect(image.raw["mimeType"] == "image/png")
        #expect(try ContentBlock.transcript("hello").raw["_meta"]?[mediaExtension]?["source"] == "audio")
        #expect(try ContentBlock.videoFrame(png, atMs: 42).raw["_meta"]?[mediaExtension]?["atMs"] == 42)
        #expect(throws: AgnetaError.self) { try ContentBlock.transcript("  ") }
        #expect(throws: AgnetaError.self) { try ContentBlock.videoFrame(png, atMs: -1) }
        #expect(throws: AgnetaError.self) { try ContentBlock.image(Data([1, 2])) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try png.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try ContentBlock.image(contentsOf: file) == image)
        #expect(try Artwork(contentsOf: file).data == png)
        #expect(throws: AgnetaError.self) {
            try ContentBlock.image(contentsOf: URL(string: "https://example.com/a.png")!)
        }
        let update = try SessionUpdate(raw: ["sessionUpdate": "agent_message_chunk", "content": image.raw])
        #expect(update.artwork.first?.data == png)
        #expect(update.artwork.first?.thumbnail() != nil)
        let bad = try SessionUpdate(raw: [
            "sessionUpdate": "agent_message_chunk",
            "content": ["type": "image", "data": "bad", "mimeType": "image/png", "uri": "https://example.com"]
        ])
        #expect(bad.artwork.isEmpty)
        let tool = try SessionUpdate(raw: [
            "sessionUpdate": "tool_call", "toolCallId": "t", "content": [["type": "content", "content": image.raw]]
        ])
        #expect(tool.artwork.first?.source == .tool)
        #expect(tool.artwork.first?.toolCallID == "t")
        await #expect(throws: AgnetaError.self) {
            try await MediaPreparation.frames(from: URL(string: "https://example.com/movie")!)
        }
    }

    @Test func preflightAndReceipts() async throws {
        let host = StandIn(), client = try host.client()
        defer { client.close() }
        _ = try await client.connect()
        let old = try await client.newSession()
        #expect(old.capabilities.media == nil)
        #expect(throws: AgnetaError.self) { try old.prompt([.transcript("hello")]) }
        #expect(host.transport.calls("session/prompt").isEmpty)
        client.close()
        let newer = StandIn(); newer.extensions.append(mediaExtension)
        let client2 = try newer.client()
        defer { client2.close() }
        let block = try ContentBlock.image(png)
        newer.overrides = { method, message, socket in
            guard method == "session/prompt" else { return false }
            let id = message["params"]!["sessionId"]!.string!
            socket.update(id, ["sessionUpdate": "agent_message_chunk", "content": block.raw])
            socket.reply(
                message,
                result: [
                    "stopReason": "end_turn",
                    "_meta": [mediaExtension: [["index": 0, "source": "image", "representation": "image"]]]
                ])
            return true
        }
        _ = try await client2.connect()
        let session = try await client2.newSession()
        let turn = try session.prompt([block, .transcript("hello")])
        let result = try await turn.result
        #expect(result.media.first?.index == 0)
        #expect(result.artwork.first?.data == png)
        #expect(turn.artwork == result.artwork)
        let sent = newer.transport.calls("session/prompt").first?["params"]?["prompt"]?.array
        #expect(sent?.count == 2)
        let issue = AgnetaError.rpc(
            code: -32602, message: "bad", data: ["agneta": ["media": ["index": 1, "reason": "invalidImage"]]])
        #expect(issue.media?.index == 1 && issue.media?.reason == "invalidImage")
    }

    @Test func repeatedToolArtworkIsAccumulatedOncePerCall() async throws {
        let host = StandIn(), client = try host.client()
        defer { client.close() }
        let image = try ContentBlock.image(png)
        let other = try ContentBlock.image(png + Data([0]))
        host.overrides = { method, message, socket in
            guard method == "session/prompt" else { return false }
            let id = message["params"]!["sessionId"]!.string!
            for (kind, tool, block) in [
                ("tool_call", "first", image), ("tool_call_update", "first", image),
                ("tool_call_update", "first", other), ("tool_call", "second", image)
            ] {
                socket.update(
                    id,
                    [
                        "sessionUpdate": .string(kind), "toolCallId": .string(tool),
                        "content": [["type": "content", "content": block.raw]]
                    ])
            }
            socket.reply(message, result: ["stopReason": "end_turn"])
            return true
        }
        _ = try await client.connect()
        let turn = try await client.newSession().prompt("draw")
        let result = try await turn.result
        #expect(result.artwork.map(\.toolCallID) == ["first", "first", "second"])
        #expect(result.artwork.map(\.data) == [png, png + Data([0]), png])
        #expect(turn.artwork == result.artwork)
        #expect(turn.history.count == 4)
    }

    @Test func outgoingFrameIsBounded() async throws {
        let host = StandIn(), client = try host.client()
        defer { client.close() }
        _ = try await client.connect()
        let session = try await client.newSession()
        let turn = try session.prompt(String(repeating: "x", count: 16 * 1024 * 1024))
        await expectKind(.invalidParams) { try await turn.result }
        #expect(host.transport.calls("session/prompt").isEmpty)
        #expect(client.connection?.isOpen == true)
    }
}

#if compiler(>=6.2)
    @available(macOS 26, *)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AGNETA_TEST_SPEECH_FILE"] != nil), .timeLimit(.minutes(1)))
    func localSpeechSample() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AGNETA_TEST_SPEECH_FILE"])
        let locale = Locale(identifier: "en-US")
        guard await MediaPreparation.speechSupport(for: locale) == .ready else {
            await #expect(throws: AgnetaError.self) {
                try await MediaPreparation.transcribe(URL(filePath: path), locale: locale)
            }
            print("Speech model unavailable. Verified that transcription requires explicit installation.")
            return
        }
        let sample = try await MediaPreparation.transcribe(URL(filePath: path), locale: locale)
        #expect(sample.raw["_meta"]?[mediaExtension]?["source"] == "audio")
        #expect(sample.raw["text"]?.string?.isEmpty == false)
    }
#endif
