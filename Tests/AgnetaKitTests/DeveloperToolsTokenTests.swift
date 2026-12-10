// Agneta Dev's token for developer tools on this Mac, and agneta-diag's grant commands that read it.
import Foundation
import Testing

@testable import AgnetaKit

@Suite struct DeveloperToolsTokenTests {
    static func mode(_ url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.posixPermissions]
            as? Int) ?? -1
    }

    /// A development build writes it owner-only, keeps it across launches and replaces it when asked; a release build
    /// writes none, and removes one left in its folder.
    @Test func writtenOwnerOnlyInDevelopmentOnly() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-devtoken-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = "http://127.0.0.1:47333/mcp"

        #expect(try DeveloperToolsToken.prepare(root: root, url: url, development: false) == nil)
        #expect(!FileManager.default.fileExists(atPath: DeveloperToolsToken.folder(root: root).path))

        let token = try #require(try DeveloperToolsToken.prepare(root: root, url: url, development: true))
        #expect(token.hasPrefix("agd_dev_") && token.count > 40)
        #expect(Self.mode(DeveloperToolsToken.folder(root: root)) == 0o700)
        #expect(Self.mode(DeveloperToolsToken.tokenFile(root: root)) == 0o600)
        #expect(Self.mode(DeveloperToolsToken.urlFile(root: root)) == 0o600)
        let read = try #require(DeveloperToolsToken.read(root: root))
        #expect(read.token == token && read.url == url)
        #expect(
            (try FileManager.default.contentsOfDirectory(atPath: DeveloperToolsToken.folder(root: root).path)).sorted()
                == ["diagnostics-token", "diagnostics-url"], "no temporary file left")

        #expect(try DeveloperToolsToken.prepare(root: root, url: url, development: true) == token, "kept")
        let replaced = try DeveloperToolsToken.prepare(root: root, url: url, development: true, replace: true)
        #expect(replaced != token && DeveloperToolsToken.read(root: root)?.token == replaced)

        // Loosened permissions are put back.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: DeveloperToolsToken.folder(root: root).path)
        #expect(DeveloperToolsToken.read(root: root) == nil)
        #expect(try DeveloperToolsToken.prepare(root: root, url: url, development: true) != replaced)
        #expect(Self.mode(DeveloperToolsToken.folder(root: root)) == 0o700)

        // A release build in the same folder leaves nothing behind.
        #expect(try DeveloperToolsToken.prepare(root: root, url: url, development: false) == nil)
        #expect(DeveloperToolsToken.read(root: root) == nil)
    }

    /// A folder that's a link (somewhere else) is replaced by a real one, never written through.
    @Test func aLinkedFolderIsReplaced() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-devtoken-\(UUID().uuidString)", directoryHint: .isDirectory)
        let elsewhere = root.appending(path: "elsewhere", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: DeveloperToolsToken.folder(root: root), withDestinationURL: elsewhere)
        _ = try DeveloperToolsToken.prepare(root: root, url: "http://127.0.0.1:1/mcp", development: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        #expect(DeveloperToolsToken.read(root: root) != nil)
    }

    @Test func grantCommandsParse() throws {
        #expect(try GrantCommand.parse("grants", []) == .init(tool: "list_grants", arguments: ["json": false]))
        #expect(
            try GrantCommand.parse("requests", ["--json"]) == .init(tool: "list_requests", arguments: ["json": true]))
        #expect(
            try GrantCommand.parse("answer", ["A1B2", "allow"])
                == .init(tool: "answer_request", arguments: ["id": "A1B2", "allow": true, "json": false]))
        #expect(
            try GrantCommand.parse("answer", ["--once", "A1B2", "allow", "--json"])
                == .init(
                    tool: "answer_request", arguments: ["id": "A1B2", "allow": true, "remember": false, "json": true]))
        #expect(
            try GrantCommand.parse("answer", ["A1B2", "allow", "--remember"]).arguments["remember"] == true)
        #expect(try GrantCommand.parse("answer", ["A1B2", "deny"]).arguments["allow"] == false)
        for bad in [
            ["A1B2"], ["A1B2", "yes"], ["A1B2", "deny", "--once"], ["A1B2", "allow", "--once", "--remember"], []
        ] {
            #expect(throws: GrantCommand.Usage.self) { try GrantCommand.parse("answer", bad) }
        }
        #expect(throws: GrantCommand.Usage.self) { try GrantCommand.parse("grants", ["extra"]) }
    }

    @Test func onlyTheCanonicalLoopbackEndpointIsAccepted() {
        let valid = "http://127.0.0.1:47333/mcp"
        #expect(GrantCommand.endpoint(valid)?.absoluteString == valid)
        for invalid in [
            "", "https://127.0.0.1:47333/mcp", "http://localhost:47333/mcp", "http://127.0.0.1:0/mcp",
            "http://127.0.0.1:65536/mcp", "http://127.0.0.1:47333/mcp?other", "http://127.0.0.1:47333/",
            "http://127.0.0.1/mcp", "http://127.0.0.1:47333/mcp#fragment"
        ] {
            #expect(GrantCommand.endpoint(invalid) == nil)
        }
    }

    @Test func aGrantCommandProofIsBoundToOneBodyAndOneUse() throws {
        let auth = GrantCommandAuth(token: "test")
        let nonce = try #require(auth.issue())
        let payload = Data("request".utf8)
        let proof = GrantCommandAuth.sign("call", nonce, body: payload, key: auth.key)
        #expect(!auth.consume(nonce, proof: proof, body: Data("different request".utf8)))
        #expect(auth.consume(nonce, proof: proof, body: payload))
        #expect(!auth.consume(nonce, proof: proof, body: payload))
    }
}
