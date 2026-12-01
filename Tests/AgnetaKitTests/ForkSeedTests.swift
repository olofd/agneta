import Foundation
import Testing

@testable import AgnetaKit

/// A native fork's fresh engine home starts with a copy of the folders where its engine keeps the source's
/// conversation: a copy that diverges from the source, and never a link a session planted in its home.
@Suite struct ForkSeedTests {
    @Test func aSeededHomeIsACopyThatNeverFollowsALink() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-seed-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let supervisor = EngineSupervisor(.init(shellTool: URL(filePath: "/usr/bin/true"), root: root))
        let source = EngineHomes.home(root: root, key: "a/one")
        try FileManager.default.createDirectory(
            at: source.appending(path: "codex/sessions"), withIntermediateDirectories: true)
        try Data("rollout".utf8).write(to: source.appending(path: "codex/sessions/r.jsonl"))
        try FileManager.default.createSymbolicLink(
            at: source.appending(path: "data"), withDestinationURL: outside)
        let key = try await supervisor.seed(account: "a", from: "a/one", paths: ["codex", "data", "../escape"])
        #expect(key.hasPrefix("a/") && key != "a/one")
        let home = EngineHomes.home(root: root, key: key)
        let copied = home.appending(path: "codex/sessions/r.jsonl")
        #expect(try String(contentsOf: copied, encoding: .utf8) == "rollout")
        // The copy is the fork's own: writing it leaves the source as it was.
        try Data("fork".utf8).write(to: copied)
        #expect(try String(contentsOf: source.appending(path: "codex/sessions/r.jsonl"), encoding: .utf8) == "rollout")
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "data").path(percentEncoded: false)))
        await #expect(throws: RPCError.self) {
            _ = try await supervisor.seed(account: "b", from: "a/one", paths: ["codex"])
        }
    }
}
