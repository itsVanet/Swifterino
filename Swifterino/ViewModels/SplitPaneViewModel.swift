import SwiftUI
import AppKit

/// What a pane is showing, derived from its channel ID alone.
enum SplitPaneKind: Equatable {
    /// No channel picked yet.
    case empty
    /// The Mentions feed: read-only, so no input bar and no channel-specific
    /// header actions or avatar.
    case mentions
    /// The list of whisper conversations: read-only like Mentions.
    case whispersList
    /// One whisper conversation: a normal chat with an input bar.
    case whisperChat(peerLogin: String)
    /// A real channel chat: the only kind with channel-specific header actions.
    case channel

    init(channelID: String?) {
        guard let channelID else {
            self = .empty
            return
        }
        if channelID == ChannelStore.mentionsChannelID {
            self = .mentions
        } else if channelID == ChannelStore.whispersChannelID {
            self = .whispersList
        } else if let peer = ChannelStore.whisperPeerLogin(fromConversationID: channelID) {
            self = .whisperChat(peerLogin: peer)
        } else {
            self = .channel
        }
    }

    /// Mentions and the whisper list: no input bar.
    var isReadOnlyFeed: Bool { self == .mentions || self == .whispersList }

    var whisperPeerLogin: String? {
        if case let .whisperChat(peer) = self { return peer }
        return nil
    }

    var isWhisperChat: Bool { whisperPeerLogin != nil }

    /// Mentions and the whisper list have no avatar above the header bubble;
    /// every real channel and every single whisper conversation does.
    var hasHeaderAvatar: Bool {
        switch self {
        case .channel, .whisperChat: true
        case .empty, .mentions, .whispersList: false
        }
    }
}

/// The pane's header and blur measurements. Pure arithmetic over a few
/// inputs, so the view only asks for numbers.
struct SplitPaneHeaderLayout {
    let kind: SplitPaneKind
    /// The avatar or the close button would collide with a titlebar control,
    /// so the header is lowered past the titlebar strip.
    let requiresTitlebarClearance: Bool

    /// How far the top blur continues below a resting pin card.
    private static let pinBlurReach: CGFloat = 10

    var reservedHeaderHeight: CGFloat {
        SplitPaneView.headerHeight
            + (requiresTitlebarClearance ? SplitPaneView.titlebarClearance : 0)
            + (kind.hasHeaderAvatar ? SplitPaneView.avatarSize - SplitPaneView.avatarOverlap : 0)
    }

    /// The chat's top inset leaves out the titlebar clearance. That
    /// clearance only lowers the header bubble past the titlebar buttons;
    /// adding it to the scroll view's inset shifted the whole message list
    /// down with the bubble (a top inset change moves top-anchored content).
    /// Messages scroll under the header and its blur either way.
    var chatTopContentInset: CGFloat {
        reservedHeaderHeight - (requiresTitlebarClearance ? SplitPaneView.titlebarClearance : 0)
    }

    /// Gap between the header bubble and the accessory (pin card or search
    /// bar) below it: the same ~10 pt whether or not the header is lifted.
    var accessoryTopPadding: CGFloat { requiresTitlebarClearance ? 6 : -6 }

    func bottomInset(inputBarHeight: CGFloat) -> CGFloat {
        kind.isReadOnlyFeed ? SplitPaneView.mentionsBottomInset : inputBarHeight
    }

    /// How much further down the Whispers list starts while its search bar
    /// is open, so the first row sits below the bar instead of under it.
    func whisperSearchBarReach(isSearchPresented: Bool) -> CGFloat {
        guard isSearchPresented, kind == .whispersList else { return 0 }
        return ContentView.toolbarButtonSize + accessoryTopPadding + 8
    }

    /// Everything that floats at the top: the header (which grows by the
    /// avatar and the titlebar clearance) and, while open, the pin card or
    /// the search bar with the same vertical padding it is laid out with.
    func topBlurHeight(
        hasVisiblePin: Bool,
        topAccessoryHeight: CGFloat,
        isSearchPresented: Bool,
        supportsSearch: Bool
    ) -> CGFloat {
        var height = reservedHeaderHeight
        if hasVisiblePin {
            // The accessory's size depends on the pin (one line, or the whole
            // message), so it is measured rather than computed. The same
            // reach with the card or the search capsule on show: the blur
            // must not change when ⌘F turns one into the other.
            height += accessoryTopPadding + topAccessoryHeight + Self.pinBlurReach
        } else if isSearchPresented, supportsSearch {
            height += ContentView.toolbarButtonSize + accessoryTopPadding + ChatEdgeBlur.searchReach
        }
        return height
    }

    /// Whether something `width` wide centred at `centerX` (window-content
    /// space) would touch the sidebar toggle or the trailing search/split
    /// pill, keeping `margin` points clear of them.
    static func overlapsTitlebarControl(
        centerX: CGFloat,
        width: CGFloat,
        margin: CGFloat,
        sidebarControlCenterX: CGFloat,
        splitControlCenterX: CGFloat
    ) -> Bool {
        let sidebarReach = (width + ContentView.toolbarButtonSize) / 2 + margin
        let trailingReach = (width + ContentView.trailingControlsWidth) / 2 + margin
        return abs(centerX - sidebarControlCenterX) < sidebarReach
            || abs(centerX - splitControlCenterX) < trailingReach
    }
}

/// State and actions of one split pane, apart from what must stay in the
/// view: the three values bound into `ChatView` (kept as `@State` so SwiftUI
/// can compare the bindings and skip re-running the message list) and the
/// presentation flags of the pane's own popovers.
///
/// Knows nothing about the pane's channel: the pane keeps its identity when
/// its channel is switched, so every method that needs the channel takes it.
@Observable
final class SplitPaneViewModel {
    @ObservationIgnored private let store: ChannelStore
    @ObservationIgnored private let paneID: SplitPane.ID
    @ObservationIgnored private let emoteManager: EmoteManager

    init(store: ChannelStore, paneID: SplitPane.ID, emoteManager: EmoteManager) {
        self.store = store
        self.paneID = paneID
        self.emoteManager = emoteManager
    }

    // MARK: - Measured layout

    var avatarOverlapsTitlebarControl = false
    var closeButtonOverlapsTitlebarControl = false
    var inputBarHeight: CGFloat = SplitPaneView.inputHeight
    /// Height of the @-mention list floating above the composer (0 = closed).
    var inputPopupHeight: CGFloat = 0
    /// Measured height of the pinned-message / search accessory under the
    /// header, while one is on show. The top blur reaches down past it.
    var topAccessoryHeight: CGFloat = 0

    // MARK: - In-chat search

    /// In-chat search (⌘F / the titlebar search button). The query and its
    /// matches live inside `ChatSearchBar`; the pane only knows whether the
    /// bar is open and forwards its "scroll to this message" requests.
    private(set) var isSearchPresented = false
    private(set) var searchFocusRequestID = UUID()
    var searchJumpRequest: ChatJumpRequest?
    /// The Whispers list's search text. An object of its own, so typing
    /// re-evaluates only the search bar and the list, not the pane.
    let whisperSearch = WhisperSearchModel()

    /// Chats with a message list: a channel, Mentions or a whisper
    /// conversation. Not the whisper list or an empty pane.
    func supportsSearch(channelID: String?) -> Bool {
        guard let channelID, SplitPaneKind(channelID: channelID) != .whispersList else { return false }
        return store.channel(id: channelID) != nil
    }

    /// The Find in Chat hotkey and the loupe button: opens the search bar, or
    /// closes it when it is already open.
    func toggleSearch(channelID: String?, animation: Animation) {
        if isSearchPresented {
            closeSearch(channelID: channelID, animation: animation)
        } else {
            openSearch(channelID: channelID, animation: animation)
        }
    }

    func openSearch(channelID: String?, animation: Animation) {
        guard supportsSearch(channelID: channelID) || SplitPaneKind(channelID: channelID) == .whispersList else { return }
        searchFocusRequestID = UUID()
        withAnimation(animation) { isSearchPresented = true }
    }

    /// Closes the bar and hands the keyboard back to the message input.
    func closeSearch(channelID: String?, animation: Animation) {
        withAnimation(animation) { isSearchPresented = false }
        searchJumpRequest = nil
        whisperSearch.query = ""
        guard let channelID, !SplitPaneKind(channelID: channelID).isReadOnlyFeed else { return }
        store.paneCommandRequest = PaneCommandRequest(paneID: paneID, channelID: channelID, command: .focusInput)
    }

    func jump(toMessageID messageID: String) {
        searchJumpRequest = ChatJumpRequest(messageID: messageID)
    }

    /// Search belongs to one chat: switching the pane's channel ends it.
    func channelDidChange() {
        isSearchPresented = false
        searchJumpRequest = nil
        whisperSearch.query = ""
    }

    // MARK: - Channel entry (empty pane)

    var isChannelEntryPresented = false
    var channelName = ""

    func beginChannelEntry() {
        channelName = ""
        isChannelEntryPresented = true
    }

    func openEnteredChannel() {
        let normalized = normalizedChannelName(channelName)
        guard !normalized.isEmpty else { return }
        Task { @MainActor [store, paneID] in
            guard await store.addChannelIfValid(normalized) else { return }
            store.setChannel(forPane: paneID, channelID: normalized)
        }
    }

    // MARK: - Pane and channel actions

    func activate() {
        store.activatePane(paneID)
    }

    func closePane() {
        store.closePane(paneID)
    }

    func show(channelID: String?) {
        store.setChannel(forPane: paneID, channelID: channelID)
    }

    func showWhispersList() {
        show(channelID: ChannelStore.whispersChannelID)
    }

    func loadProfileIfNeeded(login: String) {
        store.loadUserProfileIfNeeded(login: login)
    }

    func openInBrowser(login: String) {
        guard let url = URL(string: "https://twitch.tv/\(login)") else { return }
        NSWorkspace.shared.open(url)
    }

    func reconnect(channelID: String) {
        store.reconnectChannel(channelID)
    }

    func reloadEmotes(channelID: String) {
        store.reloadEmotes(forChannel: channelID)
    }

    func togglePopupOverlay(channelID: String) {
        ChatOverlayWindowController.shared.toggleOverlay(channelID: channelID, store: store, emoteManager: emoteManager)
    }
}
