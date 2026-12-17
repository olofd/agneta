// Media stays in ordered ACP blocks. Apps prepare transcripts and video frames locally and mark them
// on the block. The router labels those representations for the engine and reports exactly what it sent.
import Foundation

public struct MediaCapabilities: Codable, Sendable, Equatable {
    public var image: Bool
    public var audio = false
    public var video = false
    public var transcript = true
    public var videoFrame: Bool
    public var imageTypes = ["image/png", "image/jpeg", "image/webp", "image/gif"]
    public var maxImages = 8
    public var maxBytes = 8 << 20
    /// Whether `agneta/steer` takes the same media as a prompt (images, frames, transcripts) on this engine.
    public var steering: Bool

    init(image: Bool, steering: Bool = false) {
        self.image = image
        self.videoFrame = image
        self.steering = image && steering
    }
}

struct PromptMedia {
    static let key = "agneta/media"
    var blocks: [JSONValue] = []
    var report: [JSONValue] = []

    /// `steering`: the input is for `agneta/steer`; `steersImages`: the engine passes media in steering on; `links`:
    /// whether a file link may name a file (SessionPolicy.allowsLink), nil where none may.
    init(
        _ prompt: JSONValue?, engine: String, acceptsImages: Bool, steering: Bool, steersImages: Bool = false,
        links: ((URL) -> Bool)? = nil
    ) throws(RPCError) {
        let limits = MediaCapabilities(image: acceptsImages, steering: steersImages)
        var images = 0, bytes = 0
        guard let input = prompt?.arrayValue else {
            throw RPCError(code: RPCError.invalidParams, message: "Expected an array of prompt content blocks.")
        }
        for (index, block) in input.enumerated() {
            let type = block["type"]?.stringValue
            let marker = block["_meta"]?[Self.key]
            func refuse(_ reason: String, _ detail: String, unsupported: Bool = false) -> RPCError {
                RPCError(
                    code: unsupported ? Router.engineCantDoThat : RPCError.invalidParams,
                    message: "prompt[\(index)]: \(detail)",
                    data: [
                        "agneta": [
                            "engine": .string(engine),
                            "media": ["index": .int(Int64(index)), "reason": .string(reason)]
                        ]
                    ])
            }
            if type == "audio" || type == "video" {
                throw refuse(
                    "unsupported",
                    "Send an explicit transcript or sampled frames. Original audio and video aren't supported.",
                    unsupported: true)
            }
            // A file link: the file stays where it is, in the session's folders, and the engine opens it with its own
            // tools (a picture or a recording too, large or many, without its bytes in the prompt). Named in the report.
            if type == "resource_link", let uri = block["uri"]?.stringValue, let url = URL(string: uri), url.isFileURL {
                guard marker == nil else {
                    throw refuse("invalidMarker", "A file link carries no agneta/media description.")
                }
                guard let links, links(url) else {
                    throw refuse("outsideFolders", "Link only to a file in the session's folders.")
                }
                var isFolder: ObjCBool = false
                guard
                    FileManager.default.fileExists(
                        atPath: url.realFileURL.path(percentEncoded: false), isDirectory: &isFolder),
                    !isFolder.boolValue
                else { throw refuse("notFound", "The linked file isn't there.") }
                blocks.append(block)
                report.append(["index": .int(Int64(index)), "source": "file", "representation": "link"])
                continue
            }
            if type == "resource" || type == "resource_link" {
                let resource = block["resource"] ?? block
                let mime = resource["mimeType"]?.stringValue?.lowercased() ?? ""
                if mime.hasPrefix("video/") || mime.hasPrefix("audio/") || mime.hasPrefix("image/")
                    || Self.isMediaURI(resource["uri"]) || Self.isMediaURI(block["uri"])
                {
                    throw refuse(
                        "unsupported", "Use an inline image, transcript or sampled frames for media.", unsupported: true
                    )
                }
            }
            guard type == "image" || marker != nil else { blocks.append(block); continue }
            guard !steering || steersImages else {
                throw refuse(
                    "steering", "Send media in the next prompt. This engine's steering only takes text.",
                    unsupported: true)
            }
            var item: JSONValue = ["index": .int(Int64(index)), "source": "image", "representation": "image"]
            var value = block
            if let marker {
                guard let fields = marker.objectValue,
                    Set(fields.keys).isSubset(of: ["source", "representation", "atMs"]),
                    let source = marker["source"]?.stringValue, source == "audio" || source == "video",
                    let representation = marker["representation"]?.stringValue
                else { throw refuse("invalidMarker", "Invalid agneta/media description.") }
                item = marker.setting("index", to: .int(Int64(index)))
                var meta = block["_meta"]?.objectValue ?? [:]
                meta[Self.key] = nil
                value = value.setting("_meta", to: meta.isEmpty ? nil : .object(meta))
                switch (type, representation) {
                case ("text", "transcript"):
                    guard marker["atMs"] == nil, let text = block["text"]?.stringValue,
                        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    else { throw refuse("invalidTranscript", "Provide a nonempty transcript.") }
                    bytes += text.utf8.count
                    value = value.setting("text", to: .string("[\(source.capitalized) transcript, text only]\n" + text))
                case ("image", "frame"):
                    guard source == "video", let ms = marker["atMs"]?.intValue, (0...9_007_199_254_740_991).contains(ms)
                    else { throw refuse("invalidFrame", "A video frame needs a nonnegative integer atMs.") }
                    blocks.append(["type": "text", "text": .string("[Sampled video frame at \(ms) ms]")])
                default: throw refuse("invalidMarker", "The block doesn't match its media description.")
                }
            }
            if type == "image" {
                guard limits.image else {
                    throw refuse("unsupported", "This engine doesn't accept images.", unsupported: true)
                }
                images += 1
                guard images <= limits.maxImages else {
                    throw refuse("tooManyImages", "Send at most \(limits.maxImages) images, including frames.")
                }
                guard let mime = value["mimeType"]?.stringValue, limits.imageTypes.contains(mime),
                    let data = value["data"]?.stringValue, !data.isEmpty, let decoded = Data(base64Encoded: data),
                    decoded.base64EncodedString() == data, Self.matches(decoded, mime)
                else {
                    throw refuse("invalidImage", "Provide base64 PNG, JPEG, WebP or GIF data matching its MIME type.")
                }
                bytes += decoded.count
                // Some adapters prefer a URI to the bytes. A prompt must always use the supplied bytes.
                value = value.setting("uri", to: nil)
            }
            guard bytes <= limits.maxBytes else { throw refuse("tooLarge", "Send at most 8 MiB of media per prompt.") }
            blocks.append(value)
            report.append(item)
        }
    }

    static func isMediaURI(_ value: JSONValue?) -> Bool {
        guard let uri = value?.stringValue else { return false }
        let prefix = uri.drop(while: { $0.isWhitespace }).prefix(11).lowercased()
        return ["data:image/", "data:audio/", "data:video/"].contains(prefix)
    }

    private static func matches(_ data: Data, _ mime: String) -> Bool {
        switch mime {
        case "image/png": data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        case "image/jpeg": data.starts(with: [255, 216, 255])
        case "image/gif": data.starts(with: "GIF87a".utf8) || data.starts(with: "GIF89a".utf8)
        case "image/webp": data.starts(with: "RIFF".utf8) && data.dropFirst(8).starts(with: "WEBP".utf8)
        default: false
        }
    }

    func reporting(_ reply: JSONValue) -> JSONValue {
        var meta = reply["_meta"]?.objectValue ?? [:]
        guard !report.isEmpty || meta[Self.key] != nil else { return reply }
        meta[Self.key] = report.isEmpty ? nil : .array(report)
        return reply.setting("_meta", to: .object(meta))
    }
}
