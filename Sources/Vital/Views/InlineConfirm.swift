import AppKit
import SwiftUI

/// Collects the bounds anchor of the currently armed inline-confirmation button so `PanelView`
/// can float a callout in its root overlay without ScrollView clipping or layout shift.
struct ConfirmAnchorKey: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct InlineConfirmState: Identifiable {
    let id: String
    let title: String
    let detail: String
    let confirmLabel: String
    let destructive: Bool
    let onConfirm: @MainActor () -> Void
}

/// Same-spot morphing action pill: first click arms confirmation at the exact same coordinates
/// (disabled for `NSEvent.doubleClickInterval` to prevent accidental double-click destruction),
/// while a floating callout explains the consequence above/below without shifting any rows.
struct InlineActionButton: View {
    @ObservedObject var model: PanelModel
    let id: String
    let label: String
    let confirmLabel: String
    var busyLabel: String = "Quitting…"
    let title: String
    let detail: String
    var destructive: Bool = false
    var translucent: Bool = false
    var onConfirm: @MainActor () -> Void

    private var isArmed: Bool { model.inlineConfirm?.id == id }
    private var isBusy: Bool { model.busyIDs.contains(id) }

    var body: some View {
        HStack(spacing: 5) {
            if isBusy {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                    Text(busyLabel).font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .accessibilityLabel(busyLabel)
            } else if isArmed {
                Button { model.cancelConfirm() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.primary.opacity(0.12)))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel \(label)")

                Button(confirmLabel) { model.executeConfirm() }
                    .buttonStyle(PillButton(destructive: true))
                    .disabled(!model.inlineConfirmReady)
                    .opacity(model.inlineConfirmReady ? 1 : 0.55)
                    .anchorPreference(key: ConfirmAnchorKey.self, value: .bounds) { [id: $0] }
                    .accessibilityLabel("\(confirmLabel). \(title) \(detail)")
                    .onDisappear { if isArmed { model.cancelConfirm() } }
            } else {
                Button(label) {
                    model.armConfirm(InlineConfirmState(
                        id: id, title: title, detail: detail,
                        confirmLabel: confirmLabel, destructive: destructive,
                        onConfirm: onConfirm
                    ))
                }
                .buttonStyle(PillButton(destructive: destructive, translucent: translucent))
                .lineLimit(1)
            }
        }
    }
}

/// Root-level floating callout anchored to whichever `InlineActionButton` is currently armed.
/// Flips below the button when near the top of the panel and clamps inside panel margins.
struct ConfirmCalloutOverlay: View {
    let confirm: InlineConfirmState
    let anchors: [String: Anchor<CGRect>]
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private static let maxWidth: CGFloat = 232
    private static let margin: CGFloat = 12
    private static let gap: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            if let anchor = anchors[confirm.id] {
                let rect = proxy[anchor]
                let showBelow = rect.minY < 84
                let w = min(Self.maxWidth, proxy.size.width - Self.margin * 2)
                let centerX = min(max(rect.midX, Self.margin + w / 2), proxy.size.width - Self.margin - w / 2)
                let y = showBelow ? (rect.maxY + Self.gap + 28) : (rect.minY - Self.gap - 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(confirm.title).font(Typo.smallBold).foregroundStyle(.primary)
                    Text(confirm.detail).font(Typo.small).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .frame(width: w, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(reduceTransparency
                              ? Color(nsColor: .windowBackgroundColor)
                              : Color(nsColor: .controlBackgroundColor).opacity(0.96))
                        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12))
                )
                .position(x: centerX, y: min(max(y, 38), proxy.size.height - 38))
                .allowsHitTesting(false)
            }
        }
    }
}
