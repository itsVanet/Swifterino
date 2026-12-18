import AppKit
import ObjectiveC

extension NSWindow {
    /// Gives the window the tall titlebar of a native toolbar window (Safari,
    /// Notes): an empty, non-customizable `NSToolbar` in the unified style.
    /// AppKit then places the traffic lights itself — inset from the corner
    /// and centred in that taller titlebar — and keeps them there through
    /// resizes, key changes and full screen.
    ///
    /// This replaces moving the buttons by hand (`setFrameOrigin` after a
    /// deferred tick and after every resize). AppKit lays the titlebar out
    /// again on its own schedule, so the hand-placed buttons kept flashing
    /// back at their default spot before being moved again.
    ///
    /// The sidebar toggle and the search/split pill are drawn by
    /// `ContentView` in this strip (`TitlebarControls`), not as toolbar items.
    func useInsetTitlebar() {
        if toolbar == nil {
            let toolbar = NSToolbar(identifier: "Swifterino.Titlebar")
            toolbar.allowsUserCustomization = false
            toolbar.allowsDisplayModeCustomization = false
            toolbar.displayMode = .iconOnly
            self.toolbar = toolbar
        }
        // Whoever owns the toolbar (this empty one, or the one SwiftUI's
        // `NavigationSplitView` brings), the titlebar keeps the same style.
        toolbarStyle = .unified
        titlebarSeparatorStyle = .none
    }

    /// Turns off "drag the window by clicking its background content" —
    /// `.hiddenTitleBar` windows have this on by default, and it directly
    /// fights with any custom drag gesture placed near the window's edges
    /// (e.g. the sidebar's resize handle in `ContentView`): every drag was
    /// simultaneously being interpreted as "the user is moving the window"
    /// *and* "the user is resizing the sidebar", which is what made
    /// resizing look like it was shaking, and could leave a gesture only
    /// half-recognized afterward (e.g. the sidebar toggle button no longer
    /// responding to clicks) once the two interpretations stopped agreeing
    /// on where the mouse actually was.
    ///
    /// The window can still be moved as normal by dragging the real
    /// titlebar strip near the traffic lights — this only disables dragging
    /// from clicks on the content underneath it.
    func disableBackgroundDragging() {
        isMovableByWindowBackground = false
    }
}
