import SwiftUI
import VitalCore

/// Storage tab: startup disk capacity, reclaimable dev caches & stale Git worktrees, and folder breakdown.
struct StorageBreakdownView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var store: StorageStore

    init(model: PanelModel) {
        self.model = model
        self.store = model.storage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let capacity = store.capacity ?? model.snapshot.storage {
                StorageCapacityCard(reading: capacity, reclaimableBytes: store.clutter?.safeBytes ?? 0)
            }
            if let report = store.clutter, (!report.items.isEmpty || report.configError != nil) {
                SectionLabel(title: "Reclaimable") {
                    HStack(spacing: 6) {
                        if store.scanningClutter { ProgressView().controlSize(.mini) }
                        if report.configError != nil {
                            Text("Config error").foregroundStyle(Palette.orange)
                        } else {
                            Text(report.safeBytes > 0 ? "Up to \(Format.bytes(report.safeBytes, base: .decimal)) safe" : "Review")
                        }
                        Button("+ Folder") { model.chooseCustomDevFolder() }
                            .buttonStyle(.plain)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .help("Add a custom developer folder to scan for build caches and worktrees")
                    }
                }
                ReclaimableCard(model: model, report: report)
            } else if store.scanningClutter {
                SectionLabel(title: "Reclaimable") {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("Checking caches…")
                    }
                }
            }
            SectionLabel(title: "Folders on this Mac") { ScanProgress(store: store) }
            if let b = store.breakdown {
                let used = (store.capacity ?? model.snapshot.storage)?.usedBytes ?? 0
                VStack(spacing: 0) {
                    ForEach(ordered(b.categories)) { c in CategoryRow(model: model, category: c) }
                    if b.isComplete {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Other & unmeasured").font(Typo.mediumBold).foregroundStyle(.secondary)
                            Spacer()
                            Text(Format.bytes(b.otherBytes(usedBytes: used), base: .decimal)).font(Typo.medium).monospacedDigit()
                                .foregroundStyle(.secondary)
                            Color.clear.frame(width: 9, height: 1)     // lines up with the chevrons above
                        }
                        .padding(.vertical, 6)
                        .help("Space not accounted for by this scan, including snapshots, other users and unreadable or unscanned folders. Folder totals may differ because APFS shares file data and macOS includes reclaimable space in available storage.")
                        .accessibilityElement(children: .combine)
                    }
                }
                .card()
            }
        }
        .animation(.easeOut(duration: 0.2), value: store.breakdown?.doneCount)
    }

    /// Finished categories by size, then the one being scanned, then those waiting.
    private func ordered(_ cats: [StorageCategory]) -> [StorageCategory] {
        let rank: (ScanStatus) -> Int = { $0 == .done ? 0 : ($0 == .scanning ? 1 : ($0 == .waiting ? 2 : 3)) }
        return cats.enumerated().sorted { a, b in
            let ra = rank(a.element.status), rb = rank(b.element.status)
            if ra != rb { return ra < rb }
            if ra == 0 && a.element.bytes != b.element.bytes { return a.element.bytes > b.element.bytes }
            return a.offset < b.offset
        }.map(\.element)
    }
}

/// Capacity comes from macOS, independently of the partial folder scan below.
struct StorageCapacityCard: View {
    let reading: StorageReading
    var reclaimableBytes: UInt64 = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Mac storage").font(Typo.mediumBold)
                Spacer()
                Button("Settings…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!)
                }
                .buttonStyle(.plain)
                .font(Typo.small).foregroundStyle(.secondary)
                .help("Open macOS Storage settings")
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(Format.bytes(reading.availableBytes, base: .decimal)).font(Typo.large).monospacedDigit()
                Text("available of \(Format.bytes(reading.totalBytes, base: .decimal))")
                    .font(Typo.small).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
            }
            Meter(fraction: reading.usedFraction, level: Health.storage(usedFraction: reading.usedFraction))
                .frame(height: 6)
                .help("Startup disk · Available includes space macOS can reclaim.")
        }
        .card()
        .accessibilityElement(children: .contain)
    }
}

/// Collapsed-by-default rebuildable caches & stale worktrees grouped by category.
struct ReclaimableCard: View {
    @ObservedObject var model: PanelModel
    let report: ClutterReport

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let err = report.configError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11)).foregroundStyle(Palette.orange)
                    Text("Cleanup paused: \(err)")
                        .font(Typo.small).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
            }
            ForEach(ClutterCategory.allCases, id: \.self) { cat in
                let items = report.items.filter { $0.category == cat }
                if !items.isEmpty {
                    ClutterCategoryRow(model: model, category: cat, items: items)
                }
            }
        }
        .card()
    }
}

struct ClutterCategoryRow: View {
    @ObservedObject var model: PanelModel
    let category: ClutterCategory
    let items: [ClutterItem]

    private var rowID: String { "clutter:\(category.rawValue)" }
    private var isOpen: Bool { model.expanded.contains(rowID) }
    private var totalBytes: UInt64 { items.reduce(0) { $0 + $1.estimatedBytes } }
    private var safeCount: Int { items.filter { $0.safety == .safe }.count }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                model.cancelConfirm()
                if isOpen { model.expanded.remove(rowID) } else { model.expanded.insert(rowID) }
            } label: {
                HStack(spacing: 6) {
                    Text(category.rawValue).font(Typo.mediumBold)
                        .foregroundStyle(category == .modelCache ? .secondary : .primary)
                    Text(subtitle).font(Typo.small).foregroundStyle(.tertiary).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(Format.bytes(totalBytes, base: .decimal)).font(Typo.medium).monospacedDigit()
                        .foregroundStyle(category == .modelCache ? .secondary : .primary)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.faint).rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .hoverRow()

            if isOpen {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        ClutterItemRow(model: model, item: item)
                    }
                    let safeItems = items.filter { $0.safety == .safe }
                    if safeItems.count > 1 && category != .modelCache {
                        let safeBytes = safeItems.reduce(UInt64(0)) { $0 + $1.estimatedBytes }
                        let isWT = category == .worktree
                        HStack {
                            Spacer()
                            InlineActionButton(
                                model: model,
                                id: "clean:\(category.rawValue)",
                                label: isWT ? "Remove \(safeItems.count) safe via Git" : "Delete \(safeItems.count) safe",
                                confirmLabel: isWT ? "Confirm Remove" : "Confirm Delete",
                                busyLabel: isWT ? "Removing…" : "Deleting…",
                                title: isWT ? "Remove \(safeItems.count) clean worktree\(safeItems.count == 1 ? "" : "s")?" : "Delete \(safeItems.count) safe cache\(safeItems.count == 1 ? "" : "s") (\(Format.bytes(safeBytes, base: .decimal)))?",
                                detail: isWT ? "Up to \(Format.bytes(safeBytes, base: .decimal)) freed via Git. Active/dirty worktrees stay untouched." : "Permanently deletes rebuildable caches and frees space immediately.",
                                destructive: true,
                                translucent: true
                            ) { model.cleanClutterItems(safeItems, actionID: "clean:\(category.rawValue)") }
                        }
                        .padding(.top, 4)
                    }
                }
                .font(Typo.small).foregroundStyle(.secondary)
                .padding(.leading, 10).padding(.bottom, 6)
            }
        }
    }

    private var subtitle: String {
        if category == .modelCache { return "re-download" }
        if safeCount > 0 { return "\(safeCount) safe" }
        return "\(items.count) \(items.count == 1 ? "item" : "items")"
    }
}

/// Clean two-line clutter row (zero wrapping on sizes) that expands on click to reveal Finder + Delete/Trash/Remove actions.
struct ClutterItemRow: View {
    @ObservedObject var model: PanelModel
    let item: ClutterItem

    private var rowID: String { "clutterItem:\(item.id)" }
    private var isOpen: Bool { model.expanded.contains(rowID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                model.cancelConfirm()
                if isOpen { model.expanded.remove(rowID) } else { model.expanded.insert(rowID) }
            } label: {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(item.safety == .inUse ? .tertiary : .primary)
                        if item.safety == .inUse {
                            Label("in use", systemImage: "lock.fill")
                                .font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
                        } else {
                            Text(item.detail)
                                .font(.system(size: 10))
                                .foregroundStyle(item.safety == .manual ? Palette.orange : .secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(Format.bytes(item.estimatedBytes, base: .decimal))
                        .monospacedDigit().fixedSize()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Palette.faint)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .hoverRow()

            if isOpen {
                HStack(spacing: 6) {
                    Spacer()
                    Button("Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                    }
                    .buttonStyle(PillButton())
                    .help("Reveal in Finder")

                    if item.safety != .inUse {
                        let useGit = item.category == .worktree && item.safety == .safe
                        let permanentDelete = item.category == .projectBuild || item.category == .globalCache
                        let actionID = "cleanOne:\(item.id)"
                        let detailText: String = {
                            if useGit { return "Removes clean, merged worktree via Git." }
                            if permanentDelete { return "Permanently deletes cache and frees space immediately; can be rebuilt or reinstalled." }
                            if item.category == .worktree { return "Moves worktree to Trash (recoverable without pruning Git metadata)." }
                            return "Large model cache — moves to Trash; re-downloading may take time."
                        }()
                        InlineActionButton(
                            model: model,
                            id: actionID,
                            label: useGit ? "Remove via Git" : (permanentDelete ? "Delete" : "Move to Trash"),
                            confirmLabel: useGit ? "Confirm Remove" : (permanentDelete ? "Confirm Delete" : "Confirm Trash"),
                            busyLabel: useGit ? "Removing…" : (permanentDelete ? "Deleting…" : "Moving…"),
                            title: useGit ? "Remove \(item.name)?" : (permanentDelete ? "Delete \(item.name)?" : "Move \(item.name) to Trash?"),
                            detail: detailText,
                            destructive: useGit || permanentDelete || item.category == .worktree,
                            translucent: useGit || permanentDelete || item.category == .worktree
                        ) { model.cleanSingleClutterItem(item, actionID: actionID) }
                    }
                }
                .padding(.top, 2).padding(.bottom, 5)
            }
        }
    }
}

/// Scan progress, or when the folders were last measured.
struct ScanProgress: View {
    @ObservedObject var store: StorageStore
    var body: some View {
        HStack(spacing: 5) {
            if store.scanning {
                ProgressView().controlSize(.mini)
                Text("Measuring \(store.breakdown?.doneCount ?? 0) of \(store.breakdown?.scannableCount ?? 0)")
            } else if let b = store.breakdown, b.isComplete {
                Text("Measured \(ago(b.scannedAt))")
            }
        }
        .monospacedDigit()
    }

    private func ago(_ d: Date) -> String {
        let s = Date().timeIntervalSince(d)
        if s < 60 { return "just now" }
        let m = Int(s / 60)
        return m == 1 ? "1 min ago" : "\(m) min ago"
    }
}

struct CategoryRow: View {
    @ObservedObject var model: PanelModel
    let category: StorageCategory

    private var isOpen: Bool { model.expanded.contains("storage:" + category.name) }
    private var expandable: Bool { category.status == .done && !category.top.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                guard expandable else { return }
                let id = "storage:" + category.name
                if isOpen { model.expanded.remove(id) } else { model.expanded.insert(id) }
            } label: {
                HStack(spacing: 6) {
                    Text(category.name).font(Typo.mediumBold)
                        .foregroundStyle(category.status == .waiting || category.status == .skipped ? .secondary : .primary)
                    if category.partial && category.status == .done {
                        Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(Palette.faint)
                            .help("Some folders here could not be read")
                    }
                    Spacer()
                    value
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Palette.faint)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .opacity(expandable ? 1 : 0)
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .accessibilityElement(children: .combine)
            .accessibilityValue(accessibilityValue)
            if isOpen {
                ForEach(category.top) { f in
                    HStack {
                        Text((f.path as NSString).lastPathComponent).lineLimit(1)
                        Spacer()
                        Text(Format.bytes(f.bytes, base: .decimal)).monospacedDigit()
                        Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)]) } label: {
                            Image(systemName: "magnifyingglass")
                        }
                        .buttonStyle(.plain).help("Reveal in Finder").accessibilityLabel("Reveal \((f.path as NSString).lastPathComponent) in Finder")
                    }
                    .font(Typo.small).foregroundStyle(.secondary).padding(.leading, 12).padding(.bottom, 4)
                }
            }
        }
    }

    @ViewBuilder private var value: some View {
        switch category.status {
        case .waiting:
            Text("—").font(Typo.small).foregroundStyle(.tertiary)
        case .scanning:
            Text(Format.bytes(category.bytes, base: .decimal) + "…").font(Typo.medium).foregroundStyle(.secondary).monospacedDigit()
        case .skipped:
            Button("Scan") { model.storage.allow(category.name, busy: model.snapshot.band != .calm) }
                .buttonStyle(PillButton())
                .help("macOS will ask once for permission to read this folder")
        case .done:
            if category.bytes == 0 && category.partial {
                Text("Not readable").font(Typo.small).foregroundStyle(.secondary)
            } else {
                Text(Format.bytes(category.bytes, base: .decimal)).font(Typo.medium).monospacedDigit()
            }
        }
    }

    private var accessibilityValue: String {
        switch category.status {
        case .waiting: return "waiting"
        case .scanning: return "measuring, \(Format.bytes(category.bytes, base: .decimal)) so far"
        case .skipped: return "not scanned, private folder. Choose Scan to include it"
        case .done: return Format.bytes(category.bytes, base: .decimal) + (category.partial ? ", partial" : "")
        }
    }
}
