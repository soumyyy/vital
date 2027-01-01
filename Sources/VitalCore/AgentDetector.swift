import Foundation

public enum AgentKind: String, Codable, Equatable, Sendable {
    case codingAgent
    case localAI
    case mcpServer
}

/// A live coding agent, local LLM runtime, or standalone MCP server plus its spawned descendants.
public struct AgentTree: Identifiable, Sendable {
    public var root: ProcessKey
    public var name: String
    public var kind: AgentKind
    public var members: [ProcessRow]
    public var repoName: String?
    public var ports: [UInt16]
    public var footprintBytes: UInt64
    public var cpuCores: Double
    public var isProtected: Bool
    public var isKeepingAwake: Bool
    public var id: ProcessKey { root }

    public init(root: ProcessKey, name: String, kind: AgentKind, members: [ProcessRow],
                repoName: String? = nil, ports: [UInt16] = [],
                footprintBytes: UInt64, cpuCores: Double = 0,
                isProtected: Bool = false, isKeepingAwake: Bool = false) {
        self.root = root; self.name = name; self.kind = kind; self.members = members
        self.repoName = repoName; self.ports = ports; self.footprintBytes = footprintBytes
        self.cpuCores = cpuCores; self.isProtected = isProtected; self.isKeepingAwake = isKeepingAwake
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
        .init(displayName: "Claude Code", kind: .codingAgent, exactNames: ["claude"], exactBundles: ["claude.app"]),
        .init(displayName: "Codex", kind: .codingAgent, exactNames: ["codex"], exactBundles: ["codex.app"]),
        .init(displayName: "T3 Code", kind: .codingAgent, exactNames: ["t3-code", "t3 code"], exactBundles: ["t3 code.app", "t3 code (nightly).app"]),
        .init(displayName: "Antigravity", kind: .codingAgent, exactNames: ["antigravity", "agy", "antigravity-acp"], exactBundles: ["antigravity.app"]),
        .init(displayName: "Cursor", kind: .codingAgent, exactNames: ["cursor"], exactBundles: ["cursor.app"]),
        .init(displayName: "Windsurf", kind: .codingAgent, exactNames: ["windsurf"], exactBundles: ["windsurf.app"]),
        .init(displayName: "OpenCode", kind: .codingAgent, exactNames: ["opencode"], exactBundles: ["opencode.app"]),
        .init(displayName: "Aider", kind: .codingAgent, exactNames: ["aider"], exactBundles: []),
        .init(displayName: "Gemini CLI", kind: .codingAgent, exactNames: ["gemini-cli"], exactBundles: []),
        .init(displayName: "Goose", kind: .codingAgent, exactNames: ["goose", "goose-cli"], exactBundles: ["goose.app"]),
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
        selfPid: Int32 = getpid()
    ) -> [AgentTree] {
        let filtered = excludedKeys.isEmpty ? rows : rows.filter { !excludedKeys.contains($0.key) }
        let tree = ProcessTree(filtered)

        // Match candidate agent processes.
        var matchedByPid: [Int32: (row: ProcessRow, rule: Rule)] = [:]
        for row in filtered {
            if let rule = matchRule(for: row) {
                matchedByPid[row.pid] = (row, rule)
            }
        }
        guard !matchedByPid.isEmpty else { return [] }

        // Keep only top-most matched roots (if an agent spawns a child helper/agent, roll it into the parent tree).
        var roots: [(row: ProcessRow, rule: Rule)] = []
        for (_, entry) in matchedByPid {
            var ancestor = entry.row.lineage?.ppid ?? 0
            var hasMatchedAncestor = false
            var depth = 0
            while ancestor > 1 && depth < 16 {
                if matchedByPid[ancestor] != nil { hasMatchedAncestor = true; break }
                ancestor = tree.byPid[ancestor]?.lineage?.ppid ?? 0
                depth += 1
            }
            if !hasMatchedAncestor { roots.append(entry) }
        }

        // Collect all PIDs across matched trees, pruning managed services and unrelated `.app` bundles.
        var claimed = Set<ProcessKey>()
        var subtrees: [(root: ProcessRow, rule: Rule, members: [ProcessRow])] = []
        for entry in roots.sorted(by: { $0.row.footprintBytes > $1.row.footprintBytes }) {
            if claimed.contains(entry.row.key) { continue }
            let members = safeAgentSubtree(root: entry.row, tree: tree, claimed: claimed, selfPid: selfPid)
            guard !members.isEmpty else { continue }
            for m in members { claimed.insert(m.key) }
            subtrees.append((entry.row, entry.rule, members))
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
                repoName = (cwd as NSString).lastPathComponent
            }

            let displayName = item.rule.kind == .mcpServer ? item.root.name : item.rule.displayName
            return AgentTree(
                root: item.root.key,
                name: displayName,
                kind: item.rule.kind,
                members: item.members,
                repoName: repoName,
                ports: ports,
                footprintBytes: totalBytes,
                cpuCores: totalCPU,
                isProtected: isProtected,
                isKeepingAwake: awake
            )
        }.sorted { $0.footprintBytes > $1.footprintBytes }
    }

    /// Prunes managed services (postgres, docker, ollama, shells) and unrelated `.app` bundles
    /// so stopping an agent tree never collateral-kills databases or other desktop apps.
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
                if LeftoverClassifier.isManagedService(kid) { continue }
                if let kidBundle = Grouping.bundlePath(of: kid.path), kidBundle != rootBundle { continue }
                out.append(kid)
                frontier.append((kid.pid, depth + 1))
            }
        }
        return out
    }

    public static func matchRule(for row: ProcessRow) -> Rule? {
        if row.path.hasPrefix("/System/") || row.path.hasPrefix("/usr/libexec/") { return nil }
        let name = row.name.lowercased()
        let bundleName = Grouping.bundlePath(of: row.path).map { ($0 as NSString).lastPathComponent.lowercased() }
        let pathComponents = row.path.lowercased().split(separator: "/").map(String.init)
        for rule in rules {
            if rule.mcpPrefix {
                if name.hasPrefix("mcp-server") || name.hasPrefix("mcp_") || pathComponents.contains("@modelcontextprotocol") {
                    return rule
                }
                continue
            }
            if rule.exactNames.contains(name) { return rule }
            if let b = bundleName, rule.exactBundles.contains(b) { return rule }
        }
        return nil
    }
}
