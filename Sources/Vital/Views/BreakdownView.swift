import SwiftUI
import VitalCore

/// Small heading above a list or a details card.
struct SectionLabel<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(Typo.smallBold).foregroundStyle(.secondary)
            Spacer()
            trailing.font(Typo.small).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4)
        .padding(.top, 6)
    }
}

extension SectionLabel where Trailing == EmptyView {
    init(_ title: String) { self.title = title; self.trailing = EmptyView() }
}

/// The apps using the most of the selected vital (delegates Storage and Agents to their dedicated views).
struct BreakdownView: View {
    @ObservedObject var model: PanelModel
    static let shortCount = 6, longCount = 12

    var body: some View {
        if model.tab == .storage {
            StorageBreakdownView(model: model)
        } else if model.tab == .agents {
            AgentsBreakdownView(model: model)
        } else if !model.snapshot.hasProcessData {
            // Same height as the list it stands in for, so the panel does not jump when apps arrive.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading apps…").font(Typo.small).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity).frame(height: CGFloat(Self.shortCount) * 32).card()
            }
        } else {
            // On Heat, rows that round to 0.0 W say nothing. On Memory, hide groups whose processes are
            // already shown in LeftoversRow so leftovers are never listed twice.
            let leftoverKeys: Set<ProcessKey> = model.tab == .memory ? Set(model.leftovers.flatMap { $0.members.map(\.key) }) : []
            let all = (model.tab == .heat ? model.ranked.filter { ($0.watts ?? 0) >= 0.05 } : model.ranked)
                .filter { g in g.isAggregate || leftoverKeys.isEmpty || !g.processes.allSatisfy { leftoverKeys.contains($0.key) } }
            let apps = all.filter { !$0.isAggregate && !$0.isSystemManaged }
            let systemManaged = all.filter { !$0.isAggregate && $0.isSystemManaged }
            let groups = Array(apps.prefix(model.showAll ? Self.longCount : Self.shortCount))
            let system = model.tab == .heat ? nil : all.first { $0.isAggregate }
            VStack(alignment: .leading, spacing: 6) {
                VStack(spacing: 0) {
                    if model.tab == .memory, !model.leftovers.isEmpty {
                        LeftoversRow(model: model, trees: model.leftovers)
                        Divider().opacity(0.35).padding(.vertical, 3)
                    }
                    if groups.isEmpty && systemManaged.isEmpty {
                        Text("No app is drawing noticeable power.").font(Typo.small).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                    }
                    ForEach(groups) { g in GroupRow(model: model, group: g) }
                    if apps.count > Self.shortCount {
                        Button(model.showAll ? "Show fewer" : "Show more") {
                            model.cancelConfirm()
                            model.showAll.toggle()
                        }
                            .buttonStyle(.plain).focusEffectDisabled()
                            .font(Typo.small).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 30).padding(.vertical, 6)
                    }
                    if !systemManaged.isEmpty || (system != nil && (model.tab == .memory ? system!.footprintBytes > 0 : system!.cpuCores >= 0.005)) {
                        SystemManagedRow(model: model, managed: systemManaged, aggregate: system)
                    }
                }
                .card()
            }
        }
    }
}

struct GroupRow: View {
    @ObservedObject var model: PanelModel
    let group: AppGroup

    private var isOpen: Bool { model.expanded.contains(group.id) }
    private var hung: Bool { model.isUnresponsive(group) }
    private var expandable: Bool { !group.processes.isEmpty }
    /// "96 processes" when an app is more than one process, so one row's figure is clearly the sum of its helpers.
    private var processLabel: String? { group.isAggregate ? nil : PendingAction.processCount(group.processes.count) }

    var body: some View {
        VStack(spacing: 0) {
            Button { if expandable { model.toggle(group) } } label: {
                HStack(spacing: 10) {
                    if group.isAggregate {
                        Image(systemName: "gearshape.2").font(.system(size: 13)).frame(width: 20, height: 20).foregroundStyle(Color.primary.opacity(0.55))
                    } else {
                        Image(nsImage: model.icon(for: group)).resizable().frame(width: 20, height: 20)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(group.name).font(Typo.mediumBold).lineLimit(1).layoutPriority(1)
                                .foregroundStyle(group.isAggregate ? .secondary : .primary)
                            if model.tab == .memory, let rate = group.maxGrowthBytesPerMinute {
                                Text("+\(Format.bytes(UInt64(rate), base: .binary))/m")
                                    .font(Typo.small).foregroundStyle(Palette.orange).lineLimit(1).fixedSize()
                            } else if !group.isAggregate && group.processes.count > 1 {
                                Text("×\(group.processes.count)")
                                    .font(Typo.small).foregroundStyle(.tertiary).monospacedDigit().fixedSize()
                                    .accessibilityLabel("\(group.processes.count) processes")
                            }
                        }
                        if hung { Text("Not responding").font(Typo.small).foregroundStyle(Palette.red) }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 4)
                    Text(value).font(Typo.medium).monospacedDigit()
                        .foregroundStyle(group.isAggregate ? .secondary : .primary)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.faint).rotationEffect(.degrees(isOpen ? 90 : 0))
                        .opacity(expandable ? 1 : 0)
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .hoverRow()
            .help(group.isAggregate ? "Approximate: macOS does not let apps read these processes exactly" : "")
            .accessibilityElement(children: .combine)
            .accessibilityHint(expandable ? (isOpen ? "Hides processes" : "Shows processes and Quit") : "")

            if isOpen { expanded }
        }
    }

    private var coreCount: Int { model.snapshot.cpu?.perCore.count ?? 1 }

    private var value: String {
        let approx = group.isAggregate ? "≈ " : ""
        switch model.tab {
        case .cpu: return approx + Format.cpuShare(cores: group.cpuCores, coreCount: coreCount)
        case .memory: return approx + Format.bytes(group.footprintBytes, base: .binary)
        case .heat: return group.watts.map { String(format: "%.1f W", $0) } ?? "n/a"
        case .storage, .agents: return ""
        }
    }

    /// Process list, power-user extras for this vital, then Quit / Force Quit.
    private var expanded: some View {
        VStack(alignment: .leading, spacing: 4) {
            let kinds = ProcessKind.merge(group.processes, by: model.tab.metric)
            ForEach(kinds.prefix(6)) { k in
                HStack(spacing: 6) {
                    Text(k.name).lineLimit(1)
                    if k.count > 1 { Text("×\(k.count)").foregroundStyle(.tertiary) }
                    Spacer()
                    processValue(k)
                }
            }
            if kinds.count > 6 {
                Text("+ \(kinds.count - 6) more").foregroundStyle(.tertiary)
            }
            if model.tab == .heat {
                if group.wakeupsPerSec >= 1 {
                    Text("Wakes the CPU \(Int(group.wakeupsPerSec.rounded())) times a second").foregroundStyle(.tertiary)
                }
                if group.processes.contains(where: { model.snapshot.sleepBlockers[$0.pid] != nil }) {
                    Label("Keeping your Mac awake", systemImage: "moon.zzz.fill").foregroundStyle(Palette.orange)
                }
            }
            actionBar.padding(.top, 4)
        }
        .font(Typo.small).foregroundStyle(.secondary)
        .padding(.leading, 30).padding(.bottom, 8)
    }

    @ViewBuilder private func processValue(_ k: ProcessKind) -> some View {
        switch model.tab {
        case .cpu:
            Text(Format.cpuShare(cores: k.cpuCores, coreCount: coreCount)).monospacedDigit()
                .help("\(Format.ofOneCore(k.cpuCores)), as Activity Monitor shows it")
        case .memory: Text(Format.bytes(k.footprintBytes, base: .binary)).monospacedDigit()
        case .heat: Text(k.watts.map { String(format: "%.1f W", $0) } ?? "n/a").monospacedDigit()
        case .storage, .agents: EmptyView()
        }
    }

    @ViewBuilder private var actionBar: some View {
        if group.isAggregate {
            EmptyView()
        } else if group.isProtected {
            Label("Protected: Vital will not quit this", systemImage: "lock.fill")
        } else {
            let countNote = PendingAction.processCount(group.processes.count).map { "\($0) will close. " } ?? ""
            let quitArmed = model.inlineConfirm?.id == "quit:\(group.id)"
            let forceArmed = model.inlineConfirm?.id == "force:\(group.id)"
            HStack(spacing: 8) {
                Spacer()
                InlineActionButton(
                    model: model,
                    id: "quit:\(group.id)",
                    label: "Quit",
                    confirmLabel: "Confirm",
                    busyLabel: "Quitting…",
                    title: "Quit \(group.name)?",
                    detail: countNote + "The app can ask you to save first.",
                    destructive: false
                ) { model.quitGroup(group, force: false, actionID: "quit:\(group.id)") }
                .opacity(forceArmed ? 0 : 1)
                .disabled(forceArmed)

                InlineActionButton(
                    model: model,
                    id: "force:\(group.id)",
                    label: "Force Quit",
                    confirmLabel: "Confirm Force",
                    busyLabel: "Stopping…",
                    title: "Force Quit \(group.name)?",
                    detail: countNote + "Unsaved work will be lost.",
                    destructive: true
                ) { model.quitGroup(group, force: true, actionID: "force:\(group.id)") }
                .opacity(quitArmed ? 0 : 1)
                .disabled(quitArmed)
            }
        }
    }
}

/// Collapsed-by-default leftover background processes row on the Memory and Agents tabs.
struct LeftoversRow: View {
    @ObservedObject var model: PanelModel
    let trees: [LeftoverTree]

    private let rowID = "memory:leftovers"
    private var isOpen: Bool { model.expanded.contains(rowID) }
    private var totalBytes: UInt64 { trees.reduce(0) { $0 + $1.footprintBytes } }
    private var confirmed: [LeftoverTree] { trees.filter { $0.confidence == .confirmed && !$0.isProtected } }

    private var totalProcessCount: Int { trees.reduce(0) { $0 + $1.members.count } }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                model.cancelConfirm()
                if isOpen { model.expanded.remove(rowID) } else { model.expanded.insert(rowID) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.orange)
                        .frame(width: 20, height: 20)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Palette.orange.opacity(0.16)))
                    HStack(spacing: 6) {
                        Text("Leftover background").font(Typo.mediumBold).lineLimit(1)
                        Text("\(totalProcessCount) \(totalProcessCount == 1 ? "process" : "processes")")
                            .font(Typo.small).foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                    }
                    Spacer(minLength: 4)
                    Text(Format.bytes(totalBytes, base: .binary)).font(Typo.medium).monospacedDigit()
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.faint).rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .hoverRow()

            if isOpen {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(trees) { t in
                        HStack(spacing: 6) {
                            Text(t.name).lineLimit(1).foregroundStyle(.primary)
                            Text(t.confidence == .confirmed ? "detached" : "likely")
                                .font(.system(size: 10)).foregroundStyle(t.confidence == .confirmed ? Palette.orange : .secondary)
                            Spacer(minLength: 4)
                            Text(Format.bytes(t.footprintBytes, base: .binary)).monospacedDigit()
                            if !t.isProtected {
                                let lid = "leftover:\(t.root.pid):\(t.root.start)"
                                let needsForce = model.stubbornIDs.contains(lid)
                                InlineActionButton(
                                    model: model,
                                    id: lid,
                                    label: needsForce ? "Force" : "Quit",
                                    confirmLabel: needsForce ? "Confirm Force" : "Confirm",
                                    busyLabel: needsForce ? "Forcing…" : "Quitting…",
                                    title: needsForce ? "Force quit \(t.name)?" : "Quit \(t.name)?",
                                    detail: needsForce ? "Immediately kills \(t.members.count) process\(t.members.count == 1 ? "" : "es")." : (t.formerOwner.map { "Detached after \($0) exited." } ?? "Using \(Format.bytes(t.footprintBytes, base: .binary))."),
                                    destructive: true,
                                    translucent: !needsForce
                                ) { model.quitLeftovers([t], force: needsForce, actionID: lid) }
                            }
                        }
                    }
                    if confirmed.count > 1 {
                        let bytes = confirmed.reduce(UInt64(0)) { $0 + $1.footprintBytes }
                        HStack {
                            Spacer()
                            InlineActionButton(
                                model: model,
                                id: "leftover:allConfirmed",
                                label: "Quit \(confirmed.count) confirmed",
                                confirmLabel: "Confirm Quit",
                                busyLabel: "Quitting…",
                                title: "Quit \(confirmed.count) detached processes?",
                                detail: "Using \(Format.bytes(bytes, base: .binary)). Parent exit was observed.",
                                destructive: true,
                                translucent: true
                            ) { model.quitLeftovers(confirmed, actionID: "leftover:allConfirmed") }
                        }
                        .padding(.top, 2)
                    }
                }
                .font(Typo.small).foregroundStyle(.secondary)
                .padding(.leading, 30).padding(.bottom, 8)
            }
        }
    }
}

/// Expandable "macOS & System" row folding un-actionable Apple CoreServices & background daemons
/// (loginwindow, ControlCenter, Spotlight, mediaanalysisd, etc.) alongside the root/system remainder.
struct SystemManagedRow: View {
    @ObservedObject var model: PanelModel
    let managed: [AppGroup]
    let aggregate: AppGroup?

    private var rowID: String { "system:\(model.tab.rawValue)" }
    private var isOpen: Bool { model.expanded.contains(rowID) }
    private var expandable: Bool { !managed.isEmpty }
    private var coreCount: Int { model.snapshot.cpu?.perCore.count ?? 1 }

    private var totalCPU: Double {
        managed.reduce(0) { $0 + $1.cpuCores } + (aggregate?.cpuCores ?? 0)
    }
    private var totalBytes: UInt64 {
        managed.reduce(0) { $0 + $1.footprintBytes } + (aggregate?.footprintBytes ?? 0)
    }
    private var totalWatts: Double {
        managed.compactMap(\.watts).reduce(0, +)
    }

    private var formattedTotal: String {
        let approx = (aggregate != nil && ((model.tab == .memory && aggregate!.footprintBytes > 0) || (model.tab == .cpu && aggregate!.cpuCores >= 0.005))) ? "≈ " : ""
        switch model.tab {
        case .cpu: return approx + Format.cpuShare(cores: totalCPU, coreCount: coreCount)
        case .memory: return approx + Format.bytes(totalBytes, base: .binary)
        case .heat: return String(format: "%.1f W", totalWatts)
        case .storage, .agents: return ""
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                guard expandable else { return }
                model.cancelConfirm()
                if isOpen { model.expanded.remove(rowID) } else { model.expanded.insert(rowID) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape.2")
                        .font(.system(size: 13)).frame(width: 20, height: 20)
                        .foregroundStyle(Color.primary.opacity(0.55))
                    HStack(spacing: 5) {
                        Text("macOS & System").font(Typo.mediumBold).foregroundStyle(.secondary).lineLimit(1)
                        if managed.count > 1 {
                            Text("×\(managed.count)").font(Typo.small).foregroundStyle(.tertiary).monospacedDigit()
                        }
                    }
                    Spacer(minLength: 4)
                    Text(formattedTotal).font(Typo.medium).monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.faint).rotationEffect(.degrees(isOpen ? 90 : 0))
                        .opacity(expandable ? 1 : 0)
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .hoverRow()

            if isOpen {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(managed.prefix(6)) { g in
                        HStack(spacing: 6) {
                            Text(g.name).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(valueText(g)).monospacedDigit()
                        }
                    }
                    if managed.count > 6 {
                        Text("+ \(managed.count - 6) more").foregroundStyle(.tertiary)
                    }
                    if let agg = aggregate, (model.tab == .memory ? agg.footprintBytes > 0 : agg.cpuCores >= 0.005) {
                        HStack(spacing: 6) {
                            Text("Other system").lineLimit(1).foregroundStyle(.tertiary)
                            Spacer(minLength: 4)
                            Text(model.tab == .memory
                                 ? "≈ \(Format.bytes(agg.footprintBytes, base: .binary))"
                                 : "≈ \(Format.cpuShare(cores: agg.cpuCores, coreCount: coreCount))")
                            .monospacedDigit().foregroundStyle(.tertiary)
                        }
                    }
                    Label("Managed by macOS", systemImage: "lock.fill")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                        .padding(.top, 2)
                }
                .font(Typo.small).foregroundStyle(.secondary)
                .padding(.leading, 30).padding(.bottom, 8)
            }
        }
    }

    private func valueText(_ g: AppGroup) -> String {
        switch model.tab {
        case .cpu: return Format.cpuShare(cores: g.cpuCores, coreCount: coreCount)
        case .memory: return Format.bytes(g.footprintBytes, base: .binary)
        case .heat: return g.watts.map { String(format: "%.1f W", $0) } ?? "n/a"
        case .storage, .agents: return ""
        }
    }
}

struct PillButton: ButtonStyle {
    var destructive = false
    var prominent = false
    var translucent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(Capsule().fill(destructive ? Palette.red.opacity(translucent ? 0.14 : 0.75) : (prominent ? Palette.blue : Color.primary.opacity(0.14))))
            .foregroundStyle(destructive && translucent ? Palette.red : (destructive || prominent ? Color.white : Color.primary))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Processes of one app merged by name ("Browser Helper (Renderer) ×24"), largest first.
struct ProcessKind: Identifiable {
    var name: String
    var count: Int
    var cpuCores: Double
    var footprintBytes: UInt64
    var watts: Double?
    var id: String { name }

    static func merge(_ rows: [ProcessRow], by metric: RankMetric) -> [ProcessKind] {
        var byName: [String: ProcessKind] = [:]
        var order: [String] = []
        for r in rows {
            if var k = byName[r.name] {
                k.count += 1; k.cpuCores += r.cpuCores; k.footprintBytes += r.footprintBytes
                if let w = r.watts { k.watts = (k.watts ?? 0) + w }
                byName[r.name] = k
            } else {
                byName[r.name] = ProcessKind(name: r.name, count: 1, cpuCores: r.cpuCores, footprintBytes: r.footprintBytes, watts: r.watts)
                order.append(r.name)
            }
        }
        func value(_ k: ProcessKind) -> Double {
            switch metric {
            case .memory: return Double(k.footprintBytes)
            case .power: return k.watts ?? 0
            default: return k.cpuCores
            }
        }
        return order.compactMap { byName[$0] }.sorted { value($0) > value($1) }
    }
}
