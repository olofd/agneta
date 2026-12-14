import Foundation
import Testing

@testable import AgnetaKit

@Suite struct SubscriptionTests {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-sub-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL

    /// Goose's Claude route runs the user's own Claude Code with the account's own folders.
    @Test func gooseRunsTheUsersClaudeCode() {
        let account = SubscriptionAccount(
            route: .claudeCode, home: root.appending(path: "Accounts/claude", directoryHint: .isDirectory),
            claudeCode: URL(filePath: "/Applications/Claude.app/Contents/MacOS/claude"))
        let env = account.gooseEnvironment(model: "haiku")
        #expect(env["GOOSE_PROVIDER"] == "claude-acp" && env["GOOSE_MODEL"] == "haiku")
        #expect(env["CLAUDE_CODE_EXECUTABLE"] == "/Applications/Claude.app/Contents/MacOS/claude")
        #expect(account.runtimeFolders.map { $0.lastPathComponent } == ["Claude.app"])
    }

    @Test func claudeConfigPathNeverEndsInASlash() {
        // Claude Code keys its keychain entry by this exact text.
        let folder = URL(filePath: "/Users/u/Accounts/claude/claude", directoryHint: .isDirectory)
        #expect(ClaudeCodeSignIn.configPath(folder) == "/Users/u/Accounts/claude/claude")
        let account = SubscriptionAccount(
            route: .claudeCode, home: URL(filePath: "/Users/u/Accounts/claude", directoryHint: .isDirectory))
        #expect(account.gooseEnvironment()["CLAUDE_CONFIG_DIR"] == "/Users/u/Accounts/claude/claude")
    }
}

/// The runtime installer (claude-agent-acp): pinned, one install at a time, verified on every use.
@Suite struct RuntimeInstallerTests {
    func fixture() throws -> (installer: RuntimeInstaller, root: URL, zip: URL) {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-runtime-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        let payload = root.appending(path: "payload/tool-1", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        let tool = payload.appending(path: "tool")
        try "#!/bin/sh\necho ok\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: tool.path(percentEncoded: false))
        let zip = root.appending(path: "tool.zip")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", payload.path(percentEncoded: false), zip.path(percentEncoded: false)]
        try process.run()
        process.waitUntilExit()
        let sha = RuntimeInstaller.sha256(try Data(contentsOf: zip))
        let lock = root.appending(path: "runtimes.lock")
        let asset: JSONValue = ["url": .string(zip.absoluteString), "sha256": .string(sha)]
        try JSONCoding.encode(
            ["tool": ["version": "1", "assets": .object([RuntimeInstaller.architecture: asset])]] as JSONValue
        ).write(to: lock)
        return (
            RuntimeInstaller(lockFile: lock, runtimes: root.appending(path: "Runtimes", directoryHint: .isDirectory)),
            root, zip
        )
    }

    @Test func installsOnceAndVerifiesEveryUse() async throws {
        let (installer, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // Two at once share one install.
        async let first = installer.install("tool")
        async let second = installer.install("tool")
        let (a, b) = try await (first, second)
        #expect(a == b && FileManager.default.isExecutableFile(atPath: a.path(percentEncoded: false)))
        let folder = a.deletingLastPathComponent()
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appending(path: ".content-sha256").path(percentEncoded: false)))
        // A copy that no longer hashes as installed is replaced, not trusted for its marker.
        try "#!/bin/sh\necho tampered\n".write(to: a, atomically: true, encoding: .utf8)
        let again = try await installer.install("tool")
        #expect(try String(contentsOf: again, encoding: .utf8).contains("ok"))
        #expect(
            try FileManager.default.contentsOfDirectory(
                atPath: folder.deletingLastPathComponent().path(percentEncoded: false)) == ["1"])
    }

    /// An archive whose unpacking writes much to its output (tar warns once for each entry it refuses, then fails)
    /// comes to an end: the output is read, never left to fill its pipe and block tar, which then held every later
    /// install of the same version for ever.
    @Test func anArchiveThatTarWarnsAboutStillUnpacks() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-noisy-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appending(path: "noisy.tar.gz")
        let make = Process()
        make.executableURL = URL(filePath: "/usr/bin/python3")
        make.arguments = [
            "-I", "-c",
            """
            import io, sys, tarfile
            with tarfile.open(sys.argv[1], "w:gz") as t:
                for i in range(3000):
                    info = tarfile.TarInfo("../outside-%04d-%s" % (i, "x" * 40)); info.size = 0
                    t.addfile(info, io.BytesIO(b""))
                data = b"#!/bin/sh\\n"; info = tarfile.TarInfo("bin/tool"); info.size = len(data); info.mode = 0o755
                t.addfile(info, io.BytesIO(data))
            """,
            archive.path(percentEncoded: false)
        ]
        try make.run()
        make.waitUntilExit()
        try #require(make.terminationStatus == 0)
        let sha = RuntimeInstaller.sha256(try Data(contentsOf: archive))
        let asset: JSONValue = ["url": .string(archive.absoluteString), "sha256": .string(sha)]
        let lock = root.appending(path: "tool.lock")
        try JSONCoding.encode(
            ["engine": "tool", "version": "1", "assets": .object([RuntimeInstaller.architecture: asset])] as JSONValue
        ).write(to: lock)
        let installer = RuntimeInstaller(
            lockFile: lock, runtimes: root.appending(path: "Runtimes", directoryHint: .isDirectory))
        let finished = LoginBox(false)
        let install = Task {
            defer { finished.mutate { $0 = true } }
            return try? await installer.install("tool", executable: "bin/tool")
        }
        for _ in 0..<200 where !finished.value { try await Task.sleep(for: .milliseconds(50)) }
        #expect(finished.value, "unpacking hung on its own output")
        if !finished.value { install.cancel() }
    }

    /// OpenCode's pin is its whole engine lock (`opencode.lock`), with the archive's size.
    @Test func installsFromAnEngineLock() async throws {
        let (_, root, zip) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let sha = RuntimeInstaller.sha256(try Data(contentsOf: zip))
        let lock = root.appending(path: "tool.lock")
        let asset: JSONValue = ["url": .string(zip.absoluteString), "sha256": .string(sha), "size": 1234]
        try JSONCoding.encode(
            ["engine": "tool", "version": "2", "assets": .object([RuntimeInstaller.architecture: asset])] as JSONValue
        ).write(to: lock)
        let installer = RuntimeInstaller(
            lockFile: lock, runtimes: root.appending(path: "Runtimes", directoryHint: .isDirectory))
        #expect(try installer.asset("tool").size == 1234)
        #expect(throws: InstallError.self) { _ = try installer.asset("other") }
        let tool = try await installer.install("tool")
        #expect(tool.path(percentEncoded: false).hasSuffix("Runtimes/tool/2/tool"))
        #expect(FileManager.default.isExecutableFile(atPath: tool.path(percentEncoded: false)))
    }

    @Test func installsTarPackageWithoutMovingItsExecutableOutOfBin() async throws {
        let (_, root, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appending(path: "package", directoryHint: .isDirectory)
        let bin = payload.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let executable = bin.appending(path: "codex")
        try "#!/bin/sh\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: executable.path(percentEncoded: false))
        try "manifest".write(to: payload.appending(path: "codex-package.json"), atomically: true, encoding: .utf8)

        let archive = root.appending(path: "codex.tar.gz")
        let tar = Process()
        tar.executableURL = URL(filePath: "/usr/bin/tar")
        tar.arguments = [
            "-czf", archive.path(percentEncoded: false), "-C", payload.path(percentEncoded: false), "bin",
            "codex-package.json"
        ]
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        let lock = root.appending(path: "codex-cli.lock")
        let asset: JSONValue = [
            "url": .string(archive.absoluteString),
            "sha256": .string(RuntimeInstaller.sha256(try Data(contentsOf: archive)))
        ]
        try JSONCoding.encode(
            ["engine": "codex-cli", "version": "1", "assets": .object([RuntimeInstaller.architecture: asset])]
                as JSONValue
        ).write(to: lock)
        let installer = RuntimeInstaller(lockFile: lock, runtimes: root.appending(path: "Runtimes"))
        let program = try await installer.install("codex-cli", executable: "bin/codex")
        #expect(program.path(percentEncoded: false).hasSuffix("codex-cli/1/bin/codex"))
        #expect(installer.verified("codex-cli", executable: "bin/codex") == program)

        let installedRoot = program.deletingLastPathComponent().deletingLastPathComponent()
        let manifest = installedRoot.appending(path: "codex-package.json")
        #expect(try String(contentsOf: manifest, encoding: .utf8) == "manifest")
        try "changed".write(to: manifest, atomically: true, encoding: .utf8)
        #expect(installer.verified("codex-cli", executable: "bin/codex") == nil)
    }

    /// Earlier pins' versions go once the pinned one is installed (until then one shows the program was installed, to
    /// follow a new pin), and so do installs Agneta quit in the middle of; a program the lock doesn't pin is left alone.
    @Test func earlierVersionsAndUnfinishedInstallsAreRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-runtime-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let runtimes = root.appending(path: "Runtimes", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: runtimes, withIntermediateDirectories: true)
        let lock = root.appending(path: "codex-cli.lock")
        let asset: JSONValue = ["url": "https://example.com/codex.tar.gz", "sha256": "00"]
        try JSONCoding.encode(
            ["engine": "codex-cli", "version": "2", "assets": .object([RuntimeInstaller.architecture: asset])]
                as JSONValue
        ).write(to: lock)
        let fm = FileManager.default
        for folder in ["codex-cli/1", "codex-cli/.1-old-AB12", "unpinned/7", ".staging-CD34/bin"] {
            try fm.createDirectory(at: runtimes.appending(path: folder), withIntermediateDirectories: true)
        }
        func here(_ path: String) -> Bool {
            fm.fileExists(atPath: runtimes.appending(path: path).path(percentEncoded: false))
        }
        let installer = RuntimeInstaller(lockFile: lock, runtimes: runtimes)

        installer.pruneOlder("codex-cli")
        #expect(here("codex-cli/1"), "the only install was removed before its successor was here")

        try fm.createDirectory(at: runtimes.appending(path: "codex-cli/2"), withIntermediateDirectories: true)
        installer.pruneOlder("codex-cli")
        installer.pruneOlder("unpinned")
        RuntimeInstaller.removeLeftovers(in: runtimes)
        #expect(
            try fm.contentsOfDirectory(atPath: runtimes.appending(path: "codex-cli").path(percentEncoded: false)) == [
                "2"
            ])
        #expect(here("unpinned/7") && !here(".staging-CD34"))
    }

    @Test(.enabled(if: BuiltTools.shellBuilt)) func repackedRuntimeRequiresVerifiedInstalledContent() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "codex-runtime/1")
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let node = folder.appending(path: "node")
        try manager.copyItem(at: BuiltTools.shell, to: node)
        // The build tool may have left an Intel executable unsigned. Sign the test copy ad hoc.
        let sign = Process()
        sign.executableURL = URL(filePath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", node.path(percentEncoded: false)]
        try sign.run()
        sign.waitUntilExit()
        try #require(sign.terminationStatus == 0)
        let script = folder.appending(path: "adapter.js")
        try Data("old".utf8).write(to: script)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: script.path(percentEncoded: false))
        func record() throws {
            let hash = try #require(RuntimeTree.treeHash(folder))
            try Data(hash.utf8).write(to: folder.appending(path: ".content-sha256"))
        }
        try Data(String(repeating: "a", count: 64).utf8).write(to: folder.appending(path: ".sha256"))
        try record()
        let pin = try #require(RuntimeTree.treeHash(folder, signedNode: true))
        let lock = root.appending(path: "runtime.lock")
        let installer = RuntimeInstaller(lockFile: lock, runtimes: root)
        func writeLock(_ expected: String?) throws {
            let asset: JSONValue = [
                "url": "https://example.invalid/runtime.zip", "sha256": .string(String(repeating: "b", count: 64))
            ]
            try JSONCoding.encode(
                [
                    "engine": "codex-runtime", "version": "1",
                    "assets": .object([
                        RuntimeInstaller.architecture: asset.setting(
                            "installedSHA256", to: expected.map(JSONValue.string))
                    ])
                ] as JSONValue
            ).write(to: lock)
        }
        func verified() -> URL? { installer.verified("codex-runtime", executable: "node") }
        try writeLock(nil)
        #expect(verified() == nil)
        try writeLock(pin)
        #expect(verified() == node)
        try Data(String(repeating: "b", count: 64).utf8).write(to: folder.appending(path: ".sha256"))
        #expect(verified() == node)
        try Data("new".utf8).write(to: script)
        #expect(verified() == nil)
        try record()
        #expect(verified() == nil)
        try Data("old".utf8).write(to: script)
        try record()
        #expect(verified() == node)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: script.path(percentEncoded: false))
        try record()
        #expect(verified() == nil)
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: script.path(percentEncoded: false))
        try Data("not signed code".utf8).write(to: node)
        try record()
        #expect(verified() == nil)
        #expect(RuntimeTree.treeHash(folder, signedNode: true) == nil)
    }

    /// Codex's runtime: a program (node) with a folder beside it (codex-acp), installed together under the lock's name.
    @Test func installsAProgramWithWhatSitsBesideIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "agneta-runtime-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
        ).realFileURL
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appending(path: "payload/codex-runtime", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: payload.appending(path: "codex-acp/dist"), withIntermediateDirectories: true)
        try "#!/bin/sh\necho ok\n".write(to: payload.appending(path: "node"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: payload.appending(path: "node").path(percentEncoded: false))
        try "// adapter".write(
            to: payload.appending(path: "codex-acp/dist/index.js"), atomically: true, encoding: .utf8)
        // A folder deeper down with the program's name, as codex-acp's dependencies have: not the program.
        try FileManager.default.createDirectory(
            at: payload.appending(path: "codex-acp/node_modules/a/node"), withIntermediateDirectories: true)
        try "x".write(
            to: payload.appending(path: "codex-acp/node_modules/a/node/index.js"), atomically: true, encoding: .utf8)
        let zip = root.appending(path: "runtime.zip")
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/ditto")
        process.arguments = [
            "-c", "-k", "--keepParent", payload.path(percentEncoded: false), zip.path(percentEncoded: false)
        ]
        try process.run()
        process.waitUntilExit()
        let asset: JSONValue = [
            "url": .string(zip.absoluteString), "sha256": .string(RuntimeInstaller.sha256(try Data(contentsOf: zip)))
        ]
        let lock = root.appending(path: "codex-runtime.lock")
        try JSONCoding.encode(
            [
                "engine": "codex-runtime", "version": "node-1-codex-acp-2",
                "assets": .object([RuntimeInstaller.architecture: asset])
            ] as JSONValue
        ).write(to: lock)
        let installer = RuntimeInstaller(
            lockFile: lock, runtimes: root.appending(path: "Runtimes", directoryHint: .isDirectory))
        #expect(installer.installed("codex-runtime", executable: "node") == nil)
        let node = try await installer.install("codex-runtime", executable: "node")
        #expect(node.path(percentEncoded: false).hasSuffix("Runtimes/codex-runtime/node-1-codex-acp-2/node"))
        #expect(
            FileManager.default.fileExists(
                atPath: node.deletingLastPathComponent().appending(path: "codex-acp/dist/index.js").path(
                    percentEncoded: false)))
        #expect(installer.installed("codex-runtime", executable: "node") == node)
        // What sits beside the program is checked too: changed JavaScript fails the check, and an install replaces it.
        #expect(installer.verified("codex-runtime", executable: "node") == node)
        let script = node.deletingLastPathComponent().appending(path: "codex-acp/dist/index.js")
        try "// changed".write(to: script, atomically: true, encoding: .utf8)
        #expect(installer.verified("codex-runtime", executable: "node") == nil)
        _ = try await installer.install("codex-runtime", executable: "node")
        #expect(try String(contentsOf: script, encoding: .utf8) == "// adapter")
        #expect(installer.verified("codex-runtime", executable: "node") == node)
    }

    @Test func aDownloadThatDoesntMatchItsPinIsRefused() async throws {
        let (installer, root, zip) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not the pinned archive".utf8).write(to: zip)
        await #expect(throws: InstallError("the download didn't match its pinned checksum")) {
            _ = try await installer.install("tool")
        }
    }
}
