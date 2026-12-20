import SwiftUI

/// The sidebar's width and, while it is unpinned, when its floating copy
/// shows: the hover state machine, the resize drag and remembering the width.
/// `ContentView` and its `FloatingSidebarLayer` draw it.
///
/// Held apart from the window view so that hovering the left edge or dragging
/// the floating sidebar's handle re-evaluates only the small layer reading
/// this, not the whole window (the split view, the docked sidebar, the panes).
@Observable
final class SidebarLayoutModel {
    /// One width for both modes: docked and floating.
    let minWidth = CGFloat(AppSettings.sidebarWidthRange.lowerBound)
    let maxWidth = CGFloat(AppSettings.sidebarWidthRange.upperBound)

    /// Starts at Settings ▸ Layout ▸ Default Width (240 unless changed).
    var sidebarWidth = CGFloat(AppSettings.shared.defaultSidebarWidth)

    /// The docked sidebar's starting width, fixed at launch. The native column
    /// takes it as its *ideal* width; feeding the live width back in would
    /// make the column fight the user's own resize.
    let dockedIdealWidth = CGFloat(AppSettings.shared.defaultSidebarWidth)

    /// Sets the docked column's width when it was chosen elsewhere (the
    /// floating sidebar's handle, or Settings).
    let dockedColumn = SidebarColumnController(width: CGFloat(AppSettings.shared.defaultSidebarWidth))

    @ObservationIgnored private var widthAtDragStart = CGFloat(AppSettings.shared.defaultSidebarWidth)

    // MARK: - Floating sidebar visibility

    /// Only meaningful while the sidebar is unpinned: whether the mouse is
    /// over the slim hot-zone on the window's left edge, or over the floating
    /// sidebar itself once it's peeked open. Either one reveals the floating
    /// popover; leaving both hides it again.
    private(set) var isHoveringEdge = false
    private(set) var isHoveringSidebar = false
    private(set) var isResizing = false
    /// Bridges the tiny gap while the pointer travels from the reveal strip
    /// into the floating sidebar. Without it SwiftUI can report "left edge"
    /// one event before it reports "entered sidebar", making the sidebar
    /// flash closed under a normally moving cursor.
    private(set) var isHoldingOpen = false
    @ObservationIgnored private var hideToken = UUID()

    /// Whether anything here wants the floating sidebar on screen.
    var isRevealed: Bool {
        isHoveringEdge || isHoveringSidebar || isResizing || isHoldingOpen
    }

    func edgeHoverChanged(_ hovering: Bool) {
        isHoveringEdge = hovering
        updateVisibility(for: hovering)
    }

    func sidebarHoverChanged(_ hovering: Bool) {
        isHoveringSidebar = hovering
        updateVisibility(for: hovering)
    }

    /// Holds the floating sidebar open for a fraction of a second after the
    /// cursor leaves either of its two hover regions. This makes the edge
    /// reveal area and the sidebar behave like one continuous target rather
    /// than two controls separated by a flickering seam.
    private func updateVisibility(for isHovering: Bool) {
        hideToken = UUID()
        let token = hideToken
        if isHovering {
            isHoldingOpen = true
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self,
                  self.hideToken == token,
                  !self.isHoveringEdge,
                  !self.isHoveringSidebar,
                  !self.isResizing else { return }
            self.isHoldingOpen = false
        }
    }

    // MARK: - Resizing the floating sidebar

    /// One sample of the drag on the handle, with the translation measured in
    /// global space (the handle moves while the width changes; in its own
    /// space the translation would feed back into the next sample and make
    /// the edge shake).
    func resizeChanged(translationWidth: CGFloat) {
        if !isResizing {
            // The docked column may have changed the width since.
            widthAtDragStart = sidebarWidth
            isResizing = true
        }
        let proposed = widthAtDragStart + translationWidth
        let clamped = min(max(proposed, minWidth), maxWidth)
        // Skip sub-point changes; they only cost layout.
        if abs(clamped - sidebarWidth) >= 1 {
            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) { sidebarWidth = clamped }
        }
    }

    func resizeEnded() {
        finishResize()
        // The pointer may be past the sidebar's edge (drag beyond a limit):
        // don't hide it instantly.
        isHoldingOpen = true
        updateVisibility(for: false)
    }

    /// Safety net: if the handle goes away mid-drag (e.g. the sidebar is
    /// toggled with its hotkey) no `onEnded` will come.
    func handleDidDisappear() {
        if isResizing { finishResize() }
    }

    /// Ends a resize drag and remembers the width: it is stored as Settings ▸
    /// Layout ▸ Default Width, which is what the next launch starts from.
    private func finishResize() {
        widthAtDragStart = sidebarWidth
        isResizing = false
        // The hidden native column takes the same width.
        dockedColumn.request(width: sidebarWidth)
        persistWidth()
    }

    // MARK: - Width changed elsewhere

    /// The user dragged the docked column's divider.
    func dockedColumnResized(to width: CGFloat) {
        if abs(width - sidebarWidth) >= 1 { sidebarWidth = width }
    }

    /// Settings ▸ Layout ▸ Default Width applies immediately.
    func defaultWidthChanged(to newWidth: Double) {
        let width = CGFloat(newWidth)
        // Not for the echo of our own save of a dragged width.
        if abs(width - sidebarWidth) >= 1 {
            dockedColumn.request(width: width)
        }
        sidebarWidth = width
        widthAtDragStart = width
    }

    /// Remembers the width as Settings ▸ Layout ▸ Default Width (what the next
    /// launch starts from).
    func persistWidth() {
        let width = Double(sidebarWidth.rounded())
        if AppSettings.shared.defaultSidebarWidth != width {
            AppSettings.shared.defaultSidebarWidth = width
        }
    }
}
