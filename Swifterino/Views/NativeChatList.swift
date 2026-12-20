import SwiftUI
import AppKit
import Observation

// A native chat list: one `NSScrollView` whose document view draws only the
// rows that are on screen, straight into its graphics context.
//
// The SwiftUI list this replaces built a view tree per message (a view per
// word, per emote, per badge) and kept every row it had shown alive, so memory
// and layout cost grew with the scrollback and every resize frame laid out all
// of it. Here a message is plain data (`ChatRow`): its items are measured once,
// wrapping to a width is arithmetic over those sizes, and drawing touches only
// the visible rows. Animated emotes redraw their own rectangle on a shared
// timer; nothing goes through SwiftUI's update machinery while scrolling.

extension Notification.Name {
    /// Something every row depends on changed (emote sets, badge catalogs).
    static let chatRenderInvalidated = Notification.Name("swifterino.chatRenderInvalidated")
    /// One chatter's 7TV cosmetics arrived or changed (`userInfo["login"]`).
    static let chatCosmeticsChanged = Notification.Name("swifterino.chatCosmeticsChanged")
    /// A list started a text selection; every other list drops its own.
    static let chatSelectionStarted = Notification.Name("swifterino.chatSelectionStarted")
}

// MARK: - Controller (SwiftUI → list commands)

final class NativeChatController {
    fileprivate weak var list: ChatListView?

    func scrollToBottom() { list?.scrollToBottom() }
    func scroll(toMessage id: String) { list?.scroll(toMessage: id) }
    func selectedText() -> String? { list?.selectedText() }
}

// MARK: - SwiftUI wrapper

struct NativeChatList: NSViewRepresentable {
    let messages: [TwitchMessage]
    let revision: UInt64
    let store: ChannelStore
    let emoteManager: EmoteManager
    let isMentionsFeed: Bool
    let topInset: CGFloat
    let bottomInset: CGFloat
    let showsScrollIndicators: Bool
    let allowsSelection: Bool
    let textColorOverride: Color?
    let animatesEmotes: Bool
    let controller: NativeChatController
    let interactions: ChatListInteractions
    let isFollowing: Binding<Bool>
    let onRightMouseDown: (NSEvent, NSView) -> Bool
    let onSwipeScroll: (NSEvent) -> Bool
    /// The swipe-to-reply row and how far it has been dragged.
    let swipeState: () -> (messageID: String?, offset: CGFloat)
    let onScrollOffset: (CGFloat, CGFloat) -> Void

    func makeNSView(context: Context) -> ChatScrollView {
        let scroll = ChatScrollView()
        let list = ChatListView()
        scroll.documentView = list
        scroll.attach(list)
        controller.list = list
        apply(to: scroll, list: list)
        return scroll
    }

    func updateNSView(_ scroll: ChatScrollView, context: Context) {
        guard let list = scroll.documentView as? ChatListView else { return }
        controller.list = list
        apply(to: scroll, list: list)
    }

    static func dismantleNSView(_ scroll: ChatScrollView, coordinator: ()) {
        (scroll.documentView as? ChatListView)?.teardown()
    }

    private func apply(to scroll: ChatScrollView, list: ChatListView) {
        // Scrolling done while applying (pin to the end, new insets) reports
        // back into SwiftUI state; that must not happen inside this update.
        list.beginUpdate()
        defer { list.endUpdate() }
        if scroll.hasVerticalScroller != showsScrollIndicators { scroll.hasVerticalScroller = showsScrollIndicators }
        scroll.onSwipeScroll = { [weak list, onSwipeScroll, swipeState] event in
            let consumed = onSwipeScroll(event)
            let swipe = swipeState()
            list?.swipeChanged(messageID: swipe.messageID, offset: swipe.offset)
            return consumed
        }
        list.configure(
            store: store, emoteManager: emoteManager, isMentionsFeed: isMentionsFeed,
            allowsSelection: allowsSelection,
            textColorOverride: textColorOverride.map { NSColor($0) },
            animatesEmotes: animatesEmotes,
            interactions: interactions, isFollowing: isFollowing,
            onRightMouseDown: onRightMouseDown, onScrollOffset: onScrollOffset
        )
        list.setInsets(top: topInset, bottom: bottomInset)
        list.apply(messages: messages, revision: revision)
    }
}

// MARK: - Scroll view

final class ChatScrollView: NSScrollView {
    var onSwipeScroll: ((NSEvent) -> Bool)?
    private var boundsObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        // Native inertia and rubber-banding: the list always stretches past its
        // ends (`.automatic` only does so while the content overflows), and
        // sideways gestures are left to the pane row's own scrolling.
        verticalScrollElasticity = .allowed
        horizontalScrollElasticity = .none
        usesPredominantAxisScrolling = true
        automaticallyAdjustsContentInsets = false
        contentView.postsBoundsChangedNotifications = true
        contentView.drawsBackground = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func attach(_ list: ChatListView) {
        list.autoresizingMask = [.width]
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: contentView, queue: .main
        ) { [weak list] _ in
            MainActor.assumeIsolated { list?.clipBoundsChanged() }
        }
    }

    deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }

    /// Axis of the scroll gesture in progress, fixed by its first movement.
    private enum GestureAxis { case horizontal, vertical }
    private var gestureAxis: GestureAxis?

    override func scrollWheel(with event: NSEvent) {
        if onSwipeScroll?(event) == true { return }
        // The chat only scrolls vertically; the pane row around it scrolls
        // sideways. A scroll view that can't scroll along a gesture's axis
        // forwards its first events but can swallow the momentum that follows,
        // which makes the pane row stop dead when the fingers lift. So the axis
        // is decided once per gesture and a sideways gesture, momentum
        // included, goes to the pane row directly.
        let isMomentum = !event.momentumPhase.isEmpty
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) { gestureAxis = nil }
        if event.phase.isEmpty && !isMomentum { gestureAxis = nil }
        if !isMomentum, gestureAxis == nil, event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
            gestureAxis = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? .horizontal : .vertical
        }
        let axis = gestureAxis
        if isMomentum, event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
            gestureAxis = nil
        }
        switch axis {
        case .horizontal?:
            nextResponder?.scrollWheel(with: event)
        case .vertical?:
            super.scrollWheel(with: event)
        case nil:
            // Not decided yet (the gesture's opening events carry no movement):
            // both sides see it so neither misses the start.
            super.scrollWheel(with: event)
            nextResponder?.scrollWheel(with: event)
        }
    }
}

// MARK: - Painted username host

/// Hosts one painted name. It never takes a hit: clicks and hover belong to the list.
private final class PaintHostingView: NSHostingView<AnyView> {
    /// Margin around the name so the paint's drop shadows aren't clipped.
    static let shadowRoom: CGFloat = 8

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = []
        safeAreaRegions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Swiped row

/// Sits where the swiped row is; `content` (the row) slides inside it and the
/// reply arrow shows in the space it frees. Takes no hits.
private final class SwipeRowView: NSView {
    let content = SwipeContentView()
    let arrow = SwipeArrowView(frame: NSRect(x: 0, y: 0, width: 28, height: 28))

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        arrow.alphaValue = 0
        addSubview(arrow)
        addSubview(content)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Draws the row once; moving it afterwards costs no redraw.
private final class SwipeContentView: NSView {
    var onDraw: () -> Void = {}

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) { onDraw() }
}

private final class SwipeArrowView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(ovalIn: bounds).fill()
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor]))
        guard let symbol = NSImage(systemSymbolName: "arrowshape.turn.up.left.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return }
        symbol.draw(in: NSRect(x: bounds.midX - symbol.size.width / 2, y: bounds.midY - symbol.size.height / 2,
                               width: symbol.size.width, height: symbol.size.height))
    }
}

// MARK: - Style

/// Everything about how a row is measured and drawn that comes from Settings.
struct ChatStyle {
    let textSize: CGFloat
    let font: NSFont
    let boldFont: NSFont
    let timestampFont: NSFont
    let smallFont: NSFont
    let lineHeight: CGFloat
    let boldLineHeight: CGFloat
    let timestampLineHeight: CGFloat
    let smallLineHeight: CGFloat
    let badgeSize: CGFloat
    let emoteHeight: CGFloat
    let timestampColumn: CGFloat
    let showTimestamps: Bool
    let showSevenTVBadges: Bool
    let showSevenTVPaints: Bool
    let highlightMentions: Bool

    static func lineHeight(of font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    static func current() -> ChatStyle {
        let settings = AppSettings.shared
        let size = CGFloat(settings.chatTextSize)
        let font = NSFont.systemFont(ofSize: size)
        let bold = NSFont.systemFont(ofSize: size, weight: .semibold)
        let timestamp = NSFont.monospacedDigitSystemFont(ofSize: size - 2, weight: .regular)
        let small = NSFont.systemFont(ofSize: size - 2)
        return ChatStyle(
            textSize: size, font: font, boldFont: bold, timestampFont: timestamp, smallFont: small,
            lineHeight: lineHeight(of: font), boldLineHeight: lineHeight(of: bold),
            timestampLineHeight: lineHeight(of: timestamp), smallLineHeight: lineHeight(of: small),
            badgeSize: CGFloat(settings.badgeSize),
            emoteHeight: EmoteImageCache.shared.targetHeight,
            timestampColumn: settings.showTimestamps ? CGFloat(settings.timestampColumnWidth) : 0,
            showTimestamps: settings.showTimestamps,
            showSevenTVBadges: settings.showSevenTVBadges,
            showSevenTVPaints: settings.showSevenTVPaints,
            highlightMentions: settings.highlightMentions
        )
    }
}

// MARK: - Row model

/// One measured piece of a chat row.
struct ChatItem {
    enum Kind {
        case timestamp, channel, username, word, link(URL)
        case emote(EmoteInfo)
        /// `animated` badges go through the emote cache (7TV); the rest are cached stills.
        case badge(url: URL, animated: Bool, background: NSColor?, title: String)
    }

    var kind: Kind
    var text: String
    var size: CGSize
    var attrs: [NSAttributedString.Key: Any]
    var isOverlay = false

    var isSelectable: Bool {
        if isOverlay { return false }
        if case .badge = kind { return false }
        return true
    }
}

final class ChatRow {
    let message: TwitchMessage
    var index = 0
    var y: CGFloat = 0
    var height: CGFloat = 0

    // Prepared once per settings epoch.
    var isPrepared = false
    var background: NSColor?
    var items: [ChatItem] = []
    var noticeText: NSAttributedString?
    var headerText: NSAttributedString?
    var replyText: NSAttributedString?
    var replyParentID: String?

    // Placed per width.
    var placedWidth: CGFloat = -1
    var frames: [CGRect] = []
    /// Slices of words wider than the line (a raw URL), by item index.
    var pieces: [Int: [(text: String, rect: CGRect)]] = [:]
    var noticeRect: CGRect = .zero
    var headerRect: CGRect = .zero
    var replyRect: CGRect = .zero
    var lastFrameIndex: [Int: Int] = [:]
    /// 7TV paint of the sender; its name is drawn by a hosted SwiftUI view.
    var paint: SevenTVNamePaint?
    /// Bumped on every `prepare`, so hosted views know to refresh.
    var generation = 0

    init(message: TwitchMessage) { self.message = message }
}

// MARK: - The list

final class ChatListView: NSView {
    // Dependencies, refreshed by `configure`.
    private var store: ChannelStore?
    private var emoteManager: EmoteManager?
    private var isMentionsFeed = false
    private var allowsSelection = true
    private var textColorOverride: NSColor?
    private var animatesEmotes = true
    private var interactions: ChatListInteractions?
    private var isFollowing: Binding<Bool>?
    private var onRightMouseDown: (NSEvent, NSView) -> Bool = { _, _ in false }
    private var onScrollOffset: (CGFloat, CGFloat) -> Void = { _, _ in }

    // Data.
    private var rows: [ChatRow] = []
    private var rowByID: [String: ChatRow] = [:]
    private var lastRevision: UInt64 = .max
    private var totalHeight: CGFloat = 0
    private var layoutWidth: CGFloat = 0
    private var style = ChatStyle.current()
    private var lastClipHeight: CGFloat = 0

    // Scrolling.
    private var topInset: CGFloat = 0
    private var bottomInset: CGFloat = 0
    private var updateDepth = 0
    private var deferredPublish = false
    private var deferredForceNotFollowing = false
    private var isProgrammaticScroll = false
    private var needsInitialPin = true
    /// Set while a pin to the end is held back during a rubber-band: the old end.
    private var pendingPinBase: CGFloat?

    // Hover / interaction.
    private var hoverRowID: String?
    private var downPoint: CGPoint?
    private var didDrag = false

    // Selection. A point is a caret between two characters: `offset` counts the
    // characters of `item` before it. Text selects letter by letter; an emote
    // has a length of 1, so it is selected whole or not at all.
    private struct SelPoint: Equatable {
        var rowIndex: Int
        var item: Int
        var offset: Int
    }
    private var selAnchor: SelPoint?
    private var selFocus: SelPoint?

    // Images.
    private var held: [ObjectIdentifier: (asset: EmoteAsset, animated: Bool)] = [:]
    private var trackedAssets = Set<ObjectIdentifier>()
    private var loadingBadges = Set<URL>()
    private var redrawScheduled = false

    // Timer (animated emotes + jump flash).
    private var timer: Timer?
    private var flashRowID: String?
    private var flashStart = Date.distantPast

    // Painted usernames of on-screen rows, by message ID.
    private var paintViews: [String: (view: PaintHostingView, row: ObjectIdentifier, generation: Int)] = [:]

    // Swipe-to-reply.
    private var swipeRowID: String?
    private var swipeOffset: CGFloat = 0
    private var swipeReleasing = false
    /// The swiped row, lifted out of the canvas so sliding it only moves a layer.
    private var swipeView: SwipeRowView?
    private var swipeDrawn: (row: ObjectIdentifier, generation: Int, size: CGSize)?
    /// Guards a finished animation from ending a newer swipe.
    private var swipeToken = 0

    private var keyMonitor: Any?
    private var accessibilityRows: [String: NSAccessibilityElement] = [:]

    private var observers: [NSObjectProtocol] = []
    private var pendingInvalidate = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        installObservers()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Configuration

    func configure(
        store: ChannelStore, emoteManager: EmoteManager, isMentionsFeed: Bool,
        allowsSelection: Bool, textColorOverride: NSColor?, animatesEmotes: Bool,
        interactions: ChatListInteractions, isFollowing: Binding<Bool>,
        onRightMouseDown: @escaping (NSEvent, NSView) -> Bool,
        onScrollOffset: @escaping (CGFloat, CGFloat) -> Void
    ) {
        self.store = store
        self.emoteManager = emoteManager
        if self.isMentionsFeed != isMentionsFeed { self.isMentionsFeed = isMentionsFeed; invalidateAll() }
        self.allowsSelection = allowsSelection
        if !allowsSelection { selAnchor = nil; selFocus = nil }
        if self.textColorOverride != textColorOverride { self.textColorOverride = textColorOverride; invalidateAll() }
        if self.animatesEmotes != animatesEmotes { self.animatesEmotes = animatesEmotes; syncHeldAssets(); updateTimer() }
        self.interactions = interactions
        self.isFollowing = isFollowing
        self.onRightMouseDown = onRightMouseDown
        self.onScrollOffset = onScrollOffset
    }

    /// While SwiftUI is updating this view (`updateNSView`), scroll changes
    /// must not write SwiftUI state ("Modifying state during view update").
    /// They are remembered and published once, right after the update.
    func beginUpdate() { updateDepth += 1 }

    func endUpdate() {
        updateDepth -= 1
        guard updateDepth == 0, deferredPublish else { return }
        deferredPublish = false
        let forceNotFollowing = deferredForceNotFollowing
        deferredForceNotFollowing = false
        Task { @MainActor [weak self] in
            guard let self, let clip = self.clip else { return }
            self.onScrollOffset(clip.bounds.origin.y, clip.bounds.height)
            self.publishScrollState(forceNotFollowing: forceNotFollowing)
        }
    }

    func setInsets(top: CGFloat, bottom: CGFloat) {
        guard let scroll = enclosingScrollView else { topInset = top; bottomInset = bottom; return }
        guard top != topInset || bottom != bottomInset || scroll.contentInsets.top != top else { return }
        let wasAtBottom = isFollowing?.wrappedValue ?? true
        topInset = top
        bottomInset = bottom
        // The scroller track is already laid out inside `contentInsets`;
        // `scrollerInsets` is applied on top of them, so it stays zero.
        scroll.contentInsets = NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        scroll.scrollerInsets = NSEdgeInsets()
        if wasAtBottom { scrollToBottom() }
    }

    func teardown() {
        for entry in held.values { EmoteImageCache.shared.release(entry.asset, animated: entry.animated) }
        held.removeAll()
        timer?.invalidate()
        timer = nil
        finishSwipe()
        removePaintViews()
        removeKeyMonitor()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    private func installObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .chatRenderInvalidated, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleInvalidateAll() }
        })
        observers.append(center.addObserver(forName: AppSettings.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleInvalidateAll() }
        })
        observers.append(center.addObserver(forName: .chatSelectionStarted, object: nil, queue: .main) { [weak self] note in
            let sender = note.object as AnyObject?
            MainActor.assumeIsolated {
                guard let self, sender !== self, self.selAnchor != nil else { return }
                self.selAnchor = nil
                self.selFocus = nil
                self.needsDisplay = true
            }
        })
        observers.append(center.addObserver(forName: .chatCosmeticsChanged, object: nil, queue: .main) { [weak self] note in
            let login = note.userInfo?["login"] as? String
            MainActor.assumeIsolated { self?.cosmeticsChanged(login: login) }
        })
    }

    // MARK: Epoch invalidation

    private func scheduleInvalidateAll() {
        guard !pendingInvalidate else { return }
        pendingInvalidate = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.pendingInvalidate = false
            self.invalidateAll()
        }
    }

    /// Re-measures every row (settings, emote sets or badge catalogs changed).
    private func invalidateAll() {
        style = ChatStyle.current()
        relayoutKeepingPosition()
    }

    private func cosmeticsChanged(login: String?) {
        guard let login else { return }
        var changed = false
        for row in rows where row.message.username.lowercased() == login {
            row.isPrepared = false
            changed = true
        }
        if changed { relayoutKeepingPositionLight() }
    }

    // MARK: Messages

    func apply(messages: [TwitchMessage], revision: UInt64) {
        if revision == lastRevision && messages.count == rows.count { return }
        lastRevision = revision

        let following = isFollowing?.wrappedValue ?? true
        let anchor = following ? nil : captureAnchor()
        let bounce = currentBounce()

        // Selection is stored by row index; remember which messages those were.
        let anchorID = selAnchor.flatMap { $0.rowIndex < rows.count ? rows[$0.rowIndex].message.id : nil }
        let focusID = selFocus.flatMap { $0.rowIndex < rows.count ? rows[$0.rowIndex].message.id : nil }

        var newRows: [ChatRow] = []
        newRows.reserveCapacity(messages.count)
        var newMap: [String: ChatRow] = [:]
        newMap.reserveCapacity(messages.count)
        for message in messages {
            if let existing = rowByID[message.id], existing.message.isDeleted == message.isDeleted {
                newRows.append(existing)
                newMap[message.id] = existing
            } else {
                let row = ChatRow(message: message)
                newRows.append(row)
                newMap[message.id] = row
            }
        }
        rows = newRows
        rowByID = newMap

        layoutRows()
        if let anchorID, let focusID, let start = rows.firstIndex(where: { $0.message.id == anchorID }),
           let end = rows.firstIndex(where: { $0.message.id == focusID }) {
            selAnchor?.rowIndex = start
            selFocus?.rowIndex = end
        } else {
            selAnchor = nil
            selFocus = nil
        }
        applyDocumentHeight()
        if following || needsInitialPin, layoutWidth > 0 {
            pinToBottom(bounce)
            needsInitialPin = false
        } else if let anchor, !bounce.isActive {
            restore(anchor)
        }
        syncHeldAssets()
        needsDisplay = true
        if NSWorkspace.shared.isVoiceOverEnabled {
            NSAccessibility.post(element: self, notification: .layoutChanged)
        }
    }

    /// Places every row at the current width and recomputes their offsets.
    private func layoutRows() {
        guard layoutWidth > 0, let store, let emoteManager else { return }
        var y: CGFloat = 0
        for (index, row) in rows.enumerated() {
            if !row.isPrepared { prepare(row, store: store, emoteManager: emoteManager) }
            if row.placedWidth != layoutWidth { place(row) }
            row.index = index
            row.y = y
            y += row.height
        }
        totalHeight = y
    }

    private func applyDocumentHeight() {
        let height = max(totalHeight, 1)
        if abs(frame.height - height) > 0.5 || abs(frame.width - layoutWidth) > 0.5 {
            super.setFrameSize(NSSize(width: layoutWidth > 0 ? layoutWidth : frame.width, height: height))
        }
    }

    /// Re-prepares and re-places every row, keeping what the user is looking at in place.
    private func relayoutKeepingPosition() {
        guard layoutWidth > 0 else { return }
        let following = isFollowing?.wrappedValue ?? true
        let anchor = following ? nil : captureAnchor()
        let bounce = currentBounce()
        for row in rows { row.isPrepared = false; row.placedWidth = -1 }
        layoutRows()
        applyDocumentHeight()
        if following { pinToBottom(bounce) } else if let anchor, !bounce.isActive { restore(anchor) }
        syncHeldAssets()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        guard abs(newSize.width - layoutWidth) > 0.5 else {
            super.setFrameSize(newSize)
            return
        }
        let following = isFollowing?.wrappedValue ?? true
        let anchor = (following || needsInitialPin) ? nil : captureAnchor()
        layoutWidth = newSize.width
        layoutRows()
        super.setFrameSize(NSSize(width: newSize.width, height: max(totalHeight, 1)))
        if following || needsInitialPin {
            if !rows.isEmpty || needsInitialPin { scrollToBottom() }
            if !rows.isEmpty { needsInitialPin = false }
        } else if let anchor {
            restore(anchor)
        }
        syncHeldAssets()
        needsDisplay = true
    }

    // MARK: Scrolling

    private var clip: NSClipView? { enclosingScrollView?.contentView }

    private struct Anchor { let id: String; let offset: CGFloat }

    private func captureAnchor() -> Anchor? {
        guard let clip, !rows.isEmpty else { return nil }
        let top = clip.bounds.origin.y
        let index = rowIndex(atY: top)
        let row = rows[index]
        return Anchor(id: row.message.id, offset: row.y - top)
    }

    private func restore(_ anchor: Anchor) {
        guard let row = rowByID[anchor.id] else { return }
        setScrollOffset(row.y - anchor.offset)
    }

    private func maxScrollOffset(_ clip: NSClipView) -> CGFloat {
        max(-topInset, totalHeight + bottomInset - clip.bounds.height)
    }

    /// Whether the clip is stretched past an end of the content, and where the
    /// bottom end was when it was measured (before any content change).
    private struct Bounce { let isActive: Bool; let end: CGFloat }

    private func currentBounce() -> Bounce {
        guard let clip else { return Bounce(isActive: false, end: 0) }
        let y = clip.bounds.origin.y
        let end = maxScrollOffset(clip)
        return Bounce(isActive: y < -topInset - 0.5 || y > end + 0.5, end: end)
    }

    /// While the user rubber-bands, AppKit animates the clip itself. Moving it
    /// here would clamp it back into range and end the bounce on the spot, so a
    /// pin to the end waits until the clip is back at the old end (see
    /// `settlePendingPin`); the document may already have grown meanwhile.
    private func pinToBottom(_ bounce: Bounce) {
        if bounce.isActive { pendingPinBase = bounce.end } else { scrollToBottom() }
    }

    private func settlePendingPin(_ clip: NSClipView) {
        guard let base = pendingPinBase else { return }
        let y = clip.bounds.origin.y
        guard y <= base + 0.5 else { return }
        pendingPinBase = nil
        // Back at the old end: catch up with what arrived. Further up means the
        // user left the bottom; the follow state is then published as usual.
        if y >= base - 4, isFollowing?.wrappedValue ?? true { scrollToBottom() }
    }

    private func setScrollOffset(_ y: CGFloat) {
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let clamped = min(max(y, -topInset), maxScrollOffset(clip))
        // Re-asserting the current offset would still interrupt a scroll in flight.
        guard abs(clamped - clip.bounds.origin.y) > 0.5 else { return }
        isProgrammaticScroll = true
        clip.scroll(to: NSPoint(x: 0, y: clamped))
        scroll.reflectScrolledClipView(clip)
        isProgrammaticScroll = false
    }

    func scrollToBottom() {
        guard let clip else { return }
        pendingPinBase = nil
        setScrollOffset(maxScrollOffset(clip))
        needsDisplay = true
    }

    func scroll(toMessage id: String) {
        guard let row = rowByID[id], let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        let target = min(max(row.y + row.height / 2 - clip.bounds.height / 2, -topInset), maxScrollOffset(clip))
        isProgrammaticScroll = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.3
            clip.animator().setBoundsOrigin(NSPoint(x: 0, y: target))
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                scroll.reflectScrolledClipView(clip)
                self?.isProgrammaticScroll = false
                self?.publishScrollState(forceNotFollowing: true)
            }
        }
        flashRowID = id
        flashStart = Date()
        updateTimer()
    }

    func clipBoundsChanged() {
        guard let clip else { return }
        if updateDepth > 0 {
            deferredPublish = true
        } else {
            onScrollOffset(clip.bounds.origin.y, clip.bounds.height)
        }
        settlePendingPin(clip)
        // The pane was resized vertically: a following chat stays at its end.
        if abs(clip.bounds.height - lastClipHeight) > 0.5 {
            lastClipHeight = clip.bounds.height
            if !rows.isEmpty, isFollowing?.wrappedValue ?? true { scrollToBottom() }
        } else if !isProgrammaticScroll {
            publishScrollState()
        }
        syncHeldAssets()
        refreshHoverFromMouse()
    }

    private func publishScrollState(forceNotFollowing: Bool = false) {
        if updateDepth > 0 {
            deferredPublish = true
            deferredForceNotFollowing = deferredForceNotFollowing || forceNotFollowing
            return
        }
        // Mid-bounce the document has grown past what the clip shows; that is not the user leaving the end.
        guard let clip, let isFollowing, pendingPinBase == nil || forceNotFollowing else { return }
        let atBottom = clip.bounds.maxY >= totalHeight + bottomInset - 4
        let value = forceNotFollowing ? false : atBottom
        if isFollowing.wrappedValue != value { isFollowing.wrappedValue = value }
    }

    private func rowIndex(atY y: CGFloat) -> Int {
        guard !rows.isEmpty else { return 0 }
        var low = 0, high = rows.count - 1
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].y + rows[mid].height <= y { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func visibleRowRange(from top: CGFloat, to bottom: CGFloat) -> ClosedRange<Int>? {
        guard !rows.isEmpty else { return nil }
        let first = rowIndex(atY: top)
        var last = first
        while last + 1 < rows.count, rows[last + 1].y < bottom { last += 1 }
        return first...last
    }

    // MARK: Preparing rows (measure once)

    private func prepare(_ row: ChatRow, store: ChannelStore, emoteManager: EmoteManager) {
        let message = row.message
        let style = self.style
        row.isPrepared = true
        row.items = []
        row.noticeText = nil
        row.headerText = nil
        row.replyText = nil
        row.replyParentID = nil
        row.background = nil
        row.placedWidth = -1
        row.paint = nil
        row.generation += 1

        let isMention = store.isMention(message)
        row.background = Self.background(for: message, isMention: isMention)

        let primary = textColorOverride ?? NSColor.labelColor
        let secondary = NSColor.secondaryLabelColor

        // Moderation / event / system lines: one wrapped paragraph.
        if message.isSystemMessage {
            row.noticeText = noticeText(for: message, style: style)
            return
        }

        if let header = message.noticeHeader {
            let size = message.notice == .announcement ? style.textSize + 4 : style.textSize
            row.headerText = NSAttributedString(string: header, attributes: [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: secondary,
            ])
        }
        if let reply = message.reply {
            let parentColor = store.channel(id: message.channel)?.senderColor(ofMessageID: reply.parentMessageID)
            let text = NSMutableAttributedString()
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            text.append(NSAttributedString(string: "↩ Replying to ", attributes: [.font: style.smallFont, .foregroundColor: secondary]))
            text.append(NSAttributedString(string: "@\(reply.parentDisplayName): ", attributes: [
                .font: NSFont.systemFont(ofSize: style.textSize - 2, weight: .semibold),
                .foregroundColor: parentColor.map { NSColor($0) } ?? NSColor.labelColor,
            ]))
            text.append(NSAttributedString(string: reply.parentMessageText, attributes: [.font: style.smallFont, .foregroundColor: NSColor.labelColor]))
            text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
            row.replyText = text
            row.replyParentID = reply.parentMessageID
        }

        var items: [ChatItem] = []

        if style.showTimestamps {
            let text = AppSettings.shared.timestampString(for: message.timestamp)
            items.append(ChatItem(
                kind: .timestamp, text: text,
                size: CGSize(width: style.timestampColumn, height: style.timestampLineHeight),
                attrs: [.font: style.timestampFont, .foregroundColor: secondary]
            ))
        }
        if isMentionsFeed {
            let text = "#\(message.channel)"
            items.append(ChatItem(
                kind: .channel, text: text,
                size: CGSize(width: Self.width(text, style.timestampFont), height: style.timestampLineHeight),
                attrs: [.font: style.timestampFont, .foregroundColor: secondary]
            ))
        }

        let badgeBox = CGSize(width: style.badgeSize, height: style.badgeSize)
        for badge in message.badges {
            if let url = store.badgeImageURL(setID: badge.setID, version: badge.version, channel: message.channel) {
                let title = store.badgeTitle(setID: badge.setID, version: badge.version, channel: message.channel)
                items.append(ChatItem(kind: .badge(url: url, animated: false, background: nil, title: title), text: "", size: badgeBox, attrs: [:]))
            }
        }
        for badge in store.thirdPartyBadges(forUserID: message.twitchUserID) {
            let background = badge.backgroundHex.flatMap { Color(hex: $0) }.map { NSColor($0) }
            items.append(ChatItem(kind: .badge(url: badge.imageURL, animated: badge.isAnimated, background: background, title: badge.title), text: "", size: badgeBox, attrs: [:]))
        }
        if style.showSevenTVBadges, let badge = store.sevenTVBadge(for: message.username), let url = badge.imageURL {
            items.append(ChatItem(kind: .badge(url: url, animated: true, background: nil, title: badge.tooltip), text: "", size: badgeBox, attrs: [:]))
        }

        // Username (a painted one is drawn by `syncPaintViews` instead).
        let usernameText = message.isAction ? "• \(message.displayName)" : "\(message.displayName):"
        let nameColor = message.color.map { NSColor($0) } ?? NSColor.labelColor
        if style.showSevenTVPaints {
            row.paint = store.sevenTVPaint(for: message.username)
        }
        items.append(ChatItem(
            kind: .username, text: usernameText,
            size: CGSize(width: Self.width(usernameText, style.boldFont), height: style.boldLineHeight),
            attrs: [.font: style.boldFont, .foregroundColor: nameColor]
        ))

        // Body: words, links and emotes, from the same segments the old row used.
        let wordColor = message.isAction ? (message.color.map { NSColor($0) } ?? primary) : primary
        let wordAttrs: [NSAttributedString.Key: Any] = [.font: style.font, .foregroundColor: wordColor]
        let linkAttrs: [NSAttributedString.Key: Any] = [
            .font: style.font, .foregroundColor: NSColor.controlAccentColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        var previousWasEmote = false
        for segment in MessageSegmentBuilder.segments(for: message, emoteManager: emoteManager) {
            switch segment {
            case .emote(let emote):
                let size = Self.reservedSize(for: emote, height: style.emoteHeight)
                items.append(ChatItem(kind: .emote(emote), text: emote.name, size: size, attrs: [:],
                                      isOverlay: emote.isZeroWidth && previousWasEmote))
                previousWasEmote = true
            case .text(let text):
                var added = false
                for word in text.split(whereSeparator: \.isWhitespace) {
                    let word = String(word)
                    if let url = MessageRowView.detectedLink(in: word) {
                        items.append(ChatItem(kind: .link(url), text: word,
                                              size: CGSize(width: Self.width(word, style.font), height: style.lineHeight),
                                              attrs: linkAttrs))
                    } else {
                        items.append(ChatItem(kind: .word, text: word,
                                              size: CGSize(width: Self.width(word, style.font), height: style.lineHeight),
                                              attrs: wordAttrs))
                    }
                    added = true
                }
                if added { previousWasEmote = false }
            }
        }
        row.items = items
    }

    private func noticeText(for message: TwitchMessage, style: ChatStyle) -> NSAttributedString {
        let secondary = NSColor.secondaryLabelColor
        let primary = NSColor.labelColor
        let result = NSMutableAttributedString()
        func add(_ text: String, _ font: NSFont, _ color: NSColor) {
            result.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        guard message.notice != nil else {
            let italic = NSFontManager.shared.convert(NSFont.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
            add(message.text, italic, secondary)
            return result
        }
        if style.showTimestamps {
            add(AppSettings.shared.timestampString(for: message.timestamp) + " ", style.timestampFont, secondary)
        }
        let name = message.displayName
        if let redemption = message.redemption {
            add(name, style.boldFont, primary)
            add(" redeemed ", style.font, primary)
            add(redemption.title, style.boldFont, primary)
            add("  ◉ \(redemption.cost)", style.boldFont, primary)
        } else if !name.isEmpty, message.text.hasPrefix(name) {
            add(name, style.boldFont, message.color.map { NSColor($0) } ?? primary)
            add(String(message.text.dropFirst(name.count)), style.font, secondary)
        } else {
            add(message.text, style.font, secondary)
        }
        return result
    }

    private static func background(for message: TwitchMessage, isMention: Bool) -> NSColor? {
        if message.notice == .announcement, let tint = announcementTint(message.announcementColor) { return tint }
        if let notice = message.notice, let kind = HighlightKind(notice: notice) {
            return NSColor(AppSettings.shared.color(for: kind))
        }
        if isMention, AppSettings.shared.highlightMentions { return NSColor(AppSettings.shared.color(for: .mention)) }
        return nil
    }

    private static func announcementTint(_ name: String?) -> NSColor? {
        switch name {
        case "blue": return NSColor(red: 0.25, green: 0.55, blue: 0.95, alpha: 0.35)
        case "green": return NSColor(red: 0.20, green: 0.70, blue: 0.35, alpha: 0.35)
        case "orange": return NSColor(red: 1.0, green: 0.60, blue: 0.10, alpha: 0.35)
        default: return nil
        }
    }

    private static func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// The size an emote occupies before (and after) its image arrives.
    private static func reservedSize(for emote: EmoteInfo, height: CGFloat) -> CGSize {
        if let width = emote.pixelWidth, let pixelHeight = emote.pixelHeight, width > 0, pixelHeight > 0 {
            return EmoteLayout.slotSize(aspect: CGFloat(width) / CGFloat(pixelHeight), height: height)
        }
        if let aspect = EmoteImageCache.shared.aspectRatio(for: emote.imageURL) {
            return EmoteLayout.slotSize(aspect: aspect, height: height)
        }
        return CGSize(width: height, height: height)
    }

    /// Text items that may be split across lines when wider than the row.
    private static func breaksByCharacter(_ kind: ChatItem.Kind) -> Bool {
        switch kind {
        case .word, .link: return true
        default: return false
        }
    }

    // MARK: Placing rows (arithmetic only)

    private static let leftPadding: CGFloat = 6
    private static let rightPadding: CGFloat = 10
    private static let verticalPadding: CGFloat = 2
    private static let horizontalSpacing: CGFloat = 4
    private static let verticalSpacing: CGFloat = 2

    private func measure(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        ceil(text.boundingRect(
            with: NSSize(width: width, height: 100_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        ).height)
    }

    private func place(_ row: ChatRow) {
        let width = layoutWidth
        let style = self.style
        row.placedWidth = width
        row.pieces.removeAll(keepingCapacity: true)
        let left = Self.leftPadding
        let contentWidth = max(40, width - Self.leftPadding - Self.rightPadding)
        var y = Self.verticalPadding

        if let notice = row.noticeText {
            let height = measure(notice, width: contentWidth)
            row.noticeRect = CGRect(x: left, y: y, width: contentWidth, height: height)
            row.height = y + height + Self.verticalPadding
            row.frames = []
            return
        }
        if let header = row.headerText {
            let height = measure(header, width: contentWidth)
            row.headerRect = CGRect(x: left, y: y, width: contentWidth, height: height)
            y += height + 1
        }
        if row.replyText != nil {
            let x = left + style.timestampColumn + Self.leftPadding
            row.replyRect = CGRect(x: x, y: y, width: max(20, left + contentWidth - x), height: style.smallLineHeight)
            y += style.smallLineHeight + 1
        }

        var frames = [CGRect](repeating: .zero, count: row.items.count)
        var x = left
        var lineY = y
        var lineHeight: CGFloat = 0
        var base: CGRect?
        let right = left + contentWidth

        for (index, item) in row.items.enumerated() {
            let size = item.size
            if item.isOverlay, let base {
                frames[index] = CGRect(x: base.midX - size.width / 2, y: base.midY - size.height / 2, width: size.width, height: size.height)
                lineHeight = max(lineHeight, size.height)
                continue
            }
            // One word or link wider than the whole line: break it by character.
            if size.width > contentWidth, Self.breaksByCharacter(item.kind) {
                if x > left {
                    x = left
                    lineY += lineHeight + Self.verticalSpacing
                    lineHeight = 0
                }
                var chunks: [String] = []
                var current = ""
                for character in item.text {
                    let candidate = current + String(character)
                    if !current.isEmpty, Self.width(candidate, style.font) > contentWidth {
                        chunks.append(current)
                        current = String(character)
                    } else {
                        current = candidate
                    }
                }
                if !current.isEmpty { chunks.append(current) }
                var slices: [(text: String, rect: CGRect)] = []
                for (k, chunk) in chunks.enumerated() {
                    let rect = CGRect(x: left, y: lineY + CGFloat(k) * size.height, width: Self.width(chunk, style.font), height: size.height)
                    slices.append((chunk, rect))
                }
                row.pieces[index] = slices
                frames[index] = CGRect(x: left, y: lineY, width: contentWidth, height: size.height * CGFloat(max(1, chunks.count)))
                lineY += size.height * CGFloat(max(0, chunks.count - 1))
                lineHeight = size.height
                x = right + Self.horizontalSpacing
                base = frames[index]
                continue
            }
            if x > left, x + size.width > right {
                x = left
                lineY += lineHeight + Self.verticalSpacing
                lineHeight = 0
            }
            let frame = CGRect(x: x, y: lineY, width: min(size.width, contentWidth), height: size.height)
            frames[index] = frame
            base = frame
            x += size.width + Self.horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
        row.frames = frames
        row.height = lineY + lineHeight + Self.verticalPadding
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext,
              let range = visibleRowRange(from: dirtyRect.minY, to: dirtyRect.maxY) else { return }
        let now = Date().timeIntervalSinceReferenceDate
        for index in range {
            let row = rows[index]
            guard row.y < dirtyRect.maxY, row.y + row.height > dirtyRect.minY else { continue }
            // The swiped row is drawn by `swipeView`.
            if row.message.id == swipeRowID { continue }
            drawRow(row, context: context, dirty: dirtyRect, now: now)
        }
    }

    private func drawRow(_ row: ChatRow, context: CGContext, dirty: NSRect, now: TimeInterval) {
        let rowRect = NSRect(x: 0, y: row.y, width: bounds.width, height: row.height)
        let deleted = row.message.isDeleted
        if deleted { context.setAlpha(0.5); context.beginTransparencyLayer(auxiliaryInfo: nil) }
        defer { if deleted { context.endTransparencyLayer(); context.setAlpha(1) } }

        if let background = row.background {
            background.setFill()
            NSBezierPath(roundedRect: rowRect, xRadius: 5, yRadius: 5).fill()
        }
        if row.message.id == flashRowID {
            let intensity = flashIntensity()
            if intensity > 0 {
                NSColor.labelColor.withAlphaComponent(0.18 * intensity).setFill()
                NSBezierPath(roundedRect: rowRect, xRadius: 5, yRadius: 5).fill()
            }
        }
        drawSelection(of: row)

        if let notice = row.noticeText {
            notice.draw(with: row.noticeRect.offsetBy(dx: 0, dy: row.y), options: [.usesLineFragmentOrigin, .usesFontLeading])
            return
        }
        if let header = row.headerText {
            header.draw(with: row.headerRect.offsetBy(dx: 0, dy: row.y), options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
        if let reply = row.replyText {
            reply.draw(with: row.replyRect.offsetBy(dx: 0, dy: row.y), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }

        for (index, item) in row.items.enumerated() {
            let frame = row.frames[index].offsetBy(dx: 0, dy: row.y)
            guard frame.maxY >= dirty.minY, frame.minY <= dirty.maxY else { continue }
            switch item.kind {
            case .username where row.paint != nil:
                break
            case .timestamp, .channel, .username, .word, .link:
                if let slices = row.pieces[index] {
                    for slice in slices {
                        (slice.text as NSString).draw(at: slice.rect.offsetBy(dx: 0, dy: row.y).origin, withAttributes: item.attrs)
                    }
                } else {
                    (item.text as NSString).draw(at: frame.origin, withAttributes: item.attrs)
                }
            case .emote(let emote):
                drawEmote(emote, in: frame, rowVisible: true, now: now)
            case .badge(let url, let animated, let background, _):
                drawBadge(url: url, animated: animated, background: background, in: frame, now: now)
            }
        }
    }

    private func drawEmote(_ emote: EmoteInfo, in frame: CGRect, rowVisible: Bool, now: TimeInterval) {
        let asset = EmoteImageCache.shared.asset(for: emote)
        if let image = currentImage(of: asset, animated: animatesEmotes && rowVisible, now: now) {
            // Aspect-fit and centred: a slot is wider/taller than a thin image.
            let aspect = image.size.height > 0 ? image.size.width / image.size.height : 1
            let target = EmoteLayout.fit(aspect: aspect, in: frame)
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else if asset.hasFailed {
            (emote.name as NSString).draw(at: frame.origin, withAttributes: [
                .font: style.font, .foregroundColor: NSColor.secondaryLabelColor,
            ])
        } else {
            track(asset)
        }
    }

    private func drawBadge(url: URL, animated: Bool, background: NSColor?, in frame: CGRect, now: TimeInterval) {
        if let background {
            background.setFill()
            NSBezierPath(roundedRect: frame, xRadius: 3, yRadius: 3).fill()
        }
        let image: NSImage?
        if animated {
            let asset = EmoteImageCache.shared.asset(for: url)
            image = currentImage(of: asset, animated: animatesEmotes, now: now)
            if image == nil { track(asset) }
        } else {
            image = BadgeImageCache.shared.image(for: url)
            if image == nil { loadBadge(url) }
        }
        guard let image, image.size.width > 0, image.size.height > 0 else { return }
        // Aspect fit inside the badge square.
        let scale = min(frame.width / image.size.width, frame.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    private func currentImage(of asset: EmoteAsset, animated: Bool, now: TimeInterval) -> NSImage? {
        if animated, let animation = asset.animation, animation.isAnimated {
            let total = max(animation.totalDuration, 0.01)
            let elapsed = now.truncatingRemainder(dividingBy: total)
            return animation.images[Self.frameIndex(at: elapsed, in: animation)]
        }
        return asset.image
    }

    private static func frameIndex(at elapsed: TimeInterval, in frames: AnimatedImageFrames) -> Int {
        var accumulated: TimeInterval = 0
        for (index, duration) in frames.durations.enumerated() {
            accumulated += duration
            if elapsed < accumulated { return index }
        }
        return frames.images.count - 1
    }

    /// Redraws once an image that wasn't ready when a row drew arrives.
    private func track(_ asset: EmoteAsset) {
        let id = ObjectIdentifier(asset)
        guard trackedAssets.insert(id).inserted else { return }
        withObservationTracking {
            _ = asset.image
            _ = asset.hasFailed
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.trackedAssets.remove(id)
                self.assetChanged()
            }
        }
    }

    private func loadBadge(_ url: URL) {
        guard loadingBadges.insert(url).inserted else { return }
        Task { [weak self] in
            _ = await BadgeImageCache.shared.load(url)
            self?.loadingBadges.remove(url)
            self?.scheduleRedraw()
        }
    }

    private func assetChanged() {
        reconcileEmoteSizes()
        scheduleRedraw()
    }

    private func scheduleRedraw() {
        guard !redrawScheduled else { return }
        redrawScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.redrawScheduled = false
            self.needsDisplay = true
        }
    }

    /// An emote's real shape can differ from the space reserved for it (a
    /// Twitch emote reports no size up front); re-measure rows where it does.
    private func reconcileEmoteSizes() {
        guard let clip else { return }
        guard let range = visibleRowRange(from: clip.bounds.minY - 400, to: clip.bounds.maxY + 400) else { return }
        var changed = false
        for index in range {
            let row = rows[index]
            for item in row.items {
                guard case .emote(let emote) = item.kind else { continue }
                let reserved = Self.reservedSize(for: emote, height: style.emoteHeight)
                if abs(reserved.width - item.size.width) > 0.5 { row.isPrepared = false; row.placedWidth = -1; changed = true; break }
            }
        }
        if changed { relayoutKeepingPositionLight() }
    }

    private func relayoutKeepingPositionLight() {
        guard layoutWidth > 0 else { return }
        let following = isFollowing?.wrappedValue ?? true
        let anchor = following ? nil : captureAnchor()
        let bounce = currentBounce()
        layoutRows()
        applyDocumentHeight()
        if following { pinToBottom(bounce) } else if let anchor, !bounce.isActive { restore(anchor) }
        syncSwipeView()
        syncPaintViews()
        needsDisplay = true
    }

    // MARK: Painted usernames

    /// Gradients, image layers and shadows are SwiftUI drawing, so each painted
    /// name on screen gets a small hosted view over the list.
    private func syncPaintViews() {
        guard let clip, window != nil else { return }
        var wanted = Set<String>()
        if let range = visibleRowRange(from: clip.bounds.minY - 100, to: clip.bounds.maxY + 100) {
            for index in range {
                let row = rows[index]
                guard let paint = row.paint,
                      let item = row.items.firstIndex(where: { if case .username = $0.kind { true } else { false } }),
                      item < row.frames.count else { continue }
                let id = row.message.id
                wanted.insert(id)

                let identity = ObjectIdentifier(row)
                var entry = paintViews[id]
                if entry == nil || entry?.row != identity || entry?.generation != row.generation {
                    let root = AnyView(
                        SevenTVPaintedName(
                            text: row.items[item].text, paint: paint,
                            font: .system(size: style.textSize, weight: .semibold),
                            fallback: row.message.color ?? .primary
                        )
                        .fixedSize()
                        .padding(PaintHostingView.shadowRoom)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .accessibilityHidden(true)
                    )
                    let view = entry?.view ?? PaintHostingView(rootView: root)
                    view.rootView = root
                    entry = (view, identity, row.generation)
                    paintViews[id] = entry
                }

                let room = PaintHostingView.shadowRoom
                var frame = row.frames[item].offsetBy(dx: 0, dy: row.y).insetBy(dx: -room, dy: -room)
                frame.size.width += 4
                // The swiped row's name rides on the sliding layer.
                var host: NSView = self
                if id == swipeRowID, let swipeView {
                    host = swipeView.content
                    frame.origin.y -= row.y
                }
                if let view = entry?.view {
                    if view.superview !== host { host.addSubview(view) }
                    view.frame = frame
                }
                entry?.view.alphaValue = row.message.isDeleted ? 0.5 : 1
            }
        }
        for (id, entry) in paintViews where !wanted.contains(id) {
            entry.view.removeFromSuperview()
            paintViews[id] = nil
        }
    }

    private func removePaintViews() {
        for entry in paintViews.values { entry.view.removeFromSuperview() }
        paintViews.removeAll()
    }

    // MARK: Swipe-to-reply

    /// The model owns the gesture; this follows it, and animates the slide
    /// back itself once the model has released the row.
    func swipeChanged(messageID: String?, offset: CGFloat) {
        if let messageID, offset > 0 {
            if swipeRowID != messageID || swipeReleasing { beginSwipe(messageID) }
            swipeOffset = offset
            positionSwipe()
        } else if swipeOffset > 0, !swipeReleasing {
            releaseSwipe()
        }
    }

    private func beginSwipe(_ messageID: String) {
        finishSwipe()
        guard let row = rowByID[messageID] else { return }
        swipeRowID = messageID
        let view = SwipeRowView()
        view.content.onDraw = { [weak self] in self?.drawSwipedRow() }
        addSubview(view)
        swipeView = view
        syncSwipeView()
        syncPaintViews()
        setNeedsDisplay(NSRect(x: 0, y: row.y, width: bounds.width, height: row.height))
    }

    private func drawSwipedRow() {
        guard let swipeRowID, let row = rowByID[swipeRowID],
              let context = NSGraphicsContext.current?.cgContext else { return }
        context.translateBy(x: 0, y: -row.y)
        drawRow(row, context: context,
                dirty: NSRect(x: 0, y: row.y, width: bounds.width, height: row.height),
                now: Date().timeIntervalSinceReferenceDate)
    }

    /// Keeps the lifted row where the layout has it (rows move when old
    /// messages are trimmed) and redraws it only when its content changed.
    private func syncSwipeView() {
        guard let swipeRowID, let swipeView else { return }
        guard let row = rowByID[swipeRowID] else {
            finishSwipe()
            return
        }
        swipeView.frame = NSRect(x: 0, y: row.y, width: bounds.width, height: row.height)
        let drawn = (row: ObjectIdentifier(row), generation: row.generation, size: swipeView.frame.size)
        if swipeDrawn == nil || swipeDrawn! != drawn {
            swipeDrawn = drawn
            swipeView.content.setFrameSize(drawn.size)
            swipeView.content.needsDisplay = true
        }
        swipeView.arrow.setFrameOrigin(NSPoint(x: bounds.width - 40, y: (row.height - 28) / 2))
    }

    private func positionSwipe() {
        guard let swipeView else { return }
        swipeView.content.setFrameOrigin(NSPoint(x: -swipeOffset, y: 0))
        swipeView.arrow.alphaValue = min(1, swipeOffset / SwipeReplyModel.distance)
    }

    private func releaseSwipe() {
        guard let swipeView else { return }
        swipeReleasing = true
        let token = swipeToken
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            swipeView.content.animator().setFrameOrigin(.zero)
            swipeView.arrow.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.swipeToken == token else { return }
                self.finishSwipe()
            }
        }
    }

    /// Puts the row back into the canvas.
    private func finishSwipe() {
        guard let view = swipeView else { return }
        let row = swipeRowID.flatMap { rowByID[$0] }
        swipeToken += 1
        swipeRowID = nil
        swipeOffset = 0
        swipeReleasing = false
        swipeDrawn = nil
        swipeView = nil
        syncPaintViews()   // moves the painted name back before its host goes
        view.removeFromSuperview()
        if let row { setNeedsDisplay(NSRect(x: 0, y: row.y, width: bounds.width, height: row.height)) }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { "Chat messages" }

    /// One element per message on or near the screen (the list draws its
    /// rows itself, so VoiceOver has no views to read).
    override func accessibilityChildren() -> [Any]? {
        guard let clip, let window,
              let range = visibleRowRange(from: clip.bounds.minY - 700, to: clip.bounds.maxY + 700) else { return [] }
        var kept: [String: NSAccessibilityElement] = [:]
        let children = range.map { index -> NSAccessibilityElement in
            let row = rows[index]
            let message = row.message
            let element = accessibilityRows[message.id] ?? NSAccessibilityElement()
            kept[message.id] = element
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(.staticText)
            element.setAccessibilityLabel(spokenText(of: row))
            let rect = NSRect(x: 0, y: row.y, width: bounds.width, height: row.height)
            element.setAccessibilityFrame(window.convertToScreen(convert(rect, to: nil)))
            element.setAccessibilityCustomActions(accessibilityActions(for: row))
            return element
        }
        accessibilityRows = kept
        return children
    }

    private func spokenText(of row: ChatRow) -> String {
        let message = row.message
        var parts: [String] = []
        if let header = message.noticeHeader { parts.append(header) }
        if let reply = message.reply { parts.append("Replying to \(reply.parentDisplayName): \(reply.parentMessageText)") }
        if message.isSystemMessage {
            parts.append(row.noticeText?.string ?? message.text)
        } else {
            if isMentionsFeed { parts.append("In \(message.channel)") }
            parts.append("\(message.displayName): \(message.text)")
            if style.showTimestamps { parts.append(AppSettings.shared.timestampString(for: message.timestamp)) }
        }
        if message.isDeleted { parts.append("Deleted") }
        return parts.joined(separator: ", ")
    }

    private func accessibilityActions(for row: ChatRow) -> [NSAccessibilityCustomAction] {
        let message = row.message
        guard !message.isSystemMessage else { return [] }
        var actions = [
            NSAccessibilityCustomAction(name: "Show profile") { [weak self] in
                guard let self, let clip = self.clip else { return false }
                let point = CGPoint(x: Self.leftPadding, y: row.y - clip.bounds.origin.y)
                self.interactions?.onUsernameTap(message, point)
                return true
            },
            NSAccessibilityCustomAction(name: "Copy message") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.text, forType: .string)
                return true
            },
        ]
        if !isMentionsFeed, message.acceptsReplies {
            actions.append(NSAccessibilityCustomAction(name: "Reply") { [weak self] in
                self?.store?.composeReply(to: message)
                return true
            })
        }
        if let parentID = row.replyParentID {
            actions.append(NSAccessibilityCustomAction(name: "Go to replied message") { [weak self] in
                self?.interactions?.onReplyTap(parentID)
                return true
            })
        }
        for item in row.items {
            guard case .link(let url) = item.kind else { continue }
            actions.append(NSAccessibilityCustomAction(name: "Open \(url.absoluteString)") {
                NSWorkspace.shared.open(url)
            })
        }
        return actions
    }

    // MARK: Image lifetime + animation clock

    /// Keeps the emotes of nearby rows loaded, and animates only the ones on screen.
    private func syncHeldAssets() {
        guard let clip else { return }
        let top = clip.bounds.minY, bottom = clip.bounds.maxY
        var wanted: [ObjectIdentifier: (asset: EmoteAsset, animated: Bool)] = [:]
        if let range = visibleRowRange(from: top - 700, to: bottom + 700) {
            for index in range {
                let row = rows[index]
                let isVisible = row.y < bottom && row.y + row.height > top
                let animated = animatesEmotes && isVisible
                for item in row.items {
                    let asset: EmoteAsset
                    switch item.kind {
                    case .emote(let emote): asset = EmoteImageCache.shared.asset(for: emote)
                    case .badge(let url, let isAnimated, _, _):
                        guard isAnimated else { continue }
                        asset = EmoteImageCache.shared.asset(for: url)
                    default: continue
                    }
                    let id = ObjectIdentifier(asset)
                    let previous = wanted[id]?.animated ?? false
                    wanted[id] = (asset, previous || animated)
                }
            }
        }
        for (id, entry) in held {
            if let target = wanted[id] {
                if target.animated != entry.animated {
                    EmoteImageCache.shared.release(entry.asset, animated: entry.animated)
                    EmoteImageCache.shared.retain(target.asset, animated: target.animated)
                    held[id] = target
                }
            } else {
                EmoteImageCache.shared.release(entry.asset, animated: entry.animated)
                held[id] = nil
            }
        }
        for (id, target) in wanted where held[id] == nil {
            EmoteImageCache.shared.retain(target.asset, animated: target.animated)
            held[id] = target
        }
        updateTimer()
        syncSwipeView()
        syncPaintViews()
    }

    private func updateTimer() {
        let needsAnimation = animatesEmotes && held.values.contains { $0.animated }
        let needsFlash = flashRowID != nil
        if needsAnimation || needsFlash {
            guard timer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer.tolerance = 1.0 / 240.0
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    private func flashIntensity() -> CGFloat {
        let t = Date().timeIntervalSince(flashStart)
        if t < 1.8 { return 1 }
        return CGFloat(max(0, 1 - (t - 1.8) / 0.8))
    }

    private func tick() {
        guard window?.occlusionState.contains(.visible) ?? false, let clip else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if let id = flashRowID, let row = rowByID[id] {
            setNeedsDisplay(NSRect(x: 0, y: row.y, width: bounds.width, height: row.height))
            if Date().timeIntervalSince(flashStart) > 2.7 { flashRowID = nil; updateTimer() }
        }
        guard animatesEmotes, let range = visibleRowRange(from: clip.bounds.minY, to: clip.bounds.maxY) else { return }
        for index in range {
            let row = rows[index]
            for (itemIndex, item) in row.items.enumerated() {
                let asset: EmoteAsset
                switch item.kind {
                case .emote(let emote): asset = EmoteImageCache.shared.asset(for: emote)
                case .badge(let url, let animated, _, _):
                    guard animated else { continue }
                    asset = EmoteImageCache.shared.asset(for: url)
                default: continue
                }
                guard let animation = asset.animation, animation.isAnimated else { continue }
                let elapsed = now.truncatingRemainder(dividingBy: max(animation.totalDuration, 0.01))
                let frame = Self.frameIndex(at: elapsed, in: animation)
                if row.lastFrameIndex[itemIndex] != frame {
                    row.lastFrameIndex[itemIndex] = frame
                    if row.message.id == swipeRowID {
                        swipeView?.content.needsDisplay = true
                    } else {
                        setNeedsDisplay(row.frames[itemIndex].offsetBy(dx: 0, dy: row.y).insetBy(dx: -1, dy: -1))
                    }
                }
            }
        }
    }

    // MARK: Hit testing

    private enum Region { case nothing, username, link(URL), reply, emote(String), text, badge(String) }

    private struct Hit {
        let row: ChatRow
        let item: Int?
        let region: Region
    }

    private func hit(at point: CGPoint) -> Hit? {
        guard !rows.isEmpty, point.y >= 0, point.y <= totalHeight else { return nil }
        let row = rows[rowIndex(atY: point.y)]
        let local = CGPoint(x: point.x, y: point.y - row.y)
        if row.noticeText != nil { return Hit(row: row, item: nil, region: .text) }
        if row.replyText != nil, row.replyRect.contains(local) { return Hit(row: row, item: nil, region: .reply) }
        for index in row.items.indices.reversed() {
            let item = row.items[index]
            guard !item.isOverlay, index < row.frames.count, row.frames[index].contains(local) else { continue }
            switch item.kind {
            case .username: return Hit(row: row, item: index, region: .username)
            case .link(let url): return Hit(row: row, item: index, region: .link(url))
            case .emote(let emote): return Hit(row: row, item: index, region: .emote(emote.name))
            case .badge(_, _, _, let title): return Hit(row: row, item: index, region: .badge(title))
            default: return Hit(row: row, item: index, region: .text)
            }
        }
        return Hit(row: row, item: nil, region: .nothing)
    }

    private func updateHover(at point: CGPoint) {
        guard let interactions else { return }
        let found = hit(at: point)
        if let row = found?.row {
            if hoverRowID != row.message.id {
                hoverRowID = row.message.id
                interactions.hoveredMessage = row.message
            }
        } else if hoverRowID != nil {
            hoverRowID = nil
            interactions.hoveredMessage = nil
        }
        var isUsername = false
        var tip: String?
        var pointer = false
        switch found?.region {
        case .username?: isUsername = true; pointer = true
            tip = "Click for \(found?.row.message.displayName ?? "")'s profile"
        case .link(let url)?: pointer = true; tip = url.absoluteString
        case .emote(let name)?: tip = name
        case .badge(let title)?: tip = title
        default: break
        }
        if interactions.isOverUsername != isUsername { interactions.isOverUsername = isUsername }
        if toolTip != tip { toolTip = tip }
        if pointer { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
    }

    private func refreshHoverFromMouse() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(point) else { return }
        updateHover(at: point)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hoverRowID = nil
        interactions?.hoveredMessage = nil
        interactions?.isOverUsername = false
        toolTip = nil
        NSCursor.arrow.set()
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        downPoint = point
        didDrag = false
        let found = hit(at: point)
        if allowsSelection {
            NotificationCenter.default.post(name: .chatSelectionStarted, object: self)
            if event.clickCount == 2, let found, let item = found.item, found.row.items[item].isSelectable {
                let word = wordBounds(in: found.row, item: item, at: point)
                selAnchor = SelPoint(rowIndex: found.row.index, item: item, offset: word.lowerBound)
                selFocus = SelPoint(rowIndex: found.row.index, item: item, offset: word.upperBound)
            } else if let found, let start = caret(in: found.row, at: point) {
                selAnchor = start
                selFocus = start
            } else {
                selAnchor = nil
                selFocus = nil
            }
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let downPoint, hypot(point.x - downPoint.x, point.y - downPoint.y) > 3 { didDrag = true }
        guard allowsSelection, didDrag, !rows.isEmpty else { return }
        autoscroll(with: event)
        let clamped = CGPoint(x: point.x, y: min(max(point.y, 0), max(totalHeight - 1, 0)))
        let row = rows[rowIndex(atY: clamped.y)]
        if let focus = caret(in: row, at: clamped) { selFocus = focus }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { downPoint = nil }
        guard !didDrag, let interactions else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let found = hit(at: point) else { return }
        switch found.region {
        case .username:
            selAnchor = nil; selFocus = nil
            needsDisplay = true
            let panePoint = CGPoint(x: point.x, y: point.y - (clip?.bounds.origin.y ?? 0))
            interactions.onUsernameTap(found.row.message, panePoint)
        case .link(let url):
            NSWorkspace.shared.open(url)
        case .reply:
            if let id = found.row.replyParentID { interactions.onReplyTap(id) }
        default:
            if selAnchor != nil, selAnchor == selFocus { selAnchor = nil; selFocus = nil; needsDisplay = true }
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
        if onRightMouseDown(event, self) { return }
        super.rightMouseDown(with: event)
    }

    // MARK: Selection

    private func nearestSelectable(in row: ChatRow, at point: CGPoint) -> Int? {
        if row.noticeText != nil { return 0 }
        let local = CGPoint(x: point.x, y: point.y - row.y)
        var best: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, item) in row.items.enumerated() where item.isSelectable && index < row.frames.count {
            let frame = row.frames[index]
            let dy: CGFloat = local.y < frame.minY ? frame.minY - local.y : (local.y > frame.maxY ? local.y - frame.maxY : 0)
            let dx: CGFloat = local.x < frame.minX ? frame.minX - local.x : (local.x > frame.maxX ? local.x - frame.maxX : 0)
            let distance = dy * 10_000 + dx
            if distance < bestDistance { bestDistance = distance; best = index }
        }
        return best
    }

    private var orderedSelection: (SelPoint, SelPoint)? {
        guard let a = selAnchor, let b = selFocus else { return nil }
        let isOrdered = (a.rowIndex, a.item, a.offset) <= (b.rowIndex, b.item, b.offset)
        return isOrdered ? (a, b) : (b, a)
    }

    private func isTextItem(_ item: ChatItem) -> Bool {
        switch item.kind {
        case .timestamp, .channel, .username, .word, .link: return true
        case .emote, .badge: return false
        }
    }

    /// Caret positions an item spans: its characters, or 1 for an emote.
    private func caretLength(of item: ChatItem) -> Int {
        isTextItem(item) ? item.text.count : 1
    }

    private func textWidth(_ text: Substring, _ attrs: [NSAttributedString.Key: Any]) -> CGFloat {
        text.isEmpty ? 0 : (String(text) as NSString).size(withAttributes: attrs).width
    }

    /// The caret nearest `point` within `row`.
    private func caret(in row: ChatRow, at point: CGPoint) -> SelPoint? {
        guard let item = nearestSelectable(in: row, at: point) else { return nil }
        if row.noticeText != nil { return SelPoint(rowIndex: row.index, item: 0, offset: 0) }
        return SelPoint(rowIndex: row.index, item: item, offset: caretOffset(in: row, item: item, at: point))
    }

    private func caretOffset(in row: ChatRow, item index: Int, at point: CGPoint) -> Int {
        let item = row.items[index]
        let local = CGPoint(x: point.x, y: point.y - row.y)
        let frame = row.frames[index]
        guard isTextItem(item) else { return local.x < frame.midX ? 0 : 1 }
        guard let slices = row.pieces[index], !slices.isEmpty else {
            return characterBoundary(in: item.text[...], attrs: item.attrs, x: local.x - frame.minX)
        }
        // A word wrapped over several lines: pick the line, then the character on it.
        let line = slices.firstIndex { local.y < $0.rect.maxY } ?? slices.count - 1
        let before = slices[..<line].reduce(0) { $0 + $1.text.count }
        return before + characterBoundary(in: slices[line].text[...], attrs: item.attrs, x: local.x - slices[line].rect.minX)
    }

    /// The boundary between characters of `text` closest to `x` (measured from its left edge).
    private func characterBoundary(in text: Substring, attrs: [NSAttributedString.Key: Any], x: CGFloat) -> Int {
        let count = text.count
        guard x > 0, count > 0 else { return 0 }
        func width(_ n: Int) -> CGFloat { textWidth(text.prefix(n), attrs) }
        guard x < width(count) else { return count }
        // Invariant: width(low) <= x < width(high).
        var low = 0, high = count
        while high - low > 1 {
            let mid = (low + high) / 2
            if width(mid) <= x { low = mid } else { high = mid }
        }
        return x - width(low) < width(high) - x ? low : high
    }

    /// What a double-click selects: the word under the pointer (punctuation
    /// excluded, as in any macOS text), or the whole item for links, emotes etc.
    private func wordBounds(in row: ChatRow, item index: Int, at point: CGPoint) -> ClosedRange<Int> {
        let item = row.items[index]
        let whole = 0...caretLength(of: item)
        guard case .word = item.kind, !item.text.isEmpty else { return whole }
        let text = item.text
        let under = min(caretOffset(in: row, item: index, at: point), text.count - 1)
        let location = text.index(text.startIndex, offsetBy: under).utf16Offset(in: text)
        let range = NSAttributedString(string: text).doubleClick(at: location)
        guard range.length > 0, let word = Range(range, in: text) else { return whole }
        return text.distance(from: text.startIndex, to: word.lowerBound)...text.distance(from: text.startIndex, to: word.upperBound)
    }

    /// The part of an item the selection covers, in caret positions.
    private func selectedRange(of item: Int, in row: ChatRow, from start: SelPoint, to end: SelPoint) -> Range<Int>? {
        let length = caretLength(of: row.items[item])
        let low = (row.index == start.rowIndex && item == start.item) ? min(max(start.offset, 0), length) : 0
        let high = (row.index == end.rowIndex && item == end.item) ? min(max(end.offset, 0), length) : length
        return low < high ? low..<high : nil
    }

    private func drawSelection(of row: ChatRow) {
        guard let (start, end) = orderedSelection, row.index >= start.rowIndex, row.index <= end.rowIndex else { return }
        NSColor.selectedTextBackgroundColor.withAlphaComponent(0.55).setFill()
        if row.noticeText != nil {
            NSBezierPath(rect: row.noticeRect.offsetBy(dx: 0, dy: row.y)).fill()
            return
        }
        let from = row.index == start.rowIndex ? start.item : 0
        let to = row.index == end.rowIndex ? end.item : row.items.count - 1
        guard from <= to else { return }
        for index in from...to where index < row.items.count && index < row.frames.count && row.items[index].isSelectable {
            guard let range = selectedRange(of: index, in: row, from: start, to: end) else { continue }
            for rect in selectionRects(of: index, in: row, range: range) {
                NSBezierPath(rect: rect.offsetBy(dx: 0, dy: row.y)).fill()
            }
        }
    }

    /// Highlight rectangles (row coordinates) for `range` of an item. Edges that
    /// continue into the next/previous word extend over the gap, so a multi-word
    /// selection reads as one band.
    private func selectionRects(of index: Int, in row: ChatRow, range: Range<Int>) -> [CGRect] {
        let item = row.items[index]
        let frame = row.frames[index]
        guard isTextItem(item) else { return [frame.insetBy(dx: -2, dy: -1)] }
        let text = item.text
        let attrs = item.attrs
        if let slices = row.pieces[index], !slices.isEmpty {
            var rects: [CGRect] = []
            var sliceStart = 0
            for slice in slices {
                let sliceEnd = sliceStart + slice.text.count
                let low = max(range.lowerBound, sliceStart), high = min(range.upperBound, sliceEnd)
                if low < high {
                    let x0 = slice.rect.minX + textWidth(slice.text.prefix(low - sliceStart), attrs) - (low == sliceStart ? 2 : 0)
                    let x1 = slice.rect.minX + textWidth(slice.text.prefix(high - sliceStart), attrs) + (high == sliceEnd ? 2 : 0)
                    rects.append(CGRect(x: x0, y: slice.rect.minY - 1, width: x1 - x0, height: slice.rect.height + 2))
                }
                sliceStart = sliceEnd
            }
            return rects
        }
        let x0 = range.lowerBound > 0 ? frame.minX + textWidth(text.prefix(range.lowerBound), attrs) : frame.minX - 2
        let x1 = range.upperBound < text.count ? frame.minX + textWidth(text.prefix(range.upperBound), attrs) : frame.maxX + 2
        return [CGRect(x: x0, y: frame.minY - 1, width: x1 - x0, height: frame.height + 2)]
    }

    func selectedText() -> String? {
        guard let (start, end) = orderedSelection, start.rowIndex < rows.count, end.rowIndex < rows.count else { return nil }
        var lines: [String] = []
        for rowIndex in start.rowIndex...end.rowIndex {
            let row = rows[rowIndex]
            if row.noticeText != nil {
                var text = row.message.text
                if row.message.notice != nil, style.showTimestamps {
                    text = AppSettings.shared.timestampString(for: row.message.timestamp) + " " + text
                }
                lines.append(text)
                continue
            }
            let from = rowIndex == start.rowIndex ? start.item : 0
            let to = rowIndex == end.rowIndex ? end.item : row.items.count - 1
            guard from <= to else { continue }
            let parts = (from...to).compactMap { index -> String? in
                guard index < row.items.count, row.items[index].isSelectable,
                      let range = selectedRange(of: index, in: row, from: start, to: end) else { return nil }
                let item = row.items[index]
                guard isTextItem(item) else { return item.text }
                return String(item.text.dropFirst(range.lowerBound).prefix(range.count))
            }
            if !parts.isEmpty { lines.append(parts.joined(separator: " ")) }
        }
        return lines.joined(separator: "\n")
    }

    @objc func copy(_ sender: Any?) {
        guard let text = selectedText(), !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // The message box usually keeps keyboard focus while chat text is
    // selected, so ⌘C is caught before it reaches the first responder (and
    // beeps because the box has nothing selected).
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleCopyKey(event) else { return event }
            return nil
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    private func handleCopyKey(_ event: NSEvent) -> Bool {
        guard allowsSelection, let window, event.window === window, window.isKeyWindow else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        // Physical C key (8), so ⌘C also works on non-Latin keyboard layouts.
        guard flags == .command, event.keyCode == 8 else { return false }
        // Text selected in the message box keeps its own copy.
        if let text = window.firstResponder as? NSTextView, text.selectedRange().length > 0 { return false }
        guard let selected = selectedText(), !selected.isEmpty else { return false }
        copy(nil)
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            for entry in held.values { EmoteImageCache.shared.release(entry.asset, animated: entry.animated) }
            held.removeAll()
            removePaintViews()
            removeKeyMonitor()
            finishSwipe()
            updateTimer()
        } else {
            installKeyMonitor()
            syncHeldAssets()
        }
    }
}
