import SwiftUI

/// The channels, in order, as runs: each open channel stands alone (it stays
/// put whatever the state), and every stretch of channels between them is one
/// hidden block that is shown or hidden as a unit (see
/// `SidebarView.animatedChannelBlock`).
enum SidebarChannelSegment: Identifiable {
    case open(TwitchChannel)
    case hidden(firstID: String, channels: [TwitchChannel])

    var id: String {
        switch self {
        case .open(let channel): return channel.id
        case .hidden(let firstID, _): return "hidden-" + firstID
        }
    }
}

/// What the sidebar's search field matches, computed once per evaluation by
/// whoever needs it and handed on, so the same filtering isn't repeated by
/// the list, the selection pill and the unread badges.
struct SidebarSearchResults {
    var channels: [TwitchChannel] = []
    var whispers: [TwitchChannel] = []

    var isEmpty: Bool { channels.isEmpty && whispers.isEmpty }
}

/// How an unread count is spelled in a sidebar badge.
enum SidebarUnreadBadge {
    /// The largest count a badge spells out; above it the badge reads "+9999".
    static let limit = 9_999

    /// The count capped one past the limit, so every count above it maps to
    /// the same value (and the same "+9999" text).
    static func displayCount(_ count: Int) -> Int {
        min(count, limit + 1)
    }

    static func text(forDisplayCount shown: Int) -> String {
        shown > limit ? "+\(limit)" : "\(shown)"
    }
}

/// State and logic of the sidebar: the search, which channels are listed and
/// open, the channel-list collapse animation, and the add / rename / leave
/// flows. `SidebarView` draws it.
///
/// What stays in the view: the measured row geometry (its own observable
/// object, updated every frame while the list animates), focus, and the
/// `@AppStorage` collapse preference.
@Observable
final class SidebarViewModel {
    @ObservationIgnored private let store: ChannelStore

    init(store: ChannelStore) {
        self.store = store
    }

    // MARK: - Search

    /// Text in the sidebar's search field. Non-empty switches the list to
    /// matching channels and whisper conversations.
    var searchQuery = ""

    var trimmedSearchQuery: String {
        searchQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#@"))
    }

    var isSearching: Bool { !trimmedSearchQuery.isEmpty }

    /// Matching channels (in the list's usual order) and whisper
    /// conversations (newest activity first). A search covers every channel,
    /// collapsed or not. Cheap when not searching: nothing is read.
    func searchResults() -> SidebarSearchResults {
        let query = trimmedSearchQuery
        guard !query.isEmpty else { return SidebarSearchResults() }
        return SidebarSearchResults(
            channels: store.channels.filter {
                $0.title.localizedCaseInsensitiveContains(query)
                    || $0.displayName.localizedCaseInsensitiveContains(query)
                    || $0.id.localizedCaseInsensitiveContains(query)
            },
            whispers: store.whispers.conversations.filter { whisperMatches($0, query: query) }
        )
    }

    /// A whisper conversation matches by its person's display name or login.
    private func whisperMatches(_ conversation: TwitchChannel, query: String) -> Bool {
        conversation.displayName.localizedCaseInsensitiveContains(query)
            || (ChannelStore.whisperPeerLogin(fromConversationID: conversation.id) ?? "")
                .localizedCaseInsensitiveContains(query)
    }

    // MARK: - Which channels are listed and open

    /// Collapsing is only offered once the list is long enough to be worth it.
    static let collapsibleChannelCount = 4

    var canCollapseChannelList: Bool {
        store.channels.count >= Self.collapsibleChannelCount
    }

    /// Every channel currently shown in any split pane.
    var openChannelIDs: Set<String> {
        Set(store.layoutStructure.flatMap { $0 }.compactMap(\.channelID))
    }

    /// All channels, or, when collapsed, only the opened ones (one if a
    /// single chat is open, all of them once the view is split), in the
    /// list's usual order.
    func displayedChannels(isCollapsed: Bool) -> [TwitchChannel] {
        guard isCollapsed else { return store.channels }
        let open = openChannelIDs
        return store.channels.filter { open.contains($0.id) }
    }

    func channelSegments() -> [SidebarChannelSegment] {
        let open = openChannelIDs
        var segments: [SidebarChannelSegment] = []
        var pending: [TwitchChannel] = []
        for channel in store.channels {
            if open.contains(channel.id) {
                if let first = pending.first {
                    segments.append(.hidden(firstID: first.id, channels: pending))
                    pending = []
                }
                segments.append(.open(channel))
            } else {
                pending.append(channel)
            }
        }
        if let first = pending.first {
            segments.append(.hidden(firstID: first.id, channels: pending))
        }
        return segments
    }

    /// The channel shown in the pane the user last interacted with. On
    /// startup, when no pane has been focused yet, use the first pane.
    var openChannelID: String? {
        let id: String?
        if let activePaneID = store.activePaneID,
           let activePane = store.layoutStructure.lazy.flatMap({ $0 }).first(where: { $0.id == activePaneID }) {
            id = activePane.channelID
        } else {
            id = store.layoutStructure.first?.first?.channelID
        }
        // Any single whisper conversation highlights the Whispers row, or
        // its own row when it is listed among search results. Only that one
        // conversation is tested, not the whole result list.
        if let id, ChannelStore.isWhisperConversationID(id) {
            let query = trimmedSearchQuery
            if !query.isEmpty,
               let conversation = store.whispers.conversation(forID: id),
               whisperMatches(conversation, query: query) {
                return id
            }
            return ChannelStore.whispersChannelID
        }
        return id
    }

    func isInSplit(_ channelID: String) -> Bool {
        store.layoutStructure.contains { row in
            row.contains { $0.channelID == channelID }
        }
    }

    // MARK: - Collapse animation

    /// True only while the Channels group is sliding open or shut. In that
    /// short window the channels are drawn as one container row (see
    /// `SidebarView.animatedChannelBlock`) so they can move as a single unit;
    /// the rest of the time they are the ordinary native `List` rows.
    private(set) var isChannelListAnimating = false

    /// The single run-loop turn between swapping the container in and
    /// starting the animation; clicks in that instant are ignored.
    private(set) var isChannelListStarting = false

    /// Counts toggles. Only the latest one may end the animation, so the
    /// completion or safety timer of an earlier, superseded toggle can't cut
    /// a newer animation short.
    @ObservationIgnored private var toggleGeneration = 0

    /// Expands or collapses the channel list with the whole list sliding as
    /// one block from behind (or back behind) the "Channels" header.
    ///
    /// It can't be done with the native rows: each is its own table cell and
    /// animates its own insertion, removal and move, so rows cross each other
    /// and nothing clips them at a shared edge. Instead, for the duration of
    /// the animation the channels are drawn as one container row, whose
    /// single `progress` value moves every hidden block together. The
    /// visibility rules are untouched: that container shows exactly the rows
    /// `displayedChannels` would, at both ends of the animation, so swapping
    /// it in and out is seamless.
    ///
    /// - Parameter toggleCollapsed: flips the stored preference; called
    ///   inside the animation.
    func toggleChannelList(reduceMotion: Bool, animation: Animation, toggleCollapsed: @escaping () -> Void) {
        guard !isChannelListStarting else { return }
        guard !reduceMotion else {
            toggleCollapsed()
            return
        }
        toggleGeneration += 1
        let generation = toggleGeneration

        func animate() {
            withAnimation(animation, completionCriteria: .logicallyComplete) {
                toggleCollapsed()
            } completion: {
                self.finishChannelListAnimation(generation)
            }
            // Safety net: when nothing is left to animate (every channel is
            // open, so there is no hidden block) the completion may never
            // come, and the list must not stay in its container form.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.finishChannelListAnimation(generation)
            }
        }

        if isChannelListAnimating {
            // Clicked again mid-animation: already in container form, so just
            // retarget. The block's progress turns around from wherever it is.
            animate()
        } else {
            // 1. Swap in the container at the *current* state, without
            //    animating: it looks identical to the native rows it replaces.
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                isChannelListAnimating = true
                isChannelListStarting = true
            }
            // 2. On the next turn, flip the state with animation. The
            //    container's `progress` follows it, and the native rows
            //    return afterwards.
            DispatchQueue.main.async {
                self.isChannelListStarting = false
                animate()
            }
        }
    }

    /// Leaves container form, but only if `generation` is still the latest
    /// toggle; a superseded one does nothing.
    private func finishChannelListAnimation(_ generation: Int) {
        guard generation == toggleGeneration, isChannelListAnimating else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { isChannelListAnimating = false }
    }

    // MARK: - Add and rename

    var channelNameEntry = ""

    func addChannelFromEntry() {
        let normalized = normalizedChannelName(channelNameEntry)
        guard !normalized.isEmpty else { return }
        Task { @MainActor in
            if await store.addChannelIfValid(normalized) {
                channelNameEntry = ""
            }
        }
    }

    /// Asks for a new name for `channel` (see `ChannelRenamePrompt`). Blank
    /// text restores the channel's own name (`ChannelStore.renameChannel`).
    func beginRename(_ channel: TwitchChannel) {
        let id = channel.id
        ChannelRenamePrompt.present(currentName: channel.title, originalName: channel.displayName) { [store] newName in
            store.renameChannel(id, to: newName)
        }
    }

    // MARK: - Actions

    func show(_ channelID: String) {
        store.showInActivePane(channelID)
    }

    func addToSplit(_ channelID: String) {
        store.addChannelToSplit(channelID)
    }

    func leave(_ channelID: String) {
        store.removeChannel(channelID)
    }

    func moveChannels(fromOffsets source: IndexSet, toOffset destination: Int) {
        store.moveChannels(fromOffsets: source, toOffset: destination)
    }

    func loadProfileIfNeeded(login: String) {
        store.loadUserProfileIfNeeded(login: login)
    }

    // MARK: - Dragging a row onto a pane

    /// The channel whose row sits at `point` (window coordinates), given the
    /// rows' measured frames.
    func channel(at point: CGPoint, rowFrames: [String: CGRect]) -> String? {
        store.channels.first { rowFrames[$0.id]?.contains(point) == true }?.id
    }

    func updateSplitDrag(channelID: String, at point: CGPoint?, now: TimeInterval) {
        store.updateSidebarDrag(channelID: channelID, at: point, now: now)
    }

    func endSplitDrag(drop: Bool) {
        if drop { store.finishSidebarDrag() } else { store.cancelSidebarDrag() }
    }
}
