import SwiftUI

/// Progressive blur for rows that scroll into the soft edges of a scrolling
/// surface — the sidebar's top/bottom and the whisper list.
/// It replaces the gradients that used to fade content out there.
///
/// Use `scrollEdgeBlurContainer` on the scroll view (or `List`) and
/// `scrollEdgeBlur` on each row: every row's live frame is read through
/// `visualEffect` and blurred by `ScrollEdgeBlurSpec`.

/// Where and how strongly content is blurred near the viewport's edges.
nonisolated struct ScrollEdgeBlurSpec: Equatable, Sendable {
    /// Length of the blur ramp at the top / bottom of the viewport, in points.
    var topZone: CGFloat
    var bottomZone: CGFloat
    /// Blur radius at the very edge of the viewport.
    var maxRadius: CGFloat
    /// Opacity at the very edge of the viewport.
    var minOpacity: CGFloat
    /// How far the bottom ramp *starts* above the viewport's bottom edge. A floating composer covers that much of
    /// the scroll view, and the ramp must begin at the composer's top edge
    /// while being (much) shorter than the composer itself. `nil` = the ramp
    /// starts one `bottomZone` above the edge.
    var bottomLead: CGFloat?
    /// Shapes the onset: 1 is a plain smoothstep, larger values keep rows
    /// sharper for longer and build the blur up more gradually near the edge.
    var onsetPower: CGFloat

    init(topZone: CGFloat, bottomZone: CGFloat, maxRadius: CGFloat, minOpacity: CGFloat = 0.08, bottomLead: CGFloat? = nil, onsetPower: CGFloat = 1) {
        self.topZone = topZone
        self.bottomZone = bottomZone
        self.maxRadius = maxRadius
        self.minOpacity = minOpacity
        self.bottomLead = bottomLead
        self.onsetPower = onsetPower
    }

    /// The look shared by the chat and the whisper list: a short ramp at the
    /// very top edge of the pane (rows stay sharp while they pass behind the
    /// floating header bubble) and a short one at the composer's top edge,
    /// with a small blur radius. `bottomInset` is the height of whatever floats over the
    /// bottom of the list.
    static func pane(bottomInset: CGFloat) -> ScrollEdgeBlurSpec {
        let lead = max(0, bottomInset)
        return ScrollEdgeBlurSpec(
            topZone: 56,
            bottomZone: min(36, lead),
            maxRadius: 5,
            bottomLead: lead,
            onsetPower: 1.8
        )
    }

    /// No blur anywhere.
    static let off = ScrollEdgeBlurSpec(topZone: 0, bottomZone: 0, maxRadius: 0)

    var isActive: Bool { maxRadius > 0 }

    /// 0 outside the zones, rising smoothly to 1 at the viewport edge.
    /// `midY` is the row's vertical centre measured from the viewport's top.
    func amount(midY: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        var depth: CGFloat = 0
        if topZone > 0 {
            depth = max(depth, (topZone - midY) / topZone)
        }
        // An unmeasured viewport (height 0) must not blur everything.
        if bottomZone > 0, viewportHeight > 0 {
            let start = viewportHeight - (bottomLead ?? bottomZone)
            depth = max(depth, (midY - start) / bottomZone)
        }
        let t = min(1, max(0, depth))
        let eased = t * t * (3 - 2 * t)
        return onsetPower == 1 ? eased : pow(eased, onsetPower)
    }

    /// Both are rounded (0.5 pt / 2 %) so a scroll doesn't republish values
    /// that are visually identical.
    func radius(for amount: CGFloat) -> CGFloat {
        (maxRadius * amount * 4).rounded() / 4
    }

    func opacity(for amount: CGFloat) -> CGFloat {
        ((1 - (1 - minOpacity) * amount) * 50).rounded() / 50
    }
}

// MARK: - SwiftUI scroll containers

/// What rows inside a `scrollEdgeBlurContainer` need to know.
nonisolated struct ScrollEdgeBlurContext: Equatable, Sendable {
    var spec: ScrollEdgeBlurSpec
    /// The container's frame in window coordinates. Rows are compared with
    /// it in the same (window) space, which — unlike a named coordinate
    /// space — can't disagree about where the container's top edge is.
    var viewportMinY: CGFloat
    var viewportHeight: CGFloat
}

private struct ScrollEdgeBlurContextKey: EnvironmentKey {
    static let defaultValue = ScrollEdgeBlurContext(spec: .off, viewportMinY: 0, viewportHeight: 0)
}

extension EnvironmentValues {
    var scrollEdgeBlur: ScrollEdgeBlurContext {
        get { self[ScrollEdgeBlurContextKey.self] }
        set { self[ScrollEdgeBlurContextKey.self] = newValue }
    }
}

/// Measures the scroller's frame and hands it, with the spec, to the rows
/// below through the environment. The measurement lives here, so a window
/// resize re-evaluates this modifier and the rows' effects — not the host.
private struct ScrollEdgeBlurContainer: ViewModifier {
    var spec: ScrollEdgeBlurSpec
    /// Points above the measured frame that still belong to the viewport:
    /// a scroller whose top is shortened by a `safeAreaInset` (the sidebar's
    /// titlebar area) reports a frame that starts below it, but its rows
    /// scroll up to the real top edge of the window.
    var topExtension: CGFloat
    /// The same at the bottom: a scroller whose bottom is shortened by a
    /// `safeAreaInset` (the sidebar's compose-button panel) still has rows
    /// scrolling to the real bottom edge behind it.
    var bottomExtension: CGFloat
    @State private var frame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { newFrame in
                frame = newFrame
            }
            .environment(
                \.scrollEdgeBlur,
                ScrollEdgeBlurContext(
                    spec: spec,
                    viewportMinY: frame.minY - topExtension,
                    viewportHeight: frame.height + topExtension + bottomExtension
                )
            )
    }
}

/// Blurs and dims one row by its live position inside the container.
/// Outside a container the context is `.off` and this changes nothing.
private struct ScrollEdgeBlurRow: ViewModifier {
    @Environment(\.scrollEdgeBlur) private var context

    @ViewBuilder
    func body(content: Content) -> some View {
        // A plain value, so the `@Sendable` effect closure captures no view state.
        let edge = context
        if edge.spec.isActive {
            content.visualEffect { effect, proxy in
                let midY = proxy.frame(in: .global).midY - edge.viewportMinY
                let amount = edge.spec.amount(midY: midY, viewportHeight: edge.viewportHeight)
                return effect
                    .blur(radius: edge.spec.radius(for: amount))
                    .opacity(edge.spec.opacity(for: amount))
            }
        } else {
            content
        }
    }
}

extension View {
    /// Put on the scroll view (or `List`) whose rows should blur at its edges.
    func scrollEdgeBlurContainer(_ spec: ScrollEdgeBlurSpec, topExtension: CGFloat = 0, bottomExtension: CGFloat = 0) -> some View {
        modifier(ScrollEdgeBlurContainer(spec: spec, topExtension: topExtension, bottomExtension: bottomExtension))
    }

    /// Put on every row (and header) inside a `scrollEdgeBlurContainer`.
    func scrollEdgeBlur() -> some View {
        modifier(ScrollEdgeBlurRow())
    }

    /// For content that is positioned by hand rather than being a row, such
    /// as the sidebar's selection pill: applies the amount the caller worked
    /// out with `ScrollEdgeBlurSpec.amount`.
    func scrollEdgeBlur(amount: CGFloat, spec: ScrollEdgeBlurSpec) -> some View {
        blur(radius: spec.radius(for: amount))
            .opacity(spec.opacity(for: amount))
    }
}
