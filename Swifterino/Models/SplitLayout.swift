import Foundation

/// One pane in the split layout — shows a single channel's chat, or is
/// empty until the user assigns one via its picker.
struct SplitPane: Identifiable, Equatable {
    let id = UUID()
    var channelID: String?
    /// Relative width weight within its row, used by `SplitLayoutView`'s
    /// custom resizable layout. Two panes with equal `flex` split the row's
    /// width evenly; dragging the divider between them shifts weight from
    /// one to the other.
    var flex: CGFloat = 1
}

/// A row of side-by-side panes. Multiple rows stack vertically, giving a
/// two-level grid (rows of columns) rather than fully recursive splits —
/// covers the common layouts (2x2, a row of 3, etc.) with much simpler
/// layout code.
struct SplitRow: Identifiable, Equatable {
    let id = UUID()
    var panes: [SplitPane]
}

/// A pane without its `flex`: just what *which panes exist, and what they
/// show* depends on. `ChannelStore.layoutStructure` mirrors the layout in
/// this form so views that only care about structure are not invalidated by
/// every divider-drag event, which changes nothing but `flex`.
struct PaneSnapshot: Equatable {
    let id: SplitPane.ID
    let channelID: String?
}
