import SwiftUI
import AppKit

// Text selection for the chat list.
//
// A chat row is not one piece of text: it is a `FlowLayout` of separate views
// (timestamp, username, one view per word, emotes). SwiftUI therefore cannot
// select across them, and AppKit's own selection only ever sees one word.
// Selection is instead modelled over the message data:
//
//  * A selection is two points, each (message id, character index), where the
//    index counts into the message's *selectable text*: every selectable item
//    (timestamp, username, each word, each emote's name) joined by one space.
//    That text is also what gets copied, so "21:11 BzzVanet: hello Kappa".
//  * `FlowLayout` reports where it put each item (`FlowFrameRecorder`), rows
//    report where their flow sits in the scroll content, and the controller
//    maps a mouse point to the nearest (message, character) from that.
//  * The highlight is drawn by one viewport-sized AppKit layer above the
//    scroll view, not by the rows, so a drag never invalidates any row.

// MARK: - Environment

extension EnvironmentValues {
    /// The selection controller of the chat list a row is shown in. `nil`
    /// outside a chat list (user card, popup overlay): those rows do nothing.
    @Entry var chatSelection: ChatSelectionController? = nil
}

// MARK: - Selectable text of a message

/// One selectable piece of a message row, in reading order.
struct SelectableItem {
    enum Kind {
        case timestamp, channelLabel, username, word, emote
        /// A row selected as one unit (moderation / event notices).
        case whole
    }

    let kind: Kind
    let text: String
    /// Number of characters in `text`.
    let length: Int
    /// Offset of the first character in the message's selectable text.
    let start: Int
    /// A zero-width emote drawn on top of the previous one: no space of its own.
    let isOverlay: Bool

    var end: Int { start + length }
    /// Emotes and notices are selected whole, never part of their name.
    var isAtomic: Bool { kind == .emote || kind == .whole }
}

/// A message's selectable items and the `FlowLayout` tag of each leading item.
/// Items are tagged by their index, so tag == index into `items`.
struct SelectableLayout {
    var items: [SelectableItem]
    var timestampTag: Int?
    var channelTag: Int?
    var usernameTag: Int
    /// Tag of the first message word/emote; atom `n` has tag `atomBase + n`.
    var atomBase: Int
}

enum ChatSelectableText {
    /// The items of an ordinary chat row. `segments` must be the same ones the
    /// row renders, so item order and the row's flow children line up.
    static func layout(for message: TwitchMessage, segments: [MessageSegment], isMentionsFeed: Bool) -> SelectableLayout {
        let settings = AppSettings.shared
        var raw: [(kind: SelectableItem.Kind, text: String, overlay: Bool)] = []
        var timestampTag: Int?
        var channelTag: Int?

        if settings.showTimestamps {
            timestampTag = raw.count
            raw.append((.timestamp, settings.timestampString(for: message.timestamp), false))
        }
        if isMentionsFeed {
            channelTag = raw.count
            raw.append((.channelLabel, "#\(message.channel)", false))
        }
        let usernameTag = raw.count
        raw.append((.username, message.isAction ? "• \(message.displayName)" : "\(message.displayName):", false))

        let atomBase = raw.count
        var previousIsEmote = false
        for segment in segments {
            switch segment {
            case .emote(let emote):
                raw.append((.emote, emote.name, emote.isZeroWidth && previousIsEmote))
                previousIsEmote = true
            case .text(let text):
                var addedWord = false
                for word in text.split(whereSeparator: \.isWhitespace) {
                    raw.append((.word, String(word), false))
                    addedWord = true
                }
                if addedWord { previousIsEmote = false }
            }
        }

        return SelectableLayout(
            items: numbered(raw),
            timestampTag: timestampTag,
            channelTag: channelTag,
            usernameTag: usernameTag,
            atomBase: atomBase
        )
    }

    /// A moderation or event line: one whole-row item.
    static func noticeLayout(for message: TwitchMessage) -> SelectableLayout {
        let settings = AppSettings.shared
        var text = message.text
        if message.notice != nil, settings.showTimestamps {
            text = settings.timestampString(for: message.timestamp) + " " + text
        }
        return SelectableLayout(
            items: numbered([(.whole, text, false)]),
            timestampTag: nil,
            channelTag: nil,
            usernameTag: 0,
            atomBase: 0
        )
    }

    private static func numbered(_ raw: [(kind: SelectableItem.Kind, text: String, overlay: Bool)]) -> [SelectableItem] {
        var cursor = 0
        var items: [SelectableItem] = []
        items.reserveCapacity(raw.count)
        for entry in raw {
            let length = entry.text.count
            items.append(SelectableItem(kind: entry.kind, text: entry.text, length: length, start: cursor, isOverlay: entry.overlay))
            // One separator space between items.
            cursor += length + 1
        }
        return items
    }
}

// MARK: - Per-row layout data

/// What one realized row tells the controller about itself. A plain class
/// that nothing observes, so updating it never re-renders anything.
final class RowLayoutBox {
    var messageID = ""
    var items: [SelectableItem] = []
    /// Item frames relative to the flow's own origin, written by `FlowLayout`.
    let recorder = FlowFrameRecorder()
    /// The flow's origin in the scroll content's space.
    var origin: CGPoint = .zero
    var hasOrigin = false
    /// Notice rows: the whole row's frame in the scroll content's space.
    var noticeFrame: CGRect?
}

/// Reports a row's position in the scroll content to the controller, and
/// registers the row there while it exists. Does nothing without a controller.
struct SelectionRowReporter: ViewModifier {
    let box: RowLayoutBox
    let controller: ChatSelectionController?
    /// True for notice rows (report the whole frame), false for flow rows.
    let isNotice: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if let controller {
            content
                .onGeometryChange(for: CGRect.self) { proxy in
                    proxy.frame(in: .named(ChatSelectionController.contentSpace))
                } action: { rect in
                    if isNotice {
                        box.noticeFrame = rect
                    } else {
                        box.origin = rect.origin
                        box.hasOrigin = true
                    }
                    controller.register(box)
                }
                .onAppear { controller.register(box) }
                .onDisappear { controller.unregister(box) }
        } else {
            content
        }
    }
}

// MARK: - Selection model

struct ChatSelectionPoint: Equatable {
    var messageID: String
    /// Character index into the message's selectable text, 0...length.
    var index: Int
}

/// Where a mouse point landed: the caret position, plus the bounds of the
/// item it is on (for word selection) and the message's length.
private struct SelectionHit {
    var point: ChatSelectionPoint
    var itemStart: Int
    var itemEnd: Int
    var messageLength: Int
}

private struct SelectionSpan {
    var startIndex: Int
    var startChar: Int
    var endIndex: Int
    var endChar: Int
}

private struct GeoItem {
    let tag: Int
    /// In the scroll content's space.
    let frame: CGRect
}

private struct GeoLine {
    let y: CGFloat
    let height: CGFloat
    /// Left to right.
    let items: [GeoItem]
}

private struct RowGeometry {
    let box: RowLayoutBox
    let lines: [GeoLine]
    /// Set for notice rows, which select as one block.
    let wholeFrame: CGRect?
    let minY: CGFloat
    let maxY: CGFloat
}

// MARK: - Controller

/// The selection of one chat list: the model, mouse and keyboard handling,
/// and the drawing of the highlight. Created by `ChatView`.
final class ChatSelectionController {
    /// Name of the coordinate space of the scroll content (see `ChatView`).
    static let contentSpace = "chatContent"
    /// Only one chat list holds a selection at a time, like the system's.
    private static weak var active: ChatSelectionController?

    // Wired up by ChatView.
    var messages: () -> [TwitchMessage] = { [] }
    var emoteManager: EmoteManager?
    var isMentionsFeed = false
    /// Parts of the pane covered by the floating header and composer; a press
    /// there does not start a selection.
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    /// Auto-scroll while dragging above the list moves away from the newest
    /// message; the list must stop following new messages then.
    var onAutoScrollUp: () -> Void = {}

    weak var probe: SelectionProbeView?
    weak var overlay: SelectionOverlayView?

    private var rows: [String: RowLayoutBox] = [:]

    private(set) var anchor: ChatSelectionPoint?
    private(set) var focus: ChatSelectionPoint?

    var hasSelection: Bool {
        if let anchor, let focus { return anchor != focus }
        return false
    }

    // Drag state.
    private enum Granularity { case character, word, message }
    private var granularity = Granularity.character
    private var isTracking = false
    private var didDrag = false
    private var downViewPoint = CGPoint.zero
    private var pendingAnchor: SelectionHit?
    private var baseRange: (start: ChatSelectionPoint, end: ChatSelectionPoint)?

    private var monitor: Any?
    private var scrollObserver: NSObjectProtocol?
    private var autoScrollTimer: Timer?

    private struct OrderCache {
        var count: Int
        var first: String?
        var last: String?
        var map: [String: Int]
    }
    private var orderCache: OrderCache?

    // MARK: Registry

    func register(_ box: RowLayoutBox) {
        guard !box.messageID.isEmpty else { return }
        rows[box.messageID] = box
        invalidateDisplay()
    }

    func unregister(_ box: RowLayoutBox) {
        if rows[box.messageID] === box { rows[box.messageID] = nil }
    }

    private func invalidateDisplay() {
        if hasSelection { overlay?.needsDisplay = true }
    }

    // MARK: Attach / detach

    /// Idempotent; called whenever the probe joins a window and on updates.
    func attach() {
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]
            ) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
        if scrollObserver == nil, let clip = probe?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            // The highlight lives outside the scrolling content, so it is
            // redrawn from the scroll offset on every scroll.
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clip,
                queue: .main
            ) { [weak self] _ in
                self?.invalidateDisplay()
            }
        }
    }

    func detach() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        stopAutoScroll()
        isTracking = false
    }

    // MARK: Selection state

    func clearSelection() {
        guard anchor != nil || focus != nil else { return }
        anchor = nil
        focus = nil
        overlay?.needsDisplay = true
    }

    private func setSelection(anchor: ChatSelectionPoint, focus: ChatSelectionPoint) {
        self.anchor = anchor
        self.focus = focus
        if hasSelection {
            if let other = Self.active, other !== self { other.clearSelection() }
            Self.active = self
        }
        overlay?.needsDisplay = true
    }

    // MARK: Message order

    private func orderMap(_ messages: [TwitchMessage]) -> [String: Int] {
        if let cache = orderCache,
           cache.count == messages.count,
           cache.first == messages.first?.id,
           cache.last == messages.last?.id {
            return cache.map
        }
        var map = [String: Int](minimumCapacity: messages.count)
        for (index, message) in messages.enumerated() { map[message.id] = index }
        orderCache = OrderCache(count: messages.count, first: messages.first?.id, last: messages.last?.id, map: map)
        return map
    }

    private func orderKey(_ point: ChatSelectionPoint, _ map: [String: Int]) -> (Int, Int) {
        (map[point.messageID] ?? -1, point.index)
    }

    /// The selection as an ordered span. A point whose message has left the
    /// buffer counts as the very start.
    private func span(map: [String: Int]) -> SelectionSpan? {
        guard hasSelection, let anchor, let focus else { return nil }
        func resolve(_ point: ChatSelectionPoint) -> (Int, Int) {
            if let index = map[point.messageID] { return (index, point.index) }
            return (0, 0)
        }
        let a = resolve(anchor)
        let f = resolve(focus)
        let (start, end) = a <= f ? (a, f) : (f, a)
        guard start != end else { return nil }
        return SelectionSpan(startIndex: start.0, startChar: start.1, endIndex: end.0, endChar: end.1)
    }

    // MARK: Copy

    private func items(for message: TwitchMessage) -> [SelectableItem] {
        if let box = rows[message.id], !box.items.isEmpty { return box.items }
        if message.isSystemMessage { return ChatSelectableText.noticeLayout(for: message).items }
        guard let emoteManager else { return [] }
        let segments = MessageSegmentBuilder.segments(for: message, emoteManager: emoteManager)
        return ChatSelectableText.layout(for: message, segments: segments, isMentionsFeed: isMentionsFeed).items
    }

    /// The selected text, messages separated by line breaks.
    func selectedText() -> String? {
        let messages = self.messages()
        let map = orderMap(messages)
        guard let selected = span(map: map) else { return nil }
        var parts: [String] = []
        for index in selected.startIndex...selected.endIndex {
            guard index < messages.count else { break }
            let chars = Array(items(for: messages[index]).map(\.text).joined(separator: " "))
            let lo = index == selected.startIndex ? selected.startChar : 0
            let hi = index == selected.endIndex ? selected.endChar : chars.count
            let a = max(0, min(lo, chars.count))
            let b = max(a, min(hi, chars.count))
            if a < b { parts.append(String(chars[a..<b])) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    @discardableResult
    func copySelection() -> Bool {
        guard let text = selectedText(), !text.isEmpty else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return true
    }

    // MARK: Geometry

    private func textFont(for kind: SelectableItem.Kind) -> NSFont {
        let size = CGFloat(AppSettings.shared.chatTextSize)
        switch kind {
        case .timestamp: return .monospacedDigitSystemFont(ofSize: size - 2, weight: .regular)
        case .channelLabel: return .systemFont(ofSize: size - 2)
        case .username: return .systemFont(ofSize: size, weight: .semibold)
        default: return .systemFont(ofSize: size)
        }
    }

    private func singleLineHeight(of font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    private func textWidth(_ chars: [Character], count: Int, font: NSFont) -> CGFloat {
        guard count > 0 else { return 0 }
        return (String(chars[0..<count]) as NSString).size(withAttributes: [.font: font]).width
    }

    private func geometry(of box: RowLayoutBox) -> RowGeometry? {
        guard !box.items.isEmpty else { return nil }
        if box.items.count == 1, box.items[0].kind == .whole {
            guard let frame = box.noticeFrame else { return nil }
            return RowGeometry(box: box, lines: [], wholeFrame: frame, minY: frame.minY, maxY: frame.maxY)
        }
        guard box.hasOrigin, !box.recorder.frames.isEmpty else { return nil }

        var placed: [GeoItem] = []
        for (tag, local) in box.recorder.frames where tag >= 0 && tag < box.items.count && !box.items[tag].isOverlay {
            placed.append(GeoItem(tag: tag, frame: local.offsetBy(dx: box.origin.x, dy: box.origin.y)))
        }
        guard !placed.isEmpty else { return nil }
        placed.sort { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }

        // Items of one visual line share their top edge (the flow top-aligns).
        var lines: [GeoLine] = []
        var current: [GeoItem] = []
        var currentY: CGFloat = 0
        func flush() {
            guard !current.isEmpty else { return }
            let height = current.map { $0.frame.height }.max() ?? 0
            lines.append(GeoLine(y: currentY, height: height, items: current.sorted { $0.frame.minX < $1.frame.minX }))
            current = []
        }
        for item in placed {
            if current.isEmpty {
                currentY = item.frame.minY
            } else if abs(item.frame.minY - currentY) > 1 {
                flush()
                currentY = item.frame.minY
            }
            current.append(item)
        }
        flush()

        guard let first = lines.first else { return nil }
        let maxY = lines.map { $0.y + $0.height }.max() ?? first.y
        return RowGeometry(box: box, lines: lines, wholeFrame: nil, minY: first.y, maxY: maxY)
    }

    // MARK: Hit testing

    /// The caret position nearest to a point in the scroll content's space,
    /// among the rows that currently exist.
    private func hitTest(_ point: CGPoint) -> SelectionHit? {
        var best: (geo: RowGeometry, distance: CGFloat)?
        for box in rows.values {
            guard let geo = geometry(of: box) else { continue }
            let distance: CGFloat
            if point.y < geo.minY {
                distance = geo.minY - point.y
            } else if point.y > geo.maxY {
                distance = point.y - geo.maxY
            } else {
                distance = 0
            }
            if best == nil || distance < best!.distance { best = (geo, distance) }
        }
        guard let geo = best?.geo else { return nil }

        let items = geo.box.items
        let total = items.last?.end ?? 0
        func hit(_ caret: Int, _ item: SelectableItem) -> SelectionHit {
            SelectionHit(
                point: ChatSelectionPoint(messageID: geo.box.messageID, index: caret),
                itemStart: item.start,
                itemEnd: item.end,
                messageLength: total
            )
        }

        if let whole = geo.wholeFrame, let item = items.first {
            return hit(point.x < whole.midX ? 0 : total, item)
        }
        guard !geo.lines.isEmpty else { return nil }

        var lineIndex = 0
        for (index, line) in geo.lines.enumerated() where line.y - 1 <= point.y { lineIndex = index }
        let lineItems = geo.lines[lineIndex].items
        guard let first = lineItems.first, let last = lineItems.last else { return nil }

        if point.x <= first.frame.minX {
            let item = items[first.tag]
            return hit(item.start, item)
        }
        if point.x >= last.frame.maxX {
            let item = items[last.tag]
            return hit(item.end, item)
        }
        for (k, entry) in lineItems.enumerated() where point.x <= entry.frame.maxX {
            let item = items[entry.tag]
            if point.x < entry.frame.minX, k > 0 {
                // In the gap before this item: the nearer neighbour wins.
                let previous = lineItems[k - 1]
                let previousItem = items[previous.tag]
                let left = point.x - previous.frame.maxX
                let right = entry.frame.minX - point.x
                return left <= right ? hit(previousItem.end, previousItem) : hit(item.start, item)
            }
            return hit(item.start + caretOffset(in: item, frame: entry.frame, point: point), item)
        }
        return hit(items[last.tag].end, items[last.tag])
    }

    /// Which character boundary inside an item a point is nearest to.
    private func caretOffset(in item: SelectableItem, frame: CGRect, point: CGPoint) -> Int {
        if item.isAtomic { return point.x < frame.midX ? 0 : item.length }
        let font = textFont(for: item.kind)
        let lineHeight = singleLineHeight(of: font)

        // A single very long word wraps inside its own frame; position by
        // fraction of its total text.
        if frame.height > lineHeight * 1.6, frame.width > 0 {
            let lineCount = max(2, Int((frame.height / lineHeight).rounded()))
            let lineSpan = frame.height / CGFloat(lineCount)
            let row = min(lineCount - 1, max(0, Int((point.y - frame.minY) / lineSpan)))
            let x = min(max(point.x - frame.minX, 0), frame.width)
            let fraction = (CGFloat(row) * frame.width + x) / (CGFloat(lineCount) * frame.width)
            return min(item.length, max(0, Int((fraction * CGFloat(item.length)).rounded())))
        }

        let chars = Array(item.text)
        let x = point.x - frame.minX
        var lo = 0
        var hi = chars.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if textWidth(chars, count: mid, font: font) < x { lo = mid + 1 } else { hi = mid }
        }
        if lo == 0 { return 0 }
        let before = textWidth(chars, count: lo - 1, font: font)
        let after = textWidth(chars, count: lo, font: font)
        return (x - before) < (after - x) ? lo - 1 : lo
    }

    // MARK: Drawing

    /// Horizontal extent of characters `a..<b` of an item, in content space.
    private func horizontalExtent(of item: SelectableItem, frame: CGRect, from a: Int, to b: Int) -> (CGFloat, CGFloat) {
        if item.isAtomic || (a == 0 && b == item.length) { return (frame.minX, frame.maxX) }
        let font = textFont(for: item.kind)
        if frame.height > singleLineHeight(of: font) * 1.6 { return (frame.minX, frame.maxX) }
        let chars = Array(item.text)
        let x0 = a == 0 ? frame.minX : frame.minX + textWidth(chars, count: a, font: font)
        let x1 = b == item.length ? frame.maxX : frame.minX + textWidth(chars, count: b, font: font)
        return (x0, max(x0, x1))
    }

    private func selectionRects(visible: CGRect, map: [String: Int], span: SelectionSpan) -> [CGRect] {
        var rects: [CGRect] = []
        for (id, box) in rows {
            guard let index = map[id], index >= span.startIndex, index <= span.endIndex,
                  let geo = geometry(of: box) else { continue }
            guard geo.maxY >= visible.minY - 4, geo.minY <= visible.maxY + 4 else { continue }

            let items = box.items
            let total = items.last?.end ?? 0
            let lo = index == span.startIndex ? span.startChar : 0
            let hi = index == span.endIndex ? span.endChar : total
            guard lo < hi else { continue }

            if let whole = geo.wholeFrame {
                rects.append(whole)
                continue
            }
            for line in geo.lines {
                var extents: [(CGFloat, CGFloat)] = []
                for (k, entry) in line.items.enumerated() {
                    let item = items[entry.tag]
                    let a = max(lo, item.start) - item.start
                    let b = min(hi, item.end) - item.start
                    if a < b {
                        extents.append(horizontalExtent(of: item, frame: entry.frame, from: a, to: b))
                    }
                    // The space between two selected items is selected too.
                    if k + 1 < line.items.count {
                        let next = line.items[k + 1]
                        if lo <= item.end, hi >= items[next.tag].start {
                            extents.append((entry.frame.maxX, next.frame.minX))
                        }
                    }
                }
                guard !extents.isEmpty else { continue }
                extents.sort { $0.0 < $1.0 }
                var merged: [(CGFloat, CGFloat)] = []
                for extent in extents {
                    if var lastExtent = merged.last, extent.0 <= lastExtent.1 + 0.5 {
                        lastExtent.1 = max(lastExtent.1, extent.1)
                        merged[merged.count - 1] = lastExtent
                    } else {
                        merged.append(extent)
                    }
                }
                for extent in merged where extent.1 > extent.0 {
                    // One point of extra height on each side closes the gap
                    // between wrapped lines.
                    rects.append(CGRect(x: extent.0, y: line.y - 1, width: extent.1 - extent.0, height: line.height + 2))
                }
            }
        }
        return rects
    }

    func drawSelection(in overlay: SelectionOverlayView) {
        guard let probe else { return }
        let messages = self.messages()
        let map = orderMap(messages)
        guard let selected = span(map: map) else { return }
        let visible = overlay.convert(overlay.bounds, to: probe)
        NSColor.labelColor.withAlphaComponent(0.22).setFill()
        for rect in selectionRects(visible: visible, map: map, span: selected) {
            NSBezierPath(rect: probe.convert(rect, to: overlay)).fill()
        }
    }

    // MARK: Events

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let overlay, let probe, let window = overlay.window, event.window === window else { return event }
        switch event.type {
        case .leftMouseDown:
            mouseDown(event, overlay: overlay, probe: probe)
        case .leftMouseDragged:
            mouseDragged(event, overlay: overlay, probe: probe)
        case .leftMouseUp:
            isTracking = false
            stopAutoScroll()
        case .keyDown:
            return handleKey(event, window: window) ? nil : event
        default:
            break
        }
        // Never consumed: username taps, links and buttons keep working.
        return event
    }

    private func isInTextArea(_ point: CGPoint, overlay: NSView) -> Bool {
        let bounds = overlay.bounds
        return point.x >= 0 && point.x < bounds.width - 14
            && point.y >= topInset && point.y < bounds.height - bottomInset
    }

    private func mouseDown(_ event: NSEvent, overlay: SelectionOverlayView, probe: SelectionProbeView) {
        isTracking = false
        stopAutoScroll()
        // Normally attached already; this covers a view that joined late.
        attach()
        let viewPoint = overlay.convert(event.locationInWindow, from: nil)
        guard isInTextArea(viewPoint, overlay: overlay),
              !SidebarSelectionShield.ShieldView.covers(event) else { return }
        guard let hit = hitTest(probe.convert(event.locationInWindow, from: nil)) else {
            clearSelection()
            return
        }
        isTracking = true
        didDrag = false
        downViewPoint = viewPoint

        let id = hit.point.messageID
        switch event.clickCount {
        case 1:
            granularity = .character
            pendingAnchor = hit
            baseRange = nil
            clearSelection()
        case 2:
            granularity = .word
            let start = ChatSelectionPoint(messageID: id, index: hit.itemStart)
            let end = ChatSelectionPoint(messageID: id, index: hit.itemEnd)
            baseRange = (start, end)
            setSelection(anchor: start, focus: end)
        default:
            granularity = .message
            let start = ChatSelectionPoint(messageID: id, index: 0)
            let end = ChatSelectionPoint(messageID: id, index: hit.messageLength)
            baseRange = (start, end)
            setSelection(anchor: start, focus: end)
        }
    }

    private func mouseDragged(_ event: NSEvent, overlay: SelectionOverlayView, probe: SelectionProbeView) {
        guard isTracking else { return }
        let viewPoint = overlay.convert(event.locationInWindow, from: nil)
        if !didDrag {
            // A click that wobbles a little is still a click.
            guard hypot(viewPoint.x - downViewPoint.x, viewPoint.y - downViewPoint.y) >= 3 else { return }
            didDrag = true
        }
        updateFocus(toViewPoint: viewPoint, overlay: overlay, probe: probe)
        let bottom = overlay.bounds.height - bottomInset
        if viewPoint.y < topInset || viewPoint.y > bottom {
            startAutoScroll()
        } else {
            stopAutoScroll()
        }
    }

    /// Moves the free end of the selection to a point in the overlay's space.
    private func updateFocus(toViewPoint point: CGPoint, overlay: SelectionOverlayView, probe: SelectionProbeView) {
        // Beyond the list the end sticks to its first/last visible line.
        let bottom = max(topInset, overlay.bounds.height - bottomInset)
        let clamped = CGPoint(
            x: min(max(point.x, 0), overlay.bounds.width),
            y: min(max(point.y, topInset), bottom)
        )
        guard let hit = hitTest(overlay.convert(clamped, to: probe)) else { return }
        let id = hit.point.messageID

        switch granularity {
        case .character:
            guard let start = pendingAnchor else { return }
            setSelection(anchor: start.point, focus: hit.point)
        case .word, .message:
            guard let base = baseRange else { return }
            let map = orderMap(messages())
            let lower: ChatSelectionPoint
            let upper: ChatSelectionPoint
            if granularity == .word {
                lower = ChatSelectionPoint(messageID: id, index: hit.itemStart)
                upper = ChatSelectionPoint(messageID: id, index: hit.itemEnd)
            } else {
                lower = ChatSelectionPoint(messageID: id, index: 0)
                upper = ChatSelectionPoint(messageID: id, index: hit.messageLength)
            }
            if orderKey(hit.point, map) < orderKey(base.start, map) {
                setSelection(anchor: base.end, focus: lower)
            } else if orderKey(hit.point, map) > orderKey(base.end, map) {
                setSelection(anchor: base.start, focus: upper)
            } else {
                setSelection(anchor: base.start, focus: base.end)
            }
        }
    }

    private func handleKey(_ event: NSEvent, window: NSWindow) -> Bool {
        guard hasSelection, Self.active === self, window.isKeyWindow else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Physical C key (8), so ⌘C also works on non-Latin keyboard layouts.
        guard flags == .command, event.keyCode == 8 else { return false }
        // Text selected in the message box keeps its own copy.
        if let text = window.firstResponder as? NSTextView, text.selectedRange().length > 0 { return false }
        return copySelection()
    }

    // MARK: Auto-scroll while dragging past the edge

    private func startAutoScroll() {
        guard autoScrollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.autoScrollTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        autoScrollTimer = timer
    }

    private func stopAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
    }

    private func autoScrollTick() {
        guard isTracking, didDrag, let overlay, let probe, let window = overlay.window,
              let scrollView = probe.enclosingScrollView else {
            stopAutoScroll()
            return
        }
        let point = overlay.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let top = topInset
        let bottom = overlay.bounds.height - bottomInset
        var delta: CGFloat = 0
        if point.y < top {
            delta = -min(40, 3 + (top - point.y) * 0.4)
        } else if point.y > bottom {
            delta = min(40, 3 + (point.y - bottom) * 0.4)
        }
        guard delta != 0 else {
            stopAutoScroll()
            return
        }
        if delta < 0 { onAutoScrollUp() }
        let clip = scrollView.contentView
        var rect = clip.bounds
        rect.origin.y += delta
        let target = clip.constrainBoundsRect(rect).origin
        if abs(target.y - clip.bounds.origin.y) > 0.1 {
            clip.scroll(to: target)
            scrollView.reflectScrolledClipView(clip)
        }
        updateFocus(toViewPoint: point, overlay: overlay, probe: probe)
    }
}

// MARK: - AppKit views

/// Sits behind the scroll content, exactly the size of it, and never takes a
/// hit. Its coordinate system *is* the scroll content's space (top-left
/// origin), so `convert` gives content coordinates for any window point.
final class SelectionProbeView: NSView {
    weak var controller: ChatSelectionController?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            controller?.attach()
        } else {
            controller?.detach()
        }
    }
}

struct SelectionProbe: NSViewRepresentable {
    let controller: ChatSelectionController

    func makeNSView(context: Context) -> SelectionProbeView {
        let view = SelectionProbeView()
        view.controller = controller
        controller.probe = view
        return view
    }

    func updateNSView(_ nsView: SelectionProbeView, context: Context) {
        nsView.controller = controller
        controller.probe = nsView
        controller.attach()
    }

    static func dismantleNSView(_ nsView: SelectionProbeView, coordinator: Void) {
        nsView.controller?.detach()
    }
}

/// A pane-sized layer above the scroll view that paints the highlight. It
/// never takes a hit, so the list underneath behaves exactly as before.
final class SelectionOverlayView: NSView {
    weak var controller: ChatSelectionController?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        controller?.drawSelection(in: self)
    }
}

struct SelectionOverlay: NSViewRepresentable {
    let controller: ChatSelectionController
    let topInset: CGFloat
    let bottomInset: CGFloat

    func makeNSView(context: Context) -> SelectionOverlayView {
        let view = SelectionOverlayView()
        view.controller = controller
        controller.overlay = view
        return view
    }

    func updateNSView(_ nsView: SelectionOverlayView, context: Context) {
        nsView.controller = controller
        controller.overlay = nsView
        controller.topInset = topInset
        controller.bottomInset = bottomInset
    }
}
