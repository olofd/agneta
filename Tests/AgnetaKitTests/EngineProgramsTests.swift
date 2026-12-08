import Foundation
import Testing

@testable import AgnetaKit

/// An app may deny a folder the engine's own program is installed in (Codex's standalone installer uses `~/.codex`,
/// which apps deny as another agent's data). The engine still runs and reads its program; the rest stays denied.
/// Measured before the fix: Codex couldn't read its own folder's metadata, and every HTTPS request it made failed as a
/// connection error.
@Test func anEnginesOwnProgramStaysReadableInsideADeniedFolder() throws {
    let root = FileManager.default.temporaryDirectory.appending(
        path: "agneta-programs-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory
    ).realFileURL
    defer { try? FileManager.default.removeItem(at: root) }
    let hidden = root.appending(path: ".codex", directoryHint: .isDirectory)
    let package = hidden.appending(path: "packages/standalone/releases/1.0.0", directoryHint: .isDirectory)
    let bin = package.appending(path: "bin", directoryHint: .isDirectory)
    let work = root.appending(path: "work", directoryHint: .isDirectory)
    for folder in [bin, work] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let program = bin.appending(path: "codex")
    try "#!/bin/sh\necho ran\n".write(to: program, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path(percentEncoded: false))
    try "{}".write(to: package.appending(path: "codex-package.json"), atomically: true, encoding: .utf8)
    try "secret".write(to: hidden.appending(path: "auth.json"), atomically: true, encoding: .utf8)

    #expect(EngineLaunch.programFolder(program) == package)
    #expect(EngineLaunch.programFolder(work.appending(path: "tool")) == work)

    func run(_ profile: SandboxProfile, _ command: String) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile.render(), "/bin/sh", "-c", command]
        process.currentDirectoryURL = work
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
    let binPath = bin.path(percentEncoded: false), json = package.appending(path: "codex-package.json")
    var profile = SandboxProfile(kind: .engine, writable: [work], denied: [hidden], readable: [package])
    // As it was: the policy's denial, rendered after the engine's readable folders, hid the program's folder.
    #expect(
        try run(profile, "stat '\(binPath)'") != 0, "the denial no longer hides the program: the test proves nothing")

    profile.programs = [EngineLaunch.programFolder(program)]
    #expect(try run(profile, "stat '\(binPath)'") == 0, "the program's folder was hidden")
    #expect(try run(profile, "cat '\(json.path(percentEncoded: false))'") == 0, "the program's package was unreadable")
    #expect(try run(profile, "'\(program.path(percentEncoded: false))'") == 0, "the program didn't run")
    let secret = hidden.appending(path: "auth.json").path(percentEncoded: false)
    #expect(try run(profile, "cat '\(secret)'") != 0, "the rest of the denied folder became readable")
    #expect(try run(profile, "stat '\(secret)'") != 0, "the rest of the denied folder became visible")
    #expect(try run(profile, "echo x > '\(json.path(percentEncoded: false))'") != 0, "the program became writable")
}

/// A program's folder that is or holds a protected folder (the home folder, its Library, a secret, Agneta's data, a
/// folder the session denies) is never allowed back: that would undo the denials inside it. One inside them stays.
@Test func noProgramFolderReopensAProtectedFolder() {
    let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
    var launch = EngineLaunch(
        executable: URL(filePath: "/bin/sh"), arguments: [], environment: [:], writable: [], readable: [],
        stateRoot: URL(filePath: "/tmp"))
    let package = URL(filePath: "/Users/someone/.codex/packages/standalone/releases/1.0.0", directoryHint: .isDirectory)
    let runtime = URL(
        filePath: "/Users/someone/Library/Application Support/Agneta/Runtimes/codex-cli/1.0.0",
        directoryHint: .isDirectory)
    let tools = URL(filePath: "/opt/tools/bin", directoryHint: .isDirectory)
    let agneta = URL(filePath: "/Users/someone/Library/Application Support/Agneta", directoryHint: .isDirectory)
    let denied = URL(filePath: "/Volumes/Private/notes", directoryHint: .isDirectory)
    launch.programs = [
        home, URL(filePath: "/Users", directoryHint: .isDirectory), URL(filePath: "/"), package, runtime, tools,
        home.appending(path: ".codex", directoryHint: .isDirectory),
        home.appending(path: ".ssh", directoryHint: .isDirectory),
        home.appending(path: "Library", directoryHint: .isDirectory),
        home.appending(path: "Library/Application Support", directoryHint: .isDirectory), agneta,
        URL(filePath: "/Volumes/Private", directoryHint: .isDirectory)
    ]
    #expect(
        launch.programs(clearOf: EngineLaunch.protectedFolders(home: home) + [agneta, denied]) == [
            package, runtime, tools
        ])
}
