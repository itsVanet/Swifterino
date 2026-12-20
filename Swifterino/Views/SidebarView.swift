import SwiftUI
import AppKit

/// Tracks the bottom edge of the *last* channel row in the sidebar list, in
/// the list's own coordinate space (see `SidebarView.listCoordinateSpace`).
/// Every row reports its own bottom edge; `reduce` keeps only the largest,
/// which — since rows stack top to bottom — is always the last row's,
/// regardless of how many there are or how tall each one measures.
private struct ListContentBottomKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Current row frames in the list's coordinate space. Keeping the active-row
/// highlight behind the List itself prevents it from being captured in the
/// system's row-reordering drag preview.
private struct ChannelRowFramesKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, newer in newer })
    }
}

/// What the sidebar measures about its rows (see `SidebarView.geometry`).
@Observable
private final class SidebarGeometry {
    var rowFrames: [String: CGRect] = [:]
    var contentBottom: CGFloat = 0
}

/// The strip below the last row that drags the window. It is its own view so
/// that `contentBottom` — which changes every frame during the channel list
/// animation — is read here and not in the sidebar's own body.
private struct DragTailCatcher: View {
    let geometry: SidebarGeometry

    var body: some View {
        WindowDragArea()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, geometry.contentBottom)
    }
}

/// Lays out one block of rows at its natural height times `progress`, with the
/// block's bottom edge pinned to the bottom of that shrinking frame. At 1 the
/// block sits where it normally would; as `progress` falls it slides up out of
/// its own frame (clip it with `.clipped()`) — a single rigid movement, so
/// every row keeps its exact position relative to every other row. The frame
/// itself shrinks by the same amount, so whatever follows is pushed along with
/// no gap and no overlap.
private struct ChannelRevealLayout: Layout {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let natural = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: natural.width, height: natural.height * progress)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let natural = content.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        content.place(
            at: CGPoint(x: bounds.minX, y: bounds.maxY - natural.height),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: natural.height)
        )
    }
}

struct SidebarView: View {
    var store: ChannelStore
    var authManager: TwitchAuthManager
    @Binding var isChannelEntryPresented: Bool
    @Binding var isProfilePresented: Bool
    @Environment(\.colorScheme) private var colorScheme
    /// State and logic of the sidebar (see `SidebarViewModel`).
    @State private var viewModel: SidebarViewModel
    @FocusState private var isSearchFocused: Bool
    /// Owned by `ContentView`, like the channel prompt: the floating sidebar
    /// must stay open while either prompt is up, or it would take the alert
    /// away with it.
    @Binding var isNewWhisperPresented: Bool
    @Binding var newWhisperError: String?

    init(
        store: ChannelStore,
        authManager: TwitchAuthManager,
        isChannelEntryPresented: Binding<Bool>,
        isProfilePresented: Binding<Bool>,
        isNewWhisperPresented: Binding<Bool>,
        newWhisperError: Binding<String?>
    ) {
        self.store = store
        self.authManager = authManager
        _isChannelEntryPresented = isChannelEntryPresented
        _isProfilePresented = isProfilePresented
        _isNewWhisperPresented = isNewWhisperPresented
        _newWhisperError = newWhisperError
        _viewModel = State(initialValue: SidebarViewModel(store: store))
    }

    /// User's choice to show only the channels currently open in a pane.
    /// Only takes effect while the arrow is offered (see
    /// `isChannelListCollapsed`).
    @AppStorage("sidebarChannelListCollapsed") private var collapseChannelList = false

    /// See `SidebarViewModel.isChannelListAnimating`.
    private var isChannelListAnimating: Bool { viewModel.isChannelListAnimating }
    /// The slide's timing, shared by the list and the chevron so they move
    /// together. A smooth (non-bouncy) curve; short enough to feel immediate.
    private static let channelListAnimation = Animation.smooth(duration: 0.22)
    /// The selection pill moving from one row to another.
    private static let selectionSlideAnimation = Animation.smooth(duration: 0.28)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Roughly the height of the traffic-light row at the top of the
    /// window. The sidebar itself extends behind that area (so its glass
    /// background reaches the very top of the window), but its *content*
    /// needs this much clearance so the channel list doesn't render
    /// underneath the toggle button and traffic lights.
    private static let titlebarClearance: CGFloat = 54
    /// Height of the native search field (same as the one in System Settings).
    private static let searchFieldHeight: CGFloat = 30
    private static let searchFieldBottomGap: CGFloat = 10
    /// Everything above the list: the traffic-light row plus the search field.
    private static let topChromeHeight: CGFloat = titlebarClearance + searchFieldHeight + searchFieldBottomGap
    private var topChrome: CGFloat { Self.topChromeHeight }
    /// Where the top blur ramp is anchored, measured down from the window's
    /// top edge. It used to be the whole titlebar row; the search field now
    /// sits below that row, so rows only start to blur as they scroll under
    /// the field (see `edgeBlur`).
    private static let blurTopExtension: CGFloat = topChromeHeight - 40
    /// Height of the panel under the list (`bottomBar`): its round buttons
    /// plus its 8 pt padding on both sides. Rows scroll under it, and the
    /// bottom blur ramp is laid over exactly this strip (see `edgeBlur`).
    private static let bottomBarHeight: CGFloat = ContentView.toolbarButtonSize + 16
    /// Points below the measured list frame that still belong to the
    /// viewport: the list's frame ends where the bottom panel starts, but
    /// its rows keep scrolling to the window's bottom edge behind the panel.
    private static let blurBottomExtension: CGFloat = bottomBarHeight
    /// Leaves a rim of glass around the avatar inside its button.
    private static let profileAvatarSize: CGFloat = 30

    /// How far down the `List`'s own content (the "Channels" header plus
    /// every row) actually extends, measured live off the last row's
    /// rendered frame — see `ListContentBottomKey`/`chatRow`'s background
    /// reader below. Drives `windowDragTailCatcher`, which needs this exact
    /// figure (not a guessed row-height × count) to start exactly where the
    /// real content ends.
    ///
    /// Held in an observable object, not `@State`: these values change on
    /// every frame while the channel list animates, and as `@State` of this
    /// view that re-evaluated the whole sidebar (and its List) 60 times a
    /// second. Only the few views that actually read them — the selection
    /// pill, the unread badges and the drag strip — update now.
    @State private var geometry = SidebarGeometry()

    /// Name for the coordinate space rooted at the `List`'s own bounds, so
    /// `ListContentBottomKey` readings (taken from inside the list's rows)
    /// and `windowDragTailCatcher`'s top padding (applied outside the list,
    /// via `.overlay`) agree on the same origin.
    private static let listCoordinateSpace = "SidebarView.channelList"

    /// Rows (and headers) blur and dim as they scroll into the 48 pt ramp
    /// above the list (behind the search field), or into the bottom panel.
    ///
    /// The bottom ramp is exactly the strip of the bottom button panel:
    /// rows stay sharp down to the panel's top edge and then blur
    /// progressively until the window's bottom edge (`blurBottomExtension`
    /// extends the measured viewport down to there). At rest the last row
    /// sits above the panel, so it is never touched by the ramp.
    private static let edgeBlur = ScrollEdgeBlurSpec(topZone: 48, bottomZone: bottomBarHeight, maxRadius: 3, minOpacity: 0.35, bottomLead: bottomBarHeight, onsetPower: 2)

    var body: some View {
        // Computed once and handed on: the list, the selection pill and the
        // unread badges all need the matches.
        let search = viewModel.searchResults()
        List {
            if isSearching {
                searchResults(search)
            } else {
                // The non-collapsible group at the top: one read-only chat
                // collecting every mention of the user from the channels
                // below, then the list of whisper conversations.
                Section {
                    mentionsRow
                        .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                        .background { rowFrameReporter(for: ChannelStore.mentionsChannelID) }
                        .listRowBackground(Color.clear)
                    whispersRow
                        .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                        .background { rowFrameReporter(for: ChannelStore.whispersChannelID) }
                        .listRowBackground(Color.clear)
                } header: {
                    plainSectionHeader("Inbox")
                }

                Section {
                    if isChannelListAnimating {
                        // Only while the group slides open or shut: every channel
                        // as ONE row, so the whole block moves together.
                        animatedChannelBlock
                            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                            .listRowBackground(Color.clear)
                    } else {
                        ForEach(displayedChannels) { channel in
                            channelRow(channel)
                                .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                                .contextMenu { channelContextMenu(channel) }
                                // Reports this row's own bottom edge, in the List's
                                // named coordinate space, as a preference; the key's
                                // `reduce` keeps the largest value it sees, so after
                                // every row reports in, what's left is simply the
                                // bottom-most (last) row's edge — i.e. where the
                                // list's real content ends.
                                .background { rowFrameReporter(for: channel.id) }
                                .listRowBackground(Color.clear)
                        }
                        // `onMove` indexes into the *displayed* rows, which only match
                        // the store's order while nothing is hidden.
                        .onMove(perform: channelMoveAction)
                    }
                } header: {
                    channelsHeader
                }
            }
        }
        .coordinateSpace(name: Self.listCoordinateSpace)
        // Channels being joined or left animate in and out of the list. Keyed
        // on *which* channels exist, not their order: reordering by dragging
        // is already animated natively by the List, and animating it again on
        // drop would make the rows jump twice.
        .animation(Self.channelListAnimation, value: Set(store.channels.map(\.id)))
        .scrollEdgeBlurContainer(Self.edgeBlur, topExtension: Self.blurTopExtension, bottomExtension: Self.blurBottomExtension)
        .onPreferenceChange(ListContentBottomKey.self) { geometry.contentBottom = $0 }
        .onPreferenceChange(ChannelRowFramesKey.self) { geometry.rowFrames = $0 }
        // Draw selection behind the native rows in the List's own coordinate
        // space. Applying it here keeps the measured frame aligned before
        // safe-area modifiers wrap the List.
        .background {
            GeometryReader { proxy in
                selectedChannelHighlight(in: proxy)
                    // Slides to the newly selected row. Keyed on the
                    // selection alone, so the pill following its row while
                    // the list scrolls is not animated (it would lag).
                    .animation(Self.selectionSlideAnimation, value: openChannelID)
                    .allowsHitTesting(false)
            }
        }
        // Unread badges are separate from each row's drag snapshot. They
        // stay with their channel in the list without turning into a white
        // system drag-preview bubble.
        .overlay {
            GeometryReader { proxy in
                unreadBadges(in: proxy, search: search)
                    .allowsHitTesting(false)
            }
        }
        .listStyle(.sidebar)
        // The sidebar list draws its own translucent AppKit background by
        // default, which was fighting with the single `.glassEffect()` this
        // whole sidebar gets from `ContentView` — the two overlapping
        // materials are what made the glass look "broken"/patchy. Hiding
        // the list's own background leaves exactly one glass layer.
        .scrollContentBackground(.hidden)
        // Keep the native scroll gesture and content, but hide the indicator.
        .scrollIndicators(.hidden)
        // Reserve the titlebar area. The transparent top inset keeps the
        // section heading fully visible at rest; rows that scroll into the
        // top or bottom band are blurred by `scrollEdgeBlur` (see above).
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                // Traffic lights and the sidebar toggle live in this strip.
                Color.clear.frame(height: Self.titlebarClearance)
                searchField
                    .padding(.horizontal, 10)
                    .padding(.bottom, Self.searchFieldBottomGap)
            }
        }
        // Sits behind everything above (the channel list and the top inset)
        // so free space anywhere in the sidebar drags the window, without
        // intercepting clicks meant for the rows/controls in front of it.
        // See `WindowDragArea`.
        //
        // This alone doesn't reach the empty space *below* the last channel
        // row, though: `List` is backed by a real AppKit table/scroll view
        // that claims every mouse-down inside its own bounds, whether or
        // not a row is actually drawn there, so that empty tail never falls
        // through to a plain `.background()` behind it. `windowDragTailCatcher`
        // below covers exactly that leftover strip instead.
        //
        // Layered *here* — before `.safeAreaInset(edge: .bottom)` is added —
        // so its `maxHeight: .infinity` fill is bounded by the list's own
        // frame and can't spill past it. Adding the bottom inset first used
        // to size this overlay against the *combined* frame (list + the
        // bottom panel below it), which put the drag catcher directly
        // on top of the profile and add-channel buttons
        // and swallowed their clicks.
        .background(WindowDragArea())
        // Scrolls the list while a row is dragged to the top/bottom edge.
        .background(
            SidebarDragAutoscroll(
                isEnabled: !isChannelListCollapsed && !isChannelListAnimating && !isSearching,
                topInset: topChrome,
                channelAt: { point in
                    viewModel.channel(at: point, rowFrames: geometry.rowFrames)
                },
                onSplitDrag: { channelID, point, now in
                    viewModel.updateSplitDrag(channelID: channelID, at: point, now: now)
                },
                onSplitDragEnd: { drop in
                    viewModel.endSplitDrag(drop: drop)
                },
                scrollToTopKey: trimmedSearchQuery
            )
        )
        .overlay(alignment: .top) {
            windowDragTailCatcher
        }
        .safeAreaInset(edge: .bottom) {
            bottomBar
        }
    }

    /// Whether the collapse arrow is offered at all.
    private var canCollapseChannelList: Bool { viewModel.canCollapseChannelList }

    /// Collapsed only while the arrow exists, so a list that shrinks back
    /// below the threshold never stays stuck hiding channels.
    private var isChannelListCollapsed: Bool {
        collapseChannelList && canCollapseChannelList
    }

    /// Drag-to-reorder, unavailable while rows are hidden.
    private var channelMoveAction: ((IndexSet, Int) -> Void)? {
        guard !isChannelListCollapsed else { return nil }
        return { source, destination in
            viewModel.moveChannels(fromOffsets: source, toOffset: destination)
        }
    }

    private var displayedChannels: [TwitchChannel] {
        viewModel.displayedChannels(isCollapsed: isChannelListCollapsed)
    }

    // MARK: Collapse / expand animation

    private func toggleChannelList() {
        viewModel.toggleChannelList(
            reduceMotion: reduceMotion,
            animation: Self.channelListAnimation
        ) {
            collapseChannelList.toggle()
        }
    }

    /// All channels as one container. Open channels are ordinary rows; each
    /// run of other channels is a single block driven by one shared
    /// `progress` (0 = hidden, 1 = shown) and clipped to its own frame, so it
    /// emerges from behind whatever sits above it — the "Channels" header for
    /// the first block — and slides back behind it. No row has an offset,
    /// transition or animation of its own.
    private var animatedChannelBlock: some View {
        let progress: CGFloat = isChannelListCollapsed ? 0 : 1
        return VStack(spacing: 0) {
            ForEach(viewModel.channelSegments()) { segment in
                switch segment {
                case .open(let channel):
                    // Open rows keep reporting their frame: the selection pill
                    // follows them as the blocks above push them along.
                    animatedChannelRow(channel)
                        .background { rowFrameReporter(for: channel.id) }
                case .hidden(_, let channels):
                    ChannelRevealLayout(progress: progress) {
                        VStack(spacing: 0) {
                            ForEach(channels) { channel in
                                animatedChannelRow(channel)
                            }
                        }
                    }
                    .clipped()
                    // One measurement for the whole block, not one per row.
                    .background { blockBottomReporter }
                }
            }
        }
    }

    /// A channel row inside the container: the same row as a native one, plus
    /// its unread badge drawn in the row itself (the usual badge overlay sits
    /// outside the list and would not be clipped with the block). Kept as
    /// light as possible, since it only lives for the length of the animation:
    /// no context menu, and no per-row frame reporting.
    private func animatedChannelRow(_ channel: TwitchChannel) -> some View {
        // The edge blur is applied once, after the badge, so the badge goes
        // with its row.
        channelRow(channel, appliesEdgeBlur: false)
            .overlay(alignment: .trailing) {
                if channel.unreadCount > 0 {
                    unreadBadgeLabel(count: channel.unreadCount)
                        .padding(.trailing, -Self.unreadBadgeOutset)
                }
            }
            .scrollEdgeBlur()
    }

    /// "Channels" with a trailing disclosure arrow, like the section headers
    /// in Apple's Music sidebar.
    private var channelsHeader: some View {
        Button {
            toggleChannelList()
        } label: {
            HStack {
                Text("Channels")
                Spacer()
                if canCollapseChannelList {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isChannelListCollapsed ? -90 : 0))
                        .animation(Self.channelListAnimation, value: isChannelListCollapsed)
                }
            }
            .padding(.trailing, 4)
            // Makes the empty space between the title and the arrow
            // (the whole header row) part of the hit area.
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Without enough channels there is nothing to collapse, so the
        // header stays a plain label. (`.disabled` would dim the title.)
        .allowsHitTesting(canCollapseChannelList)
        .help(isChannelListCollapsed ? "Show all channels" : "Show only open channels")
        // The header counts as list content for `windowDragTailCatcher`, so
        // that strip never covers the header even when no row is shown.
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: ListContentBottomKey.self,
                    value: proxy.frame(in: .named(Self.listCoordinateSpace)).maxY
                )
            }
        }
        .scrollEdgeBlur()
    }

    /// Reports where a block of rows ends, for `DragTailCatcher`.
    private var blockBottomReporter: some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: ListContentBottomKey.self,
                value: proxy.frame(in: .named(Self.listCoordinateSpace)).maxY
            )
        }
    }

    /// Reports a row's frame (list and global coordinate spaces) through the
    /// preference keys that drive the selection pill, unread badges and
    /// `windowDragTailCatcher`.
    private func rowFrameReporter(for id: String) -> some View {
        GeometryReader { proxy in
            let rowFrame = proxy.frame(in: .named(Self.listCoordinateSpace))
            let globalRowFrame = proxy.frame(in: .global)
            Color.clear.preference(
                key: ListContentBottomKey.self,
                value: rowFrame.maxY
            )
            .preference(key: ChannelRowFramesKey.self, value: [id: globalRowFrame])
        }
    }

    /// Plain section label (no disclosure arrow): "Inbox", and the groups of
    /// search results. Counts as list content for `windowDragTailCatcher`,
    /// like `channelsHeader`.
    private func plainSectionHeader(_ title: String) -> some View {
        Text(title)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: ListContentBottomKey.self,
                        value: proxy.frame(in: .named(Self.listCoordinateSpace)).maxY
                    )
                }
            }
            .scrollEdgeBlur()
    }

    /// A channel row's label starts 16 pt in: the 8 pt status dot plus an
    /// 8 pt gap. The Inbox rows reserve the same width for their icon, so the
    /// labels line up with the channel names.
    private static let inboxIconColumnWidth: CGFloat = 16
    private static let inboxIconSize: CGFloat = 14
    /// Icons are wider than the dot; shifting them left keeps a visible gap
    /// to the label and puts their left edge near the dots'.
    private static let inboxIconNudge: CGFloat = -6

    /// Bell in the system accent color, then "Mentions". Same tap-target
    /// approach as `channelRow` (the whole row).
    private var mentionsRow: some View {
        HStack {
            HStack(spacing: 0) {
                // Outline, filled while this row is the open one. Smaller
                // than the system sidebar icons and nudged left so the label
                // starts where the channel names do (see `inboxIconColumnWidth`).
                Image(systemName: openChannelID == ChannelStore.mentionsChannelID ? "bell.fill" : "bell")
                    .contentTransition(.identity)
                    .animation(nil, value: openChannelID == ChannelStore.mentionsChannelID)
                    .font(.system(size: Self.inboxIconSize))
                    .foregroundStyle(ChannelStore.mentionsIconColor)
                    .frame(width: Self.inboxIconColumnWidth)
                    .offset(x: Self.inboxIconNudge)
                Text("Mentions")
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.primary)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.show(ChannelStore.mentionsChannelID)
        }
        .scrollEdgeBlur()
    }

    /// Message icon in the system accent color, then "Whispers". Built like
    /// `mentionsRow`.
    private var whispersRow: some View {
        HStack {
            HStack(spacing: 0) {
                Image(systemName: openChannelID == ChannelStore.whispersChannelID
                      ? "\(ChannelStore.whispersIconName).fill" : ChannelStore.whispersIconName)
                    .contentTransition(.identity)
                    .animation(nil, value: openChannelID == ChannelStore.whispersChannelID)
                    .font(.system(size: Self.inboxIconSize))
                    .foregroundStyle(ChannelStore.mentionsIconColor)
                    .frame(width: Self.inboxIconColumnWidth)
                    .offset(x: Self.inboxIconNudge)
                Text("Whispers")
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.primary)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.show(ChannelStore.whispersChannelID)
        }
        .scrollEdgeBlur()
    }

    /// A second drag catcher, layered *in front of* the list, that only
    /// occupies the space below the last channel row — from
    /// `geometry.contentBottom` (the real, measured bottom of the row
    /// content) down to wherever the list's assigned area ends. Since it's
    /// an actual view placed on top of the list for that specific strip, it
    /// wins hit-testing there even though the list's own table view
    /// technically extends underneath it too; the padding above it is bare
    /// layout space with nothing drawn, so clicks on the real rows above
    /// still fall straight through to them untouched.
    private var windowDragTailCatcher: some View {
        DragTailCatcher(geometry: geometry)
    }

    private var openChannelID: String? { viewModel.openChannelID }

    /// A compact native-style selection pill drawn behind the List rows.
    /// Its inset keeps the highlight shorter vertically and farther from
    /// the sidebar's horizontal edges.
    @ViewBuilder
    private func selectedChannelHighlight(in container: GeometryProxy) -> some View {
        if let channelID = openChannelID,
           let frame = geometry.rowFrames[channelID] {
            let origin = container.frame(in: .global).origin
            // Drawn outside the rows, so it gets its row's blur from the
            // same position math.
            let amount = Self.edgeBlur.amount(midY: frame.midY - origin.y + Self.blurTopExtension, viewportHeight: container.size.height + Self.blurTopExtension + Self.blurBottomExtension)
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .light ? 0.10 : 0.14))
                .frame(width: frame.width + 40, height: 30)
                .scrollEdgeBlur(amount: amount, spec: Self.edgeBlur)
                .offset(x: frame.minX - origin.x - 20, y: frame.midY - origin.y - 15)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func unreadBadges(in container: GeometryProxy, search: SidebarSearchResults) -> some View {
        let origin = container.frame(in: .global).origin
        // While the channel list animates, its rows draw their own badges.
        // Every row keeps a slot (an empty, badge-sized view) for its badge, so
        // a badge appearing or disappearing is an insertion into / removal from
        // a slot that stays put — which is what lets it pop in and out.
        let badgeChannels = isSearching
            ? search.channels + search.whispers
            : isChannelListAnimating ? [store.mentionsChannel] : store.channels + [store.mentionsChannel]
        ForEach(badgeChannels) { channel in
            if let frame = geometry.rowFrames[channel.id] {
                unreadBadge(count: channel.unreadCount, in: frame, origin: origin, viewportHeight: container.size.height)
            }
        }
        // One badge on the Whispers row for every conversation's unread.
        if let frame = geometry.rowFrames[ChannelStore.whispersChannelID] {
            unreadBadge(count: store.whispers.totalUnread, in: frame, origin: origin, viewportHeight: container.size.height)
        }
    }

    /// How far a badge reaches past the row's content edge, towards the
    /// sidebar's edge. The row content ends 10 pt inside the list's inset and
    /// the selection pill extends 20 pt past it, so the badge sits inside the
    /// pill instead of floating far from its edge and over long names.
    private static let unreadBadgeOutset: CGFloat = 10

    /// Pop in/out of an unread badge, and the roll of its number.
    private static let unreadBadgeAnimation = Animation.spring(response: 0.3, dampingFraction: 0.7)

    /// The system accent colour, like the Mentions bell and the Whispers icon.
    private func unreadBadgeLabel(count: Int) -> some View {
        let shown = SidebarUnreadBadge.displayCount(count)
        return Text(SidebarUnreadBadge.text(forDisplayCount: shown))
            .font(.caption2.bold())
            .contentTransition(.numericText(value: Double(shown)))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(ChannelStore.mentionsIconColor, in: Capsule())
            .foregroundStyle(.white)
            .fixedSize()
    }

    /// The badge's place on a row: a fixed, row-wide strip pinned to the row's
    /// trailing edge, holding the badge when there are unread messages. The
    /// badge grows from nothing and shrinks back (scaling around its own
    /// centre), and the number rolls when the count changes; the strip itself
    /// never moves, so the right edge of the badge stays put as digits change.
    private func unreadBadge(count: Int, in frame: CGRect, origin: CGPoint, viewportHeight: CGFloat) -> some View {
        let amount = Self.edgeBlur.amount(midY: frame.midY - origin.y + Self.blurTopExtension, viewportHeight: viewportHeight + Self.blurTopExtension + Self.blurBottomExtension)
        return ZStack(alignment: .trailing) {
            if count > 0 {
                unreadBadgeLabel(count: count)
                    .transition(.scale(scale: 0.01).combined(with: .opacity))
            }
        }
        // Only a change of the count animates; the strip following its row
        // while scrolling or while the list animates does not.
        // Keyed on the shown value: past the limit the text no longer
        // changes, so new messages there start no animation.
        .animation(Self.unreadBadgeAnimation, value: SidebarUnreadBadge.displayCount(count))
        .frame(width: frame.width + Self.unreadBadgeOutset, height: 18, alignment: .trailing)
        .scrollEdgeBlur(amount: amount, spec: Self.edgeBlur)
        .offset(x: frame.minX - origin.x, y: frame.midY - origin.y - 9)
    }

    /// The whole row is the click target, via a plain tap gesture. It was
    /// once a `Button` with a full-row `.contentShape`, which caused:
    /// 1. A `Button` spanning the full row claims the mouse-down itself
    ///    before the list's native click-and-drag row reordering ever sees
    ///    it, so `.onMove` never fired no matter how the row was dragged.
    /// 2. That same full-width hit area sat in front of the window-drag
    ///    catcher behind the sidebar, so grabbing the window anywhere to
    ///    the right of a short channel name (before reaching the unread
    ///    badge) just selected the channel instead of moving the window.
    /// Problem 1 stays fixed because a plain tap gesture (unlike a `Button`)
    /// doesn't compete with the list's own row-drag recognizer. Problem 2 is
    /// now accepted on purpose: the row's empty space selects the channel
    /// instead of dragging the window; the sidebar's other free space (below
    /// the rows, section headers) still drags it.
    @ViewBuilder
    private func channelRow(_ channel: TwitchChannel, appliesEdgeBlur: Bool = true) -> some View {
        let row = HStack {
            HStack(spacing: 8) {
                Circle()
                    .fill(channel.isLive ? Color.red : Color(red: 0.52, green: 0.52, blue: 0.54))
                    .frame(width: 8, height: 8)
                    // Fades between grey and red when the channel goes live
                    // or offline.
                    .animation(.smooth(duration: 0.3), value: channel.isLive)
                    // Preserve the status-dot color in SwiftUI's translucent
                    // drag snapshot while the List reordering preview moves.
                    .drawingGroup()
                Text(channel.title)
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.primary)
            }

            Spacer()

        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        // The whole row (name, empty space and the unread badge's spot) is
        // the click target. Still a plain tap gesture, not a `Button`, so the
        // list's own row-drag recognizer keeps working for reordering.
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.show(channel.id)
        }
        if appliesEdgeBlur {
            row.scrollEdgeBlur()
        } else {
            row
        }
    }

    // MARK: Search and compose

    private var trimmedSearchQuery: String { viewModel.trimmedSearchQuery }

    private var isSearching: Bool { viewModel.isSearching }

    /// The list while searching: matching channels, then matching whisper
    /// conversations, each under its own plain header. Reordering is off
    /// here, since only some rows are shown.
    @ViewBuilder
    private func searchResults(_ search: SidebarSearchResults) -> some View {
        let channels = search.channels
        let whispers = search.whispers
        if !channels.isEmpty {
            Section {
                ForEach(channels) { channel in
                    channelRow(channel)
                        .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                        .contextMenu { channelContextMenu(channel) }
                        .background { rowFrameReporter(for: channel.id) }
                        .listRowBackground(Color.clear)
                }
            } header: {
                plainSectionHeader("Channels")
            }
        }
        if !whispers.isEmpty {
            Section {
                ForEach(whispers) { conversation in
                    whisperResultRow(conversation)
                        .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
                        .background { rowFrameReporter(for: conversation.id) }
                        .listRowBackground(Color.clear)
                }
            } header: {
                plainSectionHeader("Whispers")
            }
        }
        if channels.isEmpty && whispers.isEmpty {
            Text("No Results")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 36)
                .background { blockBottomReporter }
                .listRowBackground(Color.clear)
        }
    }

    /// A whisper conversation among search results: the person's avatar
    /// (sized like the Inbox icons) and name. Same tap-target approach as
    /// `channelRow`; opens the conversation in the active pane.
    private func whisperResultRow(_ conversation: TwitchChannel) -> some View {
        let peer = ChannelStore.whisperPeerLogin(fromConversationID: conversation.id) ?? conversation.id
        return HStack {
            HStack(spacing: 8) {
                ProfileImageView(url: store.userProfile(for: peer)?.profileImageURL)
                    .frame(width: 22, height: 22)
                    .clipShape(Circle())
                Text(conversation.displayName)
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.primary)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            viewModel.show(conversation.id)
        }
        .task(id: peer) {
            viewModel.loadProfileIfNeeded(login: peer)
        }
        .scrollEdgeBlur()
    }

    @ViewBuilder
    private func channelContextMenu(_ channel: TwitchChannel) -> some View {
        Button("Rename Channel…") {
            viewModel.beginRename(channel)
        }
        Button("Add to Split") {
            viewModel.addToSplit(channel.id)
        }
        .disabled(viewModel.isInSplit(channel.id))
        Divider()
        Button("Leave Channel", role: .destructive) {
            viewModel.leave(channel.id)
        }
    }

    /// The profile button on the left and the compose button on the right.
    private var bottomBar: some View {
        @Bindable var viewModel = viewModel
        return HStack {
            profileButton
            Spacer(minLength: 0)
            composeButton
        }
        // 8 + buttons + 8 = `bottomBarHeight`, which the bottom blur ramp relies on.
        .padding(8)
        .channelEntryAlert(
            isPresented: $isChannelEntryPresented,
            channelName: $viewModel.channelNameEntry,
            confirmTitle: "Add",
            onConfirm: viewModel.addChannelFromEntry
        )
        // The alert can also be opened by the Add Channel hotkey, which
        // doesn't go through the compose menu's own reset of the text field.
        .onChange(of: isChannelEntryPresented) { _, isPresented in
            if isPresented { viewModel.channelNameEntry = "" }
        }
    }

    /// Filters the sidebar to matching channels and whisper conversations.
    /// Looks like the search field at the top of System Settings: a Liquid
    /// Glass capsule with a loupe and "Search", and a system-accent outline
    /// while it is being edited.
    private var searchField: some View {
        @Bindable var viewModel = viewModel
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.secondary)

            TextField("Search", text: $viewModel.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($isSearchFocused)
                .onKeyPress(.escape) {
                    guard !viewModel.searchQuery.isEmpty else { return .ignored }
                    viewModel.searchQuery = ""
                    return .handled
                }

            if !viewModel.searchQuery.isEmpty {
                Button { viewModel.searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: Self.searchFieldHeight)
        .contentShape(Capsule())
        .onTapGesture { isSearchFocused = true }
        .background {
            Color.clear
                .glassEffect(.regular, in: .capsule)
        }
        .overlay {
            // The focus ring, in the system accent color, outside the capsule.
            Capsule()
                .inset(by: -1.5)
                .stroke(Color.accentColor.opacity(0.6), lineWidth: 3)
                .opacity(isSearchFocused ? 1 : 0)
                .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: 0.12), value: isSearchFocused)
    }

    /// The signed-in account's avatar in a round glass button; opens
    /// `ProfileSheet`.
    private var profileButton: some View {
        let name = authManager.displayName ?? authManager.loginName
        return Button {
            isProfilePresented = true
        } label: {
            ProfileImageView(url: authManager.profileImageURL)
                .frame(width: Self.profileAvatarSize, height: Self.profileAvatarSize)
                .clipShape(Circle())
                .frame(width: ContentView.toolbarButtonSize, height: ContentView.toolbarButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help(name ?? "Profile")
        .accessibilityLabel("Profile")
    }

    /// Round glass button, the size of the app's other toolbar buttons,
    /// with a menu to add a channel or start a whisper.
    private var composeButton: some View {
        Menu {
            Button("Add Channel…", systemImage: "number") {
                viewModel.channelNameEntry = ""
                isChannelEntryPresented = true
            }
            Button("New Whisper…", systemImage: ChannelStore.whispersIconName) {
                isNewWhisperPresented = true
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .regular))
                .frame(width: ContentView.toolbarButtonSize, height: ContentView.toolbarButtonSize)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .glassEffect(.regular.interactive(), in: .circle)
        .help("Add Channel or New Whisper")
        .accessibilityLabel("Add Channel or New Whisper")
        .newWhisperPrompt(store: store, isPresented: $isNewWhisperPresented, error: $newWhisperError)
    }
}

