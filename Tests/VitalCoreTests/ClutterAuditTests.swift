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
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: swiftRepo.appendingPathComponent(".build/blob").path)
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
    for sub in [wtClean, wtSecret] {
        if let enumerator = fm.enumerator(atPath: sub.path) {
            for case let rel as String in enumerator {
                try? fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: sub.appendingPathComponent(rel).path)
            }
        }
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: sub.path)
    }

    let report = ClutterAudit.scan(
        devRoots: [tmp.path],
        staleDays: 7,
        minBytes: 1_000,
        includeGlobalCaches: false,
        activeCWDs: []
    )
    let cleanItem = report.items.first { $0.name == "repo / feat-clean" }
    let secretItem = report.items.first { $0.name == "repo / feat-secret" }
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

@Test func clutterActionsRefusesModelCacheAndActivePathAndTrashesSafeCache() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vital-clean-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let buildDir = tmp.appendingPathComponent(".build")
    try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
    try Data(repeating: 5, count: 4096).write(to: buildDir.appendingPathComponent("a.o"))

    // Model cache must be refused.
    let modelItem = ClutterItem(id: "m", name: "HF", path: buildDir.path, category: .modelCache,
                                safety: .manual, rebuildCost: .largeModelCache, estimatedBytes: 4096, detail: "manual")
    if case .unsafe = ClutterActions.trashCache(modelItem, activeCWDs: []) {} else {
        Issue.record("Expected .unsafe for model cache")
    }

    // Active CWD must be refused with .inUse.
    let safeItem = ClutterItem(id: "b", name: "repo / .build", path: buildDir.path, category: .projectBuild,
                               safety: .safe, rebuildCost: .localRebuild, estimatedBytes: 4096, detail: "10d", repoRoot: tmp.path)
    #expect(ClutterActions.trashCache(safeItem, activeCWDs: [tmp.path]) == .inUse)

    // Safe inactive cache moves to Trash cleanly (when stale).
    let oldDate = Date().addingTimeInterval(-10 * 86_400)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: buildDir.appendingPathComponent("a.o").path)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: buildDir.path)
    let outcome = ClutterActions.trashCache(safeItem, staleDays: 7, activeCWDs: [])
    #expect(outcome == .trashed(bytes: 4096))
    #expect(!FileManager.default.fileExists(atPath: buildDir.path))
}

@Test func opusFinalReviewRegressionsNestedBuildEnvFreshFileAndConfigStaleDays() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vital-reg-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmp) }
    let fm = FileManager.default

    // 1. Newest file inside .build is fresh (0d) even though parent .build dir has old mtime -> must be .review, NOT .safe!
    let repo = tmp.appendingPathComponent("fresh-inner")
    let buildDir = repo.appendingPathComponent(".build")
    try fm.createDirectory(at: buildDir, withIntermediateDirectories: true)
    try Data("// Package".utf8).write(to: repo.appendingPathComponent("Package.swift"))
    try Data(repeating: 1, count: 64_000).write(to: buildDir.appendingPathComponent("recent.o"))
    let oldDate = Date().addingTimeInterval(-20 * 86_400)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: buildDir.path)
    // `recent.o` keeps today's mtime!
    let r1 = ClutterAudit.scan(devRoots: [tmp.path], staleDays: 7, minBytes: 1_000, includeGlobalCaches: false, activeCWDs: [], runningToolNames: [])
    #expect(r1.items.first { $0.name == "fresh-inner / .build" }?.safety == .review)

    // 2. Config staleDays (30) is honored when staleDays arg is nil.
    let cfgDir = tmp.appendingPathComponent(".config/vital")
    try fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)
    try Data("{\"staleDays\":30}".utf8).write(to: cfgDir.appendingPathComponent("config.json"))
    let r2 = ClutterAudit.scan(home: tmp.path, devRoots: [tmp.path], staleDays: nil, minBytes: 1_000, includeGlobalCaches: false, activeCWDs: [], runningToolNames: [])
    #expect(r2.staleDays == 30)

    // 3. Worktree with tracked `build/` containing ignored `build/.env` must be `.review` (NOT `.safe`).
    guard ClutterAudit.hasGitTools() else { return }
    let gitRepo = tmp.appendingPathComponent("gitrepo")
    try fm.createDirectory(at: gitRepo.appendingPathComponent("build"), withIntermediateDirectories: true)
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
    #expect(git(["init", "-b", "main"], in: gitRepo))
    #expect(git(["config", "user.email", "t@vital.local"], in: gitRepo))
    #expect(git(["config", "user.name", "Vital"], in: gitRepo))
    try Data("build/.env\n".utf8).write(to: gitRepo.appendingPathComponent(".gitignore"))
    try Data("keep".utf8).write(to: gitRepo.appendingPathComponent("build/README.txt"))
    #expect(git(["add", "."], in: gitRepo))
    #expect(git(["commit", "-m", "init"], in: gitRepo))

    let wt = tmp.appendingPathComponent("wt-build-env")
    #expect(git(["worktree", "add", "-b", "feat-env", wt.path], in: gitRepo))
    try Data("SECRET=1".utf8).write(to: wt.appendingPathComponent("build/.env"))
    let check = ClutterAudit.inspectWorktreeSafety(wtPath: wt.path, repo: gitRepo.path, branch: "feat-env")
    #expect(!check.isCleanAndSafe)
    #expect(check.reason.contains("ignored"))

    // 4. Entirely ignored `build/` (collapsed by git to `!! build/`) containing `.env` MUST also be blocked!
    try Data("build/\n".utf8).write(to: gitRepo.appendingPathComponent(".gitignore"))
    #expect(git(["rm", "-rf", "build"], in: gitRepo))
    #expect(git(["commit", "-am", "ignore whole build dir"], in: gitRepo))
    let wtCollapsed = tmp.appendingPathComponent("wt-collapsed-env")
    #expect(git(["worktree", "add", "-b", "feat-collapsed", wtCollapsed.path], in: gitRepo))
    try fm.createDirectory(at: wtCollapsed.appendingPathComponent("build"), withIntermediateDirectories: true)
    try Data("TOP_SECRET=1".utf8).write(to: wtCollapsed.appendingPathComponent("build/.env"))
    let collapsedCheck = ClutterAudit.inspectWorktreeSafety(wtPath: wtCollapsed.path, repo: gitRepo.path, branch: "feat-collapsed")
    #expect(!collapsedCheck.isCleanAndSafe)

    // 5. Committed nested `ios/Pods` in a monorepo must be skipped (never rated safe!).
    let iosDir = gitRepo.appendingPathComponent("ios")
    try fm.createDirectory(at: iosDir.appendingPathComponent("Pods"), withIntermediateDirectories: true)
    try Data("platform :ios".utf8).write(to: iosDir.appendingPathComponent("Podfile"))
    try Data(repeating: 9, count: 64_000).write(to: iosDir.appendingPathComponent("Pods/lib.a"))
    #expect(git(["add", "ios"], in: gitRepo))
    #expect(git(["commit", "-m", "commit Pods"], in: gitRepo))
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: iosDir.appendingPathComponent("Pods/lib.a").path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: iosDir.appendingPathComponent("Pods").path)
    let r3 = ClutterAudit.scan(devRoots: [gitRepo.path], staleDays: 7, minBytes: 1_000, includeGlobalCaches: false, activeCWDs: [], runningToolNames: [])
    #expect(!r3.items.contains { $0.name.contains("Pods") })
}

@Test func deleteCacheGuardsAndPermanentRemoval() throws {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("vital-delete-\(UUID().uuidString)")
    let cacheDir = tmp.appendingPathComponent("gradle-cache")
    try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    try Data(repeating: 7, count: 8_000).write(to: cacheDir.appendingPathComponent("jar.bin"))

    // Refuses modelCache even with allowUserOverride
    let modelItem = ClutterItem(id: "m", name: "Ollama models", path: cacheDir.path,
                                category: .modelCache, safety: .manual, rebuildCost: .largeModelCache,
                                estimatedBytes: 8_000, detail: "re-download")
    if case .unsafe = ClutterActions.deleteCache(modelItem, activeCWDs: [], allowUserOverride: true) {
        // expected
    } else {
        Issue.record("deleteCache must refuse .modelCache")
    }

    // Refuses live CWD even with allowUserOverride
    let cacheItem = ClutterItem(id: "c", name: "Gradle caches", path: cacheDir.path,
                                category: .globalCache, safety: .review, rebuildCost: .networkRedownload,
                                estimatedBytes: 8_000, detail: "recent · 1d")
    let canonical = URL(fileURLWithPath: cacheDir.path).resolvingSymlinksInPath().path
    #expect(ClutterActions.deleteCache(cacheItem, activeCWDs: [canonical], allowUserOverride: true) == .inUse)

    // Refuses live owning tool EVEN with allowUserOverride: true
    let ddItem = ClutterItem(id: "dd", name: "Xcode DerivedData", path: cacheDir.path,
                             category: .globalCache, safety: .review, rebuildCost: .localRebuild,
                             estimatedBytes: 8_000, detail: "recent · 1d")
    #expect(ClutterActions.deleteCache(ddItem, activeCWDs: [], runningToolNames: ["xcodebuild"], allowUserOverride: true, home: tmp.path) == .inUse)

    // Invalid config.json fails closed in both scan and deleteCache
    let cfgDir = tmp.appendingPathComponent(".config/vital")
    try fm.createDirectory(at: cfgDir, withIntermediateDirectories: true)
    let cfgFile = cfgDir.appendingPathComponent("config.json")
    try Data("{ bad json".utf8).write(to: cfgFile)
    let badScan = ClutterAudit.scan(home: tmp.path, devRoots: [tmp.path], includeGlobalCaches: false, activeCWDs: [], runningToolNames: [])
    #expect(badScan.configError != nil)
    #expect(badScan.items.isEmpty)
    if case .unsafe = ClutterActions.deleteCache(cacheItem, activeCWDs: [], runningToolNames: [], allowUserOverride: true, home: tmp.path) {
        // expected
    } else {
        Issue.record("deleteCache must fail closed on invalid config.json")
    }

    // Normalized excludePaths (`~/.../` with trailing slash) protects targets
    try Data("{\"excludePaths\":[\"~/gradle-cache/\"]}".utf8).write(to: cfgFile)
    if case .unsafe = ClutterActions.deleteCache(cacheItem, activeCWDs: [], runningToolNames: [], allowUserOverride: true, home: tmp.path) {
        // expected
    } else {
        Issue.record("deleteCache must honor normalized excludePaths")
    }
    try fm.removeItem(at: cfgFile)

    // Permanently deletes when user overrides and no live CWD / owning tool
    #expect(ClutterActions.deleteCache(cacheItem, activeCWDs: [], runningToolNames: [], allowUserOverride: true, home: tmp.path) == .deleted(bytes: 8_000))
    #expect(!fm.fileExists(atPath: cacheDir.path))

    // ClutterReport.merging preserves untouched categories
    let existing = ClutterReport(items: [
        ClutterItem(id: "wt:1", name: "wt1", path: "/a", category: .worktree, safety: .safe, rebuildCost: .gitWorktree, estimatedBytes: 100, detail: "clean"),
        ClutterItem(id: "g:1", name: "old-global", path: "/b", category: .globalCache, safety: .safe, rebuildCost: .networkRedownload, estimatedBytes: 200, detail: "old")
    ])
    let partial = ClutterReport(items: [
        ClutterItem(id: "g:2", name: "new-global", path: "/c", category: .globalCache, safety: .safe, rebuildCost: .networkRedownload, estimatedBytes: 300, detail: "new")
    ])
    let merged = existing.merging(partial: partial, replacingCategories: [.globalCache, .modelCache])
    #expect(merged.items.map(\.id) == ["g:2", "wt:1"])

    // Worktree display name always includes the parent project name.
    #expect(ClutterAudit.worktreeDisplayName(repo: "/Users/dev/vital", wtPath: "/Users/dev/.worktrees/main", branch: "main") == "vital / main")
    #expect(ClutterAudit.worktreeDisplayName(repo: "/Users/dev/auto-albums", wtPath: "/Users/dev/.t3/auto-albums-b608c1f5", branch: "feat/gallery") == "auto-albums / feat/gallery")
    #expect(ClutterAudit.worktreeDisplayName(repo: "/Users/dev/auto-albums", wtPath: "/Users/dev/.t3/auto-albums-b608c1f5", branch: nil) == "auto-albums / b608c1f5")
}
