import SwiftUI
import VitalCore

/// Adaptive Agents tab: paused workers, active coding agents, host IDEs, local AI runtimes (with 1-click model unload),
/// standalone MCP servers, and detached leftover background helpers.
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
                Text("\(model.agents.count) detected" + (model.leftovers.isEmpty ? "" : " · \(model.leftovers.count) leftover"))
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
    private var supportsModelUnload: Bool {
        tree.kind == .localAI && (tree.name == "Ollama" || tree.name == "LM Studio")
    }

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
                    if supportsModelUnload {
                        model.refreshLocalModels(for: tree.name)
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
                let loadedModels = supportsModelUnload ? (model.loadedLocalModels[tree.name] ?? []) : []
                VStack(alignment: .leading, spacing: 4) {
                    if !loadedModels.isEmpty {
                        ForEach(loadedModels) { lm in
                            let uid = "unloadLocal:\(tree.name):\(lm.name)"
                            HStack(spacing: 6) {
                                Image(systemName: "cube.fill").font(.system(size: 9)).foregroundStyle(Palette.blue)
                                Text(lm.name).lineLimit(1).truncationMode(.middle).foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                if lm.sizeVRAMBytes > 0 {
                                    Text(Format.bytes(lm.sizeVRAMBytes, base: .binary)).monospacedDigit()
                                }
                                Button(model.busyIDs.contains(uid) ? "Unloading…" : "Unload") {
                                    model.unloadLocalModel(lm, runtimeName: tree.name, actionID: uid)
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
