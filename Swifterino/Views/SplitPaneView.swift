import SwiftUI
import AppKit

struct SplitPaneView: View {
    var store: ChannelStore
    let paneID: SplitPane.ID
    let channelID: String?
    var emoteManager: EmoteManager
    let canClose: Bool
    let sidebarControlCenterX: CGFloat
    let splitControlCenterX: CGFloat
    @State private var viewModel: SplitPaneViewModel
    /// Drives the header shake (`ShakeEffect`) when a channel that is already
    /// open here is dragged out of the sidebar.
    @State private var headerShakes: CGFloat = 0
    @State private var latestMessagesTick = 0
    // The three below are bound into `ChatView`. They stay `@State`: SwiftUI
    // can compare a projected `@State` binding, so a pane re-evaluation does
    // not re-run the message list, which a binding built from a view
    // model's key path would not allow.
    @State private var isFollowingLatestMessages = true
    @State private var hasUnreadMessagesBelow = false
    @State private var scrollToLatestRequestID = UUID()
    /// Drives the channel-picker popover opened by tapping the header
    /// bubble. See `channelMenuBubble` for why this replaced a native
    /// `Menu`.
    @State private var isChannelPickerPresented = false
    /// Drives the right-click context popover opened on the header bubble
    /// (Open Stream in Browser / Reconnect / Reload Emotes / Popup overlay).
    /// A separate popover from the channel picker above rather than the
    /// same one with different content, so a left click never has to know
    /// or care that a right-click menu exists.
    @State private var isHeaderContextMenuPresented = false
    /// Drives the user card opened by clicking the channel's avatar above the
    /// header bubble — the same `UserCardView` a chatter's name opens, shown
    /// for the channel's owner.
    @State private var isChannelUserCardPresented = false
    /// Whether this pane's top edge is the window's top edge, i.e. its top
    /// strip is the titlebar band (see `emptyPanePlaceholder`).
    @State private var isAtWindowTop = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: ChannelStore,
        paneID: SplitPane.ID,
        channelID: String?,
        emoteManager: EmoteManager,
        canClose: Bool,
        sidebarControlCenterX: CGFloat,
        splitControlCenterX: CGFloat
    ) {
        self.store = store
        self.paneID = paneID
        self.channelID = channelID
        self.emoteManager = emoteManager
        self.canClose = canClose
        self.sidebarControlCenterX = sidebarControlCenterX
        self.splitControlCenterX = splitControlCenterX
        _viewModel = State(initialValue: SplitPaneViewModel(store: store, paneID: paneID, emoteManager: emoteManager))
    }

    /// Roughly the header bubble's own height (title font + its vertical
    /// padding) plus the header row's outer padding. `ChatView` insets its
    /// scroll content by this much so messages come to rest just below the
    /// header instead of starting underneath it — while still being able to
    /// scroll up *behind* the header's translucent glass, which is what
    /// sells the "one continuous chat" illusion from photo 1.
    static let headerHeight: CGFloat = 64
    static let titlebarClearance: CGFloat = 24
    /// The channel's profile picture floats above the header bubble, iMessage
    /// style: a circle whose bottom edge overlaps the top of the bubble by a few points.
    static let avatarSize: CGFloat = 44
    static let avatarOverlap: CGFloat = 6
    /// The close "x" is `closeButtonSize` wide, overlaid on the header bubble's
    /// trailing edge and then pushed `closeButtonOffset` points outward.
    static let closeButtonSize: CGFloat = 20
    static let closeButtonOffset: CGFloat = 32

    /// Same idea for the input bar at the bottom (`ChatInputView`'s own
    /// height plus its outer padding).
    static let inputHeight: CGFloat = ContentView.toolbarButtonSize + 8

    // No fill of its own: the pane shows the window's native background
    // (drawn by AppKit, with the system's wallpaper tint), so it matches the
    // titlebar and the area beside the sidebar. Painting a flat
    // `Color(nsColor: .windowBackgroundColor)` here resolved to a different,
    // untinted shade. Messages that scroll under the header or the input bar
    // are blurred progressively instead (see `ScrollEdgeBlur`), using the
    // header height and the input bar height as its two edge zones.

    private var kind: SplitPaneKind { SplitPaneKind(channelID: channelID) }
    private var isMentionsPane: Bool { kind == .mentions }
    private var isWhispersListPane: Bool { kind == .whispersList }
    private var whisperPeerLogin: String? { kind.whisperPeerLogin }
    private var isWhisperChatPane: Bool { kind.isWhisperChat }
    private var isRegularChannelPane: Bool { kind == .channel }
    static let mentionsBottomInset: CGFloat = 12

    /// The pane's header and blur measurements (see `SplitPaneHeaderLayout`).
    private var layout: SplitPaneHeaderLayout {
        SplitPaneHeaderLayout(kind: kind, requiresTitlebarClearance: requiresTitlebarClearance)
    }

    private var bottomInset: CGFloat { layout.bottomInset(inputBarHeight: viewModel.inputBarHeight) }

    private var latestMessagesAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.22)
    }

    private var headerTitle: String {
        if isMentionsPane { return "Mentions" }
        if isWhispersListPane { return "Whispers" }
        if let channelID, isWhisperChatPane {
            return store.channel(id: channelID)?.displayName ?? whisperPeerLogin ?? ""
        }
        return channelID.map { "#\($0)" } ?? "Choose channel"
    }

    private var hasHeaderAvatar: Bool { kind.hasHeaderAvatar }

    private var requiresTitlebarClearance: Bool {
        viewModel.avatarOverlapsTitlebarControl || (canClose && viewModel.closeButtonOverlapsTitlebarControl)
    }

    private var chatTopContentInset: CGFloat { layout.chatTopContentInset }

    private var reservedHeaderHeight: CGFloat { layout.reservedHeaderHeight }

    /// Edge blur applies to chats only (channel, Mentions, whisper
    /// conversation); the whisper list keeps its own row-based blur.
    private var showsChatEdgeBlur: Bool {
        guard AppSettings.shared.chatEdgeBlur, !isWhispersListPane, let channelID else { return false }
        return store.channel(id: channelID) != nil
    }

    private var topBlurHeight: CGFloat {
        layout.topBlurHeight(
            hasVisiblePin: hasVisiblePin,
            topAccessoryHeight: viewModel.topAccessoryHeight,
            isSearchPresented: viewModel.isSearchPresented,
            supportsSearch: supportsSearch
        )
    }

    /// The pin of this pane's channel, unless the user hid it. Only real
    /// channel chats have pins.
    private var visiblePin: PinnedChatMessage? {
        guard isRegularChannelPane, let channelID else { return nil }
        return store.channel(id: channelID)?.visiblePinnedMessage
    }

    private var hasVisiblePin: Bool { visiblePin != nil }

    private var topAccessoryTopPadding: CGFloat { layout.accessoryTopPadding }

    private var supportsSearch: Bool { viewModel.supportsSearch(channelID: channelID) }

    private var whisperSearchBarReach: CGFloat {
        layout.whisperSearchBarReach(isSearchPresented: viewModel.isSearchPresented)
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Full-bleed message content: no separate header/divider/input
            // bar reserving their own solid strip of background any more —
            // this scrolls edge-to-edge behind the header and input, which
            // float on top of it, so the chat reads as one continuous
            // surface from the top of the window to the bottom (see photo 1)
            // instead of three visually separate bars stacked on top of it.
            Group {
                if isWhispersListPane {
                    WhisperListView(
                        store: store,
                        paneID: paneID,
                        search: viewModel.whisperSearch,
                        topContentInset: reservedHeaderHeight + whisperSearchBarReach,
                        bottomContentInset: bottomInset
                    )
                        .animation(latestMessagesAnimation, value: viewModel.isSearchPresented)
                        .id(channelID)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .trailing)),
                            removal: .opacity
                        ))
                } else if let channelID, let channel = store.channel(id: channelID) {
                    ChatView(
                        channel: channel,
                        store: store,
                        emoteManager: emoteManager,
                        paneID: paneID,
                        topContentInset: chatTopContentInset,
                        bottomContentInset: bottomInset,
                        jumpRequest: viewModel.searchJumpRequest,
                        // The projected `@State` binding, not a `Binding(get:set:)` built
                        // per evaluation: SwiftUI can compare this one, so a re-evaluation
                        // of the pane (every frame of a window/sidebar resize, every pane
                        // activation) no longer re-runs the whole message list.
                        // `ChatView` animates its own writes to it.
                        isFollowingLatestMessages: $isFollowingLatestMessages,
                        hasUnreadMessagesBelow: $hasUnreadMessagesBelow,
                        scrollToLatestRequestID: $scrollToLatestRequestID
                    )
                        .id(channelID)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .trailing)),
                            removal: .opacity
                        ))
                } else {
                    emptyPanePlaceholder
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: channelID)

            // Progressive blur for messages scrolling under the header (plus
            // the search bar when open) and under the composer. Sits above the
            // list and below the floating controls. The top height follows the
            // header's own animated layout; the bottom one is animated here,
            // because the composer reports its new height without animation.
            // The "Latest messages" button is not part of either height.
            if showsChatEdgeBlur {
                ChatEdgeBlur(
                    topHeight: topBlurHeight,
                    bottomHeight: bottomInset + viewModel.inputPopupHeight,
                    isSearching: viewModel.isSearchPresented && supportsSearch && !hasVisiblePin
                )
                    .animation(
                        reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.22),
                        value: bottomInset + viewModel.inputPopupHeight
                    )
            }

            VStack(spacing: 0) {
                header
                if (viewModel.isSearchPresented || hasVisiblePin), supportsSearch, let channelID, let channel = store.channel(id: channelID) {
                    // The pinned message, the search bar, or the pin card
                    // reshaped into the search bar (see `ChatTopAccessory`).
                    ChatTopAccessory(
                        channel: channel,
                        store: store,
                        emoteManager: emoteManager,
                        showsPin: isRegularChannelPane,
                        isSearching: viewModel.isSearchPresented,
                        focusRequestID: viewModel.searchFocusRequestID,
                        onJump: { viewModel.jump(toMessageID: $0) },
                        onClose: closeSearch
                    )
                    // Measured before the padding below, which `topBlurHeight`
                    // adds itself. Followed with the pane's own animation so
                    // the blur above the list grows and shrinks with the card.
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        withAnimation(latestMessagesAnimation) { viewModel.topAccessoryHeight = height }
                    }
                    .onDisappear { viewModel.topAccessoryHeight = 0 }
                    .id(channelID)
                    .padding(.horizontal, 8)
                    .padding(.top, topAccessoryTopPadding)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .top)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.96, anchor: .top))
                    )
                } else if viewModel.isSearchPresented, isWhispersListPane {
                    // Searches every whisper conversation (names and message
                    // text); laid out exactly like the chat's find bar.
                    WhisperSearchBar(
                        search: viewModel.whisperSearch,
                        focusRequestID: viewModel.searchFocusRequestID,
                        onClose: closeSearch
                    )
                    .padding(.horizontal, 8)
                    .padding(.top, topAccessoryTopPadding)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .top)
                                .combined(with: .opacity)
                                .combined(with: .scale(scale: 0.96, anchor: .top))
                    )
                }
                Spacer(minLength: 0)
                ZStack(alignment: .bottom) {
                    VStack(spacing: 8) {
                        Group {
                            if !isFollowingLatestMessages, !isWhispersListPane {
                                latestMessagesButton
                                    // Slides up from the input bar while growing from
                                    // nothing, and does the same in reverse when it
                                    // goes. The opacity ramp keeps the first and last
                                    // frames from showing a dot of glass at scale ~0.
                                    .transition(
                                        reduceMotion
                                            ? .opacity
                                            : .move(edge: .bottom)
                                                .combined(with: .scale(scale: 0, anchor: .bottom))
                                                .combined(with: .opacity)
                                    )
                            }
                        }
                        if isMentionsPane || isWhispersListPane {
                            Color.clear.frame(height: Self.mentionsBottomInset)
                        } else if let channelID {
                            ChatInputView(channelID: channelID, store: store, emoteManager: emoteManager)
                                .onPreferenceChange(ChatInputHeightKey.self) { viewModel.inputBarHeight = $0 }
                                .onPreferenceChange(ChatInputPopupHeightKey.self) { viewModel.inputPopupHeight = $0 }
                        } else {
                            // Reserves the same height as the real input bar so
                            // an empty split doesn't jump when a channel is
                            // picked for it.
                            Color.clear.frame(height: viewModel.inputBarHeight)
                        }
                    }
                }
                // Full width, as when the (now removed) input fade sized this stack.
                .frame(maxWidth: .infinity)
            }
        }
        .onGeometryChange(for: Bool.self) { geometry in
            SplitPaneHeaderLayout.overlapsTitlebarControl(
                centerX: geometry.frame(in: .named("Swifterino.WindowContent")).midX,
                width: Self.avatarSize,
                margin: 4,
                sidebarControlCenterX: sidebarControlCenterX,
                splitControlCenterX: splitControlCenterX
            )
        } action: { overlapsButton in
            viewModel.avatarOverlapsTitlebarControl = overlapsButton
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.30),
            value: requiresTitlebarClearance
        )
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ChannelStore.windowContentSpace)) } action: { frame in
            store.paneFrames[paneID] = frame
            let atTop = frame.minY <= 1
            if atTop != isAtWindowTop { isAtWindowTop = atTop }
        }
        .onDisappear { store.paneFrames[paneID] = nil }
        // Drag highlights live in a view of their own: they read the store's
        // drag targets, which change while a drag is under way, and reading
        // them here re-evaluated every pane (its chat list included).
        .overlay { PaneDropOverlays(store: store, paneID: paneID) }
        .environment(\.isChatPaneActive, store.isPaneActive(paneID))
        .simultaneousGesture(TapGesture().onEnded { viewModel.activate() })
        .onChange(of: store.shakeRequest) { _, request in
            guard let request, request.channelID == channelID else { return }
            withAnimation(.linear(duration: 0.5)) { headerShakes += 1 }
        }
        .onChange(of: store.paneCommandRequest) { _, request in
            guard let request, request.paneID == paneID else { return }
            switch request.command {
            case .scrollToLatest: scrollToLatestMessages()
            case .findInChat: toggleSearch()
            case .focusInput, .toggleEmotePicker: break
            }
        }
        // Search belongs to one chat: switching the pane's channel ends it.
        .onChange(of: channelID) { viewModel.channelDidChange() }
    }

    private func toggleSearch() {
        viewModel.toggleSearch(channelID: channelID, animation: latestMessagesAnimation)
    }

    private func closeSearch() {
        viewModel.closeSearch(channelID: channelID, animation: latestMessagesAnimation)
    }

    private func scrollToLatestMessages() {
        hasUnreadMessagesBelow = false
        scrollToLatestRequestID = UUID()
        withAnimation(latestMessagesAnimation) {
            isFollowingLatestMessages = true
        }
    }

    /// Sits directly above the input bar inside the same stack, so it rides
    /// up with the input as a multi-line draft grows taller instead of
    /// sitting at a fixed offset from the pane's bottom edge.
    private var latestMessagesButton: some View {
        Label {
            Text("Latest messages")
        } icon: {
            Image(systemName: "arrow.down")
                .symbolEffect(.bounce.down, value: latestMessagesTick)
        }
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .contentShape(Capsule())
            .foregroundStyle(.white)
            .glassEffect(.regular.tint(.accentColor).interactive(), in: .capsule)
            .onTapGesture {
                latestMessagesTick += 1
                scrollToLatestMessages()
            }
            .help(hasUnreadMessagesBelow ? "New messages below — return to the latest" : "Return to the latest messages")
    }

    /// A `ZStack` rather than an `HStack` with a trailing `Spacer` — the close
    /// button needs to hug the trailing edge *without* pulling the bubble off
    /// center, which is exactly what happened before (the bubble's true
    /// center shifted left to make room for the button). Overlaying the close
    /// button on top instead lets the bubble center on the full header width
    /// regardless of whether a close button is present.
    ///
    /// No background of its own any more — it floats directly over the
    /// scrolling messages, which the chat list blurs progressively as they
    /// pass behind it, so the bubble stays legible without needing an opaque
    /// bar underneath.
    private var header: some View {
        ZStack(alignment: .bottom) {
            // The close target is an overlay of the bubble rather than an
            // independent edge-aligned view. This keeps it beside the title
            // at the exact same height, while only the bubble itself takes
            // part in centering.
            VStack(spacing: -Self.avatarOverlap) {
                if isMentionsPane || isWhispersListPane {
                    EmptyView()
                } else if let channelID, let peer = whisperPeerLogin {
                    // The other person's profile picture; their user card
                    // lists what they've whispered in this conversation.
                    channelAvatar(
                        for: peer,
                        userCardChannelID: channelID,
                        displayName: store.channel(id: channelID)?.displayName
                    )
                        .zIndex(1)
                } else if let channelID {
                    // Drawn above the bubble, which comes later in the stack
                    // and would otherwise paint over the overlap.
                    channelAvatar(for: channelID)
                        .zIndex(1)
                }
                channelMenuBubble
                    // The "x" is overlaid on this bubble and offset, and an
                    // offset doesn't change a frame measured on the button
                    // itself, so its collision with the titlebar controls is
                    // derived from the bubble's trailing edge plus that offset.
                    .onGeometryChange(for: Bool.self) { geometry in
                        let bubbleMaxX = geometry.frame(in: .named("Swifterino.WindowContent")).maxX
                        return SplitPaneHeaderLayout.overlapsTitlebarControl(
                            centerX: bubbleMaxX - Self.closeButtonSize / 2 + Self.closeButtonOffset,
                            width: Self.closeButtonSize,
                            margin: 8,
                            sidebarControlCenterX: sidebarControlCenterX,
                            splitControlCenterX: splitControlCenterX
                        )
                    } action: { overlapsButton in
                        viewModel.closeButtonOverlapsTitlebarControl = overlapsButton
                    }
                    .overlay(alignment: .leading) {
                        if isWhisperChatPane {
                            whispersBackButton
                                .offset(x: -32)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if canClose {
                            closeButton
                        }
                    }
            }
            .offset(y: requiresTitlebarClearance ? 0 : -12)
            .modifier(ShakeEffect(shakes: headerShakes))
        }
        // Full width, as when the (now removed) header fade sized this stack.
        .frame(maxWidth: .infinity)
        // When controls occupy the hidden titlebar, the bubble and close
        // target are anchored below that strip as one row, rather than
        // allowing the controls to overlap the title.
        // Lift the avatar and channel bubble when there is room above them.
        // If the avatar would collide with a titlebar control, retain the
        // lower position and reserve the extra header clearance instead.
        // Bottom-aligned inside the reserved height: with no fade filling
        // the ZStack any more, a plain `.frame(height:)` centred the avatar
        // and bubble and left them ~25 pt higher than before.
        .padding(.bottom, 4)
        .frame(height: reservedHeaderHeight, alignment: .bottom)
    }

    /// Returns from a whisper conversation to the list of conversations.
    private var whispersBackButton: some View {
        Button {
            viewModel.showWhispersList()
        } label: {
            Image(systemName: "chevron.left.circle.fill")
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .help("All whispers")
        .accessibilityLabel("All whispers")
    }

    /// The channel's Twitch profile picture, loaded through the same cached
    /// Helix lookup the user card uses (a repeat call is a no-op). Shows a
    /// neutral circle until the image arrives so the header doesn't shift.
    /// Clicking it opens the channel owner's user card, exactly like clicking
    /// a nickname in chat does.
    ///
    /// For a whisper conversation `channelID` is the other person's login;
    /// `userCardChannelID` then names the conversation the card draws its
    /// message list from.
    private func channelAvatar(for channelID: String, userCardChannelID: String? = nil, displayName nameOverride: String? = nil) -> some View {
        let displayName = nameOverride ?? store.channel(id: channelID)?.displayName ?? channelID
        // A plain tap gesture rather than a `Button`: a `Button` claims the
        // mouse-down itself, so the picture could not also be picked up and
        // dragged onto another pane (`paneDragSource`).
        return ProfileImageView(url: store.userProfile(for: channelID)?.profileImageURL)
            .frame(width: Self.avatarSize, height: Self.avatarSize)
            .clipShape(Circle())
            .contentShape(Circle())
            // Soft drop shadow so the picture reads as floating above the bubble.
            .shadow(color: .black.opacity(0.28), radius: 5, x: 0, y: 2)
            .onTapGesture {
                viewModel.loadProfileIfNeeded(login: channelID)
                isChannelUserCardPresented = true
            }
            .accessibilityAddTraits(.isButton)
            .paneDragSource(store: store, paneID: paneID, enabled: true)
        // Right-clicking the picture behaves like right-clicking the header
        // bubble: it opens the bubble's context popover.
        .overlay {
            RightClickCatcher { isHeaderContextMenuPresented = true }
        }
        .help("Click for \(displayName)'s profile")
        .popover(isPresented: $isChannelUserCardPresented, arrowEdge: .bottom) {
            UserCardView(
                login: channelID,
                displayName: displayName,
                channelID: userCardChannelID ?? channelID,
                store: store,
                emoteManager: emoteManager
            )
        }
        .onChange(of: channelID) { isChannelUserCardPresented = false }
        .task(id: channelID) {
            viewModel.loadProfileIfNeeded(login: channelID)
        }
    }

    /// The channel-name control on its own — sized to fit its text (rather
    /// than stretching edge-to-edge like the old full-width header bar),
    /// with a larger font and modest inner padding so it reads as a rounded
    /// "bubble" instead of a thin bar or an oversized one.
    ///
    /// This used to be a native `Menu` styled `.borderlessButton`, but that
    /// control turns out to enforce its own tiny internal minimum click
    /// region on macOS — no combination of padding, frame, or an
    /// invisible full-size overlay actually gets its real NSPopUpButton to
    /// grow past that (an invisible/empty-label attempt just rendered
    /// AppKit's own fallback glyph in the middle instead of stretching). A
    /// plain `Button`, unlike that bridged control, does reliably fill and
    /// respond across its whole given frame — including background and
    /// padding — so the whole capsule opens the channel list now via a
    /// small popover instead of a native pull-down menu.
    /// Whether the live dot is shown in the bubble; what animates it.
    private var isLiveForBubble: Bool {
        guard !isMentionsPane, !isWhispersListPane, let channelID else { return false }
        return store.channel(id: channelID)?.isLive == true
    }

    private var channelMenuBubble: some View {
        // A plain tap gesture rather than a `Button` so the bubble can also be
        // picked up and dragged onto another pane (`paneDragSource`).
        HStack(spacing: 5) {
            if isMentionsPane {
                Image(systemName: "bell")
                    .foregroundStyle(ChannelStore.mentionsIconColor)
            } else if isWhispersListPane {
                Image(systemName: ChannelStore.whispersIconName)
                    .foregroundStyle(ChannelStore.mentionsIconColor)
            } else if let channelID, store.channel(id: channelID)?.isLive == true {
                Circle()
                    .fill(.red)
                    .frame(width: 8, height: 8)
                    .transition(.scale(scale: 0.01).combined(with: .opacity))
            }
            Text(headerTitle)
                .font(.title3.weight(.semibold))
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .contentShape(Capsule())
        .onTapGesture { isChannelPickerPresented = true }
        .accessibilityAddTraits(.isButton)
        .glassEffect(.regular, in: .capsule)
        // Hover: the bubble grows slightly under the pointer.
        .modifier(HoverGrowEffect())
        // The live dot pops in and out, and the capsule glides to its new
        // width when the name changes (a channel swapped into the pane, or a
        // rename) instead of snapping.
        .animation(.smooth(duration: 0.25), value: isLiveForBubble)
        .animation(.smooth(duration: 0.25), value: headerTitle)
        .paneDragSource(store: store, paneID: paneID, enabled: channelID != nil)
        .popover(isPresented: $isChannelPickerPresented, arrowEdge: .bottom) {
            channelPickerList
        }
        // Right-clicking the bubble opens a second, independent popover —
        // same `RightClickCatcher` trick `MessageRowView` uses to give a
        // right click different behavior than the left-click button
        // underneath it — with its own arrow anchored to this same bubble,
        // directly below the channel name as required.
        .overlay {
            if isRegularChannelPane || isWhisperChatPane {
                RightClickCatcher { isHeaderContextMenuPresented = true }
            }
        }
        .popover(isPresented: $isHeaderContextMenuPresented, arrowEdge: .bottom) {
            if let peer = whisperPeerLogin {
                whisperHeaderContextMenu(peerLogin: peer)
            } else if let channelID {
                headerContextMenu(channelID: channelID)
            }
        }
    }

    /// Right-click menu for a whisper conversation's header bubble (and its
    /// avatar): opens the other person's channel in the browser.
    private func whisperHeaderContextMenu(peerLogin: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            headerContextMenuButton("Open Channel", systemImage: "arrow.up.forward") {
                viewModel.openInBrowser(login: peerLogin)
            }
        }
        .padding(6)
        .frame(minWidth: 200)
    }

    /// Right-click menu for the header bubble. Every action reuses an
    /// existing mechanism rather than inventing a new one: `NSWorkspace`
    /// for opening the browser (same as `UserCardView`'s channel-open
    /// button), and `ChannelStore`'s own reconnect/emote-reload/system-
    /// message plumbing for the rest.
    private func headerContextMenu(channelID: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            headerContextMenuButton("Open Stream in Browser", systemImage: "arrow.up.forward") {
                viewModel.openInBrowser(login: channelID)
            }
            headerContextMenuButton("Reconnect", systemImage: "arrow.clockwise") {
                viewModel.reconnect(channelID: channelID)
            }
            headerContextMenuButton("Reload Emotes", systemImage: "face.smiling") {
                viewModel.reloadEmotes(channelID: channelID)
            }
            headerContextMenuButton("Popup Overlay", systemImage: "pip") {
                viewModel.togglePopupOverlay(channelID: channelID)
            }
        }
        .padding(6)
        .frame(minWidth: 200)
    }

    /// One row of `headerContextMenu` — mirrors `channelPickerList`'s own
    /// row styling (plain button, full-width hit target) so the two
    /// popovers anchored to this same bubble read as the same family of
    /// control.
    private func headerContextMenuButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button {
            isHeaderContextMenuPresented = false
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    /// The dropdown content shown by `channelMenuBubble`'s popover — plain
    /// `Button` rows, each filling its own row's full width so (unlike the
    /// bubble's old native menu) there's no dead space inside the popover
    /// either.
    private var channelPickerList: some View {
        // Mentions + Whispers + one row per channel (or the empty hint).
        let rowCount = 2 + max(store.channels.count, 1)
        let visibleRows = min(rowCount, Self.pickerMaxVisibleRows)
        let listHeight = CGFloat(visibleRows) * Self.pickerRowHeight
            + CGFloat(visibleRows - 1) * Self.pickerRowSpacing
            + Self.pickerPadding * 2
        return ScrollView {
            channelPickerRows
        }
        // Always show the scroller, not only while scrolling.
        .scrollIndicators(.visible)
        .frame(minWidth: 160, minHeight: listHeight, maxHeight: listHeight)
        // Keeps the scroller (which spans the scroll view's full height)
        // clear of the popover's top and bottom edges.
        .padding(.vertical, Self.pickerScrollerInset)
    }

    /// Rows are a fixed height so the popover can be capped at exactly
    /// `pickerMaxVisibleRows`; anything beyond that scrolls.
    private static let pickerRowHeight: CGFloat = 30
    private static let pickerRowSpacing: CGFloat = 2
    private static let pickerPadding: CGFloat = 6
    private static let pickerMaxVisibleRows = 5
    private static let pickerScrollerInset: CGFloat = 8

    private var channelPickerRows: some View {
        VStack(alignment: .leading, spacing: Self.pickerRowSpacing) {
            Button {
                viewModel.show(channelID: ChannelStore.mentionsChannelID)
                isChannelPickerPresented = false
            } label: {
                Label {
                    Text("Mentions")
                } icon: {
                    Image(systemName: "bell")
                        .foregroundStyle(ChannelStore.mentionsIconColor)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: Self.pickerRowHeight)
            .contentShape(Rectangle())
            Button {
                viewModel.showWhispersList()
                isChannelPickerPresented = false
            } label: {
                Label {
                    Text("Whispers")
                } icon: {
                    Image(systemName: ChannelStore.whispersIconName)
                        .foregroundStyle(ChannelStore.mentionsIconColor)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: Self.pickerRowHeight)
            .contentShape(Rectangle())
            ForEach(store.channels) { channel in
                Button {
                    viewModel.show(channelID: channel.id)
                    isChannelPickerPresented = false
                } label: {
                    Text(channel.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .frame(height: Self.pickerRowHeight)
                .contentShape(Rectangle())
            }
            if store.channels.isEmpty {
                Text("Add a channel in the sidebar first")
                    .foregroundStyle(.secondary)
                    .padding(10)
            }
        }
        .padding(Self.pickerPadding)
    }

    private var closeButton: some View {
        Button { viewModel.closePane() } label: {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
                .frame(width: Self.closeButtonSize, height: Self.closeButtonSize)
        }
        .buttonStyle(.plain)
        .help("Close split")
        .accessibilityLabel("Close split")
        .offset(x: Self.closeButtonOffset)
    }

    private var emptyPanePlaceholder: some View {
        @Bindable var viewModel = viewModel
        return Button {
            viewModel.beginChannelEntry()
        } label: {
            VStack(spacing: 8) {
                Image(systemName: "rectangle.badge.plus")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                Text("Pick a channel for this split")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .buttonStyle(.plain)
        // The material over the native window background is what makes an
        // empty pane read brighter in Dark mode and darker in Light mode.
        .background(.regularMaterial)
        // The button above covers the whole pane, including the titlebar band
        // at the top of the window, so a press there never reached the window
        // and the window could not be dragged by it. Over that strip, a drag
        // area takes the press instead (the header and its buttons sit above
        // this view and keep their own clicks).
        .overlay(alignment: .top) {
            if isAtWindowTop {
                WindowDragArea()
                    .frame(height: ContentView.topBarHeight)
            }
        }
        .channelEntryAlert(
            isPresented: $viewModel.isChannelEntryPresented,
            channelName: $viewModel.channelName,
            confirmTitle: "Open",
            onConfirm: viewModel.openEnteredChannel
        )
    }
}


/// The three drop zones shown while a channel from the sidebar is held over a
/// pane: a new pane to its left, replacing its chat, or a new pane to its right.
private struct SidebarDropZonesOverlay: View {
    let activeZone: ChannelStore.SplitDropZone

    private func symbol(for zone: ChannelStore.SplitDropZone) -> String {
        switch zone {
        case .left: "rectangle.lefthalf.inset.filled"
        case .center: "rectangle.center.inset.filled"
        case .right, .endOfRow: "rectangle.righthalf.inset.filled"
        }
    }

    private func share(of zone: ChannelStore.SplitDropZone) -> CGFloat {
        zone == .center ? 1 - 2 * ChannelStore.edgeZoneFraction : ChannelStore.edgeZoneFraction
    }

    var body: some View {
        // Zones are exactly the fractions the drop uses (0.15 / 0.70 / 0.15 of
        // the pane's width); each is inset a little so neighbours don't touch.
        GeometryReader { proxy in
            HStack(spacing: 0) {
                ForEach([ChannelStore.SplitDropZone.left, .center, .right], id: \.self) { zone in
                    let isActive = zone == activeZone
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.accentColor.opacity(isActive ? 0.22 : 0.06))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(isActive ? 1 : 0.3), lineWidth: isActive ? 3 : 1)
                        }
                        .overlay {
                            Image(systemName: symbol(for: zone))
                                .font(.system(size: 20, weight: .medium))
                                .foregroundStyle(Color.accentColor.opacity(isActive ? 1 : 0.5))
                        }
                        .padding(4)
                        .frame(width: proxy.size.width * share(of: zone))
                }
            }
        }
    }
}


/// Shakes its view sideways: four swings per whole step of `shakes`, ending
/// back at rest.
private struct ShakeEffect: GeometryEffect {
    var shakes: CGFloat
    var animatableData: CGFloat {
        get { shakes }
        set { shakes = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 8 * sin(shakes * .pi * 2 * 4), y: 0))
    }
}


/// Highlights for a pane while a chat is dragged over it: where the dragged
/// chat would land, and the left / centre / right zones of a channel dragged
/// out of the sidebar. A view of its own so the store's drag targets, which
/// change during a drag, re-evaluate only this overlay and not the pane.
private struct PaneDropOverlays: View {
    var store: ChannelStore
    let paneID: SplitPane.ID

    var body: some View {
        ZStack {
            // Where the dragged chat would land.
            if store.dragTargetPaneID == paneID {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .padding(4)
                    .transition(.opacity)
            }
            // A channel dragged out of the sidebar and held over this pane:
            // left / centre / right drop zones, the one under the pointer lit.
            if let target = store.sidebarDropTarget, target.paneID == paneID, target.zone != .endOfRow {
                SidebarDropZonesOverlay(activeZone: target.zone)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: store.dragTargetPaneID == paneID)
        .animation(.easeOut(duration: 0.12), value: store.sidebarDropTarget)
        .allowsHitTesting(false)
    }
}

/// The header bubble grows slightly under the pointer. The hover flag lives
/// here, so hovering re-evaluates the bubble and not the whole pane.
private struct HoverGrowEffect: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isHovered ? 1.05 : 1)
            .onHover { isHovered = $0 }
            .animation(.smooth(duration: 0.18), value: isHovered)
    }
}
