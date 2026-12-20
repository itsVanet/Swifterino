import SwiftUI
import AppKit

struct ChatView: View {
    var channel: TwitchChannel
    var store: ChannelStore
    var emoteManager: EmoteManager
    var topContentInset: CGFloat
    var bottomContentInset: CGFloat
    /// `false` for the popup overlay, which has no use for a scrollbar.
    var showsScrollIndicators: Bool
    /// `false` for the popup overlay, which cannot be interacted with.
    var allowsTextSelection: Bool
    /// Asks this list to scroll to (and flash) a message — used by the pane's
    /// in-chat search. Each request has its own `id`, so repeats still fire.
    var jumpRequest: ChatJumpRequest?
    @Binding var isFollowingLatestMessages: Bool
    @Binding var hasUnreadMessagesBelow: Bool
    @Binding var scrollToLatestRequestID: UUID

    /// State and logic of this list (see `ChatViewModel`).
    @State private var viewModel: ChatViewModel

    private let bottomAnchorID = "chat-bottom-anchor"

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isChatPaneActive) private var isPaneActive
    @Environment(\.chatTextColorOverride) private var textColorOverride

    /// - Parameter paneID: The split pane hosting this chat; lets it
    ///   recognise a "go to message" request aimed at it. `nil` for the popup
    ///   overlay, which never jumps.
    init(
        channel: TwitchChannel,
        store: ChannelStore,
        emoteManager: EmoteManager,
        paneID: SplitPane.ID? = nil,
        topContentInset: CGFloat = SplitPaneView.headerHeight,
        bottomContentInset: CGFloat = SplitPaneView.inputHeight,
        showsScrollIndicators: Bool = true,
        allowsTextSelection: Bool = true,
        jumpRequest: ChatJumpRequest? = nil,
        isFollowingLatestMessages: Binding<Bool>,
        hasUnreadMessagesBelow: Binding<Bool>,
        scrollToLatestRequestID: Binding<UUID>
    ) {
        self.channel = channel
        self.store = store
        self.emoteManager = emoteManager
        self.topContentInset = topContentInset
        self.bottomContentInset = bottomContentInset
        self.showsScrollIndicators = showsScrollIndicators
        self.allowsTextSelection = allowsTextSelection
        self.jumpRequest = jumpRequest
        _isFollowingLatestMessages = isFollowingLatestMessages
        _hasUnreadMessagesBelow = hasUnreadMessagesBelow
        _scrollToLatestRequestID = scrollToLatestRequestID
        _viewModel = State(initialValue: ChatViewModel(store: store, paneID: paneID))
    }

    /// Writes to the follow state animate (the pane's "Latest messages"
    /// button slides in and out). Built here rather than by the pane, so the
    /// pane can hand over a plain, comparable binding.
    private var animatedFollowing: Binding<Bool> {
        Binding(
            get: { isFollowingLatestMessages },
            set: { value in
                guard value != isFollowingLatestMessages else { return }
                withAnimation(reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.22)) {
                    isFollowingLatestMessages = value
                }
            }
        )
    }

    private var isMentionsFeed: Bool { ChatViewModel.isMentionsFeed(channel) }
    private var isWhisperChat: Bool { ChatViewModel.isWhisperChat(channel) }

    /// Chats are drawn by the native list (`NativeChatList`); whisper
    /// conversations (iMessage-style bubbles) keep the SwiftUI list.
    @ViewBuilder
    var body: some View {
        if isWhisperChat {
            legacyBody
        } else {
            nativeBody
        }
    }

    private var animatesEmotes: Bool {
        switch AppSettings.shared.animatedEmoteMode {
        case .always: return true
        case .activePane: return isPaneActive
        case .never: return false
        }
    }

    @ViewBuilder
    private var nativeBody: some View {
        NativeChatList(
            messages: channel.messages,
            revision: channel.messageRevision,
            store: store,
            emoteManager: emoteManager,
            isMentionsFeed: isMentionsFeed,
            topInset: topContentInset,
            bottomInset: bottomContentInset,
            showsScrollIndicators: showsScrollIndicators,
            allowsSelection: allowsTextSelection,
            textColorOverride: textColorOverride,
            animatesEmotes: animatesEmotes,
            controller: viewModel.nativeController,
            interactions: viewModel.interactions,
            isFollowing: animatedFollowing,
            onRightMouseDown: { event, view in viewModel.handleRightClick(event, in: view, channel: channel) },
            onSwipeScroll: { event in viewModel.handleSwipeScroll(event, channel: channel) },
            swipeState: { (viewModel.swipeReply.messageID, viewModel.swipeReply.offset) },
            onScrollOffset: { y, viewHeight in viewModel.cardModel.scrolled(to: y, viewHeight: viewHeight) }
        )
        // Space in which username taps report their position; the user card
        // popover is anchored to that point.
        .coordinateSpace(name: ChatListInteractions.spaceName)
        .overlay { UserCardAnchor(model: viewModel.cardModel, store: store, emoteManager: emoteManager) }
        .onChange(of: channel.messages.last?.id) {
            // The native list pins itself to the end while following.
            if !isFollowingLatestMessages { hasUnreadMessagesBelow = true }
        }
        .onChange(of: isFollowingLatestMessages) { _, isFollowing in
            followingChanged(isFollowing)
        }
        .onChange(of: viewModel.replyJumpRequest) { _, id in
            guard let id else { return }
            viewModel.replyJumpRequest = nil
            nativeJump(to: id)
        }
        .onChange(of: jumpRequest) { _, request in
            guard let request else { return }
            nativeJump(to: request.messageID)
        }
        .onChange(of: scrollToLatestRequestID) {
            animatedFollowing.wrappedValue = true
            viewModel.nativeController.scrollToBottom()
        }
        .onAppear {
            viewModel.listDidAppear(channel: channel)
            if let targetID = viewModel.takeJumpTarget(channel: channel) {
                DispatchQueue.main.async { nativeJump(to: targetID) }
            }
        }
        .onDisappear { viewModel.listDidDisappear(channel: channel) }
    }

    /// Leaves follow mode, then centres the message and flashes it.
    private func nativeJump(to messageID: String) {
        animatedFollowing.wrappedValue = false
        hasUnreadMessagesBelow = false
        viewModel.nativeController.scroll(toMessage: messageID)
        DispatchQueue.main.async { channel.isAtBottom = false }
    }

    private func messageRow(_ message: TwitchMessage, layout: WhisperThreadLayout) -> some View {
        WhisperBubbleRow(
            message: message,
            isOutgoing: layout.outgoingIDs.contains(message.id),
            showsTimeHeader: layout.timeHeaderIDs.contains(message.id),
            showsTail: layout.tailIDs.contains(message.id)
        )
    }

    /// The whisper conversation list: iMessage-style bubbles in a SwiftUI
    /// scroll view (the native list draws chat lines only).
    @ViewBuilder
    private var legacyBody: some View {
        let layout = viewModel.whisperLayout(for: channel)
        // No inner VStack pairing this with `ChatInputView` any more — the
        // input bar (and the header above) now float on top of this as
        // separate overlays from `SplitPaneView`, so this view is just the
        // full-bleed scrolling message list. The top `safeAreaInset` keeps
        // messages below the header, and the measured bottom spacer lets the
        // final message stop just above the floating composer.
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(channel.messages) { message in
                            messageRow(message, layout: layout)
                                .modifier(ChatRowOnScreenTracking())
                                .id(message.id)
                        }
                        // The composer overlays the bottom of this scroll view.
                        // Keep its measured height inside the scrollable content
                        // so the last message can rest exactly above the composer
                        // when the user reaches the end. When this height changes
                        // (multi-line draft, reply banner), `ScrollPositionObserver`
                        // shifts the scroll offset by the same amount so whatever
                        // sits right above the composer stays there.
                        Color.clear
                            .frame(height: max(0, bottomContentInset))
                            .id(bottomAnchorID)
                    }
                    ScrollPositionObserver(
                        isAtBottom: animatedFollowing,
                        bottomInset: bottomContentInset,
                        onContentSizeChange: {
                            // SwiftUI can commit the message update before the
                            // backing document view has its new height. Re-pin from
                            // the document-view frame notification, which arrives
                            // after that layout has actually changed.
                            guard isFollowingLatestMessages else { return }
                            scrollToLatest(using: proxy)
                        },
                        onRightMouseDown: { event, view in
                            viewModel.handleRightClick(event, in: view, channel: channel)
                        },
                        onSwipeScroll: { event in
                            viewModel.handleSwipeScroll(event, channel: channel)
                        },
                        onScrollOffset: { y, viewHeight in
                            viewModel.cardModel.scrolled(to: y, viewHeight: viewHeight)
                        },
                        onNearTopChange: { isNearTop, height in
                            // Only while reading history; a following chat is
                            // pinned to the end and must keep taking messages.
                            viewModel.frozenContentHeight = (isNearTop && !isFollowingLatestMessages) ? height : nil
                        }
                    )
                        .frame(width: 0, height: 0)
                }
                .frame(height: viewModel.frozenContentHeight, alignment: .topLeading)
            }
            .scrollIndicators(showsScrollIndicators ? .automatic : .hidden)
            // The floating composer covers the bottom of this scroll view, and
            // the spacer inside the content only moves the *messages* above
            // it — the scrollbar track would still run underneath the input
            // box and its buttons. This margin affects the indicators alone.
            .contentMargins(.bottom, max(0, bottomContentInset), for: .scrollIndicators)
            .safeAreaInset(edge: .top) {
                Color.clear.frame(height: topContentInset)
            }
            // Space in which username taps report their position; the user
            // card popover is anchored to that point.
            .coordinateSpace(name: ChatListInteractions.spaceName)
            .overlay { UserCardAnchor(model: viewModel.cardModel, store: store, emoteManager: emoteManager) }
            // The message buffer is capped. Once it reaches that limit,
            // appending a message removes the oldest one and leaves `count`
            // unchanged, so observe the newest message identity instead.
            // This keeps follow mode alive in long-running, fast chats.
            .onChange(of: channel.messages.last?.id) {
                if isFollowingLatestMessages {
                    // No per-message animation: it competes with window
                    // resize/full-screen work on a busy chat.
                    // Defer one run-loop turn and re-check follow state. If
                    // the user starts scrolling up in the same burst as new
                    // messages arrive, a queued scroll must not pull them
                    // back to the bottom.
                    scrollToLatest(using: proxy)
                } else {
                    hasUnreadMessagesBelow = true
                }
            }
            .onChange(of: isFollowingLatestMessages) { _, isFollowing in
                followingChanged(isFollowing)
            }
            // A deliberate button request is separate from the passive
            // scroll-position observer. When the user naturally reaches the
            // bottom, don't issue another scroll command that can fight a
            // slow trackpad scroll at the follow threshold.
            .onChange(of: viewModel.replyJumpRequest) { _, id in
                guard let id else { return }
                viewModel.replyJumpRequest = nil
                jump(to: id, using: proxy)
            }
            .onChange(of: jumpRequest) { _, request in
                guard let request else { return }
                jump(to: request.messageID, using: proxy)
            }
            .onChange(of: scrollToLatestRequestID) {
                // The button also changes the VStack above by disappearing.
                // Scroll after that layout change, then pin once more on the
                // following run-loop turn so the target uses the new content
                // geometry instead of the pre-button layout.
                scrollToLatest(using: proxy)
            }
            // `SplitPaneView` gives this view a fresh identity per
            // channel (`.id(channelID)`), so switching channels mounts a
            // brand-new `ScrollViewReader` here that starts at the top.
            // The `onChange` above only fires on a *new* message
            // arriving, so without this, switching to a channel whose
            // message count doesn't happen to change right afterward
            // just leaves you stranded at the top of its scrollback.
            // Jump to the bottom immediately (no animation — this should
            // feel instant, like it was always there) as soon as this
            // channel's view appears.
            .onAppear {
                // "Go to message" mounts this view for the source channel
                // and leaves a request for it; honour that instead of
                // jumping to the bottom.
                if let targetID = viewModel.takeJumpTarget(channel: channel) {
                    jump(to: targetID, using: proxy)
                } else {
                    DispatchQueue.main.async {
                        proxy.scrollTo(bottomAnchorID, anchor: .bottom)
                    }
                }
            }
        }
        .onAppear { viewModel.listDidAppear(channel: channel) }
        .onDisappear { viewModel.listDidDisappear(channel: channel) }
    }

    /// Mirrors follow mode onto the channel and clears unread state.
    private func followingChanged(_ isFollowing: Bool) {
        viewModel.followingChanged(isFollowing, channel: channel)
        if isFollowing { hasUnreadMessagesBelow = false }
    }

    /// Leaves follow-latest mode first (so neither new messages nor layout
    /// changes re-pin to the bottom), then centers the message. Scrolled in
    /// two passes like `scrollToLatest`: the first pass lands on estimated
    /// row heights of the lazy stack, the second corrects it once the rows
    /// around the target have been laid out.
    private func jump(to messageID: String, using proxy: ScrollViewProxy) {
        animatedFollowing.wrappedValue = false
        hasUnreadMessagesBelow = false
        viewModel.jumpHighlight.show(messageID)
        DispatchQueue.main.async {
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(messageID, anchor: .center)
            }
            // Runs after both `onAppear` handlers, which otherwise leave the
            // channel marked as "at bottom".
            channel.isAtBottom = false
            // The correction pass waits for the glide to finish.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                proxy.scrollTo(messageID, anchor: .center)
            }
        }
    }

    /// Pins the list to its end in two passes (see `jump`). Requests that
    /// arrive while a pin is already queued are dropped: every new message
    /// asks for one from `onChange` *and* again from the document-frame
    /// notification, and a live resize asks on every frame, so without this
    /// a busy chat issued several `scrollTo` calls (each a lazy-stack layout
    /// pass) for what the single queued pin already covers.
    private func scrollToLatest(using proxy: ScrollViewProxy) {
        let pinState = viewModel.pinState
        guard !pinState.isQueued else { return }
        pinState.isQueued = true
        DispatchQueue.main.async {
            guard isFollowingLatestMessages else {
                pinState.isQueued = false
                return
            }
            proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            DispatchQueue.main.async {
                // Cleared before the second pass, so a layout change it
                // causes can queue a new pin.
                pinState.isQueued = false
                guard isFollowingLatestMessages else { return }
                proxy.scrollTo(bottomAnchorID, anchor: .bottom)
            }
        }
    }
}

/// Observes AppKit's backing scroll view, so moving up with a mouse wheel,
/// trackpad, scrollbar or drag all reliably pause automatic scrolling.
private struct ScrollPositionObserver: NSViewRepresentable {
    @Binding var isAtBottom: Bool
    /// Height of the floating composer reserved at the end of the content.
    var bottomInset: CGFloat
    var onContentSizeChange: () -> Void
    /// Right mouse button pressed inside the scroll view; return `true` to
    /// consume the event.
    var onRightMouseDown: (NSEvent, NSView) -> Bool
    /// A scroll event inside the scroll view, offered to the swipe-to-reply
    /// gesture first; return `true` to consume it.
    var onSwipeScroll: (NSEvent) -> Bool
    /// Reports the clip view's vertical offset and the visible height on
    /// every scroll, so the user card can follow its username.
    var onScrollOffset: (CGFloat, CGFloat) -> Void
    /// Called (coalesced, outside AppKit's notification) when the offset
    /// enters or leaves the zone at the top of the scrollback, with the
    /// document height at that moment.
    var onNearTopChange: (Bool, CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isAtBottom: $isAtBottom,
            onContentSizeChange: onContentSizeChange,
            onRightMouseDown: onRightMouseDown,
            onSwipeScroll: onSwipeScroll,
            onScrollOffset: onScrollOffset,
            onNearTopChange: onNearTopChange
        )
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { context.coordinator.attach(to: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isAtBottom = $isAtBottom
        context.coordinator.syncPublishedState()
        context.coordinator.onContentSizeChange = onContentSizeChange
        context.coordinator.onRightMouseDown = onRightMouseDown
        context.coordinator.onSwipeScroll = onSwipeScroll
        context.coordinator.onScrollOffset = onScrollOffset
        context.coordinator.onNearTopChange = onNearTopChange
        context.coordinator.attach(to: nsView)
        context.coordinator.applyScrollerVisibility()
        context.coordinator.noteBottomInset(bottomInset)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class Coordinator {
        var isAtBottom: Binding<Bool>
        var onContentSizeChange: () -> Void
        var onRightMouseDown: (NSEvent, NSView) -> Bool
        var onSwipeScroll: (NSEvent) -> Bool
        var onScrollOffset: (CGFloat, CGFloat) -> Void
        var onNearTopChange: (Bool, CGFloat) -> Void
        private var rightClickMonitor: Any?
        private var isNearTop = false
        private var pendingNearTop: (Bool, CGFloat)?
        /// How far below the top edge the content height already gets pinned,
        /// so it is fixed before a fast flick reaches the edge.
        private static let nearTopZone: CGFloat = 200
        private weak var scrollView: NSScrollView?
        private weak var observedDocumentView: NSView?
        private var observer: NSObjectProtocol?
        private var documentFrameObserver: NSObjectProtocol?
        private var scrollEventMonitor: Any?
        private var liveScrollObservers: [NSObjectProtocol] = []
        /// Whether the *user* is scrolling right now: a trackpad/wheel
        /// gesture (with its momentum tail) or a scroller drag. Only then can
        /// an upward move of the offset mean "stop following". Without this
        /// the observer can't tell the user from layout: in a fast chat at
        /// its scrollback cap every new message also drops the oldest row off
        /// the top of the lazy stack, and SwiftUI compensates by moving the
        /// offset up — which used to switch follow mode off for good.
        private var isLiveScrolling = false
        private var userScrollIntentUntil: TimeInterval = 0
        private static let userScrollIntentLifetime: TimeInterval = 0.3
        private var userIsScrolling: Bool {
            isLiveScrolling || ProcessInfo.processInfo.systemUptime < userScrollIntentUntil
        }
        /// AppKit flashes an overlay scroller whenever the content size
        /// changes — i.e. on every new message. The scroller is therefore kept
        /// invisible (alpha 0) and only revealed while the user scrolls, then
        /// hidden again once its own fade-out has finished.
        private var isScrollerRevealed = false
        private var scrollerHideWork: DispatchWorkItem?
        private static let scrollerRevealLifetime: TimeInterval = 1.5
        private var previousScrollOffsetY: CGFloat?
        private var lastBottomInset: CGFloat?
        private var pendingInsetShift: PendingInsetShift?
        private var lastDocumentHeight: CGFloat?
        /// The most recent document-height change, so an inset update that
        /// arrives *after* the layout it caused can still be matched to it.
        private var recentDocumentHeightChange: (delta: CGFloat, time: TimeInterval)?

        /// A composer-height change waiting for the document view to adopt
        /// its new height. `baseOffsetY` is the offset *before* the change, so
        /// the result doesn't depend on whether AppKit already clamped the
        /// offset while the document shrank.
        private struct PendingInsetShift {
            var baseOffsetY: CGFloat
            var delta: CGFloat
            var timestamp: TimeInterval
        }

        /// A shift that never met a document-height change (e.g. the content
        /// is shorter than the viewport) must not leak into a later,
        /// unrelated layout pass.
        private static let pendingShiftLifetime: TimeInterval = 0.5

        init(
            isAtBottom: Binding<Bool>,
            onContentSizeChange: @escaping () -> Void,
            onRightMouseDown: @escaping (NSEvent, NSView) -> Bool,
            onSwipeScroll: @escaping (NSEvent) -> Bool,
            onScrollOffset: @escaping (CGFloat, CGFloat) -> Void,
            onNearTopChange: @escaping (Bool, CGFloat) -> Void
        ) {
            self.onRightMouseDown = onRightMouseDown
            self.onSwipeScroll = onSwipeScroll
            self.onScrollOffset = onScrollOffset
            self.isAtBottom = isAtBottom
            self.lastPublishedIsAtBottom = isAtBottom.wrappedValue
            self.onContentSizeChange = onContentSizeChange
            self.onNearTopChange = onNearTopChange
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            if let documentFrameObserver { NotificationCenter.default.removeObserver(documentFrameObserver) }
            if let scrollEventMonitor { NSEvent.removeMonitor(scrollEventMonitor) }
            if let rightClickMonitor { NSEvent.removeMonitor(rightClickMonitor) }
            liveScrollObservers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        func attach(to view: NSView) {
            guard let newScrollView = view.enclosingScrollView else { return }
            if let currentScrollView = scrollView, currentScrollView === newScrollView {
                observeDocumentView(newScrollView.documentView)
                return
            }
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            if let documentFrameObserver {
                NotificationCenter.default.removeObserver(documentFrameObserver)
                self.documentFrameObserver = nil
            }
            scrollView = newScrollView
            previousScrollOffsetY = nil
            newScrollView.contentView.postsBoundsChangedNotifications = true
            observer = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: newScrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                self?.updateBottomState()
                if let self, let scrollView = self.scrollView {
                    self.onScrollOffset(scrollView.contentView.bounds.origin.y, scrollView.bounds.height)
                }
            }
            observeDocumentView(newScrollView.documentView)
            // Live scrolls are user-driven only (gesture or scroller drag),
            // never a programmatic `scrollTo`.
            liveScrollObservers.forEach { NotificationCenter.default.removeObserver($0) }
            isLiveScrolling = false
            liveScrollObservers = [
                NotificationCenter.default.addObserver(
                    forName: NSScrollView.willStartLiveScrollNotification,
                    object: newScrollView, queue: .main
                ) { [weak self] _ in
                    self?.isLiveScrolling = true
                    self?.revealScrollerWhileScrolling()
                },
                NotificationCenter.default.addObserver(
                    forName: NSScrollView.didEndLiveScrollNotification,
                    object: newScrollView, queue: .main
                ) { [weak self] _ in
                    self?.isLiveScrolling = false
                    self?.scheduleScrollerHide()
                }
            ]
            applyScrollerVisibility()
            if scrollEventMonitor == nil {
                // Re-evaluate after AppKit applies the user's scroll delta.
                // Content growth can also move the apparent bottom without a
                // user scroll, so follow state is derived from offset motion
                // below rather than treating every wheel event as an intent
                // to leave the bottom.
                scrollEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self, let scrollView = self.scrollView,
                          event.window === scrollView.window else { return event }
                    let point = scrollView.convert(event.locationInWindow, from: nil)
                    guard scrollView.bounds.contains(point) else { return event }
                    if self.onSwipeScroll(event) { return nil }
                    // Marked before AppKit applies the delta, so the bounds
                    // notification it causes already sees the user intent.
                    self.userScrollIntentUntil = ProcessInfo.processInfo.systemUptime + Self.userScrollIntentLifetime
                    self.revealScrollerWhileScrolling()
                    DispatchQueue.main.async { [weak self] in self?.updateBottomState() }
                    return event
                }
            }
            if rightClickMonitor == nil {
                rightClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
                    guard let self, let scrollView = self.scrollView,
                          event.window === scrollView.window else { return event }
                    let point = scrollView.convert(event.locationInWindow, from: nil)
                    guard scrollView.bounds.contains(point) else { return event }
                    return self.onRightMouseDown(event, scrollView) ? nil : event
                }
            }
            updateBottomState()
        }

        /// Also called on every SwiftUI update, so a scroller AppKit or
        /// SwiftUI has recreated starts out hidden too.
        func applyScrollerVisibility() {
            scrollView?.verticalScroller?.alphaValue = isScrollerRevealed ? 1 : 0
        }

        private func revealScrollerWhileScrolling() {
            isScrollerRevealed = true
            applyScrollerVisibility()
            scrollerHideWork?.cancel()
            // A live scroll hides it when it ends instead.
            if !isLiveScrolling { scheduleScrollerHide() }
        }

        private func scheduleScrollerHide() {
            scrollerHideWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isLiveScrolling else { return }
                self.isScrollerRevealed = false
                self.applyScrollerVisibility()
            }
            scrollerHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.scrollerRevealLifetime, execute: work)
        }

        func detach() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
            if let documentFrameObserver {
                NotificationCenter.default.removeObserver(documentFrameObserver)
                self.documentFrameObserver = nil
            }
            if let scrollEventMonitor {
                NSEvent.removeMonitor(scrollEventMonitor)
                self.scrollEventMonitor = nil
            }
            if let rightClickMonitor {
                NSEvent.removeMonitor(rightClickMonitor)
                self.rightClickMonitor = nil
            }
            liveScrollObservers.forEach { NotificationCenter.default.removeObserver($0) }
            liveScrollObservers = []
            isLiveScrolling = false
            scrollerHideWork?.cancel()
            scrollerHideWork = nil
            scrollView = nil
            observedDocumentView = nil
            previousScrollOffsetY = nil
            pendingInsetShift = nil
            lastDocumentHeight = nil
            recentDocumentHeightChange = nil
            isNearTop = false
            pendingNearTop = nil
        }

        private func observeDocumentView(_ documentView: NSView?) {
            guard let documentView, observedDocumentView !== documentView else { return }
            if let documentFrameObserver {
                NotificationCenter.default.removeObserver(documentFrameObserver)
                self.documentFrameObserver = nil
            }
            observedDocumentView = documentView
            lastDocumentHeight = documentView.frame.height
            documentView.postsFrameChangedNotifications = true
            documentFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: documentView,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.noteDocumentHeightChange()
                // The shift goes first so it lands in the same layout pass
                // that grew/shrank the document, before the follow-mode
                // re-pin below looks at the result.
                self.applyPendingInsetShift()
                self.onContentSizeChange()
            }
        }

        private func noteDocumentHeightChange() {
            guard let height = observedDocumentView?.frame.height else { return }
            if let lastDocumentHeight, abs(height - lastDocumentHeight) > 0.5 {
                recentDocumentHeightChange = (height - lastDocumentHeight, ProcessInfo.processInfo.systemUptime)
            }
            lastDocumentHeight = height
        }

        /// Called on every SwiftUI update. SwiftUI may run this either before
        /// or after the document view adopts its new height, so both orders
        /// are handled: if that layout already happened, shift right now;
        /// otherwise remember the change and shift from the document-frame
        /// notification once the new layout exists.
        func noteBottomInset(_ inset: CGFloat) {
            let previous = lastBottomInset
            lastBottomInset = inset
            guard let previous, abs(inset - previous) > 0.5, let scrollView else { return }
            let delta = inset - previous
            let now = ProcessInfo.processInfo.systemUptime

            if let change = recentDocumentHeightChange,
               now - change.time < Self.pendingShiftLifetime,
               change.delta * delta > 0,
               abs(change.delta) >= abs(delta) - 1 {
                // The document already grew/shrank for this inset change.
                recentDocumentHeightChange = nil
                let clipView = scrollView.contentView
                // When shrinking, AppKit has already clamped an offset that
                // was at the end; that offset is correct as it is.
                if delta > 0 || !isScrolledToEnd(scrollView) {
                    moveOffset(of: scrollView, from: clipView.bounds.origin.y, by: delta)
                }
                return
            }

            if var pending = pendingInsetShift, now - pending.timestamp < Self.pendingShiftLifetime {
                pending.delta += delta
                pending.timestamp = now
                pendingInsetShift = pending
            } else {
                pendingInsetShift = PendingInsetShift(
                    baseOffsetY: scrollView.contentView.bounds.origin.y,
                    delta: delta,
                    timestamp: now
                )
            }
        }

        /// Messenger-style behavior: when the composer grows by N points the
        /// content moves up by N so nothing gets covered, and when it shrinks
        /// the content moves back down. Works the same at the bottom (stays
        /// pinned) and while reading history (the message above the composer
        /// stays above it).
        private func applyPendingInsetShift() {
            guard let pending = pendingInsetShift else { return }
            pendingInsetShift = nil
            guard ProcessInfo.processInfo.systemUptime - pending.timestamp < Self.pendingShiftLifetime,
                  let scrollView else { return }
            moveOffset(of: scrollView, from: pending.baseOffsetY, by: pending.delta)
        }

        private func moveOffset(of scrollView: NSScrollView, from base: CGFloat, by delta: CGFloat) {
            let clipView = scrollView.contentView
            var rect = clipView.bounds
            rect.origin.y = base + delta
            let target = clipView.constrainBoundsRect(rect).origin
            guard abs(target.y - clipView.bounds.origin.y) > 0.5 else { return }
            clipView.scroll(to: target)
            scrollView.reflectScrolledClipView(clipView)
        }

        private func isScrolledToEnd(_ scrollView: NSScrollView) -> Bool {
            guard let documentView = scrollView.documentView else { return true }
            return documentView.bounds.height - NSMaxY(scrollView.contentView.bounds) <= 1
        }

        /// Tracks whether the offset is within `nearTopZone` of the top edge
        /// (or stretched past it by the elastic bounce). The top edge comes
        /// from the clip view's own constraint, so it includes the header inset.
        private func updateNearTopState(in scrollView: NSScrollView, documentView: NSView) {
            let clipView = scrollView.contentView
            var farAbove = clipView.bounds
            farAbove.origin.y = -1_000_000
            let topEdge = clipView.constrainBoundsRect(farAbove).origin.y
            let nearTop = clipView.bounds.origin.y < topEdge + Self.nearTopZone
            guard nearTop != isNearTop else { return }
            isNearTop = nearTop
            // Same deferral as `publishIsAtBottom`: this runs inside AppKit's
            // bounds notification, possibly mid SwiftUI update.
            let alreadyScheduled = pendingNearTop != nil
            pendingNearTop = (nearTop, documentView.frame.height)
            guard !alreadyScheduled else { return }
            Task { @MainActor [weak self] in
                guard let self, let latest = self.pendingNearTop else { return }
                self.pendingNearTop = nil
                self.onNearTopChange(latest.0, latest.1)
            }
        }

        private func updateBottomState() {
            guard let scrollView, let documentView = scrollView.documentView else { return }
            updateNearTopState(in: scrollView, documentView: documentView)
            let visibleBottom = NSMaxY(scrollView.contentView.bounds)
            let distanceFromBottom = documentView.bounds.height - visibleBottom
            let currentOffsetY = scrollView.contentView.bounds.origin.y
            // Use separate thresholds for leaving and re-entering follow mode.
            // The gap prevents small layout/scroll rounding changes at the
            // boundary from repeatedly toggling the latest-messages control.
            let threshold: CGFloat = lastPublishedIsAtBottom ? 20 : 2
            let isAtBottomNow = distanceFromBottom <= threshold
            if isAtBottomNow {
                publishIsAtBottom(true)
            } else if userIsScrolling,
                      let previousScrollOffsetY,
                      currentOffsetY < previousScrollOffsetY - 0.5 {
                // Only upward movement of the clip-view offset *caused by the
                // user* means they left the latest messages. Growing chat
                // content increases distanceFromBottom while leaving the
                // offset unchanged, and trimming the oldest row of a full
                // buffer moves the offset up without anyone scrolling; neither
                // may cancel follow mode.
                publishIsAtBottom(false)
            }
            previousScrollOffsetY = currentOffsetY
        }

        /// The last value handed to the binding (or about to be), used for
        /// the leave/re-enter hysteresis so it doesn't depend on whether
        /// SwiftUI has already applied the write.
        private var lastPublishedIsAtBottom = true
        private var pendingPublishedIsAtBottom: Bool?

        /// Picks up changes made from outside the observer (e.g. the
        /// "Latest messages" button), unless one of ours is still in flight.
        func syncPublishedState() {
            if pendingPublishedIsAtBottom == nil {
                lastPublishedIsAtBottom = isAtBottom.wrappedValue
            }
        }

        /// AppKit posts bounds-change notifications synchronously while
        /// SwiftUI is still applying a view update (its own layout moves the
        /// clip view), and writing a `@State`-backed binding there is
        /// undefined behavior. Only changed values are written, and the write
        /// is handed to the main actor after the current update finishes;
        /// bursts coalesce into the latest value.
        private func publishIsAtBottom(_ value: Bool) {
            guard value != lastPublishedIsAtBottom else { return }
            lastPublishedIsAtBottom = value
            let alreadyScheduled = pendingPublishedIsAtBottom != nil
            pendingPublishedIsAtBottom = value
            guard !alreadyScheduled else { return }
            Task { @MainActor [weak self] in
                guard let self, let latest = self.pendingPublishedIsAtBottom else { return }
                self.pendingPublishedIsAtBottom = nil
                if self.isAtBottom.wrappedValue != latest {
                    self.isAtBottom.wrappedValue = latest
                }
            }
        }
    }
}

/// Hosts the user-card popover on a pane-sized, non-interactive layer and
/// aims it at the clicked username, tracking the scroll offset.
private struct UserCardAnchor: View {
    @Bindable var model: UserCardModel
    let store: ChannelStore
    let emoteManager: EmoteManager

    var body: some View {
        // `scrollY` is read only when a card is open, so a closed card never
        // makes this view update while the chat scrolls.
        // A few points of breathing room between the name and the card.
        let rect: CGRect = model.target == nil ? .zero : model.currentAnchorRect.insetBy(dx: 0, dy: -4)
        Color.clear
            .allowsHitTesting(false)
            .popover(
                item: $model.target,
                attachmentAnchor: .rect(.rect(rect)),
                arrowEdge: .bottom
            ) { target in
                UserCardView(
                    login: target.login,
                    displayName: target.displayName,
                    channelID: target.channelID,
                    store: store,
                    emoteManager: emoteManager
                )
            }
    }
}
