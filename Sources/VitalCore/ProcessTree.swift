import Foundation

/// Parent-child process forest built from `ProcessRow.lineage`. Shared by leftovers, Agents, ports, and CLI.
public struct ProcessTree: Sendable {
    public let byPid: [Int32: ProcessRow]
    public let childrenByPid: [Int32: [ProcessRow]]

    public init(_ rows: [ProcessRow]) {
        var byPid: [Int32: ProcessRow] = Dictionary(minimumCapacity: rows.count)
        var children: [Int32: [ProcessRow]] = [:]
        for row in rows {
            byPid[row.pid] = row
            if let ppid = row.lineage?.ppid, ppid > 0, ppid != row.pid {
                children[ppid, default: []].append(row)
            }
        }
        self.byPid = byPid
        self.childrenByPid = children
    }

    /// Returns `rootPid` (if present) followed by all live descendants, with cycle and depth guards.
    public func subtree(rootPid: Int32, maxDepth: Int = 32) -> [ProcessRow] {
        guard let root = byPid[rootPid] else { return [] }
        var out: [ProcessRow] = [root]
        var visited: Set<Int32> = [rootPid]
        var frontier: [(pid: Int32, depth: Int)] = [(rootPid, 0)]
        while !frontier.isEmpty {
            let (pid, depth) = frontier.removeFirst()
            guard depth < maxDepth, let kids = childrenByPid[pid] else { continue }
            for kid in kids where !visited.contains(kid.pid) {
                visited.insert(kid.pid)
                out.append(kid)
                frontier.append((kid.pid, depth + 1))
            }
        }
        return out
    }
}
