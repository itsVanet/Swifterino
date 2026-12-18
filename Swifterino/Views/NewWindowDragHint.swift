import SwiftUI
import AppKit

/// A small floating label that follows the pointer while something is dragged
/// out of the window, saying what releasing there will do ("New Window" for a
/// chat dragged out of a pane, "Leave channel" for a sidebar row). A separate
/// borderless panel, because the in-window drag ghost cannot draw outside the
/// window.
///
/// Fixed size and no SwiftUI-driven window sizing (`sizingOptions = []`):
/// letting the hosting view size the window made AppKit re-run constraint
/// passes on every pointer move.
@MainActor
final class NewWindowDragHint {
    static let shared = NewWindowDragHint()

    private static let size = NSSize(width: 250, height: 50)
    private var panel: NSPanel?
    private var host: NSHostingView<HintView>?
    private var current: HintView?

    private struct HintView: View, Equatable {
        let text: String
        let symbol: String
        let isDestructive: Bool

        var body: some View {
            Label(text, systemImage: symbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(isDestructive ? Color.red : Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder((isDestructive ? Color.red : Color.white).opacity(0.25), lineWidth: 1))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
                .padding(.horizontal, 6)
                .frame(width: NewWindowDragHint.size.width, height: NewWindowDragHint.size.height, alignment: .leading)
        }
    }

    func show(_ text: String, symbol: String, isDestructive: Bool = false, near screenPoint: NSPoint) {
        let panel = panel ?? makePanel(HintView(text: text, symbol: symbol, isDestructive: isDestructive))
        self.panel = panel
        let view = HintView(text: text, symbol: symbol, isDestructive: isDestructive)
        if view != current {
            current = view
            host?.rootView = view
        }
        // Below and to the right of the pointer, so it never covers it.
        panel.setFrameOrigin(NSPoint(x: screenPoint.x + 4, y: screenPoint.y - Self.size.height))
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel(_ view: HintView) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: Self.size)
        self.host = host
        current = view
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        return panel
    }
}
