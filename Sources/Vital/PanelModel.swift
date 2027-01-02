import AppKit
import SwiftUI
import VitalCore

/// The vital tiles double as the selector for the list below them. `agents` is shown adaptively.
enum PanelTab: String, CaseIterable, Identifiable {
    case cpu = "CPU", memory = "Memory", storage = "Storage", heat = "Heat", agents = "Agents"
    var id: String { rawValue }
    var kind: VitalKind? {
        switch self {
        case .cpu: return .cpu; case .memory: return .memory
        case .storage: return .storage; case .heat: return .heat
        case .agents: return nil
        }
    }
    var metric: RankMetric {
        switch self {
        case .memory: return .memory
        case .heat: return .power
        default: return .cpu
        }
    }
    init(_ kind: VitalKind) {
        switch kind { case .cpu: self = .cpu; case .memory: self = .memory; case .storage: self = .storage; case .heat: self = .heat }
    }
    /// From a `--tab=` argument; "Disk" (an old tab) maps to Storage.
    init?(argument: String) {
        if argument == "Disk" { self = .storage; return }
        self.init(rawValue: argument)
    }
}

struct PendingAction: Identifiable {
    enum Kind { case quit, force, quitAllUnresponsive }
    let id = UUID()
    var kind: Kind
    var groups: [AppGroup]
    var title: String {
        switch kind {
        case .quit: return "Quit \(groups.first?.name ?? "app")?"
        case .force: return "Force Quit \(groups.first?.name ?? "app")?"
        case .quitAllUnresponsive: return "Force Quit \(groups.count) not responding?"
        }
    }
    var detail: String {
        let closing = groups.count == 1 ? Self.processCount(groups[0].processes.count).map { "\($0) will close. " } ?? "" : ""
        switch kind {
        case .quit: return closing + "The app can ask you to save first."
        case .force, .quitAllUnresponsive: return closing + "Unsaved work will be lost."
        }
    }

    /// "96 processes", or nil for a single process (nothing worth saying).
    static func processCount(_ n: Int) -> String? { n > 1 ? "\(n) processes" : nil }
}

@MainActor
final class PanelModel: ObservableObject {
    @Published var snapshot: Snapshot
    @Published var history: [Double]
    @Published var tab: PanelTab = .cpu { didSet { tabChanged(from: oldValue) } }
    @Published var expanded: Set<String> = []
    @Published var showDetails = false
    @Published var showAll = false
    @Published var showSkillSheet = false
    @Published var overview = true          // the page the panel opens on
    @Published var histories: Histories
    @Published var pending: PendingAction?
    @Published var inlineConfirm: InlineConfirmState?
    @Published var inlineConfirmReady = false
    @Published var busyIDs: Set<String> = []
    /// Action IDs whose graceful Stop/Quit timed out (.stillRunning), unlocking an inline Force Quit fallback.
    @Published var stubbornIDs: Set<String> = []
    @Published var loadedLocalModels: [String: [OllamaModel]] = [:]
    @Published var toast: String?
    /// Chosen once per panel open so the top tiles never jump mid-session.
    @Published private(set) var showAgentsTab = false
    @Published private(set) var pausedEntries: [PauseRegistry.Entry] = []

    let icons = NSCache<NSString, NSImage>()
    private let appState: AppState
    private let actions = ProcessActions()
    var storage: StorageStore { appState.storage }
    var pauseRegistry: PauseRegistry { appState.pauseRegistry }
    var fanController: FanClient { appState.fanController }
    var fanAvailability: FanControlAvailability { appState.fanController.availability }
    private var toastTask: Task<Void, Never>?
    private var armReadyTask: Task<Void, Never>?
    private var armTimeoutTask: Task<Void, Never>?
    /// Frozen snapshot while an inline confirmation is armed so rows and banners never shift under the cursor.
    private var frozenSnapshot: Snapshot?
    private var layoutDecided = false

    init(appState: AppState) {
        self.appState = appState
        self.snapshot = appState.latest
        self.history = appState.cpuHistory
        self.histories = appState.histories
        self.pausedEntries = appState.pauseRegistry.all()
        if appState.latest.hasProcessData || !self.pausedEntries.isEmpty {
            self.showAgentsTab = !appState.latest.agents.isEmpty || !appState.latest.leftovers.isEmpty || !self.pausedEntries.isEmpty
            self.layoutDecided = appState.latest.hasProcessData || self.showAgentsTab
        }
        appState.onSnapshot = { [weak self] snap in
            guard let self else { return }
            if self.inlineConfirm != nil { return }     // keep UI frozen while armed
            self.snapshot = snap
            self.history = appState.cpuHistory
            if !self.layoutDecided && snap.hasProcessData {
                self.showAgentsTab = !snap.agents.isEmpty || !snap.leftovers.isEmpty || !self.pausedEntries.isEmpty
                self.layoutDecided = true
            }
            if self.overview { self.histories = appState.histories }       // only the Overview page graphs them
        }
    }

    func close() {
        appState.onSnapshot = nil
        storage.cancel()                     // scans run only while the panel is open
        fanController.panelClosed()
        toastTask?.cancel()
        armReadyTask?.cancel()
        armTimeoutTask?.cancel()
    }

    // MARK: derived

    var headline: Headline { Health.headline(snapshot) }

    /// What is wrong with the selected vital, shown at the top of its own view. Nil when it is fine.
    var status: Headline? { tab.kind.flatMap { Health.status($0, snapshot) } }

    var visibleTabs: [PanelTab] {
        showAgentsTab ? [.cpu, .memory, .storage, .heat, .agents] : [.cpu, .memory, .storage, .heat]
    }

    var agents: [AgentTree] { snapshot.agents }

    var ranked: [AppGroup] { Ranking.sorted(snapshot.groups, by: tab.metric) }

    var leftovers: [LeftoverTree] { snapshot.leftovers }
    var confirmedLeftovers: [LeftoverTree] { snapshot.leftovers.filter { $0.confidence == .confirmed && !$0.isProtected } }

    func group(id: String) -> AppGroup? { snapshot.groups.first { $0.id == id } }

    /// Height the panel content wants; the controller resizes the window to it, keeping the top edge.
    var onHeight: ((CGFloat) -> Void)?
    var maxHeight: CGFloat = 600
    var minHeight: CGFloat = 480
    /// The Overview fits its content; the app lists keep a steady height between tabs.
    var floorHeight: CGFloat { overview ? 120 : minHeight }

    var unresponsiveGroups: [AppGroup] { headline.hungIDs.compactMap(group(id:)) }

    func isUnresponsive(_ g: AppGroup) -> Bool {
        g.processes.contains { snapshot.unresponsivePIDs.contains($0.pid) }
    }

    func icon(for g: AppGroup) -> NSImage {
        let key = (g.bundlePath ?? "exec:" + g.name) as NSString
        if let i = icons.object(forKey: key) { return i }
        let source = g.bundlePath.map { NSWorkspace.shared.icon(forFile: $0) } ?? NSWorkspace.shared.icon(for: .unixExecutable)
        let img = Self.thumbnail(of: source)
        icons.setObject(img, forKey: key)
        return img
    }

    /// An app icon from NSWorkspace carries every size from 16 to 1024 px (megabytes each). Keep only a
    /// 22 pt bitmap (44 px) so the full icon can be freed.
    static func thumbnail(of source: NSImage) -> NSImage {
        let pt: CGFloat = 22, px = 44
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return source }
        rep.size = NSSize(width: pt, height: pt)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        source.draw(in: NSRect(x: 0, y: 0, width: pt, height: pt), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: NSSize(width: pt, height: pt))
        out.addRepresentation(rep)
        return out
    }

    // MARK: actions

    func toggleOverview() {
        cancelConfirm()
        overview.toggle()
        if overview { histories = appState.histories }
    }

    func select(_ t: PanelTab) {
        cancelConfirm()
        overview = false
        guard t != tab else { return }
        tab = t
        showAll = false
    }

    func toggle(_ g: AppGroup) {
        cancelConfirm()
        if expanded.contains(g.id) { expanded.remove(g.id) } else { expanded.insert(g.id) }
    }

    func armConfirm(_ state: InlineConfirmState) {
        armReadyTask?.cancel()
        armTimeoutTask?.cancel()
        frozenSnapshot = snapshot
        inlineConfirmReady = false
        inlineConfirm = state
        let delay = max(0.28, NSEvent.doubleClickInterval)
        armReadyTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if !Task.isCancelled { self?.inlineConfirmReady = true }
        }
        armTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !Task.isCancelled { self?.cancelConfirm() }
        }
    }

    func cancelConfirm() {
        armReadyTask?.cancel()
        armTimeoutTask?.cancel()
        inlineConfirm = nil
        inlineConfirmReady = false
        if frozenSnapshot != nil {
            frozenSnapshot = nil
            snapshot = appState.latest
        }
    }

    func pauseWorker(_ row: ProcessRow) {
        let outcome = actions.pause(row, registry: pauseRegistry)
        pausedEntries = pauseRegistry.all()
        if outcome == .gone { show(toast: "Paused \(row.name) (SIGSTOP).") }
        else { show(toast: Self.message(for: outcome, name: row.name, forced: false)) }
    }

    func resumeWorker(_ key: ProcessKey, name: String) {
        let outcome = actions.resume(key, registry: pauseRegistry)
        pausedEntries = pauseRegistry.all(pruningDeadUsing: SystemProcessControl())
        if outcome == .gone { show(toast: "Resumed \(name).") }
        else { show(toast: Self.message(for: outcome, name: name, forced: false)) }
    }

    func stopAgentTree(_ tree: AgentTree, force: Bool = false, actionID: String? = nil) {
        let isGUIApp = tree.members.first.flatMap { Grouping.bundlePath(of: $0.path) } != nil
        if let actionID { busyIDs.insert(actionID) }
        Task { [weak self] in
            guard let self else { return }
            defer { if let actionID { self.busyIDs.remove(actionID) } }
            let outcome: ActionOutcome
            if force {
                outcome = isGUIApp ? await actions.forceQuit(tree.members) : await actions.quitTree(tree.members, force: true)
            } else {
                // Use gracefulQuit for `.app` roots (Cursor, T3 Code, LM Studio) so macOS can prompt to save.
                outcome = isGUIApp ? await actions.quit(tree.members) : await actions.quitTree(tree.members, force: false)
            }
            if let actionID {
                if outcome == .stillRunning { self.stubbornIDs.insert(actionID) }
                else { self.stubbornIDs.remove(actionID) }
            }
            show(toast: Self.message(for: outcome, name: tree.name, forced: force))
        }
    }

    func refreshLocalModels(for runtimeName: String) {
        Task { [weak self] in
            let models: [OllamaModel]
            switch runtimeName {
            case "Ollama": models = await OllamaClient.loadedModels()
            case "LM Studio": models = await LMStudioClient.loadedModels()
            default: models = []
            }
            await MainActor.run { [weak self] in self?.loadedLocalModels[runtimeName] = models }
        }
    }

    func unloadLocalModel(_ m: OllamaModel, runtimeName: String, actionID: String) {
        busyIDs.insert(actionID)
        Task { [weak self] in
            let ok: Bool
            let updated: [OllamaModel]
            switch runtimeName {
            case "Ollama":
                ok = await OllamaClient.unload(modelName: m.name)
                updated = await OllamaClient.loadedModels()
            case "LM Studio":
                ok = await LMStudioClient.unload(modelName: m.name)
                updated = await LMStudioClient.loadedModels()
            default:
                ok = false; updated = []
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.busyIDs.remove(actionID)
                self.loadedLocalModels[runtimeName] = updated
                if ok {
                    let sz = m.sizeVRAMBytes > 0 ? " (~\(Format.bytes(m.sizeVRAMBytes, base: .binary)))" : ""
                    self.show(toast: "Unloaded \(m.name) from \(runtimeName)\(sz).")
                } else {
                    self.show(toast: "Could not unload \(m.name) from \(runtimeName).")
                }
            }
        }
    }

    func chooseCustomDevFolder() {
        let panel = NSOpenPanel()
        panel.title = "Add Developer Folder to Vital"
        panel.message = "Vital will audit rebuildable build caches and stale Git worktrees in this folder."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Folder"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = try VitalConfig.addDevRoot(url.path)
            show(toast: "Added \(url.lastPathComponent) to developer folders.")
            storage.rescanClutter(busy: snapshot.band != .calm)
        } catch {
            show(toast: "Could not update config.json: \(error.localizedDescription)")
        }
    }

    func icon(forBundle bundlePath: String) -> NSImage {
        let key = bundlePath as NSString
        if let cached = icons.object(forKey: key) { return cached }
        let thumb = Self.thumbnail(of: NSWorkspace.shared.icon(forFile: bundlePath))
        icons.setObject(thumb, forKey: key)
        return thumb
    }

    func cleanSingleClutterItem(_ item: ClutterItem, actionID: String? = nil) {
        if let actionID { busyIDs.insert(actionID) }
        Task.detached(priority: .userInitiated) { [weak self] in
            let beforeAvail = StorageSampler.capacity()?.availableBytes
            let outcome: ClutterActionOutcome
            if item.category == .worktree && item.safety == .safe {
                outcome = ClutterActions.removeWorktree(item)
            } else if item.category == .projectBuild || item.category == .globalCache {
                outcome = ClutterActions.deleteCache(item, allowUserOverride: true)
            } else {
                outcome = ClutterActions.trashCache(item, allowUserOverride: true)
            }
            let afterAvail = StorageSampler.capacity()?.availableBytes
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let actionID { self.busyIDs.remove(actionID) }
                let freedDelta: UInt64 = {
                    guard let before = beforeAvail, let after = afterAvail, after > before else { return 0 }
                    return after - before
                }()
                switch outcome {
                case .deleted:
                    self.storage.removeClutterItems(ids: [item.id])
                    self.storage.refreshCapacity()
                    if freedDelta >= 1_000_000 {
                        self.show(toast: "Deleted \(item.name) · +\(Format.bytes(freedDelta, base: .decimal)) free.")
                    } else {
                        self.show(toast: "Deleted \(item.name). macOS may take a moment to update free space.")
                    }
                case .removedViaGit(let b):
                    self.storage.removeClutterItems(ids: [item.id])
                    self.storage.refreshCapacity()
                    if freedDelta >= 1_000_000 {
                        self.show(toast: "Removed \(item.name) via Git · +\(Format.bytes(freedDelta, base: .decimal)) free.")
                    } else {
                        self.show(toast: "Removed \(item.name) via Git (up to \(Format.bytes(b, base: .decimal))).")
                    }
                case .trashed(let b):
                    self.storage.removeClutterItems(ids: [item.id])
                    self.storage.refreshCapacity()
                    self.show(toast: "Moved \(item.name) (up to \(Format.bytes(b, base: .decimal))) to Trash.")
                case .inUse:
                    self.show(toast: "\(item.name) is currently in use and was skipped.")
                case .unsafe(let r):
                    self.show(toast: "Skipped \(item.name): \(r)")
                case .notFound:
                    self.storage.removeClutterItems(ids: [item.id])
                    self.storage.refreshCapacity()
                    self.show(toast: "\(item.name) was already removed.")
                case .failed(let msg):
                    self.show(toast: "Could not remove \(item.name): \(msg)")
                }
            }
        }
    }

    func cleanClutterItems(_ items: [ClutterItem], actionID: String? = nil) {
        let safe = items.filter { $0.safety == .safe }
        guard !safe.isEmpty else { return }
        if let actionID { busyIDs.insert(actionID) }
        Task.detached(priority: .userInitiated) { [weak self] in
            let beforeAvail = StorageSampler.capacity()?.availableBytes
            var deletedCount = 0
            var trashedBytes: UInt64 = 0
            var removedCount = 0
            var skipped = 0
            var removedIDs = Set<String>()
            for item in safe {
                let outcome: ClutterActionOutcome
                if item.category == .worktree {
                    outcome = ClutterActions.removeWorktree(item)
                } else if item.category == .projectBuild || item.category == .globalCache {
                    outcome = ClutterActions.deleteCache(item)
                } else {
                    outcome = ClutterActions.trashCache(item)
                }
                switch outcome {
                case .deleted:
                    deletedCount += 1
                    removedIDs.insert(item.id)
                case .trashed(let b):
                    trashedBytes += b
                    removedIDs.insert(item.id)
                case .removedViaGit:
                    removedCount += 1
                    removedIDs.insert(item.id)
                case .notFound:
                    removedIDs.insert(item.id)
                default:
                    skipped += 1
                }
            }
            let afterAvail = StorageSampler.capacity()?.availableBytes
            let finalDeleted = deletedCount
            let finalTrashed = trashedBytes
            let finalRemoved = removedCount
            let finalSkipped = skipped
            let finalIDs = removedIDs
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let actionID { self.busyIDs.remove(actionID) }
                if !finalIDs.isEmpty {
                    self.storage.removeClutterItems(ids: finalIDs)
                    self.storage.refreshCapacity()
                }
                let freedDelta: UInt64 = {
                    guard let before = beforeAvail, let after = afterAvail, after > before else { return 0 }
                    return after - before
                }()
                var parts: [String] = []
                if finalDeleted > 0 || finalRemoved > 0 {
                    let total = finalDeleted + finalRemoved
                    if freedDelta >= 1_000_000 {
                        parts.append("Cleared \(total) item\(total == 1 ? "" : "s") · +\(Format.bytes(freedDelta, base: .decimal)) free.")
                    } else {
                        parts.append("Cleared \(total) item\(total == 1 ? "" : "s"). macOS may take a moment to update free space.")
                    }
                }
                if finalTrashed > 0 {
                    parts.append("Moved up to \(Format.bytes(finalTrashed, base: .decimal)) to Trash.")
                }
                if finalSkipped > 0 { parts.append("\(finalSkipped) skipped (in use or changed).") }
                if !parts.isEmpty { self.show(toast: parts.joined(separator: " ")) }
            }
        }
    }

    func executeConfirm() {
        guard inlineConfirmReady, let c = inlineConfirm else { return }
        cancelConfirm()
        c.onConfirm()
    }

    /// Returns true if Escape cancelled an active confirmation or closed an inline sheet (so the panel stays open).
    func cancelActiveConfirmation() -> Bool {
        if inlineConfirm != nil { cancelConfirm(); return true }
        if pending != nil { cancelPending(); return true }
        if showSkillSheet { showSkillSheet = false; return true }
        return false
    }

    func quitGroup(_ group: AppGroup, force: Bool, actionID: String? = nil) {
        let rows = group.processes
        let name = group.name
        if let actionID { busyIDs.insert(actionID) }
        Task { [weak self] in
            guard let self else { return }
            defer { if let actionID { self.busyIDs.remove(actionID) } }
            let outcome = force ? await actions.forceQuit(rows) : await actions.quit(rows)
            show(toast: Self.message(for: outcome, name: name, forced: force))
        }
    }

    func quitLeftovers(_ trees: [LeftoverTree], force: Bool = false, actionID: String? = nil) {
        guard !trees.isEmpty else { return }
        if let actionID { busyIDs.insert(actionID) }
        Task { [weak self] in
            guard let self else { return }
            defer { if let actionID { self.busyIDs.remove(actionID) } }
            var goneCount = 0
            var anyStillRunning = false
            var messages: [String] = []
            for t in trees {
                let outcome = await actions.quitTree(t.members, force: force)
                if outcome == .gone { goneCount += 1 }
                else {
                    if outcome == .stillRunning { anyStillRunning = true }
                    messages.append(Self.message(for: outcome, name: t.name, forced: force))
                }
            }
            if let actionID {
                if anyStillRunning && !force { self.stubbornIDs.insert(actionID) }
                else { self.stubbornIDs.remove(actionID) }
            }
            if messages.isEmpty {
                let text = trees.count == 1 ? "\(trees[0].name) quit." : "Quit \(goneCount) leftover process\(goneCount == 1 ? "" : "es")."
                show(toast: text)
            } else {
                show(toast: messages.joined(separator: "\n"))
            }
        }
    }

    func request(_ kind: PendingAction.Kind, _ groups: [AppGroup]) {
        guard !groups.isEmpty else { return }
        pending = PendingAction(kind: kind, groups: groups)
    }

    func cancelPending() { pending = nil }

    func confirmPending() {
        guard let p = pending else { return }
        pending = nil
        Task { [weak self] in
            guard let self else { return }
            var messages: [String] = []
            for g in p.groups {
                let rows = g.processes
                let outcome: ActionOutcome
                switch p.kind {
                case .quit: outcome = await actions.quit(rows)
                case .force, .quitAllUnresponsive: outcome = await actions.forceQuit(rows)
                }
                messages.append(Self.message(for: outcome, name: g.name, forced: p.kind != .quit))
            }
            show(toast: messages.joined(separator: "\n"))
        }
    }

    static func message(for outcome: ActionOutcome, name: String, forced: Bool) -> String {
        switch outcome {
        case .gone: return forced ? "\(name) was force quit." : "\(name) quit."
        case .stillRunning: return "\(name) is still running. Try Force Quit."
        case .stuck: return "\(name) is stuck in the system (usually a disk or network volume). Only a restart or unplugging the device will clear it."
        case .denied: return "\(name) needs administrator rights to quit."
        case .protected: return "\(name) is a protected system process."
        }
    }

    func show(toast text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    // MARK: refresh

    /// Takes a fresh sample of everything now; on the Storage tab it also rescans the folders.
    func refresh() {
        appState.sampler.refreshNow()
        if tab == .storage { storage.rescan(busy: snapshot.band != .calm) }
    }

    var isRefreshing: Bool { tab == .storage && storage.scanning }

    // MARK: storage

    /// Leaving the Storage tab does not cancel the scan: it keeps running until the panel closes.
    private func tabChanged(from old: PanelTab) {
        if tab == .storage { storage.ensureFresh(busy: snapshot.band != .calm) }
    }
}

