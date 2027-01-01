import Foundation
import Testing
@testable import VitalCore

@Test func projectArtifactScanRequiresManifestAndLockfileAndRespectsActiveCWD() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vital-clutter-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let fm = FileManager.default

    // 1. Valid Swift repo with .build (stale)
    let swiftRepo = tmp.appendingPathComponent("my-swift")
    try fm.createDirectory(at: swiftRepo.appendingPathComponent(".build"), withIntermediateDirectories: true)
    try Data("// Package".utf8).write(to: swiftRepo.appendingPathComponent("Package.swift"))
    try Data(repeating: 1, count: 64_000).write(to: swiftRepo.appendingPathComponent(".build/blob"))
    let oldDate = Date().addingTimeInterval(-14 * 86_400)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: swiftRepo.appendingPathComponent(".build").path)

    // 2. Folder named `target` WITHOUT Cargo.toml -> must NOT be flagged!
    let fakeTarget = tmp.appendingPathComponent("not-rust/target")
    try fm.createDirectory(at: fakeTarget, withIntermediateDirectories: true)
    try Data(repeating: 2, count: 64_000).write(to: fakeTarget.appendingPathComponent("data"))

    // 3. Active Swift repo whose CWD is open -> must be marked `.inUse`!
    let activeRepo = tmp.appendingPathComponent("active-swift")
    try fm.createDirectory(at: activeRepo.appendingPathComponent(".build"), withIntermediateDirectories: true)
    try Data("// Package".utf8).write(to: activeRepo.appendingPathComponent("Package.swift"))
    try Data(repeating: 3, count: 64_000).write(to: activeRepo.appendingPathComponent(".build/blob"))
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: activeRepo.appendingPathComponent(".build").path)

    let report = ClutterAudit.scan(
        devRoots: [tmp.path],
        staleDays: 7,
        minBytes: 1_000,
        includeGlobalCaches: false,
        activeCWDs: [activeRepo.path + "/Sources"]
    )

    #expect(report.items.count == 2)
    let staleItem = report.items.first { $0.name == "my-swift / .build" }
    let activeItem = report.items.first { $0.name == "active-swift / .build" }
    #expect(staleItem?.safety == .safe)
    #expect(activeItem?.safety == .inUse)
}

@Test func worktreeAuditBlocksIgnoredEnvFileAndAllowsCleanMergedWorktree() throws {
    guard ClutterAudit.hasGitTools() else { return }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vital-wt-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let fm = FileManager.default
    let repo = tmp.appendingPathComponent("repo")
    try fm.createDirectory(at: repo, withIntermediateDirectories: true)

    @discardableResult
    func git(_ args: [String], in dir: URL) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = dir
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus == 0
    }

    #expect(git(["init", "-b", "main"], in: repo))
    #expect(git(["config", "user.email", "test@vital.local"], in: repo))
    #expect(git(["config", "user.name", "Vital Test"], in: repo))
    try Data(".env\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
    try Data("hello".utf8).write(to: repo.appendingPathComponent("README.md"))
    #expect(git(["add", "."], in: repo))
    #expect(git(["commit", "-m", "init"], in: repo))

    // Worktree 1: clean & merged (same commit as main)
    let wtClean = tmp.appendingPathComponent("wt-clean")
    #expect(git(["worktree", "add", "-b", "feat-clean", wtClean.path], in: repo))
    try Data(repeating: 7, count: 32_000).write(to: wtClean.appendingPathComponent("README.md"))
    #expect(git(["commit", "-am", "clean change"], in: wtClean))
    #expect(git(["merge", "--ff-only", "feat-clean"], in: repo))

    // Worktree 2: has ignored `.env` secret -> MUST be `.review`, NOT `.safe`!
    let wtSecret = tmp.appendingPathComponent("wt-secret")
    #expect(git(["worktree", "add", "-b", "feat-secret", wtSecret.path], in: repo))
    try Data("API_KEY=secret".utf8).write(to: wtSecret.appendingPathComponent(".env"))

    let oldDate = Date().addingTimeInterval(-10 * 86_400)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: wtClean.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: wtSecret.path)

    let report = ClutterAudit.scan(
        devRoots: [tmp.path],
        staleDays: 7,
        minBytes: 1_000,
        includeGlobalCaches: false,
        activeCWDs: []
    )
    let cleanItem = report.items.first { $0.name == "wt-clean" }
    let secretItem = report.items.first { $0.name == "wt-secret" }
    #expect(cleanItem?.safety == .safe)
    #expect(secretItem?.safety == .review)
    #expect(secretItem?.detail.contains("ignored local files") == true)
}

@Test func porcelainZParserHandlesMultipleWorktrees() {
    let raw = Data("worktree /tmp/repo\0HEAD abc123\0branch refs/heads/main\0\0worktree /tmp/wt1\0HEAD def456\0branch refs/heads/feat\0locked\0\0".utf8)
    let parsed = ClutterAudit.parseWorktreePorcelainZ(raw)
    #expect(parsed.count == 2)
    #expect(parsed[0].path == "/tmp/repo")
    #expect(parsed[0].branch == "main")
    #expect(parsed[1].path == "/tmp/wt1")
    #expect(parsed[1].locked == true)
}
