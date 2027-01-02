import Foundation
import Darwin

/// Safety & rebuildability classification shared by Storage UI, CLI (`vital clutter`), and cleanup.
public enum ClutterSafety: String, Codable, Equatable, Sendable {
    case safe       // Verified rebuildable / clean+merged, stale, no live process lock
    case review     // Needs human inspection (unmerged/dirty/ignored secrets/recent)
    case inUse      // Live process CWD or recent activity detected; locked
    case manual     // Large re-downloadable model weights (explicit opt-in only)
}

public enum RebuildCost: String, Codable, Equatable, Sendable {
    case localRebuild
    case networkRedownload
    case largeModelCache
    case gitWorktree
}

public enum ClutterCategory: String, Codable, Equatable, Sendable, CaseIterable {
    case worktree = "Stale worktrees"
    case projectBuild = "Project build caches"
    case globalCache = "Global dev caches"
    case modelCache = "Model caches"
}

public struct ClutterItem: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var path: String
    public var category: ClutterCategory
    public var safety: ClutterSafety
    public var rebuildCost: RebuildCost
    public var estimatedBytes: UInt64       // upper-bound allocated bytes (hard-link deduplicated)
    public var ageDays: Int?
    public var detail: String               // e.g. "clean · merged · 9d", "in use", "re-download"
    public var repoRoot: String?            // set for git worktrees
    public var branch: String?              // set for git worktrees
    public init(id: String, name: String, path: String, category: ClutterCategory, safety: ClutterSafety,
                rebuildCost: RebuildCost, estimatedBytes: UInt64, ageDays: Int? = nil,
                detail: String, repoRoot: String? = nil, branch: String? = nil) {
        self.id = id; self.name = name; self.path = path; self.category = category; self.safety = safety
        self.rebuildCost = rebuildCost; self.estimatedBytes = estimatedBytes; self.ageDays = ageDays
        self.detail = detail; self.repoRoot = repoRoot; self.branch = branch
    }
}

public struct ClutterReport: Codable, Equatable, Sendable {
    public var generatedAt: Date
    public var staleDays: Int
    public var scannedRoots: [String]
    public var items: [ClutterItem]
    public var configError: String?
    public var safeBytes: UInt64 { items.filter { $0.safety == .safe }.reduce(0) { $0 + $1.estimatedBytes } }
    public var totalBytes: UInt64 { items.reduce(0) { $0 + $1.estimatedBytes } }
    public init(generatedAt: Date = Date(), staleDays: Int = 7, scannedRoots: [String] = [],
                items: [ClutterItem] = [], configError: String? = nil) {
        self.generatedAt = generatedAt; self.staleDays = staleDays
        self.scannedRoots = scannedRoots; self.items = items; self.configError = configError
    }

    /// Merges a partial category phase into an existing report without dropping categories not yet refreshed.
    public func merging(partial: ClutterReport, replacingCategories: Set<ClutterCategory>) -> ClutterReport {
        let kept = items.filter { !replacingCategories.contains($0.category) }
        let added = partial.items.filter { replacingCategories.contains($0.category) }
        let merged = (kept + added).sorted { $0.estimatedBytes > $1.estimatedBytes }
        return ClutterReport(
            generatedAt: partial.generatedAt,
            staleDays: partial.staleDays,
            scannedRoots: partial.scannedRoots.isEmpty ? scannedRoots : partial.scannedRoots,
            items: merged,
            configError: partial.configError ?? configError
        )
    }
}

public enum ConfigLoadResult: Equatable, Sendable {
    case missing
    case loaded(VitalConfig)
    case invalid(String)
}

/// Optional user configuration in `~/.config/vital/config.json`.
public struct VitalConfig: Codable, Equatable, Sendable {
    public var devRoots: [String]?
    public var excludePaths: [String]?
    public var staleDays: Int?
    public init(devRoots: [String]? = nil, excludePaths: [String]? = nil, staleDays: Int? = nil) {
        self.devRoots = devRoots; self.excludePaths = excludePaths; self.staleDays = staleDays
    }

    public static func defaultURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".config/vital/config.json")
    }

    /// Expands leading `~`, strips trailing slashes, and resolves symlinks for reliable path matching.
    public static func normalizePath(_ raw: String, home: String = NSHomeDirectory()) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded: String
        if trimmed == "~" {
            expanded = home
        } else if trimmed.hasPrefix("~/") {
            expanded = home + String(trimmed.dropFirst())
        } else {
            expanded = trimmed
        }
        let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
        if resolved.count > 1 && resolved.hasSuffix("/") {
            return String(resolved.dropLast())
        }
        return resolved
    }

    public static func loadChecked(home: String = NSHomeDirectory()) -> ConfigLoadResult {
        let url = defaultURL(home: home)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let data = try Data(contentsOf: url)
            let cfg = try JSONDecoder().decode(VitalConfig.self, from: data)
            return .loaded(cfg)
        } catch {
            return .invalid("Invalid config.json: \(error.localizedDescription)")
        }
    }

    public static func load(home: String = NSHomeDirectory()) -> VitalConfig {
        if case .loaded(let cfg) = loadChecked(home: home) { return cfg }
        return VitalConfig()
    }

    public static func save(_ config: VitalConfig, home: String = NSHomeDirectory()) throws {
        let url = defaultURL(home: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try enc.encode(config)
        try data.write(to: url, options: .atomic)
    }

    /// Adds a user-chosen developer root to `config.json` while preserving existing `excludePaths` and `staleDays`.
    /// Seeds `devRoots` with the existing defaults on first customization so default folders aren't dropped.
    public static func addDevRoot(_ path: String, home: String = NSHomeDirectory()) throws -> VitalConfig {
        var cfg: VitalConfig
        switch loadChecked(home: home) {
        case .missing: cfg = VitalConfig()
        case .loaded(let loaded): cfg = loaded
        case .invalid(let msg): throw NSError(domain: "VitalConfig", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        let norm = normalizePath(path, home: home)
        var roots = (cfg.devRoots ?? ClutterRegistry.defaultDevRoots(home: home)).map { normalizePath($0, home: home) }
        if !roots.contains(norm) { roots.append(norm) }
        cfg.devRoots = roots
        try save(cfg, home: home)
        return cfg
    }
}

/// Declarative cache & project-artifact rules. Adding a new ecosystem is a single entry here.
public enum ClutterRegistry {
    public struct GlobalRule: Sendable {
        public var name: String
        public var relativePaths: [String]
        public var category: ClutterCategory
        public var defaultSafety: ClutterSafety
        public var rebuildCost: RebuildCost
    }

    public struct ProjectRule: Sendable {
        public var dirName: String
        public var requiredSiblings: [String]       // at least one must exist alongside `dirName`
        public var requiresLockfile: Bool           // true for dependency installs like node_modules
        public var rebuildCost: RebuildCost
    }

    public static let globalRules: [GlobalRule] = [
        .init(name: "Xcode DerivedData", relativePaths: ["Library/Developer/Xcode/DerivedData"], category: .globalCache, defaultSafety: .safe, rebuildCost: .localRebuild),
        .init(name: "CoreSimulator caches", relativePaths: ["Library/Developer/CoreSimulator/Caches"], category: .globalCache, defaultSafety: .safe, rebuildCost: .localRebuild),
        .init(name: "SwiftPM cache", relativePaths: ["Library/Caches/org.swift.swiftpm"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "CocoaPods cache", relativePaths: ["Library/Caches/CocoaPods"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "npm cache", relativePaths: [".npm/_cacache"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "pnpm store", relativePaths: ["Library/pnpm/store", ".pnpm-store"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "Yarn cache", relativePaths: ["Library/Caches/Yarn"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "Bun install cache", relativePaths: [".bun/install/cache"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "Playwright browsers", relativePaths: ["Library/Caches/ms-playwright"], category: .globalCache, defaultSafety: .review, rebuildCost: .networkRedownload),
        .init(name: "Cypress cache", relativePaths: ["Library/Caches/Cypress"], category: .globalCache, defaultSafety: .review, rebuildCost: .networkRedownload),
        .init(name: "pip cache", relativePaths: ["Library/Caches/pip"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "uv cache", relativePaths: [".cache/uv", "Library/Caches/uv"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "Cargo registry cache", relativePaths: [".cargo/registry/cache"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "Go build cache", relativePaths: ["Library/Caches/go-build"], category: .globalCache, defaultSafety: .safe, rebuildCost: .localRebuild),
        .init(name: "Gradle caches", relativePaths: [".gradle/caches"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        .init(name: "Homebrew cache", relativePaths: ["Library/Caches/Homebrew"], category: .globalCache, defaultSafety: .safe, rebuildCost: .networkRedownload),
        // Large AI model caches: always manual, never auto-selected
        .init(name: "Hugging Face cache", relativePaths: [".cache/huggingface"], category: .modelCache, defaultSafety: .manual, rebuildCost: .largeModelCache),
        .init(name: "PyTorch cache", relativePaths: [".cache/torch"], category: .modelCache, defaultSafety: .manual, rebuildCost: .largeModelCache),
        .init(name: "Ollama models", relativePaths: [".ollama/models"], category: .modelCache, defaultSafety: .manual, rebuildCost: .largeModelCache),
        .init(name: "LM Studio models", relativePaths: [".lmstudio/models"], category: .modelCache, defaultSafety: .manual, rebuildCost: .largeModelCache),
    ]

    public static let projectRules: [ProjectRule] = [
        .init(dirName: ".build", requiredSiblings: ["Package.swift"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: "target", requiredSiblings: ["Cargo.toml"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: "node_modules", requiredSiblings: ["package.json"], requiresLockfile: true, rebuildCost: .networkRedownload),
        .init(dirName: ".next", requiredSiblings: ["package.json"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: ".nuxt", requiredSiblings: ["package.json"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: ".turbo", requiredSiblings: ["package.json"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: ".vite", requiredSiblings: ["package.json"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: ".svelte-kit", requiredSiblings: ["package.json"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: ".venv", requiredSiblings: ["pyproject.toml", "requirements.txt"], requiresLockfile: false, rebuildCost: .networkRedownload),
        .init(dirName: ".pytest_cache", requiredSiblings: ["pyproject.toml", "requirements.txt"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: "Pods", requiredSiblings: ["Podfile"], requiresLockfile: false, rebuildCost: .networkRedownload),
        .init(dirName: ".gradle", requiredSiblings: ["build.gradle", "build.gradle.kts", "settings.gradle", "settings.gradle.kts"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: "_build", requiredSiblings: ["mix.exs"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: ".dart_tool", requiredSiblings: ["pubspec.yaml"], requiresLockfile: false, rebuildCost: .localRebuild),
        .init(dirName: "zig-cache", requiredSiblings: ["build.zig"], requiresLockfile: false, rebuildCost: .localRebuild),
    ]

    public static let jsLockfiles = ["package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "bun.lock"]

    /// Known non-TCC developer roots scanned by default when present (never Documents/Desktop/Downloads).
    public static func defaultDevRoots(home: String = NSHomeDirectory()) -> [String] {
        let candidates = [
            "Developer", "Projects", "Code", "src", "workspace", "repos", "dev", "work", "git",
            ".claude/worktrees", ".codex", ".t3", ".cursor/worktrees"
        ].map { home + "/" + $0 }
        return candidates.filter { FileManager.default.fileExists(atPath: $0) }
    }
}

/// Reads current working directories of live current-user processes via `PROC_PIDVNODEPATHINFO`.
public enum ProcessCWD {
    public static func activeDirectories() -> Set<String> {
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = max(0, min(pids.count, Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))))
        var out = Set<String>()
        for pid in pids.prefix(count) where pid > 0 {
            if let cwd = cwd(of: pid), cwd != "/" {
                out.insert(cwd)
            }
        }
        return out
    }

    public static func cwd(of pid: pid_t) -> String? {
        var vpi = proc_vnodepathinfo()
        let expected = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let rc = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vpi, expected)
        guard rc == expected else { return nil }
        return withUnsafePointer(to: vpi.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                let s = String(cString: $0)
                return s.isEmpty ? nil : s
            }
        }
    }

    public static func isPathActive(_ path: String, activeCWDs: Set<String>) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let norm = resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved
        let prefix = norm + "/"
        return activeCWDs.contains { raw in
            let r = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
            return r == norm || r.hasPrefix(prefix)
        }
    }
}

/// Read-only auditor for rebuildable caches and stale Git worktrees.
public enum ClutterAudit {
    public static let minItemBytes: UInt64 = 10_000_000   // 10 MB floor to keep output quiet

    public static func isPathExcluded(_ path: String, excluded: Set<String>, home: String = NSHomeDirectory()) -> Bool {
        guard !excluded.isEmpty else { return false }
        let norm = VitalConfig.normalizePath(path, home: home)
        for raw in excluded {
            let ex = VitalConfig.normalizePath(raw, home: home)
            if norm == ex || norm.hasPrefix(ex + "/") { return true }
        }
        return false
    }

    public static func scan(
        home: String = NSHomeDirectory(),
        devRoots: [String]? = nil,
        excludePaths: Set<String> = [],
        staleDays: Int? = nil,
        minBytes: UInt64 = minItemBytes,
        includeGlobalCaches: Bool = true,
        activeCWDs: Set<String>? = nil,
        runningToolNames: Set<String>? = nil,
        now: Date = Date(),
        isCancelled: (() -> Bool)? = nil,
        progress: ((ClutterReport, Set<ClutterCategory>) -> Void)? = nil
    ) -> ClutterReport {
        let cfgResult = VitalConfig.loadChecked(home: home)
        let cfg: VitalConfig
        let configError: String?
        switch cfgResult {
        case .missing:
            cfg = VitalConfig(); configError = nil
        case .loaded(let loaded):
            cfg = loaded; configError = nil
        case .invalid(let msg):
            // Fail closed: if config.json cannot be parsed, exclusions may be missing, so refuse to mark anything safe.
            return ClutterReport(generatedAt: now, staleDays: staleDays ?? 7, scannedRoots: [], items: [], configError: msg)
        }

        let effectiveStale = staleDays ?? cfg.staleDays ?? 7
        let rawRoots = devRoots ?? cfg.devRoots ?? ClutterRegistry.defaultDevRoots(home: home)
        let roots = rawRoots.map { VitalConfig.normalizePath($0, home: home) }
        let excluded = Set(excludePaths.union(cfg.excludePaths ?? []).map { VitalConfig.normalizePath($0, home: home) })
        let liveCWDs = activeCWDs ?? ProcessCWD.activeDirectories()
        let liveTools = runningToolNames ?? currentRunningProcessNames()

        var globalItems: [ClutterItem] = []
        var projectItems: [ClutterItem] = []
        var wtItems: [ClutterItem] = []

        func makeReport(_ list: [ClutterItem]) -> ClutterReport {
            let sorted = list.sorted { $0.estimatedBytes > $1.estimatedBytes }
            return ClutterReport(generatedAt: now, staleDays: effectiveStale, scannedRoots: roots, items: sorted, configError: configError)
        }

        // Phase 1 (fastest): Global dev/AI caches measured in parallel -> instant first results!
        if includeGlobalCaches {
            if isCancelled?() == true { return makeReport([]) }
            globalItems = scanGlobalCachesParallel(home: home, excluded: excluded, activeCWDs: liveCWDs,
                                                   runningTools: liveTools, staleDays: effectiveStale,
                                                   minBytes: minBytes, now: now)
            if isCancelled?() != true {
                progress?(makeReport(globalItems), [.globalCache, .modelCache])
            }
        }

        if isCancelled?() == true { return makeReport(globalItems) }

        // Phase 2: Per-repo project build artifacts.
        let (rawProjects, gitRepos) = scanDevRoots(roots: roots, excluded: excluded, activeCWDs: liveCWDs,
                                                   staleDays: effectiveStale, minBytes: minBytes, now: now,
                                                   home: home, isCancelled: isCancelled)
        projectItems = rawProjects
        if isCancelled?() == true { return makeReport(globalItems + projectItems) }

        // Phase 3: Linked git worktrees.
        wtItems = scanWorktrees(repoRoots: gitRepos, allowedRoots: roots, excluded: excluded, activeCWDs: liveCWDs,
                                staleDays: effectiveStale, minBytes: minBytes, now: now, home: home,
                                isCancelled: isCancelled)

        // Deduplicate: drop project build artifacts that live inside a counted worktree so bytes aren't double-counted.
        let wtPrefixes = wtItems.map { VitalConfig.normalizePath($0.path, home: home) + "/" }
        if !wtPrefixes.isEmpty {
            projectItems = projectItems.filter { item in
                let p = VitalConfig.normalizePath(item.path, home: home)
                return !wtPrefixes.contains { p.hasPrefix($0) }
            }
        }

        let finalReport = makeReport(globalItems + projectItems + wtItems)
        if isCancelled?() != true {
            progress?(finalReport, Set(ClutterCategory.allCases))
        }
        return finalReport
    }

    static func scanGlobalCachesParallel(home: String, excluded: Set<String>, activeCWDs: Set<String>,
                                         runningTools: Set<String>, staleDays: Int,
                                         minBytes: UInt64, now: Date) -> [ClutterItem] {
        let fm = FileManager.default
        var targets: [(rule: ClutterRegistry.GlobalRule, path: String)] = []
        for rule in ClutterRegistry.globalRules {
            for rel in rule.relativePaths {
                let path = home + "/" + rel
                if !isPathExcluded(path, excluded: excluded, home: home), fm.fileExists(atPath: path) {
                    targets.append((rule, path))
                }
            }
        }
        guard !targets.isEmpty else { return [] }
        let lock = NSLock()
        var out: [ClutterItem] = []
        DispatchQueue.concurrentPerform(iterations: targets.count) { idx in
            let (rule, path) = targets[idx]
            let (bytes, newest) = allocatedBytesAndNewestMtime(at: path)
            guard bytes >= minBytes else { return }
            let age = newest.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } ?? 0
            let toolActive = (owningToolsByCacheName[rule.name] ?? []).contains { runningTools.contains($0) }
            let active = toolActive || ProcessCWD.isPathActive(path, activeCWDs: activeCWDs)
            let safety: ClutterSafety
            let detail: String
            if rule.defaultSafety == .manual {
                safety = .manual; detail = "re-download · manual"
            } else if active {
                safety = .inUse; detail = "in use"
            } else if rule.defaultSafety == .review {
                safety = .review; detail = "review · \(age)d"
            } else if age >= staleDays {
                safety = .safe; detail = (rule.rebuildCost == .localRebuild ? "local rebuild" : "re-downloadable") + " · \(age)d"
            } else {
                safety = .review; detail = "recent · \(age)d"
            }
            let item = ClutterItem(
                id: "global:\(path)", name: rule.name, path: path,
                category: rule.category, safety: safety, rebuildCost: rule.rebuildCost,
                estimatedBytes: bytes, ageDays: age, detail: detail
            )
            lock.lock(); out.append(item); lock.unlock()
        }
        return out
    }

    static func currentRunningProcessNames() -> Set<String> {
        var pids = [pid_t](repeating: 0, count: 4096)
        let count = max(0, min(pids.count, Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))))
        var out = Set<String>()
        for pid in pids.prefix(count) where pid > 0 {
            var buf = [CChar](repeating: 0, count: 64)
            proc_name(pid, &buf, UInt32(buf.count))
            let n = String(cString: buf).lowercased()
            guard !n.isEmpty else { continue }
            out.insert(n)
            // Detect package managers running under generic runtimes (`node .../npm`, `python3 -m pip`, `java ... GradleDaemon`)
            // without locking caches for unrelated `node`/`python3`/`java` processes.
            if ProcessSampler.isScriptInterpreter(n) {
                if let hint = ProcessSampler.scriptHint(for: pid)?.lowercased() {
                    if let tool = Self.packageManagerTool(fromHint: hint) { out.insert(tool) }
                }
            } else if n == "java" {
                if let argv = ProcessSampler.readArgvPrefix(for: pid, limit: 24) {
                    if Self.isGradleJavaArgv(argv) { out.insert("gradle") }
                }
            }
        }
        return out
    }

    /// Maps an interpreter `scriptHint` to its owning package manager tool name when applicable.
    public static func packageManagerTool(fromHint hint: String) -> String? {
        let h = hint.lowercased()
        let last = h.split(separator: "/").last.map(String.init) ?? h
        if last == "npm" || last == "npm-cli" { return "npm" }
        if last == "pnpm" || last == "pnpm-cli" { return "pnpm" }
        if last == "yarn" || last == "yarn-cli" || last == "yarnpkg" { return "yarn" }
        if last == "pip" || last == "pip3" { return "pip" }
        if last == "pod" || last == "cocoapods" { return "pod" }
        return nil
    }

    public static func isGradleJavaArgv(_ argv: [String]) -> Bool {
        argv.contains { arg in
            let l = arg.lowercased()
            return l.contains("org.gradle.") || l.contains("gradle-launcher") || l.contains("gradle-wrapper")
        }
    }

    /// Only actual package-manager / build-tool executables — never generic runtimes (`node`, `python3`, `java`, `ruby`)
    /// so running a web dev server or editor helper doesn't permanently lock npm/pnpm/pip/Gradle caches.
    public static let owningToolsByCacheName: [String: [String]] = [
        "Xcode DerivedData": ["xcode", "xcodebuild", "swift-frontend", "sourcekit-lsp"],
        "CoreSimulator caches": ["xcode", "xcodebuild", "simulator", "simctl"],
        "SwiftPM cache": ["swift", "swift-package", "xcodebuild", "xcode"],
        "CocoaPods cache": ["pod"],
        "npm cache": ["npm"],
        "pnpm store": ["pnpm"],
        "Yarn cache": ["yarn"],
        "Bun install cache": ["bun"],
        "pip cache": ["pip", "pip3"],
        "uv cache": ["uv"],
        "Cargo registry cache": ["cargo", "rustc"],
        "Go build cache": ["go", "compile"],
        "Gradle caches": ["gradle", "gradlew"],
        "Homebrew cache": ["brew"],
    ]

    // MARK: per-repo project build artifacts

    static func scanDevRoots(roots: [String], excluded: Set<String>, activeCWDs: Set<String>,
                             staleDays: Int, minBytes: UInt64, now: Date,
                             home: String = NSHomeDirectory(),
                             isCancelled: (() -> Bool)? = nil) -> ([ClutterItem], [String]) {
        var items: [ClutterItem] = []
        var gitRepos: [String] = []
        var seenRepos = Set<String>()
        var seenArtifacts = Set<String>()
        let fm = FileManager.default
        let ruleByDir = Dictionary(uniqueKeysWithValues: ClutterRegistry.projectRules.map { ($0.dirName, $0) })

        func hasLockfile(in dir: String) -> Bool {
            ClutterRegistry.jsLockfiles.contains { fm.fileExists(atPath: dir + "/" + $0) }
        }

        func walkDir(_ dir: String, depth: Int, enclosingRepo: String?) {
            guard depth <= 4, isCancelled?() != true, !isPathExcluded(dir, excluded: excluded, home: home) else { return }
            guard let kids = try? fm.contentsOfDirectory(atPath: dir) else { return }
            let kidSet = Set(kids)

            var currentRepo = enclosingRepo
            if kidSet.contains(".git") {
                let gitPath = dir + "/.git"
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: gitPath, isDirectory: &isDir) {
                    currentRepo = dir
                    if isDir.boolValue, seenRepos.insert(dir).inserted {
                        gitRepos.append(dir)
                    }
                }
            }

            // Match verified project artifacts in this directory.
            for (dirName, rule) in ruleByDir where kidSet.contains(dirName) {
                guard rule.requiredSiblings.contains(where: { kidSet.contains($0) }) else { continue }
                var workspaceLockOnly = false
                if rule.requiresLockfile {
                    let localLock = ClutterRegistry.jsLockfiles.contains(where: { kidSet.contains($0) })
                    let repoLock = currentRepo.map { hasLockfile(in: $0) } ?? false
                    if !localLock && !repoLock { continue }
                    workspaceLockOnly = !localLock && repoLock
                }
                let artifactPath = dir + "/" + dirName
                guard !isPathExcluded(artifactPath, excluded: excluded, home: home), seenArtifacts.insert(artifactPath).inserted else { continue }

                // Check git tracking against the enclosing repo (handles monorepos like ios/Pods and apps/web/node_modules).
                // Fail closed: if git fails, mark for review rather than safe.
                var gitCheckFailed = false
                if let repo = currentRepo, hasGitTools() {
                    let relPath = artifactPath.hasPrefix(repo + "/") ? String(artifactPath.dropFirst(repo.count + 1)) : dirName
                    if let tracked = runGit(["ls-files", "--", relPath], in: repo) {
                        if !tracked.isEmpty { continue }  // committed dependency directory: never flag!
                    } else {
                        gitCheckFailed = true
                    }
                }

                let (bytes, newest) = allocatedBytesAndNewestMtime(at: artifactPath)
                guard bytes >= minBytes else { continue }
                let age = newest.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } ?? 0
                let lockRoot = currentRepo ?? dir
                let active = ProcessCWD.isPathActive(lockRoot, activeCWDs: activeCWDs)
                let safety: ClutterSafety
                let detail: String
                if active {
                    safety = .inUse; detail = "in use"
                } else if gitCheckFailed {
                    safety = .review; detail = "git check failed"
                } else if workspaceLockOnly {
                    safety = .review; detail = "workspace · \(age)d"
                } else if age >= staleDays {
                    safety = .safe; detail = "\(age)d idle"
                } else {
                    safety = .review; detail = "recent · \(age)d"
                }
                let repoName = (dir as NSString).lastPathComponent
                items.append(ClutterItem(
                    id: "artifact:\(artifactPath)", name: "\(repoName) / \(dirName)", path: artifactPath,
                    category: .projectBuild, safety: safety, rebuildCost: rule.rebuildCost,
                    estimatedBytes: bytes, ageDays: age, detail: detail, repoRoot: lockRoot
                ))
            }

            guard depth < 4 else { return }
            for kid in kids {
                if kid.hasPrefix(".") || ruleByDir[kid] != nil { continue }
                let sub = dir + "/" + kid
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: sub, isDirectory: &isDir), isDir.boolValue {
                    // Never follow symlinks out of the dev root.
                    if let attrs = try? fm.attributesOfItem(atPath: sub),
                       (attrs[.type] as? FileAttributeType) == .typeSymbolicLink { continue }
                    walkDir(sub, depth: depth + 1, enclosingRepo: currentRepo)
                }
            }
        }

        for root in roots { walkDir(root, depth: 0, enclosingRepo: nil) }
        return (items, gitRepos)
    }

    // MARK: Git worktrees (safe against core.fsmonitor & ignored secrets)

    public static func hasGitTools() -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/git")
            || fm.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/git")
            || fm.fileExists(atPath: "/opt/homebrew/bin/git")
    }

    static func isInsideAllowedRoots(_ path: String, allowedRoots: [String], excluded: Set<String>, home: String = NSHomeDirectory()) -> Bool {
        if isPathExcluded(path, excluded: excluded, home: home) { return false }
        let resolved = VitalConfig.normalizePath(path, home: home)
        return allowedRoots.contains { root in
            let rRes = VitalConfig.normalizePath(root, home: home)
            return resolved == rRes || resolved.hasPrefix(rRes + "/")
        }
    }

    static func scanWorktrees(repoRoots: [String], allowedRoots: [String], excluded: Set<String>, activeCWDs: Set<String>,
                              staleDays: Int, minBytes: UInt64, now: Date,
                              home: String = NSHomeDirectory(),
                              isCancelled: (() -> Bool)? = nil) -> [ClutterItem] {
        guard hasGitTools() else { return [] }
        var items: [ClutterItem] = []
        var seen = Set<String>()

        for repo in repoRoots {
            if isCancelled?() == true { break }
            guard let raw = runGit(["worktree", "list", "--porcelain", "-z"], in: repo) else { continue }
            let entries = parseWorktreePorcelainZ(raw)
            // First entry in `git worktree list` is the main worktree; only inspect linked worktrees.
            for wt in entries.dropFirst() {
                if isCancelled?() == true { break }
                guard !wt.path.isEmpty, seen.insert(wt.path).inserted else { continue }
                // Enforce consented dev roots so linked worktrees in Documents/Desktop/external volumes are never touched.
                guard isInsideAllowedRoots(wt.path, allowedRoots: allowedRoots, excluded: excluded, home: home) else { continue }
                guard FileManager.default.fileExists(atPath: wt.path) else { continue }
                let (bytes, newest) = allocatedBytesAndNewestMtime(at: wt.path)
                guard bytes >= minBytes else { continue }

                let age = newest.map { max(0, Int(now.timeIntervalSince($0) / 86_400)) } ?? 0
                let active = ProcessCWD.isPathActive(wt.path, activeCWDs: activeCWDs)
                let inspection = inspectWorktreeSafety(wtPath: wt.path, repo: repo, branch: wt.branch)

                let safety: ClutterSafety
                let detail: String
                if active {
                    safety = .inUse; detail = "in use"
                } else if wt.locked {
                    safety = .inUse; detail = "git locked"
                } else if inspection.isCleanAndSafe && inspection.isMerged && age >= staleDays {
                    safety = .safe; detail = "clean · merged · \(age)d"
                } else {
                    safety = .review
                    detail = inspection.reason + (age > 0 ? " · \(age)d" : "")
                }
                items.append(ClutterItem(
                    id: "worktree:\(wt.path)",
                    name: Self.worktreeDisplayName(repo: repo, wtPath: wt.path, branch: wt.branch),
                    path: wt.path,
                    category: .worktree,
                    safety: safety,
                    rebuildCost: .gitWorktree,
                    estimatedBytes: bytes,
                    ageDays: age,
                    detail: detail,
                    repoRoot: repo,
                    branch: wt.branch
                ))
            }
        }
        return items
    }

    /// Formats a linked worktree as `<project> / <branch-or-folder>` so users always see which repo it belongs to.
    public static func worktreeDisplayName(repo: String, wtPath: String, branch: String?) -> String {
        let project = (repo as NSString).lastPathComponent
        let leaf = (wtPath as NSString).lastPathComponent
        let label: String
        if let branch, !branch.isEmpty {
            label = branch
        } else if leaf.hasPrefix(project + "-") && leaf.count > project.count + 1 {
            label = String(leaf.dropFirst(project.count + 1))
        } else if leaf.hasPrefix(project + "_") && leaf.count > project.count + 1 {
            label = String(leaf.dropFirst(project.count + 1))
        } else {
            label = leaf
        }
        guard !project.isEmpty else { return label }
        if label.isEmpty || label == project { return project }
        return "\(project) / \(label)"
    }

    public struct WorktreeEntry: Equatable, Sendable {
        public var path: String
        public var head: String?
        public var branch: String?
        public var locked: Bool
    }

    public static func parseWorktreePorcelainZ(_ data: Data) -> [WorktreeEntry] {
        let tokens = data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        var out: [WorktreeEntry] = []
        var cur: WorktreeEntry?
        for tok in tokens {
            if tok.isEmpty {
                if let c = cur { out.append(c); cur = nil }
                continue
            }
            if tok.hasPrefix("worktree ") {
                if let c = cur { out.append(c) }
                cur = WorktreeEntry(path: String(tok.dropFirst(9)), head: nil, branch: nil, locked: false)
            } else if tok.hasPrefix("HEAD ") {
                cur?.head = String(tok.dropFirst(5))
            } else if tok.hasPrefix("branch ") {
                let ref = String(tok.dropFirst(7))
                cur?.branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst(11)) : ref
            } else if tok == "locked" || tok.hasPrefix("locked ") {
                cur?.locked = true
            }
        }
        if let c = cur { out.append(c) }
        return out
    }

    public struct WorktreeSafetyResult: Sendable {
        public var isCleanAndSafe: Bool
        public var isMerged: Bool
        public var reason: String
    }

    /// Strictly disposable, tool-managed ignored directories (generic `build/`, `dist/`, `target/`, `venv/`
    /// are excluded because users frequently put `.env` or local data inside them).
    private static let safeIgnoredDirs: Set<String> = [
        "node_modules/", ".build/", ".next/", ".nuxt/", ".turbo/", ".vite/",
        "__pycache__/", ".pytest_cache/", ".swiftpm/"
    ]

    private static let sensitiveFilePatterns = [".env", ".sqlite", ".db", ".pem", ".key", ".p12"]

    /// Scans an ignored directory to ensure it contains no `.env*`, keys, or local databases.
    private static func containsSensitiveFile(in dirPath: String) -> Bool {
        guard let enumerator = FileManager.default.enumerator(atPath: dirPath) else { return true }
        var scanned = 0
        while let rel = enumerator.nextObject() as? String {
            scanned += 1
            if scanned > 20_000 { return true } // fail closed on huge uninspectable trees
            let name = (rel as NSString).lastPathComponent.lowercased()
            if name == ".env" || name.hasPrefix(".env.") || sensitiveFilePatterns.dropFirst().contains(where: { name.hasSuffix($0) }) {
                return true
            }
        }
        return false
    }

    /// Shared by both `ClutterAudit` and `ClutterActions.removeWorktree` so removal always re-verifies HEAD,
    /// merge reachability, ignored files, and hidden skip-worktree/assume-unchanged edits.
    public static func inspectWorktreeSafety(wtPath: String, repo: String, branch: String?) -> WorktreeSafetyResult {
        guard let statusData = runGit(["status", "--porcelain", "--ignored=matching", "-z"], in: wtPath) else {
            return .init(isCleanAndSafe: false, isMerged: false, reason: "status unreadable")
        }
        let entries = statusData.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var hasDirty = false
        var hasUntracked = false
        var hasSensitiveIgnored = false
        for line in entries where line.count >= 4 {
            let code = String(line.prefix(2))
            let rel = String(line.dropFirst(3))
            if code == "!!" {
                if !safeIgnoredDirs.contains(rel) || containsSensitiveFile(in: wtPath + "/" + rel) {
                    hasSensitiveIgnored = true
                }
            } else if code == "??" {
                hasUntracked = true
            } else {
                hasDirty = true
            }
        }
        if hasDirty { return .init(isCleanAndSafe: false, isMerged: false, reason: "uncommitted changes") }
        if hasUntracked { return .init(isCleanAndSafe: false, isMerged: false, reason: "untracked files") }
        if hasSensitiveIgnored { return .init(isCleanAndSafe: false, isMerged: false, reason: "ignored local files") }

        // Check for skip-worktree ('S') or assume-unchanged (lowercase) flags; fail closed if git fails.
        guard let lsData = runGit(["ls-files", "-v"], in: wtPath) else {
            return .init(isCleanAndSafe: false, isMerged: false, reason: "index unreadable")
        }
        for line in String(decoding: lsData, as: UTF8.self).split(separator: "\n") {
            guard let flag = line.first else { continue }
            if flag == "S" || (flag.isASCII && flag.isLowercase) {
                return .init(isCleanAndSafe: false, isMerged: false, reason: "hidden local edits")
            }
        }

        // Re-read current HEAD and check real branches under refs/heads (ignores detached HEAD lines).
        guard let headData = runGit(["rev-parse", "HEAD"], in: wtPath) else {
            return .init(isCleanAndSafe: true, isMerged: false, reason: "not verified merged")
        }
        let head = String(decoding: headData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !head.isEmpty,
              let branchesData = runGit(["for-each-ref", "--contains", head, "--format=%(refname:short)", "refs/heads"], in: repo) else {
            return .init(isCleanAndSafe: true, isMerged: false, reason: "not verified merged")
        }
        let branches = String(decoding: branchesData, as: UTF8.self)
            .split(separator: "\n").map(String.init)
            .filter { !$0.isEmpty && $0 != branch }
        if branches.isEmpty {
            return .init(isCleanAndSafe: true, isMerged: false, reason: "not verified merged")
        }
        return .init(isCleanAndSafe: true, isMerged: true, reason: "clean")
    }

    /// Runs git read-only with `--no-optional-locks` and `core.fsmonitor=false` so untrusted repos
    /// cannot execute hooks and inspection never contends with `.git/index.lock`.
    static func runGit(_ args: [String], in directory: String) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: directory)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? data : nil
        } catch {
            return nil
        }
    }

    // MARK: filesystem helpers

    public static func allocatedBytes(at path: String) -> UInt64 {
        allocatedBytesAndNewestMtime(at: path).bytes
    }

    /// Allocated disk blocks (hard-link deduplicated) AND newest modification time anywhere in the subtree.
    public static func allocatedBytesAndNewestMtime(at path: String) -> (bytes: UInt64, newestMtime: Date?) {
        guard let cpath = strdup(path) else { return (0, nil) }
        defer { free(cpath) }
        var argv: [UnsafeMutablePointer<CChar>?] = [cpath, nil]
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return (0, nil) }
        defer { fts_close(fts) }

        struct Inode: Hashable { var dev: dev_t; var ino: ino_t }
        var seenHardLinks = Set<Inode>()
        var total: UInt64 = 0
        var newestSec: time_t = 0

        while let ent = fts_read(fts) {
            let info = Int32(ent.pointee.fts_info)
            guard info == FTS_F || info == FTS_SL || info == FTS_SLNONE || info == FTS_DEFAULT || info == FTS_D,
                  let st = ent.pointee.fts_statp else { continue }
            if st.pointee.st_mtimespec.tv_sec > newestSec {
                newestSec = st.pointee.st_mtimespec.tv_sec
            }
            if info == FTS_F && st.pointee.st_nlink > 1 {
                if !seenHardLinks.insert(Inode(dev: st.pointee.st_dev, ino: st.pointee.st_ino)).inserted { continue }
            }
            total &+= UInt64(max(0, st.pointee.st_blocks)) * 512
        }
        return (total, newestSec > 0 ? Date(timeIntervalSince1970: TimeInterval(newestSec)) : nil)
    }

    static func ageInDays(of path: String, now: Date) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let mod = attrs[.modificationDate] as? Date else { return nil }
        return max(0, Int(now.timeIntervalSince(mod) / 86_400))
    }
}
