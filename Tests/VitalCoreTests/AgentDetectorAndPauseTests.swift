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
    #expect(trees[0].members.map(\.pid) == [50])
}
