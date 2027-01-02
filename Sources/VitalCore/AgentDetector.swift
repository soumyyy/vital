import Foundation

public enum AgentKind: String, Codable, Equatable, Sendable {
    case codingAgent     // CLI coding agent session (claude, codex, aider, opencode, agy, ...)
    case agentHost       // GUI IDE / agent orchestrator (T3 Code, Cursor, Windsurf)
    case localAI         // Local inference runtime (Ollama, LM Studio, llama.cpp, MLX, vLLM)
    case mcpServer       // Standalone MCP server
}

/// A live coding agent, host IDE/orchestrator, local LLM runtime, or standalone MCP server plus its spawned descendants.
public struct AgentTree: Identifiable, Sendable {
    public var root: ProcessKey
    public var name: String
    public var kind: AgentKind
    public var members: [ProcessRow]
    public var repoName: String?
    public var hostName: String?       // e.g. "T3 Code", "Cursor", "Ghostty" when spawned inside a host app
    public var ports: [UInt16]
    public var footprintBytes: UInt64
    public var cpuCores: Double
    public var isProtected: Bool
    public var isKeepingAwake: Bool
    public var id: ProcessKey { root }

    public init(root: ProcessKey, name: String, kind: AgentKind, members: [ProcessRow],
                repoName: String? = nil, hostName: String? = nil, ports: [UInt16] = [],
                footprintBytes: UInt64, cpuCores: Double = 0,
                isProtected: Bool = false, isKeepingAwake: Bool = false) {
        self.root = root; self.name = name; self.kind = kind; self.members = members
        self.repoName = repoName; self.hostName = hostName; self.ports = ports
        self.footprintBytes = footprintBytes; self.cpuCores = cpuCores
        self.isProtected = isProtected; self.isKeepingAwake = isKeepingAwake
    }
}

/// Detects live coding agents, local AI runtimes, and standalone MCP servers from a process list.
public enum AgentDetector {
    public struct Rule: Sendable {
        public var displayName: String
        public var kind: AgentKind
        public var exactNames: Set<String>
        public var exactBundles: Set<String>
        public var mcpPrefix: Bool = false
    }

    public static let rules: [Rule] = [
        // Do NOT match `claude.app` (Claude Desktop for everyday users) as Claude Code.
        .init(displayName: "Claude Code", kind: .codingAgent, exactNames: ["claude"], exactBundles: []),
        .init(displayName: "Codex", kind: .codingAgent, exactNames: ["codex"], exactBundles: ["codex.app"]),
        .init(displayName: "Antigravity", kind: .codingAgent, exactNames: ["antigravity", "agy", "antigravity-acp"], exactBundles: ["antigravity.app"]),
        .init(displayName: "OpenCode", kind: .codingAgent, exactNames: ["opencode"], exactBundles: ["opencode.app"]),
        .init(displayName: "Aider", kind: .codingAgent, exactNames: ["aider"], exactBundles: []),
        .init(displayName: "Gemini CLI", kind: .codingAgent, exactNames: ["gemini-cli"], exactBundles: []),
        .init(displayName: "Goose", kind: .codingAgent, exactNames: ["goose", "goose-cli"], exactBundles: ["goose.app"]),
        .init(displayName: "T3 Code", kind: .agentHost, exactNames: ["t3-code", "t3 code"], exactBundles: ["t3 code.app", "t3 code (nightly).app"]),
        .init(displayName: "Cursor", kind: .agentHost, exactNames: ["cursor"], exactBundles: ["cursor.app"]),
        .init(displayName: "Windsurf", kind: .agentHost, exactNames: ["windsurf"], exactBundles: ["windsurf.app"]),
        .init(displayName: "Ollama", kind: .localAI, exactNames: ["ollama"], exactBundles: ["ollama.app"]),
        .init(displayName: "LM Studio", kind: .localAI, exactNames: ["lmstudio", "lms"], exactBundles: ["lm studio.app"]),
        .init(displayName: "llama.cpp", kind: .localAI, exactNames: ["llama-server", "llama-cli"], exactBundles: []),
        .init(displayName: "MLX", kind: .localAI, exactNames: ["mlx_lm", "mlx-lm"], exactBundles: []),
        .init(displayName: "vLLM", kind: .localAI, exactNames: ["vllm"], exactBundles: []),
        .init(displayName: "ComfyUI", kind: .localAI, exactNames: ["comfyui"], exactBundles: []),
        .init(displayName: "MCP Server", kind: .mcpServer, exactNames: [], exactBundles: [], mcpPrefix: true),
    ]

    public static func detect(
        rows: [ProcessRow],
        excluding excludedKeys: Set<ProcessKey> = [],
        sleepBlockers: [Int32: SleepBlock] = [:],
        includeLiveDetails: Bool = true,
        currentUID: UInt32 = getuid(),
        selfPid: Int32 = getpid()
    ) -> [AgentTree] {
        // Enforce current-user ownership so multi-user Macs never list another user's processes with un-actionable Stop buttons.
        let owned = rows.filter { row in
            if excludedKeys.contains(row.key) { return false }
            if let uid = row.lineage?.uid, uid != currentUID { return false }
            return true
        }
        let tree = ProcessTree(owned)

        // Match candidate agent processes.
        var matchedByPid: [Int32: (row: ProcessRow, rule: Rule)] = [:]
        for row in owned {
            if let rule = matchRule(for: row) {
                matchedByPid[row.pid] = (row, rule)
            }
        }
        guard !matchedByPid.isEmpty else { return [] }

        // Two-pass root extraction so CLI coding agents spawned inside a host (e.g. T3 Code -> Claude Code,
        // Cursor -> zsh -> Codex) always appear as their own first-class agent trees instead of being swallowed
        // inside the host, while same-tool hierarchies (Ollama.app -> ollama, Cursor -> Cursor Helper) stay unified.
        var claimed = Set<ProcessKey>()
        var subtrees: [(root: ProcessRow, rule: Rule, members: [ProcessRow], hostName: String?)] = []

        func hasSameToolAncestor(_ entry: (row: ProcessRow, rule: Rule)) -> Bool {
            var ancestor = entry.row.lineage?.ppid ?? 0
            var depth = 0
            while ancestor > 1 && depth < 16 {
                if let m = matchedByPid[ancestor] {
                    // Roll into ancestor if same displayName (e.g. Ollama.app -> ollama) OR if we are an MCP server under an agent.
                    if m.rule.displayName == entry.rule.displayName { return true }
                    if entry.rule.kind == .mcpServer && m.rule.kind != .mcpServer { return true }
                }
                ancestor = tree.byPid[ancestor]?.lineage?.ppid ?? 0
                depth += 1
            }
            return false
        }

        func findHostName(for row: ProcessRow, ownName: String) -> String? {
            var ancestor = row.lineage?.ppid ?? 0
            var depth = 0
            while ancestor > 1 && depth < 16 {
                if let m = matchedByPid[ancestor], m.rule.displayName != ownName {
                    return m.rule.displayName
                }
                if let p = tree.byPid[ancestor], let b = Grouping.bundlePath(of: p.path) {
                    let app = Grouping.appName(bundlePath: b)
                    if app != ownName { return app }
                }
                ancestor = tree.byPid[ancestor]?.lineage?.ppid ?? 0
                depth += 1
            }
            if let resp = row.responsiblePid, resp > 1, let p = tree.byPid[resp], let b = Grouping.bundlePath(of: p.path) {
                let app = Grouping.appName(bundlePath: b)
                if app != ownName { return app }
            }
            return nil
        }

        // Deterministic root ordering (priority, then PID — never fluctuating footprintBytes) and pre-reserved root keys
        // so one agent can never swallow a different nested matched agent when RAM usage changes.
        let priority: (AgentKind) -> Int = { k in
            switch k { case .codingAgent: return 0; case .localAI: return 1; case .agentHost: return 2; case .mcpServer: return 3 }
        }
        let ordered = matchedByPid.values.sorted { a, b in
            let pa = priority(a.rule.kind), pb = priority(b.rule.kind)
            if pa != pb { return pa < pb }
            return a.row.pid < b.row.pid
        }
        let distinctRoots = ordered.filter { !hasSameToolAncestor($0) }
        let reservedRootKeys = Set(distinctRoots.map(\.row.key))

        for entry in distinctRoots {
            if claimed.contains(entry.row.key) { continue }
            let otherRoots = reservedRootKeys.subtracting([entry.row.key])
            let members = safeAgentSubtree(root: entry.row, tree: tree, claimed: claimed.union(otherRoots), selfPid: selfPid)
            guard !members.isEmpty else { continue }
            for m in members { claimed.insert(m.key) }
            let host = entry.rule.kind == .codingAgent ? findHostName(for: entry.row, ownName: entry.rule.displayName) : nil
            subtrees.append((entry.row, entry.rule, members, host))
        }
        // Promote any remaining unclaimed matched agent (e.g. cut off by pruning) into its own tree.
        for entry in ordered where !claimed.contains(entry.row.key) {
            let members = safeAgentSubtree(root: entry.row, tree: tree, claimed: claimed, selfPid: selfPid)
            guard !members.isEmpty else { continue }
            for m in members { claimed.insert(m.key) }
            let host = entry.rule.kind == .codingAgent ? findHostName(for: entry.row, ownName: entry.rule.displayName) : nil
            subtrees.append((entry.row, entry.rule, members, host))
        }

        var portsByPid: [Int32: [UInt16]] = [:]
        if includeLiveDetails {
            let allPids = subtrees.flatMap { $0.members.map(\.pid) }
            for p in PortsSampler.sample(pids: allPids, includeCWD: false) {
                portsByPid[p.pid, default: []].append(p.port)
            }
        }

        return subtrees.map { item in
            let totalBytes = item.members.reduce(UInt64(0)) { $0 + $1.footprintBytes }
            let totalCPU = item.members.reduce(0.0) { $0 + $1.cpuCores }
            let isProtected = item.members.contains { Protection.isProtected(pid: $0.pid, name: $0.name, selfPid: selfPid) }
            let awake = item.members.contains { sleepBlockers[$0.pid] != nil }
            let ports = Array(Set(item.members.flatMap { portsByPid[$0.pid] ?? [] })).sorted()

            var repoName: String?
            if includeLiveDetails, let cwd = ProcessCWD.cwd(of: item.root.pid), cwd != "/", cwd != NSHomeDirectory() {
                repoName = Self.resolveProjectName(forCWD: cwd)
            }

            let displayName: String = {
                if item.rule.kind == .mcpServer {
                    return item.root.scriptHint ?? item.root.name
                }
                return item.rule.displayName
            }()
            return AgentTree(
                root: item.root.key,
                name: displayName,
                kind: item.rule.kind,
                members: item.members,
                repoName: repoName,
                hostName: item.hostName,
                ports: ports,
                footprintBytes: totalBytes,
                cpuCores: totalCPU,
                isProtected: isProtected,
                isKeepingAwake: awake
            )
        }.sorted { $0.footprintBytes > $1.footprintBytes }
    }

    /// Prunes real managed daemons (postgres, docker, tmux, sshd) and unrelated `.app` bundles,
    /// while walking THROUGH interactive shells (`zsh`/`bash`/`sh`) and keeping children from the root's own `.app` bundle
    /// (so `Ollama.app -> ollama -> runner` and `claude -> zsh -> node` stay intact).
    private static func safeAgentSubtree(root: ProcessRow, tree: ProcessTree, claimed: Set<ProcessKey>, selfPid: Int32) -> [ProcessRow] {
        let rootBundle = Grouping.bundlePath(of: root.path)
        var out: [ProcessRow] = [root]
        var visited: Set<Int32> = [root.pid]
        var frontier: [(pid: Int32, depth: Int)] = [(root.pid, 0)]
        while !frontier.isEmpty {
            let (pid, depth) = frontier.removeFirst()
            guard depth < 32, let kids = tree.childrenByPid[pid] else { continue }
            for kid in kids where !visited.contains(kid.pid) && !claimed.contains(kid.key) {
                visited.insert(kid.pid)
                if Protection.isProtected(pid: kid.pid, name: kid.name, selfPid: selfPid) { continue }
                let kidBundle = Grouping.bundlePath(of: kid.path)
                let sameBundle = (rootBundle != nil && kidBundle == rootBundle)
                if let kidBundle, kidBundle != rootBundle { continue }
                if !sameBundle && LeftoverClassifier.isManagedDaemon(kid) { continue }
                out.append(kid)
                frontier.append((kid.pid, depth + 1))
            }
        }
        return out
    }

    /// Walks up to 6 parent directories from `cwd` to find the enclosing Git repo root so agents running in
    /// `my-app/apps/web/src` report `"my-app"` instead of `"src"`. Falls back to the CWD's leaf name.
    public static func resolveProjectName(forCWD cwd: String, home: String = NSHomeDirectory()) -> String {
        let fm = FileManager.default
        let normHome = VitalConfig.normalizePath(home, home: home)
        var current = VitalConfig.normalizePath(cwd, home: home)
        for _ in 0..<6 {
            if current.isEmpty || current == "/" || current == normHome { break }
            if fm.fileExists(atPath: current + "/.git") {
                return (current as NSString).lastPathComponent
            }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return (cwd as NSString).lastPathComponent
    }

    public static func matchRule(for row: ProcessRow) -> Rule? {
        if row.path.hasPrefix("/System/") || row.path.hasPrefix("/usr/libexec/") { return nil }
        let name = row.name.lowercased()
        let bundleName = Grouping.bundlePath(of: row.path).map { ($0 as NSString).lastPathComponent.lowercased() }
        let pathComponents = row.path.lowercased().split(separator: "/").map(String.init)
        let hint = row.scriptHint?.lowercased()
        let hintLast = hint?.split(separator: "/").last.map(String.init)

        // Native Claude Code binary resolves to `~/.local/share/claude/versions/<version>` (executable name is version string).
        for i in 0..<max(0, pathComponents.count - 1) {
            if pathComponents[i] == "claude" && pathComponents[i + 1] == "versions" {
                return rules.first { $0.displayName == "Claude Code" }
            }
        }

        for rule in rules {
            if rule.mcpPrefix {
                if name.hasPrefix("mcp-server") || name.hasPrefix("mcp_") || pathComponents.contains("@modelcontextprotocol") {
                    return rule
                }
                if let h = hint, let hl = hintLast {
                    if h.hasPrefix("@modelcontextprotocol/") || hl.hasPrefix("mcp-server") || hl.hasPrefix("mcp_") || hl.hasSuffix("-mcp") {
                        return rule
                    }
                }
                continue
            }
            if let b = bundleName {
                if rule.exactBundles.contains(b) { return rule }
                // Don't match an unlisted `.app` bundle (like Claude Desktop's `Claude.app`) via CLI `exactNames`,
                // but still allow explicit `scriptHint` matches for embedded script CLIs.
            } else if rule.exactNames.contains(name) {
                return rule
            }
            if let h = hint, let hl = hintLast {
                if rule.exactNames.contains(h) || rule.exactNames.contains(hl) { return rule }
                // Handle `@anthropic-ai/claude-code` or `@openai/codex` style scoped packages
                if rule.displayName == "Claude Code" && (h == "@anthropic-ai/claude-code" || hl == "claude-code") { return rule }
                if rule.displayName == "Gemini CLI" && (h == "@google/gemini-cli" || hl == "gemini") { return rule }
            }
        }
        return nil
    }
}
