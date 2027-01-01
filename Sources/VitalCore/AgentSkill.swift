import Foundation

/// Zero-weight `SKILL.md` generator and installer for coding agents (Claude Code, Codex, etc.).
public enum AgentSkill {
    public static let markdown = """
    ---
    name: vital
    description: Inspect Mac CPU, memory pressure, swap, thermals, listening ports, and rebuildable dev caches/worktrees using the read-only `vital` CLI.
    ---

    # Vital — Host Mac Awareness

    Use `vital` (read-only, JSON) whenever checking Mac health, resource headroom before heavy parallel builds/tests, port conflicts, or disk clutter:

    - **Pre-flight headroom (RAM/swap/thermals/parallelism):**
      `vital budget --json`
    - **Full system snapshot:**
      `vital status --json`
    - **Top resource-using apps:**
      `vital apps --by memory -n 10 --json`
    - **Listening local TCP ports (who owns port 3000, etc.):**
      `vital ports --json`
    - **Rebuildable dev caches & stale git worktrees (read-only audit):**
      `vital clutter --stale 7d --json`
    - **Recent history (5m up to 24h):**
      `vital history memory --range 6h --json`

    All `vital` commands are read-only and require no confirmation. If `vital budget --json` reports `elevated` or `critical` memory pressure or `recommendedParallelism: 1`, avoid spawning parallel subagents or heavy builds until pressure drops.
    """

    public struct InstallResult: Codable, Equatable, Sendable {
        public var path: String
        public var status: String   // "installed", "skipped_exists", "failed"
    }

    /// Installs `SKILL.md` into detected coding-agent skill directories (`~/.claude/skills/vital`, `~/.codex/skills/vital`).
    /// Never overwrites an existing skill file unless `force` is true.
    public static func install(home: String = NSHomeDirectory(), force: Bool = false) -> [InstallResult] {
        let fm = FileManager.default
        let targets = [
            (root: home + "/.claude", skillDir: home + "/.claude/skills/vital"),
            (root: home + "/.codex", skillDir: home + "/.codex/skills/vital"),
        ]
        var results: [InstallResult] = []
        for t in targets {
            // Install into ~/.claude always if nothing else exists, or into any detected tool home.
            let shouldInstall = fm.fileExists(atPath: t.root) || t.root.hasSuffix("/.claude")
            guard shouldInstall else { continue }
            let fileURL = URL(fileURLWithPath: t.skillDir).appendingPathComponent("SKILL.md")
            if fm.fileExists(atPath: fileURL.path) && !force {
                results.append(InstallResult(path: fileURL.path, status: "skipped_exists"))
                continue
            }
            do {
                try fm.createDirectory(atPath: t.skillDir, withIntermediateDirectories: true)
                try Data(markdown.utf8).write(to: fileURL, options: .atomic)
                results.append(InstallResult(path: fileURL.path, status: "installed"))
            } catch {
                results.append(InstallResult(path: fileURL.path, status: "failed"))
            }
        }
        return results
    }
}
