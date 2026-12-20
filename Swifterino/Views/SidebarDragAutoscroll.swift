import SwiftUI
import AppKit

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
struct SidebarDragAutoscroll: NSViewRepresentable {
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
