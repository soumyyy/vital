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

@Test func universalDefaultsSkillAgentsAndConfigAddDevRoot() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("vital-univ-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tmp) }

    // 1. Generic `node` runtime must NOT lock npm/pnpm/Yarn caches.
    #expect(ClutterAudit.owningToolsByCacheName["npm cache"]?.contains("node") == false)
    #expect(ClutterAudit.owningToolsByCacheName["pnpm store"]?.contains("node") == false)
    #expect(ClutterAudit.owningToolsByCacheName["pip cache"]?.contains("python3") == false)
    #expect(ClutterAudit.owningToolsByCacheName["npm cache"]?.contains("npm") == true)

    // 2. AgentSkill detects Cursor, Gemini CLI, and OpenCode homes.
    try fm.createDirectory(at: tmp.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
    try fm.createDirectory(at: tmp.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
    try fm.createDirectory(at: tmp.appendingPathComponent(".config/opencode"), withIntermediateDirectories: true)
    let installed = AgentSkill.install(home: tmp.path, force: false)
    let names = Set(installed.map(\.agentName))
    #expect(names == Set(["Cursor", "Gemini CLI", "OpenCode"]))
    #expect(installed.allSatisfy { $0.status == "installed" })

    // 3. AgentSkill.installCLISymlink creates ~/.local/bin/vital cleanly, replaces Vital symlinks, and refuses unrelated files.
    let cliRes = AgentSkill.installCLISymlink(home: tmp.path, executablePath: "/Applications/Vital.app/Contents/MacOS/Vital")
    if case .installed(let linkPath, _) = cliRes {
        #expect(linkPath == tmp.path + "/.local/bin/vital")
        #expect(fm.fileExists(atPath: linkPath) || (try? fm.attributesOfItem(atPath: linkPath)) != nil)
        // Re-installing over an existing Vital symlink succeeds.
        if case .installed = AgentSkill.installCLISymlink(home: tmp.path, executablePath: "/Applications/Vital.app/Contents/MacOS/Vital") {} else {
            Issue.record("Expected replacing existing Vital symlink to succeed")
        }
        // Replacing an unrelated regular file MUST fail and preserve the file.
        try fm.removeItem(atPath: linkPath)
        try Data("user-script".utf8).write(to: URL(fileURLWithPath: linkPath))
        if case .failed = AgentSkill.installCLISymlink(home: tmp.path, executablePath: "/Applications/Vital.app/Contents/MacOS/Vital") {} else {
            Issue.record("Expected installCLISymlink to refuse overwriting a regular file")
        }
        #expect((try? String(contentsOfFile: linkPath, encoding: .utf8)) == "user-script")
    } else {
        Issue.record("Expected CLI symlink installation to succeed")
    }

    // 4. VitalConfig.addDevRoot preserves existing staleDays/excludePaths.
    let custom = tmp.appendingPathComponent("my-repos")
    try fm.createDirectory(at: custom, withIntermediateDirectories: true)
    try VitalConfig.save(VitalConfig(devRoots: nil, excludePaths: ["~/keep"], staleDays: 14), home: tmp.path)
    let updated = try VitalConfig.addDevRoot(custom.path, home: tmp.path)
    #expect(updated.staleDays == 14)
    #expect(updated.excludePaths == ["~/keep"])
    #expect(updated.devRoots?.contains(VitalConfig.normalizePath(custom.path, home: tmp.path)) == true)
}

@Test func astraUniversalityFixesClaudeDesktopUIDMonorepoAndOllamaHost() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("vital-astra-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: tmp) }

    // 1. Everyday Claude Desktop (`Claude.app`) must NOT trigger Claude Code.
    let claudeDesktop = ProcessRow(key: ProcessKey(pid: 10, start: 1), name: "Claude",
                                   path: "/Applications/Claude.app/Contents/MacOS/Claude",
                                   footprintBytes: 400_000_000, lineage: ProcessLineage(ppid: 1, pgid: 10, uid: 501))
    #expect(AgentDetector.matchRule(for: claudeDesktop) == nil)

    // 2. Multi-user UID filtering + deterministic nested-agent attribution regardless of RAM size.
    let otherUser = ProcessRow(key: ProcessKey(pid: 20, start: 1), name: "claude", path: "/usr/local/bin/claude",
                               footprintBytes: 300_000_000, lineage: ProcessLineage(ppid: 1, pgid: 20, uid: 502))
    let parentAgent = ProcessRow(key: ProcessKey(pid: 30, start: 1), name: "claude", path: "/usr/local/bin/claude",
                                 footprintBytes: 900_000_000, lineage: ProcessLineage(ppid: 1, pgid: 30, uid: 501))
    let nestedAgent = ProcessRow(key: ProcessKey(pid: 31, start: 2), name: "codex", path: "/usr/local/bin/codex",
                                 footprintBytes: 100_000_000, lineage: ProcessLineage(ppid: 30, pgid: 30, uid: 501))
    let detected = AgentDetector.detect(rows: [otherUser, parentAgent, nestedAgent], includeLiveDetails: false, currentUID: 501, selfPid: 9999)
    #expect(detected.count == 2)
    #expect(Set(detected.map(\.name)) == Set(["Claude Code", "Codex"]))

    // 3. resolveProjectName walks up to enclosing `.git` root instead of returning `"src"`.
    let repo = tmp.appendingPathComponent("my-cool-app")
    let nestedSrc = repo.appendingPathComponent("apps/web/src")
    try fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try fm.createDirectory(at: nestedSrc, withIntermediateDirectories: true)
    #expect(AgentDetector.resolveProjectName(forCWD: nestedSrc.path, home: tmp.path) == "my-cool-app")

    // 4. Monorepo workspace `apps/web/node_modules` with root `pnpm-lock.yaml` is detected (depth 4).
    let webApp = repo.appendingPathComponent("apps/web")
    let nm = webApp.appendingPathComponent("node_modules")
    try fm.createDirectory(at: nm, withIntermediateDirectories: true)
    try Data("lockfileVersion: 9".utf8).write(to: repo.appendingPathComponent("pnpm-lock.yaml"))
    try Data("{}".utf8).write(to: webApp.appendingPathComponent("package.json"))
    try Data(repeating: 1, count: 64_000).write(to: nm.appendingPathComponent("bundle.js"))
    let scan = ClutterAudit.scan(home: tmp.path, devRoots: [tmp.path], staleDays: 7, minBytes: 1_000,
                                 includeGlobalCaches: false, activeCWDs: [], runningToolNames: [])
    let wsNM = scan.items.first { $0.name == "web / node_modules" }
    #expect(wsNM != nil)
    #expect(wsNM?.safety == .review)

    // 5. Package managers running under node/python3/java are still detected by hint/argv.
    #expect(ClutterAudit.packageManagerTool(fromHint: "npm-cli") == "npm")
    #expect(ClutterAudit.packageManagerTool(fromHint: "pnpm") == "pnpm")
    #expect(ClutterAudit.packageManagerTool(fromHint: "pip") == "pip")
    #expect(ClutterAudit.packageManagerTool(fromHint: "vite") == nil)
    #expect(ClutterAudit.isGradleJavaArgv(["java", "-cp", "gradle-launcher-8.5.jar", "org.gradle.launcher.daemon.bootstrap.GradleDaemon"]))
    #expect(!ClutterAudit.isGradleJavaArgv(["java", "-jar", "my-spring-app.jar"]))

    // 6. OllamaClient and LMStudioClient respect loopback hosts and reject off-machine hosts.
    #expect(OllamaClient.resolvedBaseURL(envHost: "127.0.0.1:22434").absoluteString == "http://127.0.0.1:22434")
    #expect(OllamaClient.resolvedBaseURL(envHost: ":22434").absoluteString == "http://127.0.0.1:22434")
    #expect(OllamaClient.resolvedBaseURL(envHost: "http://evil.example:11434").absoluteString == "http://127.0.0.1:11434")
    #expect(LMStudioClient.resolvedBaseURL(envHost: "localhost:5555").absoluteString == "http://localhost:5555")
    #expect(LMStudioClient.resolvedBaseURL(envHost: "http://remote.host:1234").absoluteString == "http://127.0.0.1:1234")
}
