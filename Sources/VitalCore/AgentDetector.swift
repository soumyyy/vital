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
        public var matchTokens: [String]
    }

    public static let rules: [Rule] = [
        .init(displayName: "Claude Code", kind: .codingAgent, matchTokens: ["claude"]),
        .init(displayName: "Codex", kind: .codingAgent, matchTokens: ["codex"]),
        .init(displayName: "T3 Code", kind: .codingAgent, matchTokens: ["t3 code", "t3-code"]),
        .init(displayName: "Antigravity", kind: .codingAgent, matchTokens: ["antigravity", "agy"]),
        .init(displayName: "Cursor", kind: .codingAgent, matchTokens: ["cursor"]),
        .init(displayName: "Windsurf", kind: .codingAgent, matchTokens: ["windsurf"]),
        .init(displayName: "OpenCode", kind: .codingAgent, matchTokens: ["opencode"]),
        .init(displayName: "Aider", kind: .codingAgent, matchTokens: ["aider"]),
        .init(displayName: "Gemini CLI", kind: .codingAgent, matchTokens: ["gemini-cli"]),
        .init(displayName: "Goose", kind: .codingAgent, matchTokens: ["goose"]),
        .init(displayName: "Ollama", kind: .localAI, matchTokens: ["ollama"]),
        .init(displayName: "LM Studio", kind: .localAI, matchTokens: ["lm studio", "lmstudio"]),
        .init(displayName: "llama.cpp", kind: .localAI, matchTokens: ["llama-server", "llama-cli"]),
        .init(displayName: "MLX", kind: .localAI, matchTokens: ["mlx_lm", "mlx-lm"]),
        .init(displayName: "vLLM", kind: .localAI, matchTokens: ["vllm"]),
        .init(displayName: "ComfyUI", kind: .localAI, matchTokens: ["comfyui"]),
        .init(displayName: "MCP Server", kind: .mcpServer, matchTokens: ["mcp-server", "mcp_", "@modelcontextprotocol"]),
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

        // Collect all PIDs across matched trees so we only query listening sockets for agent PIDs.
        var claimed = Set<ProcessKey>()
        var subtrees: [(root: ProcessRow, rule: Rule, members: [ProcessRow])] = []
        for entry in roots.sorted(by: { $0.row.footprintBytes > $1.row.footprintBytes }) {
            if claimed.contains(entry.row.key) { continue }
            let members = tree.subtree(rootPid: entry.row.pid).filter { !claimed.contains($0.key) }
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

    public static func matchRule(for row: ProcessRow) -> Rule? {
        // Avoid false positives on system binaries in /System or /usr/libexec.
        if row.path.hasPrefix("/System/") || row.path.hasPrefix("/usr/libexec/") { return nil }
        let name = row.name.lowercased()
        let path = row.path.lowercased()
        for rule in rules {
            for token in rule.matchTokens {
                if name == token || name.contains(token) || path.contains("/" + token) || path.contains(token + ".app") {
                    return rule
                }
            }
        }
        return nil
    }
}
