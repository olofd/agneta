// Compiled into both the app and the release lock generator. Keep the original byte-for-byte
// digest format so an installation made by an older Agneta can be checked in place.
import CryptoKit
import Foundation
import Security

enum RuntimeTree {
    /// One hash of a folder's whole tree, in path order: each file's path, permissions and content, and each symbolic
    /// link's target (never followed). The markers at its top aren't part of it. Nil when something can't be read.
    static func treeHash(_ folder: URL, signedNode: Bool = false) -> String? {
        let root = folder.standardizedFileURL.path(percentEncoded: false)
        guard let walker = FileManager.default.enumerator(atPath: root) else { return nil }
        var sawNode = false
        var lines: [String] = []
        while let relative = walker.nextObject() as? String {
            guard relative != ".sha256", relative != ".content-sha256" else { continue }
            let path = root + (root.hasSuffix("/") ? "" : "/") + relative
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                let type = attributes[.type] as? FileAttributeType
            else { return nil }
            let mode = String((attributes[.posixPermissions] as? Int) ?? 0, radix: 8)
            if signedNode && relative == "node" {
                guard type == .typeRegular, let id = codeIdentity(URL(filePath: path)) else { return nil }
                sawNode = true
                lines.append("\(relative)\u{0}\(mode)\u{0}cdhash:\(id)")
                continue
            }
            switch type {
            case .typeSymbolicLink:
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
                lines.append("\(relative)\u{0}link\u{0}\(target)")
            case .typeRegular:
                guard let data = try? Data(contentsOf: URL(filePath: path), options: .mappedIfSafe) else { return nil }
                lines.append("\(relative)\u{0}\(mode)\u{0}\(sha256(data))")
            case .typeDirectory:
                lines.append("\(relative)\u{0}dir")
            default:
                return nil
            }
        }
        guard !signedNode || sawNode else { return nil }
        return sha256(Data(lines.sorted().joined(separator: "\n").utf8))
    }

    static func sha256(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// The release ships a thin, signed Mach-O. Validate it before using the CodeDirectory hash,
    /// which covers code and entitlements but is independent of the timestamp in the CMS signature.
    private static func codeIdentity(_ url: URL) -> String? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
            data.starts(with: [0xcf, 0xfa, 0xed, 0xfe]),
            SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
            SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
            let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        return hash.base64EncodedString()
    }
}

#if AGNETA_RUNTIME_PIN
    @main
    enum RuntimePin {
        static func main() {
            guard CommandLine.arguments.count == 2,
                let pin = RuntimeTree.treeHash(URL(filePath: CommandLine.arguments[1]), signedNode: true)
            else { fatalError("Could not verify the signed Codex runtime") }
            print(pin)
        }
    }
#endif
