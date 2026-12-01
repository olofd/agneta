// What git runs later, as the user, outside any sandbox, read from a repository's own files: its hooks, its settings
// (`core.fsmonitor`, `core.hooksPath`, aliases, filters), and the files that send git elsewhere for them (`commondir`, a
// worktree's `gitdir`, a `.git` file). A task could plant any of them in a repository inside a folder it may write, and
// the developer's next `git status` would run it. So the repositories already in a session's writable folders when its
// engine starts are found, and those files made read-only (and their folders pinned, so none can be moved aside and
// replaced): everything else in `.git` stays writable, so commits, fetches and new worktrees work, and new repositories
// (a clone, `git init`, a package manager's checkout) can be made. What this can't cover: repositories made during the
// task, hook folders tracked in the tree (`core.hooksPath` pointing at one), tools' own hook configs, embedded bare
// repositories, and anything past the scan's bounds.
import Foundation

enum GitGuard {
    struct Found: Equatable {
        /// Never written: each a file, or a folder with everything in it.
        var protected: [URL] = []
        /// `.git` entries, which can't be renamed, removed or replaced.
        var pinned: [URL] = []
    }

    /// Folders not searched: build output and dependencies, which hold no repository a developer runs git in.
    static let skipped: Set<String> = ["node_modules", "target", ".build", "DerivedData", "Pods", ".venv", "venv"]

    /// The repositories in these folders, within `entries` entries and `seconds`.
    static func scan(_ roots: [URL], entries budget: Int = 200_000, seconds: Double = 1.5) -> Found {
        var found = Found()
        var seen = 0
        let deadline = Date().addingTimeInterval(seconds)
        for root in Set(roots.map(\.realFileURL)).sorted(by: { $0.path < $1.path }) {
            guard
                let walker = FileManager.default.enumerator(
                    at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey],
                    options: [], errorHandler: { _, _ in true })
            else { continue }
            for case let url as URL in walker {
                seen += 1
                guard seen <= budget, seen % 1024 != 0 || Date() < deadline else { return found }
                let name = url.lastPathComponent
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
                if values?.isSymbolicLink == true { continue }
                if name == ".git" {
                    walker.skipDescendants()
                    found.pinned.append(url)
                    if values?.isDirectory == true {
                        gitDir(url, into: &found, depth: 0)
                    } else if values?.isRegularFile == true {
                        found.protected.append(url) // a worktree's pointer to its folder in the repository
                    }
                } else if values?.isDirectory == true, skipped.contains(name) {
                    walker.skipDescendants()
                }
            }
        }
        return found
    }

    /// A repository's own folder: its hooks and settings, its worktrees' pointers and settings, and its submodules'.
    static func gitDir(_ folder: URL, into found: inout Found, depth: Int) {
        found.protected += ["hooks", "config", "config.worktree", "commondir"].map { folder.appending(path: $0) }
        let manager = FileManager.default
        let worktrees = folder.appending(path: "worktrees", directoryHint: .isDirectory)
        for name in (try? manager.contentsOfDirectory(atPath: worktrees.path(percentEncoded: false))) ?? [] {
            let admin = worktrees.appending(path: name, directoryHint: .isDirectory)
            found.protected += ["commondir", "gitdir", "config.worktree"].map { admin.appending(path: $0) }
        }
        guard depth < 4 else { return }
        // Submodules keep their repositories under `modules`, nested as their paths are.
        func modules(_ base: URL, _ level: Int) {
            guard level < 8 else { return }
            for name in (try? manager.contentsOfDirectory(atPath: base.path(percentEncoded: false))) ?? [] {
                let item = base.appending(path: name, directoryHint: .isDirectory)
                var isFolder: ObjCBool = false
                guard manager.fileExists(atPath: item.path(percentEncoded: false), isDirectory: &isFolder),
                    isFolder.boolValue
                else { continue }
                if manager.fileExists(atPath: item.appending(path: "HEAD").path(percentEncoded: false)) {
                    gitDir(item, into: &found, depth: depth + 1)
                } else {
                    modules(item, level + 1)
                }
            }
        }
        modules(folder.appending(path: "modules", directoryHint: .isDirectory), 0)
    }
}
