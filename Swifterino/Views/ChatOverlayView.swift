import SwiftUI

/// Content of the "Popup overlay" window opened from a chat header's
/// right-click menu — the same message list as any other pane, reused as-is
/// so it picks up new messages, emotes and badges exactly like the main
/// window, but stripped down to just watching: no input bar, no scrollbar,
/// and the chat itself can't be clicked, scrolled by hand, or right-clicked.
///
/// Moving the window (drag anywhere), resizing it (drag an edge/corner) and
/// the resize cursors are all handled one level down, on the window itself —
/// see `ChatOverlayPanel`. That's deliberate: this view is never asked to
/// hit-test or claim a click for any of it, so none of it depends on how
/// SwiftUI routes events to the layers in here. The close button is the only
/// element that still receives clicks.
struct ChatOverlayView: View {
    let channelID: String
    var store: ChannelStore
    var emoteManager: EmoteManager
    /// Sample chat shown by Settings' "Show Test Overlay"; when set it is
    /// displayed instead of looking `channelID` up in the store.
    var previewChannel: TwitchChannel? = nil
    var onClose: () -> Void

    private var settings: AppSettings { AppSettings.shared }

    /// `ChatView` needs these to track its own scroll position, but the
    /// overlay has no "jump to latest" button or unread badge of its own.
    @State private var hasUnreadMessagesBelow = false
    @State private var scrollToLatestRequestID = UUID()

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let channel = previewChannel ?? store.channel(id: channelID) {
                ChatView(
                    channel: channel,
                    store: store,
                    emoteManager: emoteManager,
                    topContentInset: 8,
                    bottomContentInset: 8,
                    showsScrollIndicators: false,
                    allowsTextSelection: false,
                    // Always following the newest message is the whole point
                    // of an always-visible overlay, and unlike a pane it has
                    // no way to *recover* from leaving that mode: no scroll
                    // wheel, no "latest messages" button. A resize reflows
                    // the rows and moves the scroll offset by itself, which
                    // the scroll observer would otherwise read as "the user
                    // scrolled up" and stop following for good. A constant
                    // binding ignores that write, so the overlay stays
                    // pinned to the end no matter what the layout does.
                    isFollowingLatestMessages: .constant(true),
                    hasUnreadMessagesBelow: $hasUnreadMessagesBelow,
                    scrollToLatestRequestID: $scrollToLatestRequestID
                )
                // "Can't be interacted with": no message context menu, no
                // link taps, no user-card popover, no click-drag text
                // selection.
                .allowsHitTesting(false)
                // Settings ▸ Layout ▸ Popup Overlay ▸ Text color.
                .environment(\.chatTextColorOverride, settings.overlayTextColor?.color)
            }

            closeButton
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Transparent unless Settings ▸ Layout ▸ Popup Overlay gives it a
        // background opacity (default 0) — no material, so the window-level
        // half of the transparency (see `ChatOverlayWindowController`) stays
        // intact.
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(settings.overlayBackgroundColor.color.opacity(settings.overlayBackgroundOpacity))
        }
    }

    /// Its frame is fixed and shared with `ChatOverlayPanel` (via
    /// `OverlayMetrics`), which has to know where the button is so a click on
    /// it reaches the button instead of starting a window drag.
    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 18))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.55))
                .frame(width: OverlayMetrics.closeButtonSize, height: OverlayMetrics.closeButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(OverlayMetrics.closeButtonInset)
        .help("Close overlay")
    }
}

/// Colour the popup overlay draws message text in; `nil` (the default, and
/// the value everywhere outside the overlay) keeps the normal text colour.
private struct ChatTextColorOverrideKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    var chatTextColorOverride: Color? {
        get { self[ChatTextColorOverrideKey.self] }
        set { self[ChatTextColorOverrideKey.self] = newValue }
    }
}
