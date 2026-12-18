import SwiftUI
import AppKit

/// SwiftUI has no direct way to reach the `NSWindow` a view is hosted in.
/// This drops an invisible `NSView` into the hierarchy and reads its
/// `.window` back out once it's actually attached — used so `ChannelStore`
/// can grow the window when a new split is added instead of letting new
/// panes overflow a fixed-size window.
struct WindowAccessor: NSViewRepresentable {
    var onResolve: (NSWindow?) -> Void

    /// Remembers which window was last reported. `updateNSView` runs on every
    /// update of the hosting view — on every frame of a window or sidebar
    /// resize — and used to report the same window again each time. That
    /// re-ran `ChannelStore.hostWindow`'s `didSet` (and so
    /// `updateWindowMinSize`, which writes `contentMinSize` on the live
    /// resizing window) once per frame.
    final class Coordinator {
        weak var reportedWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            coordinator.reportedWindow = view.window
            onResolve(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // `makeNSView` can run before AppKit attaches this view to a window.
        // Resolve again, once, when the window appears so creating a split
        // always has a window to resize.
        // Deferred: `onResolve` writes observable and `@State` values, and
        // doing that inside an update pass is what produced the console's
        // "Modifying state during view update" warnings.
        guard let window = nsView.window, window !== context.coordinator.reportedWindow else { return }
        context.coordinator.reportedWindow = window
        DispatchQueue.main.async { onResolve(window) }
    }
}

/// Lets the user move the window by clicking and dragging any free space in
/// the sidebar. Plain window-background dragging
/// (`NSWindow.isMovableByWindowBackground`) is deliberately off globally
/// (see `disableBackgroundDragging`) because it fought with the sidebar's
/// own resize-handle drag gesture — every drag was interpreted as both at
/// once. Placed as the sidebar's own `.background()` instead, this view only
/// ever *sees* a click that no other subview claimed first: AppKit hit-tests
/// front-to-back, so channel row buttons, the add-channel text field, the
/// sign-out button, and the resize handle all still get first refusal at
/// their own area and keep working exactly as before. Only genuinely empty
/// sidebar space reaches this view's `mouseDown` and starts a real window
/// drag, via the same `performDrag(with:)` AppKit itself uses for
/// title-bar dragging.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragCatcherView { DragCatcherView() }
    func updateNSView(_ nsView: DragCatcherView, context: Context) {}

    final class DragCatcherView: NSView {
        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

/// The sidebar-toggle button and the search/split pill, hosted in the window's
/// own frame view instead of inside the SwiftUI content (and not in the
/// window's `NSToolbar`, which `NavigationSplitView` lays out in sidebar-aware
/// sections and overflows).
///
/// The top ~32pt of the window is the real macOS titlebar band. AppKit treats a
/// mouse-down there as the start of a window drag, so views of the SwiftUI
/// content that sit in that band never receive the press — only the later
/// release — which is why SwiftUI buttons there were dead (or lost their press
/// animation) while the lower part of the same circle worked. The traffic
/// lights are clickable in that same band only because they are real AppKit
/// views living in the window's frame view, above the titlebar's drag logic.
///
/// This puts the buttons in that same layer: a transparent strip-sized
/// `NSHostingView` added on top of the frame view, containing the real SwiftUI
/// `Button`s with their native `.interactive()` Liquid Glass. It only claims
/// hits inside the toggle circle and the pill (`hitTest`), so the rest of the strip keeps
/// dragging the window and clicking whatever is underneath it.
struct TitlebarControls: NSViewRepresentable {
    let stripHeight: CGFloat
    let buttonSize: CGFloat
    let leadingInset: CGFloat
    let isSidebarPinned: Bool
    /// Whether the sidebar is currently docked (pinned).
    /// Drives the toggle's slide animation; width changes must not.
    let isSidebarDocked: Bool
    let toggleSidebar: () -> Void
    /// The trailing search/split pill: its width, its inset from the window's
    /// right edge, and what its two buttons do.
    let trailingWidth: CGFloat
    let trailingInset: CGFloat
    let searchInChat: () -> Void
    let addSplit: () -> Void

    func makeNSView(context: Context) -> AnchorView { AnchorView() }
    func updateNSView(_ view: AnchorView, context: Context) { view.update(self) }
    static func dismantleNSView(_ view: AnchorView, coordinator: ()) { view.uninstall() }

    fileprivate var rootView: TitlebarControlsRoot {
        TitlebarControlsRoot(
            buttonSize: buttonSize,
            leadingInset: leadingInset,
            isSidebarPinned: isSidebarPinned,
            isSidebarDocked: isSidebarDocked,
            toggleSidebar: toggleSidebar,
            searchInChat: searchInChat,
            addSplit: addSplit
        )
    }

    /// Zero-size placeholder in the SwiftUI tree. It only exists to learn which
    /// window we are in and to receive state updates.
    final class AnchorView: NSView {
        private var controls: TitlebarControls?
        private var host: Host?
        private var observers: [NSObjectProtocol] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(_ controls: TitlebarControls) {
            self.controls = controls
            apply()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { uninstall() } else { apply() }
        }

        private func apply() {
            guard let controls, let window, let frameView = window.contentView?.superview else { return }
            let host = self.host ?? install(in: frameView, window: window, controls: controls)
            host.rootView = controls.rootView
            host.buttonSize = controls.buttonSize
            host.leadingInset = controls.leadingInset
            host.trailingWidth = controls.trailingWidth
            host.trailingInset = controls.trailingInset
            host.stripHeight = controls.stripHeight
            layoutHost()
        }

        private func install(in frameView: NSView, window: NSWindow, controls: TitlebarControls) -> Host {
            let host = Host(rootView: controls.rootView)
            // The strip is not a safe-area-aware layout; SwiftUI should lay the
            // buttons out in the full 54pt row.
            host.safeAreaRegions = []
            frameView.addSubview(host, positioned: .above, relativeTo: nil)
            self.host = host

            let names: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didEnterFullScreenNotification,
                NSWindow.didExitFullScreenNotification
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.layoutHost() }
                }
            }
            return host
        }

        /// Pins the host to the top `stripHeight` points of the window.
        private func layoutHost() {
            guard let host, let window, let frameView = host.superview else { return }
            let topStrip = NSRect(
                x: 0,
                y: window.frame.height - host.stripHeight,
                width: window.frame.width,
                height: host.stripHeight
            )
            let frame = frameView.convert(topStrip, from: nil)
            if host.frame != frame { host.frame = frame }
        }

        func uninstall() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers = []
            host?.removeFromSuperview()
            host = nil
        }
    }

    final class Host: NSHostingView<TitlebarControlsRoot> {
        var buttonSize: CGFloat = 36
        var leadingInset: CGFloat = 0
        var trailingWidth: CGFloat = 72
        var trailingInset: CGFloat = 9
        var stripHeight: CGFloat = 54

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        // A press on a button must never start a window drag.
        override var mouseDownCanMoveWindow: Bool { false }

        /// Only the sidebar circle and the trailing pill are hit targets;
        /// everywhere else in the strip the click falls through to the titlebar
        /// (window drag) or the content.
        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            let y = (bounds.height - buttonSize) / 2
            let leading = NSRect(x: leadingInset, y: y, width: buttonSize, height: buttonSize)
            let trailing = NSRect(x: bounds.width - trailingInset - trailingWidth, y: y, width: trailingWidth, height: buttonSize)
            guard leading.contains(local) || trailing.contains(local) else { return nil }
            return super.hitTest(point)
        }
    }
}

/// The SwiftUI content of `TitlebarControls`: the sidebar toggle's glass circle
/// at the leading side and the search/split glass pill at the trailing edge.
struct TitlebarControlsRoot: View {
    let buttonSize: CGFloat
    let leadingInset: CGFloat
    let isSidebarPinned: Bool
    let isSidebarDocked: Bool
    let toggleSidebar: () -> Void
    let searchInChat: () -> Void
    let addSplit: () -> Void
    @State private var sidebarToggleTick = 0
    @State private var searchTick = 0
    @State private var splitTick = 0

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .leading) {
                glassButton(symbol: "sidebar.left", label: isSidebarPinned ? "Hide sidebar" : "Show sidebar", tick: sidebarToggleTick) {
                    sidebarToggleTick += 1
                    toggleSidebar()
                }
                    .padding(.leading, leadingInset)
            }
            // Search and add-split: two buttons in one glass capsule, as the
            // native toolbar group they replace.
            .overlay(alignment: .trailing) {
                HStack(spacing: 0) {
                    symbolButton(symbol: "magnifyingglass", label: "Search messages", tick: searchTick) {
                        searchTick += 1
                        searchInChat()
                    }
                        .modifier(PillHoverHighlight())
                    symbolButton(symbol: "square.grid.2x2", label: "Add another channel side-by-side", tick: splitTick) {
                        splitTick += 1
                        addSplit()
                    }
                        .modifier(PillHoverHighlight())
                }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(.trailing, ContentView.controlEdgeInset)
            }
            // Slides the toggle between its docked and undocked positions.
            // Keyed on the docked state, not `leadingInset`: while the
            // sidebar is being resized the inset changes on every drag step,
            // and animating those made the button lag behind the edge.
            .animation(.easeInOut(duration: 0.22), value: isSidebarDocked)
            .ignoresSafeArea()
    }

    private func glassButton(symbol: String, label: String, tick: Int, action: @escaping () -> Void) -> some View {
        symbolButton(symbol: symbol, label: label, tick: tick, hitShape: AnyShape(Circle()), action: action)
            .glassEffect(.regular.interactive(), in: .circle)
    }

    private func symbolButton(symbol: String, label: String, tick: Int = 0, hitShape: AnyShape = AnyShape(Rectangle()), action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // Explicit frame so the glyph sits dead-center in the round glass
            // button — left to its intrinsic size, these symbols' ink is
            // slightly off-center within their own bounding box.
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .regular))
                .symbolEffect(.bounce, value: tick)
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(hitShape)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// The round highlight behind an icon of a joined glass pill while the
/// pointer is over it, as the native toolbar group draws it.
private struct PillHoverHighlight: ViewModifier {
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .background {
                Circle()
                    .fill(Color.primary.opacity(isHovering ? 0.1 : 0))
                    .padding(4)
            }
            .onHover { isHovering = $0 }
    }
}

/// Text (and optional icon) in a Liquid Glass capsule at the height of the
/// app's round glass buttons: the Whispers pane's "New Whisper" pill and the
/// Settings tabs' "Restore Defaults…".
struct GlassPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .padding(.horizontal, 16)
            .frame(height: ContentView.toolbarButtonSize)
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.45)
            .glassEffect(.regular.interactive(isEnabled), in: .capsule)
    }
}

extension ButtonStyle where Self == GlassPillButtonStyle {
    static var glassPill: GlassPillButtonStyle { GlassPillButtonStyle() }
}

/// Lets `ContentView` set the native sidebar column's width, also while the
/// column is hidden.
final class SidebarColumnController {
    fileprivate weak var probe: SidebarColumnLimits.Probe?
    /// A width forced onto the column (Settings, the floating sidebar's
    /// handle, launch). Stays pinned until the user grabs the divider: letting
    /// go as soon as the column had taken it let SwiftUI put the column back
    /// at its own remembered width a frame later, and the mouse button held
    /// down on the Settings slider made the resulting size changes look like
    /// a divider drag.
    fileprivate var pendingWidth: CGFloat?

    init(width: CGFloat) { pendingWidth = width }

    func request(width: CGFloat) {
        pendingWidth = width
        probe?.attach()
    }
}

/// Placed in the background of a `NavigationSplitView` sidebar column: puts
/// hard width limits on the column's `NSSplitViewItem`, stops it being
/// collapsed by hand, and reports the width the user drags it to.
struct SidebarColumnLimits: NSViewRepresentable {
    let controller: SidebarColumnController
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let onUserResize: (CGFloat) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.minWidth = minWidth
        view.maxWidth = maxWidth
        view.onUserResize = onUserResize
        view.controller = controller
        controller.probe = view
        view.attach()
    }

    final class Probe: NSView {
        var minWidth: CGFloat = 0
        var maxWidth: CGFloat = .greatestFiniteMagnitude
        var onUserResize: (CGFloat) -> Void = { _ in }
        var controller: SidebarColumnController?

        private weak var item: NSSplitViewItem?
        private weak var splitView: NSSplitView?
        private var mouseDownMonitor: Any?
        /// SwiftUI rewrites the item's settings while the divider is being
        /// dragged, which re-enabled collapsing to nothing.
        private var itemObservations: [NSKeyValueObservation] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                item = nil
                splitView = nil
                itemObservations = []
                if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
                mouseDownMonitor = nil
                NotificationCenter.default.removeObserver(self)
            } else {
                attach()
            }
        }

        override func layout() {
            super.layout()
            attach()
        }

        /// Finds the enclosing split item once; afterwards only re-applies
        /// the limits.
        func attach() {
            if item != nil {
                applyLimits()
                return
            }
            var ancestor = superview
            while let view = ancestor, !(view is NSSplitView) { ancestor = view.superview }
            guard let split = ancestor as? NSSplitView,
                  let splitController = split.delegate as? NSSplitViewController,
                  let found = splitController.splitViewItems.first(where: { isDescendant(of: $0.viewController.view) })
            else { return }
            item = found
            splitView = split
            if mouseDownMonitor == nil {
                mouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                    MainActor.assumeIsolated { self?.releasePinnedWidthIfDividerPressed(event) }
                    return event
                }
            }
            itemObservations = [
                found.observe(\.canCollapse) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.applyLimits() }
                },
                found.observe(\.minimumThickness) { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.applyLimits() }
                }
            ]

            let center = NotificationCenter.default
            center.removeObserver(self)
            center.addObserver(self, selector: #selector(splitWillResize),
                               name: NSSplitView.willResizeSubviewsNotification, object: split)
            center.addObserver(self, selector: #selector(splitDidResize),
                               name: NSSplitView.didResizeSubviewsNotification, object: split)
            applyLimits()
        }

        /// SwiftUI may write its own values back on an update. A requested
        /// width is forced by pinning both limits to it until the visible
        /// column has taken it.
        private func applyLimits() {
            guard let item else { return }
            if item.canCollapse { item.canCollapse = false }
            let pending = controller?.pendingWidth.map { min(max($0, minWidth), maxWidth) }
            let lower = pending ?? minWidth
            let upper = pending ?? maxWidth
            // Order matters: the minimum must never exceed the maximum.
            if item.maximumThickness < lower { item.maximumThickness = upper }
            if item.minimumThickness != lower { item.minimumThickness = lower }
            if item.maximumThickness != upper { item.maximumThickness = upper }
        }

        /// The user is about to drag the divider: the forced width ends here,
        /// before AppKit starts the drag with the normal limits.
        private func releasePinnedWidthIfDividerPressed(_ event: NSEvent) {
            guard controller?.pendingWidth != nil, let item, !item.isCollapsed,
                  let splitView, event.window === splitView.window else { return }
            let point = splitView.convert(event.locationInWindow, from: nil)
            guard abs(point.x - item.viewController.view.frame.maxX) <= 8 else { return }
            controller?.pendingWidth = nil
            applyLimits()
        }

        @objc private func splitWillResize(_ notification: Notification) {
            applyLimits()
        }

        @objc private func splitDidResize(_ notification: Notification) {
            // Only a drag of the divider: not a show/hide animation, and not
            // a width we are still forcing.
            guard NSEvent.pressedMouseButtons & 1 != 0,
                  controller?.pendingWidth == nil,
                  let item, !item.isCollapsed else { return }
            let width = item.viewController.view.frame.width
            if width >= minWidth && width <= maxWidth { onUserResize(width) }
        }
    }
}

/// Placed in a sidebar's background. A press on the sidebar, or on the resize
/// edge just past it, must not start a text selection in the chat: the chat's
/// event monitor sees every press in the window, whatever is on top.
struct SidebarSelectionShield: NSViewRepresentable {
    func makeNSView(context: Context) -> ShieldView { ShieldView() }
    func updateNSView(_ view: ShieldView, context: Context) {}

    final class ShieldView: NSView {
        private static let all = NSHashTable<ShieldView>.weakObjects()
        /// How far the dividers' grab area reaches into the chat.
        private static let resizeEdge: CGFloat = 10

        override init(frame: NSRect) {
            super.init(frame: frame)
            Self.all.add(self)
        }

        required init?(coder: NSCoder) { return nil }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        static func covers(_ event: NSEvent) -> Bool {
            all.allObjects.contains { shield in
                guard shield.window === event.window, !shield.isHiddenOrHasHiddenAncestor,
                      shield.bounds.width > 0 else { return false }
                var area = shield.bounds
                area.size.width += resizeEdge
                return area.contains(shield.convert(event.locationInWindow, from: nil))
            }
        }
    }
}
