import SwiftUI
import VitalCore

/// CPU, Memory, Storage, Heat, and (adaptively) Agents: one number each. The tiles are also the selector for the list below.
struct VitalTiles: View {
    @ObservedObject var model: PanelModel
    @Namespace private var tileSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let tabs = model.visibleTabs
        let compact = tabs.count >= 5
        let gap: CGFloat = compact ? 3 : 4
        // Fix each button's geometry, rather than relying on its label's ideal size.
        // Values must never resize the selector when load, warnings or the selected tab change.
        GeometryReader { geometry in
            let totalGaps = gap * CGFloat(max(0, tabs.count - 1))
            let width = max(0, (geometry.size.width - totalGaps) / CGFloat(max(1, tabs.count)))
            HStack(spacing: gap) {
                ForEach(tabs) { tab in tile(tab, width: width, compact: compact) }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: model.tab)
        }
        .frame(height: 68)
    }

    private func tile(_ tab: PanelTab, width: CGFloat, compact: Bool) -> some View {
        let r = reading(tab)
        let selected = model.tab == tab && !model.overview
        let hPad: CGFloat = compact ? 6 : 9
        let numFont: Font = compact
            ? Font.system(size: 16.5, weight: .semibold, design: .rounded)
            : (tab == .heat && r.fraction == nil ? Typo.mediumBold : Typo.number)
        return Button { model.select(tab) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(tab.rawValue)
                    .font(compact ? Font.system(size: 10) : Typo.small)
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1).frame(height: 14, alignment: .leading)
                Text(r.value).font(numFont).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .frame(height: 24, alignment: .leading)
                    .foregroundStyle(r.fraction == nil && tab != .agents ? .secondary : .primary)
                if tab == .agents {
                    HStack(spacing: 2) {
                        ForEach(0..<min(max(model.agents.count, 1), 5), id: \.self) { _ in
                            Capsule().fill(model.leftovers.isEmpty
                                           ? Color.primary.opacity(model.agents.isEmpty ? 0.12 : 0.42)
                                           : Palette.orange)
                        }
                    }
                    .frame(height: 3)
                    .padding(.top, 2)
                } else {
                    Meter(fraction: r.fraction, level: r.level).padding(.top, 2)
                }
            }
            .frame(width: max(0, width - hPad * 2), alignment: .leading)
            .padding(.horizontal, hPad).padding(.vertical, 8)
            .frame(width: width, height: 68, alignment: .topLeading)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.09))
                        .matchedGeometryEffect(id: "selectedTile", in: tileSelection)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(tab.rawValue), \(r.spoken)")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Shows what is using the most \(tab == .heat ? "power" : tab.rawValue.lowercased())")
    }

    fileprivate struct Reading { var value: String; var fraction: Double?; var level: HealthLevel; var spoken: String }

    private func reading(_ tab: PanelTab) -> Reading {
        let s = model.snapshot
        let missing = s.date == .distantPast ? "…" : "n/a"
        switch tab {
        case .cpu:
            guard let c = s.cpu else { return Reading(value: missing, level: .good, spoken: "unavailable") }
            return Reading(value: Format.percent(c.total), fraction: c.total, level: Health.cpu(c.total),
                           spoken: "\(Format.percent(c.total)) in use")
        case .memory:
            guard let m = s.memory else { return Reading(value: missing, level: .good, spoken: "unavailable") }
            return Reading(value: Format.percent(m.usedFraction), fraction: m.usedFraction, level: Health.memory(m.pressure),
                           spoken: "\(Format.percent(m.usedFraction)) in use")
        case .storage:
            guard let st = model.storage.capacity ?? s.storage else { return Reading(value: missing, level: .good, spoken: "unavailable") }
            return Reading(value: Format.percent(st.usedFraction), fraction: st.usedFraction, level: Health.storage(usedFraction: st.usedFraction),
                           spoken: "\(Format.percent(st.usedFraction)) full")
        case .heat:
            let level = Health.heat(s.thermal.state)
            guard let c = s.thermal.hottestCelsius else {
                // No temperature sensor: show macOS's own word instead of a number.
                return Reading(value: s.date == .distantPast ? "…" : Self.word(s.thermal.state), level: level, spoken: Self.word(s.thermal.state))
            }
            return Reading(value: "\(Int(c.rounded()))°", fraction: ThermalMath.scaleFraction(celsius: c), level: level,
                           spoken: "\(Int(c.rounded())) degrees Celsius")
        case .agents:
            let count = s.agents.count
            let left = s.leftovers.count
            let spoken = left > 0 ? "\(count) active, \(left) leftover" : "\(count) active"
            return Reading(value: "\(count)", level: left > 0 ? .warning : .good, spoken: spoken)
        }
    }

    static func word(_ s: ThermalState) -> String {
        switch s { case .nominal: return "Normal"; case .fair: return "Warm"; case .serious: return "Hot"; case .critical: return "Critical" }
    }
}

private extension VitalTiles.Reading {
    init(value: String, level: HealthLevel, spoken: String) { self.init(value: value, fraction: nil, level: level, spoken: spoken) }
}
