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

/// The apps using the most of the selected vital (folders, for Storage).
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

/// Active coding agents, local AI runtimes, standalone MCP servers, and any Vital-paused workers.
struct AgentsBreakdownView: View {
    @ObservedObject var model: PanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.pausedEntries.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Paused by Vital").font(Typo.smallBold).foregroundStyle(Palette.orange)
                    ForEach(model.pausedEntries) { entry in
                        HStack {
                            Text(entry.name).font(Typo.small)
                            Spacer()
                            Button("Resume") { model.resumeWorker(entry.key, name: entry.name) }
                                .buttonStyle(PillButton())
                        }
                    }
                }
                .card()
            }

            SectionLabel(title: "Agents & local AI") {
                Text("\(model.agents.count) active" + (model.leftovers.isEmpty ? "" : " · \(model.leftovers.count) leftover"))
            }

            VStack(spacing: 0) {
                if model.agents.isEmpty && model.leftovers.isEmpty {
                    Text("No active coding agents or local AI runtimes detected.")
                        .font(Typo.small).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }
                ForEach(model.agents) { tree in AgentTreeRow(model: model, tree: tree) }
                if !model.leftovers.isEmpty {
                    if !model.agents.isEmpty { Divider().opacity(0.35).padding(.vertical, 3) }
                    LeftoversRow(model: model, trees: model.leftovers)
                }
            }
            .card()
        }
    }
}

struct AgentTreeRow: View {
    @ObservedObject var model: PanelModel
    let tree: AgentTree

    private var rowID: String { "agent:\(tree.root.pid):\(tree.root.start)" }
    private var isOpen: Bool { model.expanded.contains(rowID) }

    private var metaText: String {
        var parts: [String] = []
        if let repo = tree.repoName { parts.append(repo) }
        if let host = tree.hostName { parts.append("via \(host)") }
        if !tree.ports.isEmpty { parts.append(tree.ports.prefix(2).map { ":\($0)" }.joined(separator: " ")) }
        if parts.isEmpty && tree.members.count > 1 { parts.append("\(tree.members.count) procs") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                model.cancelConfirm()
                if isOpen {
                    model.expanded.remove(rowID)
                } else {
                    model.expanded.insert(rowID)
                    if tree.kind == .localAI && tree.name == "Ollama" {
                        model.refreshOllamaModels()
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    if let rootPath = tree.members.first?.path, let bundle = Grouping.bundlePath(of: rootPath) {
                        Image(nsImage: model.icon(forBundle: bundle))
                            .resizable().frame(width: 20, height: 20)
                    } else {
                        Image(systemName: tree.kind == .localAI ? "cpu" : (tree.kind == .mcpServer ? "powerplug" : "sparkles"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(tree.kind == .localAI ? Palette.blue : Color.primary.opacity(0.75))
                            .frame(width: 20, height: 20)
                            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.08)))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(tree.name).font(Typo.mediumBold).lineLimit(1)
                        if !metaText.isEmpty {
                            Text(metaText).font(Typo.small).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 6)
                    Text(Format.bytes(tree.footprintBytes, base: .binary)).font(Typo.medium).monospacedDigit().fixedSize()
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Palette.faint).rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .hoverRow()

            if isOpen {
                let sortedMembers = tree.members.sorted { $0.footprintBytes > $1.footprintBytes }
                VStack(alignment: .leading, spacing: 4) {
                    if tree.kind == .localAI && tree.name == "Ollama" && !model.ollamaModels.isEmpty {
                        ForEach(model.ollamaModels) { om in
                            let uid = "unloadOllama:\(om.name)"
                            HStack(spacing: 6) {
                                Image(systemName: "cube.fill").font(.system(size: 9)).foregroundStyle(Palette.blue)
                                Text(om.name).lineLimit(1).foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                if om.sizeVRAMBytes > 0 {
                                    Text(Format.bytes(om.sizeVRAMBytes, base: .binary)).monospacedDigit()
                                }
                                Button(model.busyIDs.contains(uid) ? "Unloading…" : "Unload") {
                                    model.unloadOllamaModel(om, actionID: uid)
                                }
                                .buttonStyle(PillButton())
                                .disabled(model.busyIDs.contains(uid))
                            }
                        }
                        Divider().opacity(0.3).padding(.vertical, 2)
                    }
                    ForEach(sortedMembers.prefix(6)) { m in
                        HStack(spacing: 6) {
                            Text(m.scriptHint ?? m.name).lineLimit(1).foregroundStyle(.primary)
                            if m.cpuCores >= 0.25 {
                                Text("\(Int((m.cpuCores * 100).rounded()))%").font(.system(size: 10)).foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 4)
                            Text(Format.bytes(m.footprintBytes, base: .binary)).monospacedDigit()
                            // Demoted Pause: only offer on child worker processes (never on the root agent itself).
                            if m.key != tree.root && m.cpuCores >= 0.25 && Grouping.bundlePath(of: m.path) == nil && !Protection.isProtected(pid: m.pid, name: m.name) {
                                if model.pauseRegistry.contains(m.key) {
                                    Button("Resume") { model.resumeWorker(m.key, name: m.name) }.buttonStyle(PillButton())
                                } else {
                                    Button("Pause") { model.pauseWorker(m) }.buttonStyle(PillButton())
                                }
                            }
                        }
                    }
                    if sortedMembers.count > 6 {
                        Text("+ \(sortedMembers.count - 6) more").foregroundStyle(.tertiary)
                    }
                    if tree.isKeepingAwake {
                        Label("Keeping your Mac awake", systemImage: "moon.zzz.fill").foregroundStyle(Palette.orange)
                    }
                    if !tree.isProtected {
                        let stopID = "stopAgent:\(rowID)"
                        let needsForce = model.stubbornIDs.contains(stopID)
                        let hostedSessions = tree.kind == .agentHost ? model.agents.filter { $0.hostName == tree.name } : []
                        let stopDetail: String = {
                            var s = "Stops \(tree.members.count) process\(tree.members.count == 1 ? "" : "es") using \(Format.bytes(tree.footprintBytes, base: .binary))."
                            if !hostedSessions.isEmpty {
                                let names = Array(Set(hostedSessions.map(\.name))).sorted().joined(separator: ", ")
                                s += " May also close \(hostedSessions.count) hosted session\(hostedSessions.count == 1 ? "" : "s") (\(names))."
                            }
                            return s
                        }()
                        HStack {
                            Spacer()
                            InlineActionButton(
                                model: model,
                                id: stopID,
                                label: needsForce ? "Force Quit" : "Stop",
                                confirmLabel: needsForce ? "Confirm Force" : "Confirm Stop",
                                busyLabel: needsForce ? "Forcing…" : "Stopping…",
                                title: needsForce ? "Force quit \(tree.name)?" : "Stop \(tree.name)?",
                                detail: needsForce ? "Immediately terminates \(tree.members.count) process\(tree.members.count == 1 ? "" : "es"). Unsaved work will be lost." : stopDetail,
                                destructive: true,
                                translucent: !needsForce
                            ) { model.stopAgentTree(tree, force: needsForce, actionID: stopID) }
                        }
                        .padding(.top, 3)
                    }
                }
                .font(Typo.small).foregroundStyle(.secondary)
                .padding(.leading, 30).padding(.bottom, 8)
            }
        }
    }
}

/// Collapsed-by-default leftover background processes row on the Memory tab.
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

/// Clean two-line clutter row (zero wrapping on sizes) that expands on click to reveal Finder + Trash/Remove actions.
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
