import Foundation

public enum ClutterActionOutcome: Equatable, Sendable {
    case deleted(bytes: UInt64)
    case trashed(bytes: UInt64)
    case removedViaGit(bytes: UInt64)
    case inUse
    case unsafe(reason: String)
    case notFound
    case failed(String)
}

/// Guarded filesystem cleanup:
/// - Rebuildable dev/project caches: permanent delete (`deleteCache`) so macOS frees space immediately.
/// - Model caches & user-overridden dirty worktrees: reversible `trashCache`.
/// - Clean, merged Git worktrees: `git worktree remove` (never `--force`).
public enum ClutterActions {
    /// Permanently deletes a rebuildable project build cache or global dev cache so space is reclaimed immediately.
    /// Never permits `.worktree` or `.modelCache`. Always blocks symlinks and live CWD locks.
    public static func deleteCache(_ item: ClutterItem, staleDays: Int? = nil, activeCWDs: Set<String>? = nil,
                                   runningToolNames: Set<String>? = nil, allowUserOverride: Bool = false,
                                   now: Date = Date()) -> ClutterActionOutcome {
        guard item.category == .projectBuild || item.category == .globalCache else {
            return .unsafe(reason: "Only rebuildable project build and global dev caches can be permanently deleted.")
        }
        if let blocked = validateCacheTarget(item, staleDays: staleDays, activeCWDs: activeCWDs,
                                             runningToolNames: runningToolNames, allowUserOverride: allowUserOverride,
                                             now: now) {
            return blocked
        }
        do {
            try FileManager.default.removeItem(atPath: item.path)
            return .deleted(bytes: item.estimatedBytes)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Moves a cache/build/model/worktree directory to macOS Trash (reversible).
    /// When `allowUserOverride` is false (bulk safe clean), enforces `.safe`, staleness, and owning-tool checks.
    /// When `allowUserOverride` is true (user explicitly chose one specific item), still blocks symlinks and live CWD locks.
    public static func trashCache(_ item: ClutterItem, staleDays: Int? = nil, activeCWDs: Set<String>? = nil,
                                  runningToolNames: Set<String>? = nil, allowUserOverride: Bool = false,
                                  now: Date = Date()) -> ClutterActionOutcome {
        if !allowUserOverride {
            guard item.category == .projectBuild || item.category == .globalCache else {
                return .unsafe(reason: "Only project build and global dev caches can be moved to Trash.")
            }
        }
        if let blocked = validateCacheTarget(item, staleDays: staleDays, activeCWDs: activeCWDs,
                                             runningToolNames: runningToolNames, allowUserOverride: allowUserOverride,
                                             now: now) {
            return blocked
        }
        do {
            var trashedURL: NSURL?
            try FileManager.default.trashItem(at: URL(fileURLWithPath: item.path), resultingItemURL: &trashedURL)
            // If this was a linked worktree moved to Trash by explicit user override, prune its dead git metadata.
            if item.category == .worktree, let repoRoot = item.repoRoot, ClutterAudit.hasGitTools() {
                _ = ClutterAudit.runGit(["worktree", "prune"], in: repoRoot)
            }
            return .trashed(bytes: item.estimatedBytes)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private static func validateCacheTarget(_ item: ClutterItem, staleDays: Int?, activeCWDs: Set<String>?,
                                            runningToolNames: Set<String>?, allowUserOverride: Bool,
                                            now: Date) -> ClutterActionOutcome? {
        if !allowUserOverride {
            guard item.safety == .safe else {
                return .unsafe(reason: "Item is not marked safe (\(item.safety.rawValue)).")
            }
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.path) else { return .notFound }
        // Reject symlinks so a symlink swap cannot escape the verified target.
        if let attrs = try? fm.attributesOfItem(atPath: item.path),
           (attrs[.type] as? FileAttributeType) == .typeSymbolicLink {
            return .unsafe(reason: "Refusing to remove a symbolic link.")
        }
        let liveCWDs = activeCWDs ?? ProcessCWD.activeDirectories()
        let lockPath = item.repoRoot ?? item.path
        if ProcessCWD.isPathActive(lockPath, activeCWDs: liveCWDs) {
            return .inUse
        }
        if !allowUserOverride {
            if item.category == .globalCache, let tools = ClutterAudit.owningToolsByCacheName[item.name] {
                let liveTools = runningToolNames ?? ClutterAudit.currentRunningProcessNames()
                if tools.contains(where: { liveTools.contains($0) }) { return .inUse }
            }
            let requiredStale = staleDays ?? VitalConfig.load().staleDays ?? 7
            let (_, newest) = ClutterAudit.allocatedBytesAndNewestMtime(at: item.path)
            guard let newest, Int(now.timeIntervalSince(newest) / 86_400) >= requiredStale else {
                return .inUse
            }
        }
        return nil
    }

    /// Removes a clean, merged linked Git worktree via `git worktree remove` (never `--force`).
    /// Re-verifies active CWD, staleness, HEAD reachability, ignored secrets, and hidden edits immediately before removal.
    public static func removeWorktree(_ item: ClutterItem, staleDays: Int? = nil, activeCWDs: Set<String>? = nil, now: Date = Date()) -> ClutterActionOutcome {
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
        let requiredStale = staleDays ?? VitalConfig.load().staleDays ?? 7
        let (_, newest) = ClutterAudit.allocatedBytesAndNewestMtime(at: item.path)
        guard let newest, Int(now.timeIntervalSince(newest) / 86_400) >= requiredStale else {
            return .inUse
        }

        // Re-run the exact shared safety check (HEAD, merge reachability, ignored secrets, skip-worktree).
        let check = ClutterAudit.inspectWorktreeSafety(wtPath: item.path, repo: repoRoot, branch: item.branch)
        guard check.isCleanAndSafe && check.isMerged else {
            return .unsafe(reason: check.reason)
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
