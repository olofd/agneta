import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

#if compiler(>=6.2)
    import Speech
#endif

public let mediaExtension = "agneta/media"

public struct MediaCapabilities: Codable, Sendable, Equatable {
    public let image, audio, video, transcript, videoFrame: Bool
    public let imageTypes: [String]
    public let maxImages, maxBytes: Int
    /// Whether `agneta/steer` takes the same media as a prompt on this session; nil on an older host (no).
    public let steering: Bool?
}

public enum TranscriptSource: String, Sendable { case audio, video }

public struct MediaDelivery: Codable, Sendable, Equatable {
    public let index: Int
    public let source, representation: String
    public let atMs: Int64?
}

public struct MediaIssue: Codable, Sendable, Equatable {
    public let index: Int
    public let reason: String
}

private let maxBytes = 8 << 20

private func rasterType(_ bytes: Data) -> String? {
    guard bytes.count <= maxBytes else { return nil }
    if bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) { return "image/png" }
    if bytes.starts(with: [255, 216, 255]) { return "image/jpeg" }
    if bytes.starts(with: "GIF87a".utf8) || bytes.starts(with: "GIF89a".utf8) { return "image/gif" }
    if bytes.starts(with: "RIFF".utf8) && bytes.dropFirst(8).starts(with: "WEBP".utf8) { return "image/webp" }
    return nil
}

/// Load only a file chosen by the user or app, never a path from the engine. No network URLs or final symlinks.
private func readImage(_ file: URL) throws -> Data {
    guard file.isFileURL else { throw AgnetaError(.invalidParams, "Choose a local file.") }
    let fd = open(file.path(percentEncoded: false), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes,
        let data = try handle.read(upToCount: maxBytes + 1), data.count == info.st_size
    else { throw AgnetaError(.invalidParams, "Choose a regular image file up to 8 MiB.") }
    return data
}

extension ContentBlock {
    public static func image(_ bytes: Data) throws -> Self {
        guard let mime = rasterType(bytes) else {
            throw AgnetaError(.invalidParams, "Expected PNG, JPEG, GIF or WebP data up to 8 MiB.")
        }
        return .image(data: bytes.base64EncodedString(), mimeType: mime)
    }

    public static func image(contentsOf file: URL) throws -> Self { try image(readImage(file)) }

    public static func transcript(_ text: String, source: TranscriptSource = .audio) throws -> Self {
        guard text.utf8.count <= maxBytes, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgnetaError(.invalidParams, "Provide nonempty transcript text up to 8 MiB.")
        }
        return try Self(raw: [
            "type": "text", "text": .string(text),
            "_meta": [
                mediaExtension: [
                    "source": .string(source.rawValue), "representation": "transcript"
                ]
            ]
        ])
    }

    public static func videoFrame(_ bytes: Data, atMs: Int64) throws -> Self {
        guard (0...9_007_199_254_740_991).contains(atMs) else {
            throw AgnetaError(.invalidParams, "Expected nonnegative integer milliseconds.")
        }
        var fields = try image(bytes).raw.object!
        fields["_meta"] = [mediaExtension: ["source": "video", "representation": "frame", "atMs": .integer(atMs)]]
        return try Self(raw: .object(fields))
    }
}

/// A returned raster image. Render with Image(nsImage:) after decoding, or use thumbnail() for a bounded preview.
public struct Artwork: Sendable, Equatable {
    public enum Source: String, Sendable { case agent, tool, file }
    public let source: Source
    public let toolCallID: String?
    public let mimeType: String
    public let data: Data

    public init(contentsOf file: URL) throws {
        data = try readImage(file)
        guard let type = rasterType(data) else { throw AgnetaError(.invalidParams, "Unsupported image.") }
        mimeType = type
        source = .file
        toolCallID = nil
    }

    fileprivate init?(_ block: JSONValue, tool: String? = nil) {
        guard block["type"]?.string == "image", let text = block["data"]?.string,
            text.utf8.count <= 4 * ((maxBytes + 2) / 3), let bytes = Data(base64Encoded: text),
            bytes.base64EncodedString() == text, let type = rasterType(bytes), type == block["mimeType"]?.string
        else { return nil }
        source = tool == nil ? .agent : .tool
        toolCallID = tool
        mimeType = type
        data = bytes
    }

    public func thumbnail(maxPixels: Int = 1024) -> CGImage? {
        guard (1...4096).contains(maxPixels), let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels
            ] as CFDictionary)
    }
}

extension SessionUpdate {
    public var artwork: [Artwork] {
        if kind == "agent_message_chunk", let content, let image = Artwork(content.raw) { return [image] }
        guard kind == "tool_call" || kind == "tool_call_update", let toolCallID else { return [] }
        return (raw["content"]?.array ?? []).compactMap {
            guard $0["type"]?.string == "content", let block = $0["content"] else { return nil }
            return Artwork(block, tool: toolCallID)
        }
    }
}

/// Optional local preparation in the calling app. Agneta never receives the original path or recording.
public enum MediaPreparation {
    /// Sample stills across a local movie. Actual presentation times travel with the resulting JPEGs.
    public static func frames(from file: URL, count: Int = 4) async throws -> [ContentBlock] {
        guard file.isFileURL, (1...8).contains(count) else {
            throw AgnetaError(.invalidParams, "Choose a local movie and 1 to 8 frames.")
        }
        let movie = AVURLAsset(
            url: file,
            options: [
                AVURLAssetAllowsCellularAccessKey: false,
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
        let seconds = try await movie.load(.duration).seconds
        guard seconds.isFinite, seconds > 0 else {
            throw AgnetaError(.invalidParams, "The movie has no finite duration.")
        }
        let generator = AVAssetImageGenerator(asset: movie)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        var blocks: [ContentBlock] = []
        var total = 0
        for index in 0..<count {
            try Task.checkCancellation()
            let time = CMTime(seconds: seconds * (Double(index) + 0.5) / Double(count), preferredTimescale: 60000)
            let (image, actual) = try await generator.image(at: time)
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
            else {
                throw AgnetaError(.internalError, "Couldn't create JPEG.")
            }
            CGImageDestinationAddImage(
                destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(destination), let ms = Int64(exactly: (actual.seconds * 1000).rounded())
            else {
                throw AgnetaError(.invalidParams, "Couldn't extract a frame.")
            }
            total += bytes.length
            guard total <= maxBytes else { throw AgnetaError(.invalidParams, "Request fewer frames.") }
            blocks.append(try .videoFrame(bytes as Data, atMs: ms))
        }
        return blocks
    }

    #if compiler(>=6.2)
        @available(macOS 26, *)
        public enum SpeechSupport: Sendable { case unavailable, needsInstallation, ready }

        /// Lets the UI offer installation or a manual transcript before the user chooses a file.
        @available(macOS 26, *)
        public static func speechSupport(for locale: Locale) async -> SpeechSupport {
            guard SpeechTranscriber.isAvailable,
                let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
            else { return .unavailable }
            return await SpeechTranscriber.installedLocales.contains(match) ? .ready : .needsInstallation
        }

        /// Call only after the user requests installation. No recording is involved.
        @available(macOS 26, *)
        public static func installSpeechModel(for locale: Locale) async throws {
            guard SpeechTranscriber.isAvailable,
                let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
            else { throw AgnetaError(.invalidParams, "On-device speech is unavailable for this language.") }
            let module = SpeechTranscriber(locale: match, preset: .transcription)
            let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
            try await request?.downloadAndInstall()
            guard await speechSupport(for: locale) == .ready else {
                throw AgnetaError(.invalidParams, "The speech language could not be installed.")
            }
        }

        /// Uses an already installed on-device speech model. No permission prompts, cloud fallback or model download.
        @available(macOS 26, *)
        public static func transcribe(_ file: URL, locale: Locale) async throws -> ContentBlock {
            guard file.isFileURL, SpeechTranscriber.isAvailable,
                let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale),
                await SpeechTranscriber.installedLocales.contains(match)
            else { throw AgnetaError(.invalidParams, "Choose a local recording and an installed speech language.") }
            let transcriber = SpeechTranscriber(locale: match, preset: .transcription)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let audio = try AVAudioFile(forReading: file)
            return try await withTaskCancellationHandler {
                try await analyzer.start(inputAudioFile: audio, finishAfterFile: true)
                var text = ""
                for try await result in transcriber.results {
                    try Task.checkCancellation()
                    text += String(result.text.characters)
                    guard text.utf8.count <= maxBytes else {
                        throw AgnetaError(.invalidParams, "The transcript is too long.")
                    }
                }
                try Task.checkCancellation()
                return try .transcript(text)
            } onCancel: {
                Task { await analyzer.cancelAndFinishNow() }
            }
        }
    #endif
}
