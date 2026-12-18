import SwiftUI

/// Moving a chat between split panes by dragging its header bubble or profile
/// picture. Done with a plain gesture and the panes' measured frames instead of
/// the system drag-and-drop (which needs a declared item type and a drop
/// target registered per pane): it only ever involves this window.
extension View {
    /// Lets the user pick up this pane's chat by this view and drop it on
    /// another pane, which swaps the two chats (`ChannelStore.movePaneChannel`).
    /// A click without movement still reaches the view's own tap action.
    /// The pointer is an open hand over the view and a closed one while
    /// dragging; `PaneDragGhost` shows the bubble following the pointer.
    @ViewBuilder
    func paneDragSource(store: ChannelStore, paneID: SplitPane.ID, enabled: Bool) -> some View {
        if enabled {
            modifier(PaneDragSourceModifier(store: store, paneID: paneID))
        } else {
            self
        }
    }
}

private struct PaneDragSourceModifier: ViewModifier {
    let store: ChannelStore
    let paneID: SplitPane.ID
    @State private var isDragging = false
    /// True while the gesture runs; SwiftUI resets it however the gesture
    /// ends, including a cancel, which skips `onEnded`.
    @GestureState private var isGestureActive = false

    func body(content: Content) -> some View {
        content
            .pointerStyle(isDragging ? PointerStyle.grabActive : PointerStyle.grabIdle)
            .simultaneousGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .named(ChannelStore.windowContentSpace))
                    .updating($isGestureActive) { _, active, _ in active = true }
                    .onChanged { value in
                        isDragging = true
                        store.updatePaneDrag(from: paneID, at: value.location)
                    }
                    .onEnded { value in
                        store.updatePaneDrag(from: paneID, at: value.location)
                        store.finishPaneDrag()
                        isDragging = false
                    }
            )
            // Gesture over without `onEnded` (cancelled): `isDragging` is
            // still set, so abandon the drag instead of leaving it half done.
            .onChange(of: isGestureActive) { _, active in
                guard !active, isDragging else { return }
                isDragging = false
                store.cancelPaneDrag(from: paneID)
            }
            .onDisappear {
                guard isDragging else { return }
                isDragging = false
                store.cancelPaneDrag(from: paneID)
            }
    }
}

/// A copy of the header bubble that follows the pointer while a chat is being
/// dragged. Lives in its own view so that the pointer moving re-evaluates only
/// this, never the window's content. Layered over the window in `ContentView`,
/// in the same coordinate space the drag is measured in.
struct PaneDragGhost: View {
    var store: ChannelStore

    var body: some View {
        GeometryReader { proxy in
            // The pointer is in global space; this layer's own origin may sit
            // below the window's top (safe area), so convert.
            let origin = proxy.frame(in: .global).origin
            if let point = store.dragGhostPoint ?? store.dragLocation, let title = store.dragGhostTitle {
                Text(title)
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                    .scaleEffect(1.06)
                    .position(x: point.x - origin.x, y: point.y - origin.y - 24)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        // Appearing and disappearing animates; following the pointer does not
        // (the position changes without this value changing).
        .animation(.smooth(duration: 0.16), value: store.dragLocation == nil)
        .allowsHitTesting(false)
    }
}


/// The strip along the window's right edge that appears while a channel from
/// the sidebar is held there over a row of three or more panes: dropping adds
/// a pane at the end of the row.
struct EndOfRowDropIndicator: View {
    var store: ChannelStore

    var body: some View {
        Group {
            if let frame = store.endOfRowStripFrame {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.22))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                    }
                    .overlay {
                        Image(systemName: "rectangle.righthalf.inset.filled")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(4)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: store.endOfRowStripFrame != nil)
        .allowsHitTesting(false)
    }
}
