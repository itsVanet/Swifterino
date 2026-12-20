import SwiftUI
import AppKit

/// How the bubbles of a whisper conversation are grouped: which ones open a
/// new time group, which end a run (and get the tail), and which are ours.
struct WhisperThreadLayout {
    /// Messages that open a new time group: the first one, and any after a
    /// pause of 3 minutes or more.
    var timeHeaderIDs: Set<String> = []
    /// The last bubble of each run gets the iMessage-style tail: a run is
    /// consecutive messages from the same side, broken by the other side, a
    /// notice, or a new time group.
    var tailIDs: Set<String> = []
    var outgoingIDs: Set<String> = []

    private static let timeGap: TimeInterval = 3 * 60

    /// One pass over the messages; whose message is whose is decided once
    /// per message instead of on every comparison.
    init(messages: [TwitchMessage], currentUserLogin: String?) {
        let me = currentUserLogin ?? ""
        let isOutgoing = messages.map { $0.username.caseInsensitiveCompare(me) == .orderedSame }

        var previous: Date?
        for message in messages where !message.isSystemMessage {
            if previous.map({ message.timestamp.timeIntervalSince($0) >= Self.timeGap }) ?? true {
                timeHeaderIDs.insert(message.id)
            }
            previous = message.timestamp
        }

        for (index, message) in messages.enumerated() {
            if isOutgoing[index] { outgoingIDs.insert(message.id) }
            guard !message.isSystemMessage else { continue }
            guard index + 1 < messages.count else { tailIDs.insert(message.id); continue }
            let next = messages[index + 1]
            if next.isSystemMessage
                || timeHeaderIDs.contains(next.id)
                || isOutgoing[index + 1] != isOutgoing[index] {
                tailIDs.insert(message.id)
            }
        }
    }

    init() {}
}

/// Whether a pin to the latest message is already queued (see
/// `ChatView.scrollToLatest`). A class, so flipping it never re-renders the list.
final class PinToLatestState {
    var isQueued = false
}

/// State and logic of one chat list: the helper models its rows share, the
/// user card, reply jumps, follow-mode bookkeeping on the channel, the
/// right-click menu and the whisper grouping.
///
/// `ChatView` keeps what needs SwiftUI itself (the scroll proxy, the bindings
/// its pane passes in, environment values) and draws the list.
///
/// Every method that needs the chat takes the channel, so nothing here goes
/// stale if the view is handed a different one.
@Observable
final class ChatViewModel {
    @ObservationIgnored private let store: ChannelStore
    /// The split pane hosting this chat; lets it recognise a "go to message"
    /// request aimed at it. `nil` for the popup overlay, which never jumps.
    @ObservationIgnored private let paneID: SplitPane.ID?

    /// Hover/tap state shared with the rows (see `ChatListInteractions`).
    let interactions = ChatListInteractions()
    /// The ⌘ + swipe-to-reply gesture (see `SwipeReplyModel`).
    let swipeReply = SwipeReplyModel()
    /// The one user-card popover of this list. Kept in its own observable
    /// model so that following the scroll offset re-evaluates only
    /// `UserCardAnchor`, never the chat view.
    let cardModel = UserCardModel()
    /// Flashes the row a reply click or "Go to message" scrolled to.
    let jumpHighlight = JumpHighlightModel()
    let nativeController = NativeChatController()
    let pinState = PinToLatestState()

    /// A reply's quoted line was clicked (SwiftUI list): the id of the parent
    /// message to scroll to, consumed by the view.
    var replyJumpRequest: String?

    /// Content height pinned while the user is within reach of the top of the
    /// scrollback. `LazyVStack` keeps swapping estimated and measured heights
    /// for rows entering/leaving the realized window, which resizes the
    /// scroll view's document by a few points at a time. Every resize makes
    /// AppKit's clip view re-clamp the offset to its resting position, which
    /// cuts the elastic top bounce short. Pinning the reported height keeps
    /// the document size constant until the user leaves the top.
    var frozenContentHeight: CGFloat?

    init(store: ChannelStore, paneID: SplitPane.ID?) {
        self.store = store
        self.paneID = paneID
    }

    // MARK: - Kind of chat

    /// The read-only Mentions feed: rows show their source channel and offer
    /// "Go to message".
    static func isMentionsFeed(_ channel: TwitchChannel) -> Bool {
        channel.id == ChannelStore.mentionsChannelID
    }

    /// A whisper conversation: rows are iMessage-style bubbles instead of chat lines.
    static func isWhisperChat(_ channel: TwitchChannel) -> Bool {
        ChannelStore.isWhisperConversationID(channel.id)
    }

    // MARK: - Lifecycle

    /// Wires the rows' callbacks to this model. Closures hold the model
    /// weakly, since the model owns the objects that hold them.
    func listDidAppear(channel: TwitchChannel) {
        interactions.onUsernameTap = { [weak self] message, point in
            self?.openUserCard(for: message, at: point)
        }
        interactions.onAnchorRect = { [weak cardModel] rect in cardModel?.anchorMoved(to: rect) }
        interactions.onReplyTap = { [weak self, weak channel] parentID in
            guard let channel else { return }
            self?.replyTapped(parentID, in: channel)
        }
        // A freshly mounted chat starts at the bottom, "caught up".
        channel.isAtBottom = true
        channel.unreadCount = 0
    }

    /// No pane displays this channel any longer (closed, or the pane switched
    /// to a different one): it can't be "seen" arriving any more, so new
    /// messages should start counting as unread again.
    func listDidDisappear(channel: TwitchChannel) {
        channel.isAtBottom = false
        channel.isReadingHistory = false
    }

    // MARK: - Follow mode

    /// Mirrors follow mode onto the channel itself (rather than leaving it a
    /// pane-local value) so `ChannelStore.route` can tell, for any channel,
    /// whether the user is currently looking at its latest message: that
    /// decides whether a new message bumps the sidebar's unread badge.
    func followingChanged(_ isFollowing: Bool, channel: TwitchChannel) {
        channel.isAtBottom = isFollowing
        // While the user reads history, the oldest rows must not be dropped
        // from the top of the list (see `TwitchChannel.isReadingHistory`).
        channel.isReadingHistory = !isFollowing
        guard isFollowing else { return }
        frozenContentHeight = nil
        // Back at the latest messages: drop what was kept while reading.
        channel.trimToLimit()
        // Scrolling back down is exactly "caught up": clear whatever unread
        // count had built up while scrolled away.
        channel.unreadCount = 0
    }

    // MARK: - Jumps

    /// Clicking a reply's quoted line: scroll to the parent message if it is
    /// still in the scrollback; otherwise do nothing.
    private func replyTapped(_ parentID: String, in channel: TwitchChannel) {
        guard channel.messages.contains(where: { $0.id == parentID }) else { return }
        replyJumpRequest = parentID
    }

    /// Consumes a pending "go to message" request addressed to this pane and
    /// channel. Returns the message ID only if it is still in the buffer.
    func takeJumpTarget(channel: TwitchChannel) -> String? {
        guard let request = store.messageJumpRequest,
              request.paneID == paneID,
              request.channelID == channel.id else { return nil }
        store.messageJumpRequest = nil
        return channel.messages.contains(where: { $0.id == request.messageID }) ? request.messageID : nil
    }

    // MARK: - Interaction

    private func openUserCard(for message: TwitchMessage, at point: CGPoint) {
        store.loadUserProfileIfNeeded(login: message.username)
        cardModel.open(
            UserCardModel.Target(
                messageID: message.id,
                login: message.username,
                displayName: message.displayName,
                channelID: message.channel
            ),
            at: point
        )
    }

    /// A scroll event inside the list, offered to the swipe-to-reply gesture
    /// first; returns whether it consumed the event.
    func handleSwipeScroll(_ event: NSEvent, channel: TwitchChannel) -> Bool {
        guard !Self.isMentionsFeed(channel) else { return false }
        return swipeReply.handle(event, hovered: interactions.hoveredMessage) { [store] in
            store.composeReply(to: $0)
        }
    }

    /// The list's single right-click handler (rows no longer carry their
    /// own). Right-clicking a username inserts a mention directly; anywhere
    /// else on a chat row opens the message menu. Returns whether the click
    /// was handled; otherwise it passes through untouched.
    func handleRightClick(_ event: NSEvent, in view: NSView, channel: TwitchChannel) -> Bool {
        guard let message = interactions.hoveredMessage, !message.isSystemMessage else { return false }
        let isMentionsFeed = Self.isMentionsFeed(channel)
        if interactions.isOverUsername, !isMentionsFeed {
            store.composeMention(for: message.displayName, in: message.channel)
            return true
        }
        let menu = ChatContextMenu.make(
            for: message,
            isMentionsFeed: isMentionsFeed,
            selectedText: nativeController.selectedText(),
            store: store
        )
        NSMenu.popUpContextMenu(menu, with: event, for: view)
        return true
    }

    // MARK: - Whisper conversations

    private struct WhisperCacheKey: Equatable {
        let channel: ObjectIdentifier
        let revision: UInt64
        let currentUserLogin: String?
    }

    @ObservationIgnored private var whisperCache: (key: WhisperCacheKey, layout: WhisperThreadLayout)?

    /// The bubble grouping of a whisper conversation. Cached per message
    /// revision, so re-evaluating the view for any other reason (scrolling
    /// state, the pane's insets) doesn't walk the whole thread again.
    func whisperLayout(for channel: TwitchChannel) -> WhisperThreadLayout {
        let key = WhisperCacheKey(
            channel: ObjectIdentifier(channel),
            revision: channel.messageRevision,
            currentUserLogin: store.currentUserLogin
        )
        if let whisperCache, whisperCache.key == key { return whisperCache.layout }
        let layout = WhisperThreadLayout(messages: channel.messages, currentUserLogin: key.currentUserLogin)
        whisperCache = (key, layout)
        return layout
    }
}
