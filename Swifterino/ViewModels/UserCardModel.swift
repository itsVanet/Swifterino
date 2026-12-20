import SwiftUI

/// State of the one user card of a chat list. The card is anchored to where
/// the username was clicked and moves with the chat as it scrolls; it closes
/// once that spot leaves the visible area, like a popover tied to a view
/// scrolling out of its scroll view.
@Observable
final class UserCardModel {
    struct Target: Identifiable {
        let id = UUID()
        let messageID: String
        let login: String
        let displayName: String
        let channelID: String
    }

    var target: Target?
    /// Latest known frame of the username the card points at, in the pane's
    /// space: the click point at first, then the username's real frame as
    /// the row reports it (which also follows layout shifts such as the
    /// oldest messages being trimmed).
    var anchorRect: CGRect = .zero
    /// Scroll offset when `anchorRect` was last updated, so a frame the row
    /// has not re-reported yet (or never will, once the lazy list drops the
    /// row) is still shifted by the scrolling since then.
    private(set) var rectScrollY: CGFloat = 0
    /// Current clip-view offset. Only read while a card is open (see
    /// `UserCardAnchor`), so scrolling costs nothing otherwise.
    var scrollY: CGFloat = 0

    func open(_ target: Target, at point: CGPoint) {
        anchorRect = CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
        rectScrollY = scrollY
        self.target = target
    }

    func anchorMoved(to rect: CGRect) {
        guard target != nil else { return }
        anchorRect = rect
        rectScrollY = scrollY
    }

    /// The anchor as it is right now, accounting for scrolling the row
    /// hasn't reported yet.
    var currentAnchorRect: CGRect {
        anchorRect.offsetBy(dx: 0, dy: rectScrollY - scrollY)
    }

    func scrolled(to y: CGFloat, viewHeight: CGFloat) {
        scrollY = y
        guard target != nil else { return }
        let midY = currentAnchorRect.midY
        if midY < 0 || midY > viewHeight { self.target = nil }
    }
}
