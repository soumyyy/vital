import Foundation
import Darwin

/// Zero-weight `SKILL.md` generator and installer for coding agents (Claude Code, Codex, Gemini CLI, OpenCode, Cursor, etc.).
public enum AgentSkill {
    public static let markdown = """
    ---
    name: vital
    description: Inspect Mac CPU, memory pressure, swap, thermals, running agents, listening ports, and rebuildable dev caches/worktrees using the `vital` CLI, or gate heavy builds with `vital run`.
    ---

    # Vital — Host Mac Awareness

    Use `vital` whenever checking Mac health, resource headroom before heavy parallel builds/tests, port conflicts, running agents, or disk clutter.
    If `vital` is not on `PATH` (e.g. DMG install), invoke `/Applications/Vital.app/Contents/MacOS/Vital` with the same subcommands:

    - **Pre-flight headroom (RAM/swap/thermals/parallelism):**
      `vital budget --json`
    - **Gate heavy parallel builds/tests behind a budget-aware slot (prevents stampedes):**
      `vital run -- <command> [args...]`
    - **Running coding agents, local AI runtimes, and detached leftovers:**
      `vital agents --json`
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

    Vital never quits apps, deletes files, or changes system settings from the CLI. If `vital budget --json` reports `elevated` or `critical` memory pressure or `recommendedParallelism: 1`, wrap heavy builds in `vital run -- <cmd>` or wait until pressure drops.
    """

    public struct InstallResult: Codable, Equatable, Sendable {
        public var agentName: String
        public var path: String
        public var status: String   // "installed", "skipped_exists", "failed"
        public init(agentName: String = "", path: String, status: String) {
            self.agentName = agentName; self.path = path; self.status = status
        }
    }

    public enum CLIStatus: Equatable, Sendable {
        case ready(path: String)
        case outdated(path: String)
        case missing
    }

    public enum CLIInstallResult: Equatable, Sendable {
        case installed(path: String, onPath: Bool)
        case failed(String)
    }

    /// Checks whether a `vital` binary on PATH (or Homebrew / `~/.local/bin`) exists and supports the agent subcommands (`budget`).
    public static func checkCLIOnPath(home: String = NSHomeDirectory()) -> CLIStatus {
        let fm = FileManager.default
        let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
        let candidates = envPaths + [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        var foundPath: String?
        for dir in candidates {
            let p = (dir as NSString).appendingPathComponent("vital")
            if fm.isExecutableFile(atPath: p) {
                foundPath = p
                break
            }
        }
        guard let path = foundPath else { return .missing }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = ["help"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            return text.contains("vital budget") ? .ready(path: path) : .outdated(path: path)
        } catch {
            return .outdated(path: path)
        }
    }

    /// Symlinks `~/.local/bin/vital` to the currently running `Vital` executable (no sudo required).
    public static func installCLISymlink(home: String = NSHomeDirectory(), executablePath: String? = nil) -> CLIInstallResult {
        let target: String
        if let executablePath, !executablePath.isEmpty {
            target = executablePath
        } else {
            var size: UInt32 = 0
            _NSGetExecutablePath(nil, &size)
            var buf = [CChar](repeating: 0, count: Int(size))
            guard _NSGetExecutablePath(&buf, &size) == 0, let real = realpath(buf, nil) else {
                return .failed("Could not resolve Vital executable path.")
            }
            defer { free(real) }
            target = String(cString: real)
        }
        let fm = FileManager.default
        let binDir = home + "/.local/bin"
        let linkPath = binDir + "/vital"
        do {
            try fm.createDirectory(atPath: binDir, withIntermediateDirectories: true)
            if let attrs = try? fm.attributesOfItem(atPath: linkPath) {
                let isSymlink = (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
                let dest = isSymlink ? (try? fm.destinationOfSymbolicLink(atPath: linkPath)) : nil
                let isVitalLink = dest.map {
                    let lower = $0.lowercased()
                    return lower.hasSuffix("/vital") || lower.contains("/vital.app/")
                } ?? false
                guard isSymlink && isVitalLink else {
                    return .failed("~/.local/bin/vital already exists and is not a Vital symlink.")
                }
                try fm.removeItem(atPath: linkPath)
            }
            try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: target)
            let envPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            let onPath = envPaths.contains { VitalConfig.normalizePath($0, home: home) == VitalConfig.normalizePath(binDir, home: home) }
            return .installed(path: linkPath, onPath: onPath)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    public struct AgentTargetStatus: Identifiable, Equatable, Sendable {
        public var name: String
        public var path: String
        public var installed: Bool
        public var id: String { path }
        public init(name: String, path: String, installed: Bool) {
            self.name = name; self.path = path; self.installed = installed
        }
    }

    private static func candidateTargets(home: String) -> [(name: String, root: String, skillDir: String)] {
        [
            ("Claude Code", home + "/.claude", home + "/.claude/skills/vital"),
            ("Codex", home + "/.codex", home + "/.codex/skills/vital"),
            ("Gemini CLI", home + "/.gemini", home + "/.gemini/skills/vital"),
            ("OpenCode", home + "/.config/opencode", home + "/.config/opencode/skills/vital"),
            ("Cursor", home + "/.cursor", home + "/.cursor/skills/vital"),
        ]
    }

    /// Lists coding-agent homes detected on this Mac and whether Vital's `SKILL.md` is already installed there.
    public static func detectedTargets(home: String = NSHomeDirectory()) -> [AgentTargetStatus] {
        let fm = FileManager.default
        let all = candidateTargets(home: home)
        let detected = all.filter { fm.fileExists(atPath: $0.root) }
        let selected = detected.isEmpty ? [all[0]] : detected
        return selected.map { t in
            let file = t.skillDir + "/SKILL.md"
            return AgentTargetStatus(name: t.name, path: file, installed: fm.fileExists(atPath: file))
        }
    }

    /// Installs `SKILL.md` into detected coding-agent skill directories (Claude Code, Codex, Gemini CLI, OpenCode, Cursor).
    /// Never overwrites an existing skill file unless `force` is true.
    public static func install(home: String = NSHomeDirectory(), force: Bool = false) -> [InstallResult] {
        let fm = FileManager.default
        let all = candidateTargets(home: home)
        let detected = all.filter { fm.fileExists(atPath: $0.root) }
        let selected = detected.isEmpty ? [all[0]] : detected
        var results: [InstallResult] = []
        for t in selected {
            let fileURL = URL(fileURLWithPath: t.skillDir).appendingPathComponent("SKILL.md")
            if fm.fileExists(atPath: fileURL.path) && !force {
                results.append(InstallResult(agentName: t.name, path: fileURL.path, status: "skipped_exists"))
                continue
            }
            do {
                try fm.createDirectory(atPath: t.skillDir, withIntermediateDirectories: true)
                try Data(markdown.utf8).write(to: fileURL, options: .atomic)
                results.append(InstallResult(agentName: t.name, path: fileURL.path, status: "installed"))
            } catch {
                results.append(InstallResult(agentName: t.name, path: fileURL.path, status: "failed"))
            }
        }
        return results
    }
}
