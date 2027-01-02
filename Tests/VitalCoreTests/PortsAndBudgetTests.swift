import Foundation
import Testing
@testable import VitalCore

@Test func newAgentCommandsParseCleanly() throws {
    #expect(try AgentCommand.parse(["budget", "--json"]) == AgentCommand(kind: .budget, json: true))
    #expect(try AgentCommand.parse(["ports", "--json"]) == AgentCommand(kind: .ports, json: true))
    #expect(try AgentCommand.parse(["clutter", "--stale", "14d", "--json"]) == AgentCommand(kind: .clutter(staleDays: 14), json: true))
    #expect(try AgentCommand.parse(["skill", "install", "--force"]) == AgentCommand(kind: .skill(install: true, force: true), json: false))
    #expect(try AgentCommand.parse(["skill"]) == AgentCommand(kind: .skill(install: false, force: false), json: false))
}

@Test func budgetRecommendsLowParallelismUnderCriticalPressure() {
    var snap = Snapshot.empty
    snap.date = Date()
    snap.cpu = CPUReading(total: 0.4, perCore: Array(repeating: 0.4, count: 8), efficiency: nil, performance: nil, eCount: 4, pCount: 4)
    snap.memory = MemoryReading(usedBytes: 7_500_000_000, totalBytes: 8_589_934_592,
                                compressedBytes: 2_000_000_000, swapUsedBytes: 4_000_000_000,
                                swapTotalBytes: 6_000_000_000, pressure: .critical)
    let b = AgentReport.budget(snap)
    #expect(b.recommendedParallelism == 1)
    #expect(b.memoryPressure == "critical")
}

@Test func skillInstallWritesAndDoesNotOverwriteWithoutForce() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vital-skill-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".claude"), withIntermediateDirectories: true)

    let first = AgentSkill.install(home: tmp.path, force: false)
    #expect(first.count == 1)
    #expect(first[0].status == "installed")

    let second = AgentSkill.install(home: tmp.path, force: false)
    #expect(second[0].status == "skipped_exists")

    let forced = AgentSkill.install(home: tmp.path, force: true)
    #expect(forced[0].status == "installed")
}

@Test func scriptHintExtractionIdentifiesNodeAndPythonAgentsAndHelpersWithoutSecrets() {
    #expect(ProcessSampler.extractScriptHint(fromArgv: ["node", "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js", "--api-key", "SECRET_TOKEN"]) == "@google/gemini-cli")
    #expect(ProcessSampler.extractScriptHint(fromArgv: ["node", "/Users/dev/app/node_modules/.bin/vitest", "--watch"]) == "vitest")
    #expect(ProcessSampler.extractScriptHint(fromArgv: ["python3", "-m", "mlx_lm.server", "--model", "foo"]) == "mlx_lm")
    #expect(ProcessSampler.extractScriptHint(fromArgv: ["python3", "/Users/dev/ComfyUI/main.py", "--listen"]) == "ComfyUI")
    #expect(ProcessSampler.extractScriptHint(fromArgv: ["node", "/tmp/node_modules/@modelcontextprotocol/server-github/dist/index.js"]) == "@modelcontextprotocol/server-github")

    let gemini = ProcessRow(key: ProcessKey(pid: 100, start: 1), name: "node", path: "/opt/homebrew/bin/node",
                            footprintBytes: 200_000_000, scriptHint: "@google/gemini-cli")
    #expect(AgentDetector.matchRule(for: gemini)?.displayName == "Gemini CLI")

    let mlx = ProcessRow(key: ProcessKey(pid: 101, start: 1), name: "python3", path: "/opt/homebrew/bin/python3",
                         footprintBytes: 4_000_000_000, scriptHint: "mlx_lm")
    #expect(AgentDetector.matchRule(for: mlx)?.displayName == "MLX")

    let mcp = ProcessRow(key: ProcessKey(pid: 102, start: 1), name: "node", path: "/opt/homebrew/bin/node",
                         footprintBytes: 80_000_000, scriptHint: "@modelcontextprotocol/server-github")
    #expect(AgentDetector.matchRule(for: mcp)?.kind == .mcpServer)

    let vitest = ProcessRow(key: ProcessKey(pid: 103, start: 1), name: "node", path: "/opt/homebrew/bin/node",
                            footprintBytes: 150_000_000, scriptHint: "vitest")
    #expect(LeftoverClassifier.isKnownHelper(vitest))
}

@Test func closedPanelObserveParentsDetectsConfirmedLeftover() {
    let classifier = LeftoverClassifier()
    let parentKey = ProcessKey(pid: 500, start: 1)
    let childKey = ProcessKey(pid: 501, start: 2)

    // Panel closed: observe parent -> child relationship.
    classifier.observeParents(entries: [
        (key: parentKey, ppid: 1, name: "claude", uid: 501),
        (key: childKey, ppid: 500, name: "node", uid: 501),
    ], currentUID: 501)

    // Parent exits while panel is still closed; child reparented to PID 1.
    classifier.observeParents(entries: [
        (key: childKey, ppid: 1, name: "node", uid: 501),
    ], currentUID: 501)

    // Panel opens and classifies: child is now `.confirmed`!
    let childRow = ProcessRow(
        key: childKey, name: "node", path: "/opt/homebrew/bin/node",
        footprintBytes: 120_000_000,
        lineage: ProcessLineage(ppid: 1, pgid: 500, uid: 501, startedAt: Date().addingTimeInterval(-60)),
        scriptHint: "vitest"
    )
    let leftovers = classifier.classify(rows: [childRow], currentUID: 501, selfPid: 9999)
    #expect(leftovers.count == 1)
    #expect(leftovers[0].confidence == .confirmed)
    #expect(leftovers[0].formerOwner == "claude")
    #expect(leftovers[0].name == "vitest (node)")
}

@Test func runCommandAndAgentsCommandParseAndFlockSlotsWork() throws {
    #expect(try AgentCommand.parse(["agents", "--json"]) == AgentCommand(kind: .agents, json: true))
    #expect(try AgentCommand.parse(["run", "--slots", "2", "--timeout", "30", "--", "echo", "hi"])
            == AgentCommand(kind: .run(command: ["echo", "hi"], slots: 2, timeoutSeconds: 30), json: false))

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vital-slots-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }

    let fd1 = RunGate.tryAcquireSlot(slotsDir: tmp, maxSlots: 2)
    let fd2 = RunGate.tryAcquireSlot(slotsDir: tmp, maxSlots: 2)
    let fd3 = RunGate.tryAcquireSlot(slotsDir: tmp, maxSlots: 2)
    #expect(fd1 != nil)
    #expect(fd2 != nil)
    #expect(fd3 == nil)

    if let fd1 { RunGate.release(fd: fd1) }
    let fd4 = RunGate.tryAcquireSlot(slotsDir: tmp, maxSlots: 2)
    #expect(fd4 != nil)
    if let fd2 { RunGate.release(fd: fd2) }
    if let fd4 { RunGate.release(fd: fd4) }
}
