import SwiftUI
import VitalCore

/// Panel-level background: Liquid Glass on macOS 26+, frosted material below, opaque with Reduce Transparency.
struct PanelBackground: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    static let radius: CGFloat = 26

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        if reduceTransparency {
            content.background(shape.fill(Color(nsColor: .windowBackgroundColor)))
                .overlay(shape.strokeBorder(.primary.opacity(0.15)))
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            // Below macOS 26 the frosted blur comes from an NSVisualEffectView behind this view.
            content.overlay(shape.strokeBorder(.white.opacity(0.18)))
        }
    }
}

/// An inset card on top of the panel glass. Plain translucent fill, no border: glass on glass looks muddy.
struct CardStyle: ViewModifier {
    var radius: CGFloat = 14
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Color.primary.opacity(0.055)))
    }
}

/// Three sizes only: large for the headline and tile numbers, medium for rows, small for labels.
enum Typo {
    static let large = Font.system(size: 20, weight: .semibold)
    static let number = Font.system(size: 20, weight: .semibold, design: .rounded)
    static let medium = Font.system(size: 13)
    static let mediumBold = Font.system(size: 13, weight: .medium)
    static let small = Font.system(size: 11)
    static let smallBold = Font.system(size: 11, weight: .semibold)
}

/// Soft highlight under the pointer, so rows read as tappable.
struct HoverRow: ViewModifier {
    @State private var hovering = false
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(hovering ? 0.06 : 0)).padding(.horizontal, -6))
            .onHover { hovering = $0 }
    }
}

/// Elevated surface for floating banners (ConfirmBar, ToastBar) that sit over scrolling content.
struct FloatingSurface: ViewModifier {
    var radius: CGFloat = 14
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency {
            content
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.15)))
        } else if #available(macOS 26, *) {
            content
                .padding(.horizontal, 12).padding(.vertical, 8)
                .glassEffect(.regular, in: shape)
        } else {
            content
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18)))
        }
    }
}

/// Soft vertical fade inside scroll content margins so cards glide cleanly under chrome with zero hard cuts.
struct ScrollFade: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat
    func body(content: Content) -> some View {
        content.mask {
            VStack(spacing: 0) {
                if top > 0 {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: top)
                }
                Color.black
                if bottom > 0 {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black.opacity(0.55), location: 0.45),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .top, endPoint: .bottom
                    )
                    .frame(height: min(bottom, 56))
                    if bottom > 56 {
                        Color.clear.frame(height: bottom - 56)
                    }
                }
            }
        }
    }
}

struct ThumbMetrics: Equatable {
    var y: CGFloat = 0
    var height: CGFloat = 0
}

@available(macOS 15, *)
struct SlimIndicator: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat
    @State private var m = ThumbMetrics()
    @State private var active = false
    private var always: Bool { NSScroller.preferredScrollerStyle == .legacy }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: ThumbMetrics.self) { g in
                let total = g.contentSize.height + g.contentInsets.top + g.contentInsets.bottom
                let view = g.containerSize.height
                let track = view - top - bottom
                guard total > view + 1, track > 40 else { return ThumbMetrics() }
                let h = max(28, track * view / total)
                let off = g.contentOffset.y + g.contentInsets.top
                let p = min(max(off / (total - view), 0), 1)
                return ThumbMetrics(y: top + p * (track - h), height: h)
            } action: { _, new in
                m = new
            }
            .onScrollPhaseChange { _, phase in
                let idle = phase == .idle
                withAnimation(.easeOut(duration: idle ? 0.45 : 0.1).delay(idle ? 0.6 : 0)) {
                    active = !idle
                }
            }
            .overlay(alignment: .topTrailing) {
                Capsule()
                    .fill(Color.primary.opacity(active ? 0.35 : 0.18))
                    .frame(width: 3, height: m.height)
                    .offset(x: -5, y: m.y)
                    .opacity(m.height > 0 && (active || always) ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

extension View {
    func hoverRow() -> some View { modifier(HoverRow()) }
    func panelBackground() -> some View { modifier(PanelBackground()) }
    func card(radius: CGFloat = 14) -> some View { modifier(CardStyle(radius: radius)) }
    func floatingSurface(radius: CGFloat = 14) -> some View { modifier(FloatingSurface(radius: radius)) }
    @ViewBuilder func slimIndicator(top: CGFloat, bottom: CGFloat) -> some View {
        if #available(macOS 15, *) {
            self.modifier(SlimIndicator(top: top, bottom: bottom))
        } else {
            self
        }
    }
}

enum Palette {
    static let green = Color(red: 0.19, green: 0.82, blue: 0.35)
    static let yellow = Color(red: 1.0, green: 0.80, blue: 0.04)
    static let orange = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let red = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let blue = Color(red: 0.36, green: 0.65, blue: 1.0)
    /// Chevrons and other quiet glyphs.
    static let faint = Color.primary.opacity(0.3)

    /// Status colour for a health level (icons, meters).
    static func color(_ l: HealthLevel) -> Color {
        switch l { case .good: return green; case .warning: return yellow; case .critical: return red }
    }
    /// Text in a warning colour: yellow is unreadable on a light background, so warnings use orange.
    static func text(_ l: HealthLevel) -> Color {
        switch l { case .good: return .primary; case .warning: return orange; case .critical: return red }
    }
}
