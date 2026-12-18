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

/// Scrolls the sidebar list while a channel row is being dragged to reorder it.
///
/// The native `List` reordering drag (`.onMove`) only autoscrolls at the very
/// edge of the underlying scroll view, which here lies under the titlebar
/// area and the bottom panel, so in practice a long list never moved. This
/// watches for a press that starts on a channel row and, while the button
/// stays down and the pointer is near (or past) the top or bottom of the
/// *visible* part of the list, scrolls the list itself. The native drag keeps
/// running untouched, so the drop target follows the scrolling.
///
/// Placed as a `.background` of the list: its frame is the list's frame, from
/// which the visible viewport is derived (`topInset` is the titlebar clearance).
private struct SidebarDragAutoscroll: NSViewRepresentable {
    var isEnabled: Bool
    var topInset: CGFloat
    /// The channel whose reorderable row sits at this point (SwiftUI window
    /// coordinates, top-left origin), if any.
    var channelAt: (CGPoint) -> String?
    /// While a row is dragged: the pointer in window coordinates once it has
    /// left the sidebar (nil while still over it), and the current uptime.
    /// Lets the store offer "drop on a chat to split" (`ChannelStore`'s
    /// sidebar drag).
    var onSplitDrag: (String, CGPoint?, TimeInterval) -> Void
    /// The button went up (`drop` true) or the drag was abandoned.
    var onSplitDragEnd: (_ drop: Bool) -> Void
    /// Whenever this changes the list jumps back to its top. The sidebar's
    /// search swaps the whole list content, and the table kept its old
    /// offset, which could sit past the end of the (shorter) results and
    /// leave the list showing nothing.
    var scrollToTopKey: String = ""

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.scrollToTopKey = scrollToTopKey
        return view
    }

    func updateNSView(_ view: TrackerView, context: Context) {
        if view.scrollToTopKey != scrollToTopKey {
            view.scrollToTopKey = scrollToTopKey
            view.scrollListToTop()
        }
        view.isEnabled = isEnabled
        view.topInset = topInset
        view.channelAt = channelAt
        view.onSplitDrag = onSplitDrag
        view.onSplitDragEnd = onSplitDragEnd
    }

    static func dismantleNSView(_ view: TrackerView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class TrackerView: NSView {
        var isEnabled = true
        var topInset: CGFloat = 0
        var channelAt: (CGPoint) -> String? = { _ in nil }
        var onSplitDrag: (String, CGPoint?, TimeInterval) -> Void = { _, _, _ in }
        var onSplitDragEnd: (Bool) -> Void = { _ in }
        var scrollToTopKey = ""
        private var pressedChannelID: String?

        private var mouseDownMonitor: Any?
        private var timer: Timer?
        private var pressStart: NSPoint?
        private var lastTick: TimeInterval = 0

        /// Distance from the viewport edge in which scrolling starts.
        private static let edgeZone: CGFloat = 48
        /// Scroll speed at full depth, in points per second.
        private static let maxSpeed: CGFloat = 900
        /// The press must move this far before it counts as a drag.
        private static let dragThreshold: CGFloat = 4

        // Never claims clicks; the list and the window-drag catcher keep them.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                MainActor.assumeIsolated { self?.handleMouseDown(event) }
                return event
            }
        }

        func stopMonitoring() {
            if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
            mouseDownMonitor = nil
            stopTimer()
        }

        private func handleMouseDown(_ event: NSEvent) {
            guard isEnabled, let window, event.window === window else { return }
            let local = convert(event.locationInWindow, from: nil)
            guard bounds.contains(local) else { return }
            // Only presses on the visible list count. This view also spans
            // the titlebar clearance (`topInset`), where rows that were
            // scrolled up still sit, hidden behind the chrome; a press there
            // drags the window, and treating it as a row press made the
            // tracker autoscroll the list to the top while the window moved
            // (the pointer stays in the top edge zone during a window drag).
            let fromTop = isFlipped ? local.y : bounds.height - local.y
            guard fromTop >= topInset else { return }
            // SwiftUI's global space: window content, origin at the top left.
            let contentHeight = window.contentView?.bounds.height ?? window.frame.height
            let swiftUIPoint = CGPoint(x: event.locationInWindow.x, y: contentHeight - event.locationInWindow.y)
            guard let channelID = channelAt(swiftUIPoint) else { return }
            pressedChannelID = channelID
            pressStart = NSEvent.mouseLocation
            lastTick = ProcessInfo.processInfo.systemUptime
            startTimer()
        }

        private func startTimer() {
            guard timer == nil else { return }
            // `.common` so it also fires while AppKit tracks the drag.
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }

        private func stopTimer() {
            timer?.invalidate()
            timer = nil
            pressStart = nil
            pressedChannelID = nil
        }

        private func endDrag(drop: Bool) {
            let hadDrag = pressedChannelID != nil
            stopTimer()
            if hadDrag { onSplitDragEnd(drop) }
        }

        private func tick() {
            let now = ProcessInfo.processInfo.systemUptime
            let dt = min(now - lastTick, 0.1)
            lastTick = now

            guard NSEvent.pressedMouseButtons & 1 != 0 else {
                endDrag(drop: true)
                return
            }
            guard isEnabled,
                  let window, let start = pressStart,
                  let scrollView = Self.listScrollView(near: self) else {
                endDrag(drop: false)
                return
            }
            let mouse = NSEvent.mouseLocation
            guard hypot(mouse.x - start.x, mouse.y - start.y) > Self.dragThreshold else { return }

            // Pointer in this view's coordinates, y measured from the top.
            let inWindow = window.convertPoint(fromScreen: mouse)
            let local = convert(inWindow, from: nil)
            let y = isFlipped ? local.y : bounds.height - local.y
            // Dragged sideways out of the sidebar (e.g. onto a chat pane):
            // no autoscroll, but the store tracks which pane is underneath.
            let contentHeight = window.contentView?.bounds.height ?? window.frame.height
            let windowPoint = CGPoint(x: inWindow.x, y: contentHeight - inWindow.y)
            let leftSidebar = local.x < -20 || local.x > bounds.width + 20
            if let channelID = pressedChannelID {
                onSplitDrag(channelID, leftSidebar ? windowPoint : nil, now)
            }
            guard !leftSidebar else { return }

            let top = topInset
            let bottom = bounds.height
            let zone = Self.edgeZone
            var direction: CGFloat = 0
            var depth: CGFloat = 0
            if y < top + zone {
                direction = -1
                depth = (top + zone - y) / zone
            } else if y > bottom - zone {
                direction = 1
                depth = (y - (bottom - zone)) / zone
            }
            guard direction != 0 else { return }
            // Faster the closer to (and further past) the edge, eased.
            let t = min(max(depth, 0), 1.5)
            let eased = min(t, 1) * min(t, 1)
            let speed = Self.maxSpeed * eased * (1 + max(0, t - 1))
            scroll(scrollView, by: direction * speed * CGFloat(dt))
        }

        /// Puts the list at its very top (the top inset included).
        func scrollListToTop() {
            guard let scrollView = Self.listScrollView(near: self),
                  let document = scrollView.documentView else { return }
            let clip = scrollView.contentView
            let insets = scrollView.contentInsets
            var origin = clip.bounds.origin
            origin.y = document.isFlipped
                ? -insets.top
                : max(-insets.bottom, document.frame.height - clip.bounds.height + insets.top)
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }

        private func scroll(_ scrollView: NSScrollView, by delta: CGFloat) {
            guard let document = scrollView.documentView else { return }
            let clip = scrollView.contentView
            let insets = scrollView.contentInsets
            let minY = -insets.top
            let maxY = max(minY, document.frame.height - clip.bounds.height + insets.bottom)
            var origin = clip.bounds.origin
            let signed = document.isFlipped ? delta : -delta
            let newY = min(max(origin.y + signed, minY), maxY)
            guard abs(newY - origin.y) > 0.01 else { return }
            origin.y = newY
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }

        /// The sidebar list's scroll view: the table-backed one whose frame
        /// overlaps `view`.
        private static func listScrollView(near view: NSView) -> NSScrollView? {
            guard let root = view.window?.contentView else { return nil }
            let target = view.convert(view.bounds, to: nil)
            var best: (NSScrollView, CGFloat)?
            var stack: [NSView] = [root]
            while let current = stack.popLast() {
                if let scrollView = current as? NSScrollView, scrollView.documentView is NSTableView {
                    let frame = scrollView.convert(scrollView.bounds, to: nil)
                    let overlap = frame.intersection(target)
                    if !overlap.isNull {
                        let area = overlap.width * overlap.height
                        if area > (best?.1 ?? 0) { best = (scrollView, area) }
                    }
                }
                stack.append(contentsOf: current.subviews)
            }
            return best?.0
        }
    }
}

struct SidebarView: View {
    var store: ChannelStore
    var authManager: TwitchAuthManager
    @Binding var isChannelEntryPresented: Bool
    @Binding var isProfilePresented: Bool
    @Environment(\.colorScheme) private var colorScheme
    /// Text in the sidebar's search field. Non-empty switches the list to
    /// matching channels and whisper conversations.
    @State private var searchQuery = ""
    @FocusState private var isSearchFocused: Bool
    /// Owned by `ContentView`, like the channel prompt: the floating sidebar
    /// must stay open while either prompt is up, or it would take the alert
    /// away with it.
    @Binding var isNewWhisperPresented: Bool
    @Binding var newWhisperError: String?
    @State private var channelNameEntry = ""
    /// "Rename Channel" prompt: same alert as adding a channel, filled with
    /// the channel's current name.
    @State private var renameChannelID: String?
    @State private var renameText = ""
    @State private var isRenamePresented = false
    /// User's choice to show only the channels currently open in a pane.
    /// Only takes effect while the arrow is offered (see
    /// `isChannelListCollapsed`).
    @AppStorage("sidebarChannelListCollapsed") private var collapseChannelList = false

    /// True only while the Channels group is sliding open or shut. In that
    /// short window the channels are drawn as one container row (see
    /// `animatedChannelBlock`) so they can move as a single unit; the rest of
    /// the time they are the ordinary native `List` rows.
    @State private var isChannelListAnimating = false
    /// Counts toggles. Only the latest one may end the animation, so the
    /// completion or safety timer of an earlier, superseded toggle can't cut a
    /// newer animation short.
    @State private var channelListToggleGeneration = 0
    /// The slide's timing, shared by the list and the chevron so they move
    /// together. A smooth (non-bouncy) curve; short enough to feel immediate.
    private static let channelListAnimation = Animation.smooth(duration: 0.22)
    /// The selection pill moving from one row to another.
    private static let selectionSlideAnimation = Animation.smooth(duration: 0.28)

    /// The single run-loop turn between swapping the container in and starting
    /// the animation; clicks in that instant are ignored.
    @State private var isChannelListStarting = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The arrow only appears once the list is long enough to be worth
    /// collapsing.
    private static let collapsibleChannelCount = 4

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
        List {
            if isSearching {
                searchResults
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
                unreadBadges(in: proxy)
                    .allowsHitTesting(false)
            }
        }
        .channelEntryAlert(
            isPresented: $isRenamePresented,
            channelName: $renameText,
            confirmTitle: "Rename",
            title: "Rename channel",
            message: "Enter a new name for this channel. Leave it empty to use the original name.",
            onConfirm: {
                if let id = renameChannelID { store.renameChannel(id, to: renameText) }
            }
        )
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
                    store.channels.first { geometry.rowFrames[$0.id]?.contains(point) == true }?.id
                },
                onSplitDrag: { channelID, point, now in
                    store.updateSidebarDrag(channelID: channelID, at: point, now: now)
                },
                onSplitDragEnd: { drop in
                    if drop { store.finishSidebarDrag() } else { store.cancelSidebarDrag() }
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
    private var canCollapseChannelList: Bool {
        store.channels.count >= Self.collapsibleChannelCount
    }

    /// Collapsed only while the arrow exists, so a list that shrinks back
    /// below the threshold never stays stuck hiding channels.
    private var isChannelListCollapsed: Bool {
        collapseChannelList && canCollapseChannelList
    }

    /// Every channel currently shown in any split pane.
    private var openChannelIDs: Set<String> {
        Set(store.layoutStructure.flatMap { $0 }.compactMap(\.channelID))
    }

    /// Drag-to-reorder, unavailable while rows are hidden.
    private var channelMoveAction: ((IndexSet, Int) -> Void)? {
        guard !isChannelListCollapsed else { return nil }
        return { source, destination in
            store.moveChannels(fromOffsets: source, toOffset: destination)
        }
    }

    /// All channels, or — when collapsed — only the opened ones (one if a
    /// single chat is open, all of them once the view is split), in the
    /// list's usual order.
    private var displayedChannels: [TwitchChannel] {
        guard isChannelListCollapsed else { return store.channels }
        let open = openChannelIDs
        return store.channels.filter { open.contains($0.id) }
    }

    // MARK: Collapse / expand animation

    /// Expands or collapses the channel list with the whole list sliding as
    /// one block from behind (or back behind) the "Channels" header.
    ///
    /// It can't be done with the native rows: each is its own table cell and
    /// animates its own insertion, removal and move, so rows cross each other
    /// and nothing clips them at a shared edge. Instead, for the duration of
    /// the animation the channels are drawn as one container row (see
    /// `animatedChannelBlock`), whose single `progress` value moves every
    /// hidden block together. The visibility rules are untouched: that
    /// container shows exactly the rows `displayedChannels` would, at both
    /// ends of the animation, so swapping it in and out is seamless.
    private func toggleChannelList() {
        guard !isChannelListStarting else { return }
        guard !reduceMotion else {
            collapseChannelList.toggle()
            return
        }
        channelListToggleGeneration += 1
        let generation = channelListToggleGeneration

        func animate() {
            withAnimation(Self.channelListAnimation, completionCriteria: .logicallyComplete) {
                collapseChannelList.toggle()
            } completion: {
                finishChannelListAnimation(generation)
            }
            // Safety net: when nothing is left to animate (every channel is
            // open, so there is no hidden block) the completion may never
            // come, and the list must not stay in its container form.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                finishChannelListAnimation(generation)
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
                isChannelListStarting = false
                animate()
            }
        }
    }

    /// Leaves container form — but only if `generation` is still the latest
    /// toggle; a superseded one does nothing.
    private func finishChannelListAnimation(_ generation: Int) {
        guard generation == channelListToggleGeneration, isChannelListAnimating else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { isChannelListAnimating = false }
    }

    /// The channels, in order, as runs: each open channel stands alone (it
    /// stays put whatever the state), and every stretch of channels between
    /// them is one hidden block that is shown or hidden as a unit.
    private enum ChannelSegment: Identifiable {
        case open(TwitchChannel)
        case hidden(firstID: String, channels: [TwitchChannel])

        var id: String {
            switch self {
            case .open(let channel): return channel.id
            case .hidden(let firstID, _): return "hidden-" + firstID
            }
        }
    }

    private var channelSegments: [ChannelSegment] {
        let open = openChannelIDs
        var segments: [ChannelSegment] = []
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

    /// All channels as one container. Open channels are ordinary rows; each
    /// run of other channels is a single block driven by one shared
    /// `progress` (0 = hidden, 1 = shown) and clipped to its own frame, so it
    /// emerges from behind whatever sits above it — the "Channels" header for
    /// the first block — and slides back behind it. No row has an offset,
    /// transition or animation of its own.
    private var animatedChannelBlock: some View {
        let progress: CGFloat = isChannelListCollapsed ? 0 : 1
        return VStack(spacing: 0) {
            ForEach(channelSegments) { segment in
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
            store.showInActivePane(ChannelStore.mentionsChannelID)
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
            store.showInActivePane(ChannelStore.whispersChannelID)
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

    /// The channel shown in the pane the user last interacted with. On
    /// startup, when no pane has been focused yet, use the first pane.
    private var openChannelID: String? {
        let id: String?
        if let activePaneID = store.activePaneID,
           let activePane = store.layoutStructure.lazy.flatMap({ $0 }).first(where: { $0.id == activePaneID }) {
            id = activePane.channelID
        } else {
            id = store.layoutStructure.first?.first?.channelID
        }
        // Any single whisper conversation highlights the Whispers row —
        // or its own row when it is listed among search results.
        if let id, ChannelStore.isWhisperConversationID(id) {
            if isSearching, whisperSearchResults.contains(where: { $0.id == id }) { return id }
            return ChannelStore.whispersChannelID
        }
        return id
    }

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
    private func unreadBadges(in container: GeometryProxy) -> some View {
        let origin = container.frame(in: .global).origin
        // While the channel list animates, its rows draw their own badges.
        // Every row keeps a slot (an empty, badge-sized view) for its badge, so
        // a badge appearing or disappearing is an insertion into / removal from
        // a slot that stays put — which is what lets it pop in and out.
        let badgeChannels = isSearching
            ? channelSearchResults + whisperSearchResults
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

    /// The largest count a sidebar badge spells out; above it the badge
    /// reads "+9999".
    private static let unreadBadgeLimit = 9_999

    /// The count capped one past the limit, so every count above it maps to
    /// the same value (and the same "+9999" text).
    private static func badgeDisplayCount(_ count: Int) -> Int {
        min(count, unreadBadgeLimit + 1)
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
        let shown = Self.badgeDisplayCount(count)
        return Text(shown > Self.unreadBadgeLimit ? "+\(Self.unreadBadgeLimit)" : "\(shown)")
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
        .animation(Self.unreadBadgeAnimation, value: Self.badgeDisplayCount(count))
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
            store.showInActivePane(channel.id)
        }
        if appliesEdgeBlur {
            row.scrollEdgeBlur()
        } else {
            row
        }
    }

    // MARK: Search and compose

    private var trimmedSearchQuery: String {
        searchQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#@"))
    }

    private var isSearching: Bool { !trimmedSearchQuery.isEmpty }

    /// Joined channels whose shown name, display name or login matches, in
    /// the list's usual order. Ignores the collapsed state: a search covers
    /// every channel.
    private var channelSearchResults: [TwitchChannel] {
        let query = trimmedSearchQuery
        guard !query.isEmpty else { return [] }
        return store.channels.filter {
            $0.title.localizedCaseInsensitiveContains(query)
                || $0.displayName.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    /// Whisper conversations whose person matches, newest activity first
    /// (the Whispers list's order).
    private var whisperSearchResults: [TwitchChannel] {
        let query = trimmedSearchQuery
        guard !query.isEmpty else { return [] }
        return store.whispers.conversations.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
                || (ChannelStore.whisperPeerLogin(fromConversationID: $0.id) ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    /// The list while searching: matching channels, then matching whisper
    /// conversations, each under its own plain header. Reordering is off
    /// here, since only some rows are shown.
    @ViewBuilder
    private var searchResults: some View {
        let channels = channelSearchResults
        let whispers = whisperSearchResults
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
            store.showInActivePane(conversation.id)
        }
        .task(id: peer) {
            store.loadUserProfileIfNeeded(login: peer)
        }
        .scrollEdgeBlur()
    }

    @ViewBuilder
    private func channelContextMenu(_ channel: TwitchChannel) -> some View {
        Button("Rename Channel…") {
            renameChannelID = channel.id
            renameText = channel.title
            isRenamePresented = true
        }
        Button("Add to Split") {
            store.addChannelToSplit(channel.id)
        }
        .disabled(store.layoutStructure.contains { row in
            row.contains { $0.channelID == channel.id }
        })
        Divider()
        Button("Leave Channel", role: .destructive) {
            store.removeChannel(channel.id)
        }
    }

    /// The profile button on the left and the compose button on the right.
    private var bottomBar: some View {
        HStack {
            profileButton
            Spacer(minLength: 0)
            composeButton
        }
        // 8 + buttons + 8 = `bottomBarHeight`, which the bottom blur ramp relies on.
        .padding(8)
        .channelEntryAlert(
            isPresented: $isChannelEntryPresented,
            channelName: $channelNameEntry,
            confirmTitle: "Add",
            onConfirm: addChannelFromEntry
        )
        // The alert can also be opened by the Add Channel hotkey, which
        // doesn't go through the compose menu's own reset of the text field.
        .onChange(of: isChannelEntryPresented) { _, isPresented in
            if isPresented { channelNameEntry = "" }
        }
    }

    /// Filters the sidebar to matching channels and whisper conversations.
    /// Looks like the search field at the top of System Settings: a Liquid
    /// Glass capsule with a loupe and "Search", and a system-accent outline
    /// while it is being edited.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.secondary)

            TextField("Search", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($isSearchFocused)
                .onKeyPress(.escape) {
                    guard !searchQuery.isEmpty else { return .ignored }
                    searchQuery = ""
                    return .handled
                }

            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: {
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
                channelNameEntry = ""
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

    private func addChannelFromEntry() {
        let normalized = normalizedChannelName(channelNameEntry)
        guard !normalized.isEmpty else { return }
        Task { @MainActor in
            if await store.addChannelIfValid(normalized) {
                channelNameEntry = ""
            }
        }
    }
}

