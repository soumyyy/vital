import SwiftUI
import ServiceManagement
import VitalCore

struct PanelView: View {
    @ObservedObject var model: PanelModel
    @State private var contentHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    private var hasHeader: Bool { !model.showSkillSheet && (!model.overview || !model.unresponsiveGroups.isEmpty) }
    private var topInset: CGFloat { hasHeader ? 12 : 16 }
    private var bottomInset: CGFloat { max(46, footerHeight + 24) }
    private var panelHeight: CGFloat {
        if !model.overview && !model.showSkillSheet { return min(model.minHeight, model.maxHeight) }
        let chrome = headerHeight + bottomInset + topInset + (hasHeader ? 16 : 0)
        return min(model.maxHeight, max(model.floorHeight, contentHeight + chrome))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasHeader {
                VStack(spacing: 12) {
                    if !model.overview { VitalTiles(model: model) }
                    if !model.unresponsiveGroups.isEmpty { NotRespondingStrip(model: model) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in Color.clear.preference(key: PanelSizes.self, value: PanelSizes(header: g.size.height)) })
                .padding(.horizontal, 14).padding(.top, 16)
            }
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 12) {
                    if model.showSkillSheet {
                        AgentSkillSheet(model: model)
                    } else if model.overview {
                        OverviewView(model: model)
                    } else {
                        if let status = model.status { StatusLine(model: model, status: status) }
                        if model.tab == .heat && !model.snapshot.thermal.fans.isEmpty { FanCard(model: model) }
                        BreakdownView(model: model)
                        DetailsSection(model: model)
                    }
                }
                .background(GeometryReader { g in Color.clear.preference(key: PanelSizes.self, value: PanelSizes(content: g.size.height)) })
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .contentMargins(.horizontal, 14, for: .scrollContent)
            .contentMargins(.top, topInset, for: .scrollContent)
            .contentMargins(.bottom, bottomInset, for: .scrollContent)
            .modifier(ScrollFade(top: topInset, bottom: bottomInset))
            .slimIndicator(top: topInset, bottom: bottomInset, enabled: !model.overview)
            .frame(maxHeight: .infinity)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 10) {
                if let p = model.pending { ConfirmBar(model: model, pending: p) }
                else if let t = model.toast { ToastBar(text: t) }
                FloatingPill(model: model, storage: model.storage).frame(maxWidth: .infinity, alignment: .trailing)
            }
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { g in Color.clear.preference(key: PanelSizes.self, value: PanelSizes(footer: g.size.height)) })
            .padding(.horizontal, 14).padding(.bottom, 12)
        }
        .frame(width: 340, height: panelHeight)
        .onPreferenceChange(PanelSizes.self) { s in
            contentHeight = s.content
            headerHeight = s.header
            footerHeight = s.footer
            model.onHeight?(panelHeight)
        }
        .panelBackground()
        .overlayPreferenceValue(ConfirmAnchorKey.self) { anchors in
            if let confirm = model.inlineConfirm {
                ConfirmCalloutOverlay(confirm: confirm, anchors: anchors)
            }
        }
        .onChange(of: panelHeight, initial: true) { _, height in model.onHeight?(height) }
        .animation(.easeOut(duration: 0.15), value: model.pending?.id)
    }
}

/// Measure intrinsic sections independently; never derive chrome from the resized window.
struct PanelSizes: PreferenceKey, Equatable {
    var content: CGFloat = 0, header: CGFloat = 0, footer: CGFloat = 0
    static let defaultValue = PanelSizes()
    static func reduce(value: inout PanelSizes, nextValue: () -> PanelSizes) {
        let n = nextValue()
        value = PanelSizes(content: max(value.content, n.content), header: max(value.header, n.header), footer: max(value.footer, n.footer))
    }
}

/// What is wrong with the selected vital, with the one app that would fix it. Appears only when something is.
struct StatusLine: View {
    @ObservedObject var model: PanelModel
    let status: Headline

    var body: some View {
        let culprit = status.culpritID.flatMap(model.group(id:))
        let color = Palette.color(status.level)
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: status.level == .critical ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(color).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.title).font(Typo.mediumBold).fixedSize(horizontal: false, vertical: true)
                    if let d = status.detail {
                        Text(d).font(Typo.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            if let g = culprit {
                InlineActionButton(
                    model: model,
                    id: "status:\(g.id)",
                    label: "Quit \(g.name)",
                    confirmLabel: "Confirm",
                    busyLabel: "Quitting…",
                    title: "Quit \(g.name)?",
                    detail: "Asks \(g.name) to quit cleanly.",
                    destructive: false
                ) { model.quitGroup(g, force: false, actionID: "status:\(g.id)") }
                .frame(minWidth: 76, alignment: .trailing)
                .help("Quit \(g.name)")
            } else if model.tab == .memory, !model.confirmedLeftovers.isEmpty {
                let confirmed = model.confirmedLeftovers
                let bytes = confirmed.reduce(UInt64(0)) { $0 + $1.footprintBytes }
                InlineActionButton(
                    model: model,
                    id: "status:leftovers",
                    label: "Quit \(confirmed.count)",
                    confirmLabel: "Confirm",
                    busyLabel: "Quitting…",
                    title: "Quit \(confirmed.count) leftover process\(confirmed.count == 1 ? "" : "es")?",
                    detail: "Using \(Format.bytes(bytes, base: .binary)). Parent exit was observed.",
                    destructive: false
                ) { model.quitLeftovers(confirmed, actionID: "status:leftovers") }
                .frame(minWidth: 70, alignment: .trailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(color.opacity(0.10)))
        .accessibilityElement(children: .contain)
    }
}

/// Apps that have stopped responding. This is the one thing that interrupts whatever tab is open.
struct NotRespondingStrip: View {
    @ObservedObject var model: PanelModel
    var body: some View {
        let hung = model.unresponsiveGroups
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Palette.red).accessibilityHidden(true)
            Text(hung.count == 1 ? "\(hung[0].name) is not responding" : "\(hung.count) apps are not responding")
                .font(Typo.mediumBold).lineLimit(1)
            Spacer(minLength: 4)
            Button("Force Quit") { model.request(.quitAllUnresponsive, hung) }.buttonStyle(PillButton(destructive: true))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.red.opacity(0.14)))
        .accessibilityElement(children: .contain)
    }
}

struct ConfirmBar: View {
    @ObservedObject var model: PanelModel
    let pending: PendingAction
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(pending.title).font(Typo.mediumBold)
            Text(detail).font(Typo.small).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { model.cancelPending() }.buttonStyle(PillButton())
                Button(pending.kind == .quit ? "Quit" : "Force Quit") { model.confirmPending() }
                    .buttonStyle(PillButton(destructive: pending.kind != .quit))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .floatingSurface()
    }
    private var detail: String {
        let n = pending.groups.reduce(0) { $0 + $1.processes.count }
        return "\(pending.detail) Affects \(n) process\(n == 1 ? "" : "es")."
    }
}

struct ToastBar: View {
    let text: String
    var body: some View {
        Text(text).font(Typo.small).frame(maxWidth: .infinity, alignment: .leading).floatingSurface()
    }
}

/// Glass capsule at the foot of the panel: refresh and the three-dot menu.
struct FloatingPill: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var storage: StorageStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?

    var body: some View {
        HStack(spacing: 14) {
            Button { model.refresh() } label: {
                ZStack {
                    if model.isRefreshing { ProgressView().controlSize(.small).scaleEffect(0.7) }
                    else { Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium)) }
                }
                .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusEffectDisabled()
            .help(model.tab == .storage ? "Refresh and rescan storage" : "Refresh now")
            .accessibilityLabel(model.tab == .storage ? "Refresh and rescan storage" : "Refresh now")

            Button {
                if model.showSkillSheet { model.showSkillSheet = false }
                else { model.toggleOverview() }
            } label: {
                Image(systemName: (model.overview && !model.showSkillSheet) ? "square.grid.2x2.fill" : "square.grid.2x2").font(.system(size: 12, weight: .medium))
                    .frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusEffectDisabled()
            .help(model.overview ? "Back to apps" : "Overview of everything")
            .accessibilityLabel(model.overview ? "Back to apps" : "Overview")

            Menu {
                if loginStatus == .requiresApproval {
                    Button("Allow Launch at Login in Settings…") {
                        SMAppService.openSystemSettingsLoginItems()
                        model.show(toast: "Approve Vital in System Settings → Login Items.")
                    }
                } else {
                    Toggle("Launch at login", isOn: Binding(get: { loginStatus == .enabled }, set: setLaunchAtLogin))
                }
                Button("Add Agent Skill…") {
                    model.cancelConfirm()
                    model.showSkillSheet = true
                }
                Divider()
                Button("About Vital") { AboutPanel.show() }
                Button("Update Software…") { AboutPanel.show(checkNow: true) }
                Button("Quit Vital") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium)).frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Vital menu")
        }
        .foregroundStyle(Color.primary.opacity(0.8))
        .padding(.horizontal, 16).padding(.vertical, 7)
        .modifier(PillBackground(reduceTransparency: reduceTransparency))
        .onAppear { loginStatus = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
        .alert("Launch at login", isPresented: Binding(get: { loginError != nil }, set: { if !$0 { loginError = nil } })) {
            Button("OK", role: .cancel) { loginError = nil }
        } message: { Text(loginError ?? "") }
    }

    private func setLaunchAtLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        loginStatus = service.status
        if on && loginStatus == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            model.show(toast: "Approve Vital in System Settings → Login Items.")
            return
        }
        guard on != (loginStatus == .enabled) else { return }

        var failure: Error?
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch { failure = error }

        // Registration can throw even when macOS has queued the item for approval.
        loginStatus = service.status
        if on && loginStatus == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            model.show(toast: "Approve Vital in System Settings → Login Items.")
        } else if loginStatus == (on ? .enabled : .notRegistered) {
            model.show(toast: on ? "Vital will launch at login." : "Launch at login turned off.")
        } else {
            let msg = failure?.localizedDescription ?? "Check Vital in System Settings → General → Login Items."
            model.show(toast: msg)
            loginError = msg
        }
    }
}

struct PillBackground: ViewModifier {
    let reduceTransparency: Bool
    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Capsule().fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(Capsule().strokeBorder(.primary.opacity(0.15)))
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.thinMaterial, in: Capsule()).overlay(Capsule().strokeBorder(.white.opacity(0.2)))
        }
    }
}

/// Focused inline panel view for inspecting Vital's agent capabilities, linking the CLI, and installing `SKILL.md`
/// without fragile nested hover menus.
struct AgentSkillSheet: View {
    @ObservedObject var model: PanelModel
    @State private var targets: [AgentSkill.AgentTargetStatus] = []
    @State private var cliStatus: AgentSkill.CLIStatus = .missing

    private var allInstalled: Bool { !targets.isEmpty && targets.allSatisfy(\.installed) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Agent Skill").font(Typo.mediumBold)
                    Text("Give coding agents live Mac awareness").font(Typo.small).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { model.showSkillSheet = false }
                    .buttonStyle(PillButton())
            }

            VStack(alignment: .leading, spacing: 8) {
                capabilityRow("gauge.with.dots.needle.33percent", "Check RAM, swap & parallelism", "vital budget")
                capabilityRow("lock.shield", "Gate parallel builds with lock slots", "vital run -- <cmd>")
                capabilityRow("sparkles", "Inspect active agents & ports", "vital agents · ports")
                capabilityRow("internaldrive", "Audit rebuildable caches & worktrees", "vital clutter")
            }
            .card()

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(cliColor)
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(cliTitle).font(Typo.mediumBold)
                        Text(cliSubtitle).font(Typo.small).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if case .ready = cliStatus {} else {
                        Button("Install CLI") { installCLI() }
                            .buttonStyle(PillButton())
                    }
                }

                Divider().opacity(0.25)

                VStack(alignment: .leading, spacing: 5) {
                    Text("Detected agents").font(Typo.small).foregroundStyle(.secondary)
                    ForEach(targets) { t in
                        HStack(spacing: 6) {
                            Image(systemName: t.installed ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11))
                                .foregroundStyle(t.installed ? Palette.green : Palette.faint)
                            Text(t.name).font(Typo.medium)
                            Spacer()
                            Text(t.installed ? "Installed" : "Ready")
                                .font(Typo.small).foregroundStyle(.secondary)
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button("Copy SKILL.md") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(AgentSkill.markdown, forType: .string)
                        model.show(toast: "Copied SKILL.md to clipboard.")
                    }
                    .buttonStyle(PillButton())
                    Spacer()
                    Button(allInstalled ? "Update Skill" : "Install Skill") { installSkill() }
                        .buttonStyle(PillButton(prominent: true))
                }
                .padding(.top, 2)
            }
            .card()
        }
        .onAppear { reload() }
    }

    private func capabilityRow(_ icon: String, _ title: String, _ cmd: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Typo.small).foregroundStyle(.primary)
                Text(cmd).font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
    }

    private var cliColor: Color {
        switch cliStatus {
        case .ready: return Palette.green
        case .outdated, .missing: return Palette.orange
        }
    }

    private var cliTitle: String {
        switch cliStatus {
        case .ready: return "CLI ready"
        case .outdated: return "CLI outdated"
        case .missing: return "CLI not linked"
        }
    }

    private var cliSubtitle: String {
        switch cliStatus {
        case .ready(let p): return p
        case .outdated(let p): return "\(p) needs update"
        case .missing: return "Link ~/.local/bin/vital (no sudo)"
        }
    }

    private func reload() {
        targets = AgentSkill.detectedTargets()
        cliStatus = AgentSkill.checkCLIOnPath()
    }

    private func installCLI() {
        switch AgentSkill.installCLISymlink() {
        case .installed(let path, let onPath):
            reload()
            if onPath {
                model.show(toast: "Installed `vital` CLI at \(path).")
            } else {
                model.show(toast: "Linked \(path). Add ~/.local/bin to PATH to run `vital` anywhere.")
            }
        case .failed(let msg):
            model.show(toast: msg)
        }
    }

    private func installSkill() {
        let force = allInstalled
        let results = AgentSkill.install(force: force)
        reload()
        let installed = results.filter { $0.status == "installed" }
        let failed = results.filter { $0.status == "failed" }
        if !installed.isEmpty {
            let names = installed.map { $0.agentName.isEmpty ? $0.path : $0.agentName }.joined(separator: ", ")
            model.show(toast: "\(force ? "Updated" : "Installed") Vital skill for \(names).")
        } else if !failed.isEmpty {
            model.show(toast: "Could not write SKILL.md. Try Copy SKILL.md instead.")
        } else {
            model.show(toast: "Vital skill is already up to date.")
        }
    }
}
