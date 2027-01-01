import Foundation
import Testing
@testable import VitalCore

@Test func agentDetectorGroupsCodingAgentsAndLocalAIWithoutDoubleCounting() {
    let claude = ProcessRow(key: .init(pid: 10, start: 1), name: "claude", path: "/usr/local/bin/claude",
                            footprintBytes: 200_000_000, lineage: .init(ppid: 1, pgid: 10, uid: 501))
    let mcp = ProcessRow(key: .init(pid: 11, start: 2), name: "mcp-server-fs", path: "/usr/local/bin/mcp-server-fs",
                         footprintBytes: 150_000_000, lineage: .init(ppid: 10, pgid: 10, uid: 501))
    let ollama = ProcessRow(key: .init(pid: 20, start: 3), name: "ollama", path: "/opt/homebrew/bin/ollama",
                            footprintBytes: 2_000_000_000, lineage: .init(ppid: 1, pgid: 20, uid: 501))
    let safari = ProcessRow(key: .init(pid: 30, start: 4), name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari",
                            footprintBytes: 900_000_000, lineage: .init(ppid: 1, pgid: 30, uid: 501))

    let trees = AgentDetector.detect(rows: [claude, mcp, ollama, safari], includeLiveDetails: false, selfPid: 1)
    #expect(trees.count == 2)
    #expect(trees[0].name == "Ollama")
    #expect(trees[0].kind == .localAI)
    #expect(trees[1].name == "Claude Code")
    #expect(trees[1].kind == .codingAgent)
    #expect(trees[1].members.map(\.pid) == [10, 11])
    #expect(trees[1].footprintBytes == 350_000_000)
}

private final class FakePauseControl: ProcessControl, @unchecked Sendable {
    var alive: Set<ProcessKey> = []
    var signaled: [(Int32, Int32)] = []
    func signal(_ pid: Int32, _ sig: Int32) -> Int32 { signaled.append((pid, sig)); return 0 }
    func isAlive(_ key: ProcessKey) -> Bool { alive.contains(key) }
    func gracefulQuit(_ pid: Int32) -> Bool { false }
}

@Test func pauseRegistryPersistsAndResumesOnlyMatchingKeys() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("vital-pause-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }

    let keyAlive = ProcessKey(pid: 700, start: 111)
    let keyReused = ProcessKey(pid: 701, start: 222)

    let reg1 = PauseRegistry(url: url)
    reg1.record(key: keyAlive, name: "swift-frontend")
    reg1.record(key: keyReused, name: "cargo")

    // Reload from disk (simulating crash recovery on next launch)
    let reg2 = PauseRegistry(url: url)
    #expect(reg2.all().count == 2)

    let control = FakePauseControl()
    control.alive = [keyAlive]   // keyReused exited or PID was reused -> must NOT be signaled!
    let resumed = reg2.resumeAll(control: control)
    #expect(resumed == 1)
    #expect(control.signaled.count == 1)
    #expect(control.signaled[0].0 == 700)
    #expect(control.signaled[0].1 == SIGCONT)
    #expect(reg2.all().isEmpty)
}

@Test func agentDetectorRejectsFalsePositivesAndPrunesManagedAndOtherApps() {
    let falsePositives = [
        ProcessRow(key: .init(pid: 1, start: 1), name: "CodexBarWidget", path: "/Applications/CodexBar.app/Contents/PlugIns/CodexBarWidget.appex/Contents/MacOS/CodexBarWidget"),
        ProcessRow(key: .init(pid: 2, start: 2), name: "mongoose", path: "/usr/local/bin/mongoose"),
        ProcessRow(key: .init(pid: 3, start: 3), name: "server", path: "/Users/dev/Developer/cursor-clone/server"),
    ]
    #expect(AgentDetector.detect(rows: falsePositives, includeLiveDetails: false, selfPid: 999).isEmpty)

    // Real Cursor root with postgres, zsh, and unrelated Safari below it -> only Cursor stays in members.
    let cursor = ProcessRow(key: .init(pid: 50, start: 1), name: "Cursor", path: "/Applications/Cursor.app/Contents/MacOS/Cursor",
                            footprintBytes: 400_000_000, lineage: .init(ppid: 1, pgid: 50, uid: 501))
    let pg = ProcessRow(key: .init(pid: 51, start: 2), name: "postgres", path: "/opt/homebrew/bin/postgres",
                        footprintBytes: 200_000_000, lineage: .init(ppid: 50, pgid: 50, uid: 501))
    let zsh = ProcessRow(key: .init(pid: 52, start: 3), name: "zsh", path: "/bin/zsh",
                         footprintBytes: 10_000_000, lineage: .init(ppid: 50, pgid: 50, uid: 501))
    let safari = ProcessRow(key: .init(pid: 53, start: 4), name: "Safari", path: "/Applications/Safari.app/Contents/MacOS/Safari",
                            footprintBytes: 300_000_000, lineage: .init(ppid: 50, pgid: 50, uid: 501))
    let trees = AgentDetector.detect(rows: [cursor, pg, zsh, safari], includeLiveDetails: false, selfPid: 999)
    #expect(trees.count == 1)
    #expect(trees[0].members.map(\.pid) == [50, 52])
}

@Test func agentDetectorSeparatesHostFromSpawnedAgentsAndDetectsVersionedClaude() {
    // T3 Code spawns native versioned Claude (`2.1.326` under `claude/versions/`) -> zsh -> node, plus Codex.
    let t3 = ProcessRow(key: .init(pid: 100, start: 1), name: "T3 Code (Nightly)", path: "/Applications/T3 Code (Nightly).app/Contents/MacOS/T3 Code (Nightly)",
                        footprintBytes: 600_000_000, lineage: .init(ppid: 1, pgid: 100, uid: 501))
    let claude = ProcessRow(key: .init(pid: 101, start: 2), name: "2.1.326", path: "/Users/dev/.local/share/claude/versions/2.1.326",
                            footprintBytes: 220_000_000, lineage: .init(ppid: 100, pgid: 101, uid: 501))
    let zsh = ProcessRow(key: .init(pid: 102, start: 3), name: "zsh", path: "/bin/zsh",
                         footprintBytes: 10_000_000, lineage: .init(ppid: 101, pgid: 101, uid: 501))
    let node = ProcessRow(key: .init(pid: 103, start: 4), name: "node", path: "/opt/homebrew/bin/node",
                          footprintBytes: 150_000_000, lineage: .init(ppid: 102, pgid: 101, uid: 501))
    let codex = ProcessRow(key: .init(pid: 104, start: 5), name: "codex", path: "/opt/homebrew/bin/codex",
                           footprintBytes: 180_000_000, lineage: .init(ppid: 100, pgid: 104, uid: 501))

    let trees = AgentDetector.detect(rows: [t3, claude, zsh, node, codex], includeLiveDetails: false, selfPid: 999)
    #expect(trees.count == 3)
    let claudeTree = trees.first { $0.name == "Claude Code" }
    let codexTree = trees.first { $0.name == "Codex" }
    let t3Tree = trees.first { $0.name == "T3 Code" }

    #expect(claudeTree?.hostName == "T3 Code")
    #expect(claudeTree?.members.map(\.pid) == [101, 102, 103])
    #expect(claudeTree?.footprintBytes == 380_000_000)

    #expect(codexTree?.hostName == "T3 Code")
    #expect(codexTree?.members.map(\.pid) == [104])

    // T3 Code does NOT double-count Claude or Codex!
    #expect(t3Tree?.members.map(\.pid) == [100])
    #expect(t3Tree?.footprintBytes == 600_000_000)
}

@Test func ollamaAppKeepsBundledOllamaServerChild() {
    let app = ProcessRow(key: .init(pid: 200, start: 1), name: "Ollama", path: "/Applications/Ollama.app/Contents/MacOS/Ollama",
                         footprintBytes: 100_000_000, lineage: .init(ppid: 1, pgid: 200, uid: 501))
    let srv = ProcessRow(key: .init(pid: 201, start: 2), name: "ollama", path: "/Applications/Ollama.app/Contents/Resources/ollama",
                         footprintBytes: 2_000_000_000, lineage: .init(ppid: 200, pgid: 200, uid: 501))
    let trees = AgentDetector.detect(rows: [app, srv], includeLiveDetails: false, selfPid: 999)
    #expect(trees.count == 1)
    #expect(trees[0].members.map(\.pid) == [200, 201])
    #expect(trees[0].footprintBytes == 2_100_000_000)
}
