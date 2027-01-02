import Foundation

/// Pure, evidence-tiered classifier for leftover background helper processes (orphaned MCP servers,
/// detached browser/test workers, etc.). Never relies on `ppid == 1` alone.
public final class LeftoverClassifier {
    private struct SeenParent {
        var ppid: Int32
        var ownerName: String?
    }

    /// Observed non-PID-1 parents during this open session so we can prove when a parent actually exited.
    private var observedParents: [ProcessKey: SeenParent] = [:]
    /// Processes whose previously observed parent exited and which are now reparented to PID 1.
    private var confirmedDetached: [ProcessKey: String?] = [:]

    public static let minLikelyAgeSeconds: TimeInterval = 600          // 10 minutes
    public static let minLikelyFootprintBytes: UInt64 = 32_000_000     // 32 MB

    /// Known developer / agent helper executable or path markers.
    public static let knownHelperMarkers: [String] = [
        "mcp-server", "mcp_", "@modelcontextprotocol",
        "playwright", "chromium", "chrome-headless", "chromedriver", "geckodriver",
        "vitest", "jest", "esbuild", "tsx", "ts-node", "pytest", "uvicorn",
        "next-server", "vite", "webpack", "parcel", "turbopack",
        "swift-frontend", "sourcekit-lsp", "clangd", "rust-analyzer", "pyright", "eslint_d", "prettierd"
    ]

    /// Intentional long-lived background services that must never be flagged as leftovers or pruned from agent trees.
    public static let managedDaemonNames: Set<String> = [
        "launchd", "kernel_task", "WindowServer", "loginwindow",
        "ollama", "docker", "com.docker.backend", "orbstack", "colima", "limactl",
        "postgres", "mysqld", "redis-server", "mongod", "nginx", "caddy",
        "tmux", "screen", "ssh", "sshd", "ssh-agent", "tailscaled",
        "cfprefsd", "distnoted"
    ]

    public static let shellNames: Set<String> = ["zsh", "bash", "fish", "sh", "login"]

    public static let managedServiceNames: Set<String> = managedDaemonNames.union(shellNames)

    public init() {}

    public func reset() {
        observedParents.removeAll()
        confirmedDetached.removeAll()
    }

    /// Lightweight observation pass (run every ~60s while the panel is closed) that tracks parent PIDs
    /// and detects when a previously seen parent exits and its child is reparented to PID 1.
    public func observeParents(entries: [(key: ProcessKey, ppid: Int32, name: String, uid: UInt32)], currentUID: UInt32 = getuid()) {
        let liveKeys = Set(entries.map(\.key))
        let nameByPid = Dictionary(entries.map { ($0.key.pid, $0.name) }, uniquingKeysWith: { first, _ in first })
        observedParents = observedParents.filter { liveKeys.contains($0.key) }
        confirmedDetached = confirmedDetached.filter { liveKeys.contains($0.key) }
        for e in entries where e.uid == currentUID {
            if e.ppid > 1 {
                observedParents[e.key] = SeenParent(ppid: e.ppid, ownerName: nameByPid[e.ppid])
            } else if e.ppid == 1, let prev = observedParents[e.key], nameByPid[prev.ppid] == nil {
                confirmedDetached[e.key] = prev.ownerName
            }
        }
    }

    /// Classifies leftover process trees for the current user.
    public func classify(
        rows: [ProcessRow],
        now: Date = Date(),
        currentUID: UInt32 = getuid(),
        selfPid: Int32 = getpid(),
        launchdJobPIDs: Set<Int32> = []
    ) -> [LeftoverTree] {
        let tree = ProcessTree(rows)
        let liveKeys = Set(rows.map(\.key))
        observedParents = observedParents.filter { liveKeys.contains($0.key) }
        confirmedDetached = confirmedDetached.filter { liveKeys.contains($0.key) }

        // Live `.app` bundle roots so we never flag a helper whose owning app is still running.
        var liveAppBundles = Set<String>()
        for row in rows {
            if let b = Grouping.bundlePath(of: row.path) { liveAppBundles.insert(b) }
        }

        // Update observed parent transitions: if a process had a non-PID-1 parent that is now gone and ppid == 1.
        for row in rows {
            guard let lin = row.lineage, lin.uid == currentUID else { continue }
            if lin.ppid > 1 {
                let ownerName = tree.byPid[lin.ppid]?.name
                observedParents[row.key] = SeenParent(ppid: lin.ppid, ownerName: ownerName)
            } else if lin.ppid == 1, let prev = observedParents[row.key], tree.byPid[prev.ppid] == nil {
                confirmedDetached[row.key] = prev.ownerName
            }
        }

        // Step 1: Identify candidate leftover roots.
        var candidates: [(row: ProcessRow, confidence: LeftoverConfidence, reasons: [LeftoverReason], formerOwner: String?)] = []

        for row in rows {
            guard let lin = row.lineage else { continue }
            guard lin.uid == currentUID else { continue }
            guard !Protection.isProtected(pid: row.pid, name: row.name, selfPid: selfPid) else { continue }
            guard !Self.isManagedService(row) else { continue }
            guard !launchdJobPIDs.contains(row.pid) else { continue }

            // Exclude processes inside any `.app` bundle from leftover classification.
            if Grouping.bundlePath(of: row.path) != nil { continue }

            let helper = Self.isKnownHelper(row)
            let groupLeaderDead = lin.pgid != row.pid && tree.byPid[lin.pgid] == nil
            let ownerAlive = row.responsiblePid.map { $0 > 1 && tree.byPid[$0] != nil } ?? false

            // Tier 1: Confirmed — Vital observed its non-PID-1 parent exit AND positive helper evidence
            // AND no live responsible app (rules out nohup/disown and arbitrary background jobs).
            if lin.ppid == 1, let formerOwner = confirmedDetached[row.key], !ownerAlive, helper {
                var reasons: [LeftoverReason] = [.parentExitObserved, .knownHelper]
                if groupLeaderDead { reasons.append(.groupLeaderGone) }
                candidates.append((row, .confirmed, reasons, formerOwner))
                continue
            }

            // Tier 2: Likely — strict multi-signal heuristic (never ppid == 1 alone).
            guard lin.ppid == 1 else { continue }
            guard helper else { continue }
            guard groupLeaderDead else { continue }
            guard !ownerAlive else { continue }
            guard let startedAt = lin.startedAt, now.timeIntervalSince(startedAt) >= Self.minLikelyAgeSeconds else { continue }
            guard row.footprintBytes >= Self.minLikelyFootprintBytes else { continue }

            var reasons: [LeftoverReason] = [.groupLeaderGone, .knownHelper]
            if row.responsiblePid != nil { reasons.append(.owningAppGone) }
            candidates.append((row, .likely, reasons, nil))
        }

        // Step 2: Expand each root into its full subtree, pruning managed services and GUI `.app` subtrees.
        let candidatePids = Set(candidates.map(\.row.pid))
        var claimedKeys = Set<ProcessKey>()
        var trees: [LeftoverTree] = []

        // Prefer Confirmed over Likely, then larger footprint first.
        let ordered = candidates.sorted { a, b in
            if a.confidence != b.confidence { return a.confidence == .confirmed }
            return a.row.footprintBytes > b.row.footprintBytes
        }

        for cand in ordered {
            if claimedKeys.contains(cand.row.key) { continue }
            var ancestor = cand.row.lineage?.ppid ?? 0
            var hasCandidateAncestor = false
            var depth = 0
            while ancestor > 1 && depth < 16 {
                if candidatePids.contains(ancestor) { hasCandidateAncestor = true; break }
                ancestor = tree.byPid[ancestor]?.lineage?.ppid ?? 0
                depth += 1
            }
            if hasCandidateAncestor { continue }

            let members = Self.safeSubtree(root: cand.row, tree: tree, claimed: claimedKeys, selfPid: selfPid)
            guard !members.isEmpty else { continue }
            for m in members { claimedKeys.insert(m.key) }

            let totalFootprint = members.reduce(UInt64(0)) { $0 + $1.footprintBytes }
            let totalCPU = members.reduce(0.0) { $0 + $1.cpuCores }
            let isProtected = members.contains { Protection.isProtected(pid: $0.pid, name: $0.name, selfPid: selfPid) }

            let displayName: String = {
                if let hint = cand.row.scriptHint, ProcessSampler.isScriptInterpreter(cand.row.name) {
                    return "\(hint) (\(cand.row.name))"
                }
                return cand.row.name
            }()

            trees.append(LeftoverTree(
                root: cand.row.key,
                name: displayName,
                members: members,
                formerOwner: cand.formerOwner,
                confidence: cand.confidence,
                reasons: cand.reasons,
                footprintBytes: totalFootprint,
                cpuCores: totalCPU,
                isProtected: isProtected
            ))
        }

        return trees.sorted { $0.footprintBytes > $1.footprintBytes }
    }

    /// Expands descendants while pruning managed services, protected processes, and GUI `.app` subtrees
    /// so quitting a leftover helper can never collateral-kill a database or desktop app below it.
    private static func safeSubtree(root: ProcessRow, tree: ProcessTree, claimed: Set<ProcessKey>, selfPid: Int32) -> [ProcessRow] {
        var out: [ProcessRow] = [root]
        var visited: Set<Int32> = [root.pid]
        var frontier: [(pid: Int32, depth: Int)] = [(root.pid, 0)]
        while !frontier.isEmpty {
            let (pid, depth) = frontier.removeFirst()
            guard depth < 32, let kids = tree.childrenByPid[pid] else { continue }
            for kid in kids where !visited.contains(kid.pid) && !claimed.contains(kid.key) {
                visited.insert(kid.pid)
                if Protection.isProtected(pid: kid.pid, name: kid.name, selfPid: selfPid) { continue }
                if isManagedService(kid) { continue }
                if Grouping.bundlePath(of: kid.path) != nil { continue }
                out.append(kid)
                frontier.append((kid.pid, depth + 1))
            }
        }
        return out
    }

    /// Matches whole executable name, whole path components, or sanitized scriptHint tokens (never arbitrary substrings like "invite" -> "vite").
    public static func isKnownHelper(_ row: ProcessRow) -> Bool {
        let execName = row.name.lowercased()
        var components = row.path.lowercased().split(separator: "/").map(String.init)
        if let hint = row.scriptHint?.lowercased() {
            components.append(contentsOf: hint.split(separator: "/").map(String.init))
        }
        return knownHelperMarkers.contains { marker in
            if execName == marker || execName.hasPrefix(marker + "-") || execName.hasPrefix(marker + "_") || execName.hasSuffix("-" + marker) {
                return true
            }
            return components.contains { comp in
                comp == marker || comp.hasPrefix(marker + "-") || comp.hasPrefix(marker + "_") || comp.hasSuffix("-" + marker)
            }
        }
    }

    public static func isManagedService(_ row: ProcessRow) -> Bool {
        let lowerName = row.name.lowercased()
        if managedServiceNames.contains(row.name) || managedServiceNames.contains(lowerName) { return true }
        if row.path.hasPrefix("/System/") || row.path.hasPrefix("/usr/libexec/") || row.path.hasPrefix("/usr/sbin/") { return true }
        return false
    }

    /// True for real background daemons (databases, docker, tmux, sshd) — excludes interactive shells.
    public static func isManagedDaemon(_ row: ProcessRow) -> Bool {
        let lowerName = row.name.lowercased()
        if managedDaemonNames.contains(row.name) || managedDaemonNames.contains(lowerName) { return true }
        if row.path.hasPrefix("/System/") || row.path.hasPrefix("/usr/libexec/") || row.path.hasPrefix("/usr/sbin/") { return true }
        return false
    }
}
