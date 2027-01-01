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
