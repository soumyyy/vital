import Foundation

public enum ClutterActionOutcome: Equatable, Sendable {
    case trashed(bytes: UInt64)
    case removedViaGit(bytes: UInt64)
    case inUse
    case unsafe(reason: String)
    case notFound
    case failed(String)
}

/// Guarded, reversible filesystem cleanup for verified-safe caches (Move to Trash)
/// and clean, merged Git worktrees (`git worktree remove`, never `--force`).
public enum ClutterActions {
    /// Moves a verified-safe cache/build directory to macOS Trash. Never permanently deletes.
    public static func trashCache(_ item: ClutterItem, activeCWDs: Set<String>? = nil) -> ClutterActionOutcome {
        guard item.category == .projectBuild || item.category == .globalCache else {
            return .unsafe(reason: "Only project build and global dev caches can be moved to Trash.")
        }
        guard item.safety == .safe else {
            return .unsafe(reason: "Item is not marked safe (\(item.safety.rawValue)).")
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.path) else { return .notFound }
        // Reject symlinks so a symlink swap cannot escape the verified target.
        if let attrs = try? fm.attributesOfItem(atPath: item.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return .unsafe(reason: "Refusing to trash a symbolic link.")
        }
        let liveCWDs = activeCWDs ?? ProcessCWD.activeDirectories()
        let lockPath = item.repoRoot ?? item.path
        if ProcessCWD.isPathActive(lockPath, activeCWDs: liveCWDs) {
            return .inUse
        }
        do {
            var trashedURL: NSURL?
            try fm.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: &trashedURL)
            return .trashed(bytes: item.estimatedBytes)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Removes a clean, merged linked Git worktree via `git worktree remove` (never `--force`).
    /// Re-verifies active CWD and git status immediately before removal.
    public static func removeWorktree(_ item: ClutterItem, activeCWDs: Set<String>? = nil) -> ClutterActionOutcome {
        guard item.category == .worktree, let repoRoot = item.repoRoot else {
            return .unsafe(reason: "Not a linked Git worktree.")
        }
        guard item.safety == .safe else {
            return .unsafe(reason: "Worktree is not marked safe (\(item.detail)).")
        }
        guard ClutterAudit.hasGitTools() else {
            return .failed("Git command line tools are not installed.")
        }
        guard FileManager.default.fileExists(atPath: item.path) else { return .notFound }

        let liveCWDs = activeCWDs ?? ProcessCWD.activeDirectories()
        if ProcessCWD.isPathActive(item.path, activeCWDs: liveCWDs) {
            return .inUse
        }

        // Re-verify clean status + no sensitive ignored files immediately before removing.
        guard let statusData = ClutterAudit.runGit(["status", "--porcelain", "--ignored=matching", "-z"], in: item.path) else {
            return .unsafe(reason: "Could not re-verify git status.")
        }
        let safeIgnored = ["node_modules/", ".build/", "target/", ".next/", ".nuxt/", ".turbo/", ".vite/",
                           ".venv/", "venv/", "__pycache__/", ".pytest_cache/", "Pods/", ".gradle/", "dist/", "build/", ".swiftpm/"]
        for entry in statusData.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }) where entry.count >= 4 {
            let code = String(entry.prefix(2))
            let rel = String(entry.dropFirst(3))
            if code == "!!" {
                if !safeIgnored.contains(where: { rel == String($0.dropLast()) || rel.hasPrefix($0) }) {
                    return .unsafe(reason: "Contains ignored local file: \(rel)")
                }
            } else {
                return .unsafe(reason: "Worktree is no longer clean.")
            }
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "core.fsmonitor=false", "worktree", "remove", item.path]
        p.currentDirectoryURL = URL(fileURLWithPath: repoRoot)
        let err = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = err
        do {
            try p.run()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            if p.terminationStatus == 0 {
                return .removedViaGit(bytes: item.estimatedBytes)
            }
            let msg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(msg.isEmpty ? "git worktree remove failed" : msg)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
