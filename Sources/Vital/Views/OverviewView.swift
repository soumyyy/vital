import SwiftUI
import VitalCore

/// Everything at a glance: a small graph per vital for the last five minutes, plus network and battery.
/// Tapping a card opens that vital's list of apps.
struct OverviewView: View {
    @ObservedObject var model: PanelModel
    private static let window: TimeInterval = 300, buckets = 60

    var body: some View {
        let s = model.snapshot
        let h = model.histories
        let now = s.date == .distantPast ? Date() : s.date
        let series = { (history: History, stale: Bool) -> [Double] in
            history.resampled(window: Self.window, buckets: Self.buckets, now: now, staleAfter: stale ? 6 : nil).compactMap { $0 }
        }
        let layout = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: layout, spacing: 8) {
                cpuCard(s, series(h.cpu, false))
                memoryCard(s, series(h.memory, false))
                if model.showAgentsTab {
                    storageCard(s)
                    agentsCard(s)
                } else {
                    diskCard(s, read: series(h.diskRead, true), write: series(h.diskWrite, true))
                    heatCard(s, series(h.heat, false))
                }
            }
            thinRows(s, heat: series(h.heat, false), read: series(h.diskRead, true), write: series(h.diskWrite, true),
                     down: series(h.down, true), up: series(h.up, true))
        }
    }

    // MARK: cards

    private func cpuCard(_ s: Snapshot, _ values: [Double]) -> some View {
        let level = s.cpu.map { Health.cpu($0.total) } ?? .good
        return OverviewCard(title: "CPU", value: s.cpu.map { Format.percent($0.total) } ?? "n/a", level: level,
                            caption: Text("In use"), captionSpoken: "in use", open: { model.select(.cpu) }) {
            Sparkline(values: values, color: lineColor(level), slots: Self.buckets)
        }
    }

    private func memoryCard(_ s: Snapshot, _ values: [Double]) -> some View {
        let level = s.memory.map { Health.memory($0.pressure) } ?? .good
        let caption = s.memory.map { "\(Format.bytes($0.usedBytes, base: .binary)) of \(Format.bytes($0.totalBytes, base: .binary))" } ?? ""
        return OverviewCard(title: "Memory", value: s.memory.map { Format.percent($0.usedFraction) } ?? "n/a", level: level,
                            caption: Text(caption), captionSpoken: caption, open: { model.select(.memory) }) {
            Sparkline(values: Self.ranged(values, minSpan: 0.15), color: lineColor(level), slots: Self.buckets)
        }
    }

    private func diskCard(_ s: Snapshot, read: [Double], write: [Double]) -> some View {
        let apps = s.groups.filter { !$0.isAggregate }
        let r = apps.reduce(0) { $0 + $1.diskReadBytesPerSec }, w = apps.reduce(0) { $0 + $1.diskWriteBytesPerSec }
        let top = max(1_000_000, (read + write).max() ?? 0)           // quiet disks stay flat instead of filling the graph
        return OverviewCard(title: "Disk", value: s.hasProcessData ? Format.rate(r + w) : "…", level: .good,
                            caption: Text("●").foregroundColor(Palette.blue) + Text(" \(Format.rate(r))   ") + Text("●").foregroundColor(Palette.orange) + Text(" \(Format.rate(w))"),
                            captionSpoken: "reading \(Format.rate(r)), writing \(Format.rate(w))", open: { model.select(.storage) }) {
            ZStack {
                Sparkline(values: read.map { $0 / top }, color: Palette.blue, filled: false, slots: Self.buckets)
                Sparkline(values: write.map { $0 / top }, color: Palette.orange, filled: false, slots: Self.buckets)
            }
        }
    }

    private func heatCard(_ s: Snapshot, _ values: [Double]) -> some View {
        let level = Health.heat(s.thermal.state)
        let value = s.thermal.hottestCelsius.map { "\(Int($0.rounded()))°" } ?? VitalTiles.word(s.thermal.state)
        let scaled = Self.ranged(values, minSpan: 15)
        return OverviewCard(title: "Heat", value: value, level: level,
                            caption: Text(s.thermal.hottestCelsius == nil ? "No temperature sensor" : VitalTiles.word(s.thermal.state)),
                            captionSpoken: VitalTiles.word(s.thermal.state), open: { model.select(.heat) }) {
            Sparkline(values: scaled, color: lineColor(level), slots: Self.buckets)
        }
    }

    private func storageCard(_ s: Snapshot) -> some View {
        let st = model.storage.capacity ?? s.storage
        let level = st.map { Health.storage(usedFraction: $0.usedFraction) } ?? .good
        let reclaim = model.storage.clutter?.safeBytes ?? 0
        let captionText: String = {
            guard let st else { return "" }
            if reclaim >= 100_000_000 {
                return "\(Format.bytes(st.availableBytes, base: .decimal)) free · \(Format.bytes(reclaim, base: .decimal)) clear"
            }
            return "\(Format.bytes(st.availableBytes, base: .decimal)) free"
        }()
        return OverviewCard(title: "Storage", value: st.map { Format.percent($0.usedFraction) } ?? "n/a", level: level,
                            caption: Text(captionText), captionSpoken: captionText, open: { model.select(.storage) }) {
            Meter(fraction: st?.usedFraction, level: level).frame(height: 5).padding(.bottom, 4)
        }
    }

    private func agentsCard(_ s: Snapshot) -> some View {
        let sessions = s.agents.filter { $0.kind == .codingAgent }.count
        let hosts = s.agents.filter { $0.kind == .agentHost }.count
        let runtimes = s.agents.filter { $0.kind == .localAI }.count
        let left = s.leftovers.count
        let level: HealthLevel = left > 0 ? .warning : .good
        let totalAgentBytes = s.agents.reduce(UInt64(0)) { $0 + $1.footprintBytes }
        let leftBytes = s.leftovers.reduce(UInt64(0)) { $0 + $1.footprintBytes }
        let headline: String = {
            if sessions > 0 { return "\(sessions) session\(sessions == 1 ? "" : "s")" }
            if runtimes > 0 { return "\(runtimes) runtime\(runtimes == 1 ? "" : "s")" }
            if hosts > 0 { return "\(hosts) IDE\(hosts == 1 ? "" : "s")" }
            return "\(s.agents.count) running"
        }()
        let captionText: String = {
            if left > 0 { return "\(left) leftover · \(Format.bytes(leftBytes, base: .binary))" }
            var parts: [String] = []
            if sessions > 0 && hosts > 0 { parts.append("\(hosts) IDE\(hosts == 1 ? "" : "s")") }
            if sessions > 0 && runtimes > 0 { parts.append("\(runtimes) AI") }
            parts.append("\(Format.bytes(totalAgentBytes, base: .binary)) in use")
            return parts.joined(separator: " · ")
        }()
        return OverviewCard(title: "Agents", value: headline, level: level,
                            caption: Text(captionText), captionSpoken: captionText, open: { model.select(.agents) }) {
            GeometryReader { g in
                let total = max(1, Double(totalAgentBytes + leftBytes))
                HStack(spacing: 2) {
                    ForEach(s.agents.prefix(5)) { a in
                        let frac = max(0.08, Double(a.footprintBytes) / total)
                        Capsule()
                            .fill(Color.primary.opacity(0.45))
                            .frame(width: max(4, (g.size.width - CGFloat(max(0, min(s.agents.count, 5) - 1)) * 2) * frac))
                    }
                    if left > 0 {
                        Capsule().fill(Palette.orange)
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 5)
            .padding(.bottom, 4)
        }
    }

    /// Secondary vitals: one line each.
    private func thinRows(_ s: Snapshot, heat: [Double], read: [Double], write: [Double], down: [Double], up: [Double]) -> some View {
        let st = s.storage
        let storageLevel = st.map { Health.storage(usedFraction: $0.usedFraction) } ?? .good
        let top = max(100_000, (down + up).max() ?? 0)
        let diskTop = max(1_000_000, (read + write).max() ?? 0)
        let apps = s.groups.filter { !$0.isAggregate }
        let r = apps.reduce(0) { $0 + $1.diskReadBytesPerSec }, w = apps.reduce(0) { $0 + $1.diskWriteBytesPerSec }
        return VStack(spacing: 0) {
            if model.showAgentsTab {
                let heatLevel = Health.heat(s.thermal.state)
                let heatText = s.thermal.hottestCelsius.map { "\(Int($0.rounded()))° · \(VitalTiles.word(s.thermal.state))" } ?? VitalTiles.word(s.thermal.state)
                ThinRow(title: "Heat", value: heatText, level: heatLevel, open: { model.select(.heat) }) {
                    Sparkline(values: Self.ranged(heat, minSpan: 15), color: lineColor(heatLevel), filled: false, slots: Self.buckets).frame(height: 16)
                }
            } else {
                ThinRow(title: "Storage", value: st.map { "\(Format.percent($0.usedFraction)) · \(Format.bytes($0.availableBytes, base: .decimal)) free" } ?? "n/a",
                        level: storageLevel, open: { model.select(.storage) }) {
                    Meter(fraction: st?.usedFraction, level: storageLevel).frame(height: 4)
                }
            }
            if let n = s.network {
                let netLabel = Text("↓ ").foregroundColor(Palette.blue) + Text("\(Format.rate(n.downBytesPerSec))  ")
                    + Text("↑ ").foregroundColor(Palette.orange) + Text(Format.rate(n.upBytesPerSec))
                ThinRow(title: "Network", richValue: netLabel, spokenValue: "down \(Format.rate(n.downBytesPerSec)), up \(Format.rate(n.upBytesPerSec))", level: .good, open: nil) {
                    ZStack {
                        Sparkline(values: down.map { $0 / top }, color: Palette.blue, filled: false, slots: Self.buckets)
                        Sparkline(values: up.map { $0 / top }, color: Palette.orange, filled: false, slots: Self.buckets)
                    }.frame(height: 16)
                }
            }
            if model.showAgentsTab {
                ThinRow(title: "Disk", value: s.hasProcessData ? Format.rate(r + w) : "…", level: .good, open: { model.select(.storage) }) {
                    ZStack {
                        Sparkline(values: read.map { $0 / diskTop }, color: Palette.blue, filled: false, slots: Self.buckets)
                        Sparkline(values: write.map { $0 / diskTop }, color: Palette.orange, filled: false, slots: Self.buckets)
                    }.frame(height: 16)
                }
            }
            if let b = s.battery {
                let level: HealthLevel = !b.onPower && b.percent <= 10 ? .critical : (!b.onPower && b.percent <= 20 ? .warning : .good)
                let state = b.isCharging ? "charging" : (b.onPower ? "plugged in" : (b.minutesRemaining.map { Format.duration(minutes: $0) + " left" } ?? "on battery"))
                ThinRow(title: "Battery", value: "\(b.percent)% · \(state)", level: level, open: nil) {
                    Meter(fraction: Double(b.percent) / 100, level: level).frame(height: 4)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.055)))
    }

    /// Stretches a slowly moving series over the graph's height, never by less than `minSpan`, so small changes
    /// do not look like swings.
    static func ranged(_ values: [Double], minSpan: Double) -> [Double] {
        guard let lo = values.min(), let hi = values.max() else { return values }
        let span = max(hi - lo, minSpan)
        let base = lo - (span - (hi - lo)) / 2
        return values.map { ($0 - base) / span * 0.8 + 0.1 }
    }

    private func lineColor(_ level: HealthLevel) -> Color { level == .good ? Color.primary.opacity(0.5) : Palette.color(level) }
}

/// A half-width card: name, one number, a short caption and a graph.
private struct OverviewCard<Graph: View>: View {
    let title: String
    let value: String
    let level: HealthLevel
    let caption: Text
    var captionSpoken = ""
    let open: (() -> Void)?
    @ViewBuilder var graph: Graph
    @State private var hovering = false

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 2) {
            Text(title).font(Typo.small).foregroundStyle(.secondary)
            Text(value).font(Font.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                .foregroundStyle(level == .good ? Color.primary : Palette.text(level))
            caption.font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            graph.frame(height: 22)
        }
        .frame(maxWidth: .infinity, minHeight: 92, maxHeight: 92, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.primary.opacity(hovering && open != nil ? 0.085 : 0.055)))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(value). \(captionSpoken)")
        if let open { Button(action: open) { content }.buttonStyle(.plain).focusEffectDisabled() } else { content }
    }
}

/// One line: name, a small bar or graph, and the value.
private struct ThinRow<Graph: View>: View {
    let title: String
    let richValue: Text
    let spokenValue: String
    let level: HealthLevel
    let open: (() -> Void)?
    @ViewBuilder var graph: Graph

    init(title: String, value: String, level: HealthLevel, open: (() -> Void)?, @ViewBuilder graph: () -> Graph) {
        self.title = title; self.richValue = Text(value); self.spokenValue = value
        self.level = level; self.open = open; self.graph = graph()
    }

    init(title: String, richValue: Text, spokenValue: String, level: HealthLevel, open: (() -> Void)?, @ViewBuilder graph: () -> Graph) {
        self.title = title; self.richValue = richValue; self.spokenValue = spokenValue
        self.level = level; self.open = open; self.graph = graph()
    }

    var body: some View {
        let row = HStack(spacing: 10) {
            Text(title).font(Typo.small).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            graph.frame(maxWidth: .infinity)
            richValue.font(Typo.small).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(level == .good ? Color.primary : Palette.text(level))
                .frame(minWidth: 150, alignment: .trailing).layoutPriority(1)
        }
        .frame(height: 30).contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(spokenValue)")
        if let open { Button(action: open) { row }.buttonStyle(.plain).focusEffectDisabled() } else { row }
    }
}
