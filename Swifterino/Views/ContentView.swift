import SwiftUI
import AppKit

struct ContentView: View {
    var authManager: TwitchAuthManager
    @State private var store = ChannelStore()
    @Environment(\.openWindow) private var openWindow

    /// One width for both modes: docked and floating.
    private let minSidebarWidth = CGFloat(AppSettings.sidebarWidthRange.lowerBound)
    private let maxSidebarWidth = CGFloat(AppSettings.sidebarWidthRange.upperBound)

    /// The size every toolbar-style round glass control shares — the sidebar
    /// toggle, the split button, and (in `ChatInputView`) the emote/send
    /// buttons all use this same 36pt circle so the row reads as one
    /// consistent set of controls instead of a mix of tiny glyph buttons and
    /// full-size ones.
    static let toolbarButtonSize: CGFloat = 36

    /// The top-right control: search and split buttons joined in one native
    /// toolbar group, two buttons wide (used to keep chat content clear of it).
    static let trailingControlsWidth: CGFloat = toolbarButtonSize * 2

    /// Height of the row our own sidebar-toggle/split buttons sit in, and
    /// how far it's inset from the window's left edge to clear the
    /// traffic-light buttons. Both are picked to line the buttons up
    /// exactly with the traffic lights' own row — SwiftUI's native
    /// `.toolbar()` used to place things here automatically, but it started
    /// reserving an oversized, blank bar and dropping both buttons on top of
    /// each other instead of at opposite corners, so this row is laid out by
    /// hand instead.
    ///
    /// The traffic lights are placed by AppKit in the unified-toolbar
    /// titlebar (`useInsetTitlebar`); this strip is sized to centre our row
    /// on the same line.
    private static let topBarHeight: CGFloat = 54
    /// Match the split control's right inset to its top inset.
    static var controlEdgeInset: CGFloat { (topBarHeight - toolbarButtonSize) / 2 }
    private static let trafficLightClearWidth: CGFloat = 101

    /// Starts at Settings ▸ Layout ▸ Default Width (240 unless changed).
    @State private var sidebarWidth = CGFloat(AppSettings.shared.defaultSidebarWidth)
    @State private var sidebarWidthAtDragStart = CGFloat(AppSettings.shared.defaultSidebarWidth)
    /// The docked sidebar's starting width, fixed at launch. The native column
    /// takes it as its *ideal* width; feeding the live width back in would
    /// make the column fight the user's own resize.
    @State private var dockedSidebarIdealWidth = CGFloat(AppSettings.shared.defaultSidebarWidth)

    /// Sets the docked column's width when it was chosen elsewhere (the
    /// floating sidebar's handle, or Settings).
    @State private var dockedColumn = SidebarColumnController(
        width: CGFloat(AppSettings.shared.defaultSidebarWidth)
    )

    /// Whether the sidebar is docked open as a real, fixed column that the
    /// chat panes lay out around. This is the default, persisted state —
    /// the app should never open with the sidebar floating over the
    /// messages. Toggling this off doesn't just hide the sidebar outright;
    /// it switches to the "floating peek" behavior below.
    @AppStorage("swifterino.sidebarPinned") private var isSidebarPinned = true

    /// Only meaningful while `isSidebarPinned` is false: whether the mouse
    /// is over the slim hot-zone on the window's left edge, or over the
    /// floating sidebar itself once it's peeked open. Either one reveals the
    /// floating popover; leaving both hides it again.
    @State private var isHoveringEdge = false
    @State private var isHoveringSidebar = false
    @State private var isResizingSidebar = false
    /// Bridges the tiny gap while the pointer travels from the reveal strip
    /// into the floating sidebar. Without it SwiftUI can report "left edge"
    /// one event before it reports "entered sidebar", making the sidebar
    /// flash closed under a normally moving cursor.
    @State private var isHoldingFloatingSidebarOpen = false
    @State private var floatingSidebarHideToken = UUID()
    @State private var isSidebarChannelAlertPresented = false
    /// The account sheet opened by the sidebar's avatar button. Presented
    /// from here so it doesn't depend on a floating sidebar staying open.
    @State private var isProfilePresented = false
    @State private var isSidebarNewWhisperPresented = false
    @State private var sidebarNewWhisperError: String?

    private var isFloatingSidebarShown: Bool {
        !isSidebarPinned && (isHoveringEdge || isHoveringSidebar || isResizingSidebar || isHoldingFloatingSidebarOpen || isSidebarChannelAlertPresented || isSidebarNewWhisperPresented || sidebarNewWhisperError != nil)
    }

    /// Drives the native `NavigationSplitView`. Only our own toggle changes
    /// the mode, so whatever the system writes back is ignored.
    private var sidebarColumnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { isSidebarPinned ? .all : .detailOnly },
            set: { _ in }
        )
    }

    /// The toggle sits just inside the docked sidebar's trailing edge when
    /// fixed, and keeps its titlebar position when the sidebar floats.
    private var sidebarToggleLeadingInset: CGFloat {
        guard isSidebarPinned else { return Self.trafficLightClearWidth }
        return max(
            Self.trafficLightClearWidth,
            sidebarWidth - Self.toolbarButtonSize - Self.controlEdgeInset
        )
    }

    var body: some View {
        Group {
            if authManager.isAuthenticated, let token = authManager.accessToken, let login = authManager.loginName {
                // One `ZStack`: the native split view (docked sidebar + chat
                // panes) at the bottom, with the floating sidebar, its hover
                // zone, the titlebar controls and the drag layers above it.
                ZStack(alignment: .topLeading) {
                    // The docked sidebar is the system's own: a
                    // `NavigationSplitView` sidebar column, which AppKit draws
                    // as the native Liquid Glass sidebar (system sampling,
                    // ambient reflection, native resize and divider) instead
                    // of a glass rectangle of ours. When the sidebar isn't
                    // docked the column is collapsed and the floating sidebar
                    // below peeks over the detail exactly as it always did.
                    NavigationSplitView(columnVisibility: sidebarColumnVisibility) {
                        SidebarView(store: store, authManager: authManager, isChannelEntryPresented: $isSidebarChannelAlertPresented, isProfilePresented: $isProfilePresented, isNewWhisperPresented: $isSidebarNewWhisperPresented, newWhisperError: $sidebarNewWhisperError)
                            // The column width modifier below doesn't reliably
                            // stop the native divider, so the same limits are
                            // also set on the AppKit split item, which reports
                            // the width the user drags it to.
                            .background {
                                SidebarSelectionShield()
                                SidebarColumnLimits(
                                    controller: dockedColumn,
                                    minWidth: minSidebarWidth,
                                    maxWidth: maxSidebarWidth,
                                    onUserResize: { width in
                                        if abs(width - sidebarWidth) >= 1 { sidebarWidth = width }
                                    }
                                )
                            }
                            // Our own strip for the traffic lights and the
                            // search field sits at the very top, as before.
                            .ignoresSafeArea(.container, edges: .top)
                            .reportsSidebarFrame(to: store, as: .docked)
                            .navigationSplitViewColumnWidth(min: minSidebarWidth, ideal: dockedSidebarIdealWidth, max: maxSidebarWidth)
                            .toolbar(removing: .sidebarToggle)
                    } detail: {
                        SplitLayoutView(
                            store: store,
                            emoteManager: store.emoteManager,
                            // The split view lays the detail out beside the
                            // sidebar itself, so no leading inset of our own.
                            sidebarLeadingInset: 0,
                            sidebarControlCenterX: sidebarToggleLeadingInset + Self.toolbarButtonSize / 2
                        )
                            // The chat reaches all the way to the top,
                            // scrolling behind the titlebar buttons, instead
                            // of starting below the titlebar's safe area.
                            .ignoresSafeArea(.container, edges: .top)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    // Our own toggle and search/split pill live in the titlebar
                    // (`TitlebarControls`); the system's toggle is removed here
                    // and on the sidebar column.
                    .toolbar(removing: .sidebarToggle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Slim hover hot-zone along the left edge that
                    // peeks the sidebar open without needing a
                    // click. Only while unpinned: with a docked sidebar
                    // there's nothing to peek and the zone would just
                    // steal hover events.
                    if !isSidebarPinned {
                        Color.clear
                            // A deliberately generous edge target:
                            // it is much easier to reveal a floating
                            // sidebar by brushing the left edge than
                            // by finding a thin 32pt strip.
                            .frame(width: 54)
                            .frame(maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                isHoveringEdge = hovering
                                updateFloatingSidebarVisibility(for: hovering)
                            }
                            .allowsHitTesting(!isHoveringSidebar && !isResizingSidebar)

                        if isFloatingSidebarShown {
                            floatingSidebar
                                .onHover { hovering in
                                    isHoveringSidebar = hovering
                                    updateFloatingSidebarVisibility(for: hovering)
                                }
                                .transition(.move(edge: .leading).combined(with: .opacity))
                                .zIndex(1)
                        }
                    }

                    // The one place that decides where the two titlebar
                    // buttons go, regardless of which sidebar state is
                    // active. They are hosted above everything else in the
                    // window (see `TitlebarControls`).
                    titlebarControls

                    EndOfRowDropIndicator(store: store)
                        .zIndex(9)

                    PaneDragGhost(store: store)
                        .zIndex(10)
                }
                .coordinateSpace(name: "Swifterino.WindowContent")
                .animation(.easeInOut(duration: 0.18), value: isSidebarPinned)
                .animation(.easeInOut(duration: 0.18), value: isFloatingSidebarShown)
                .task(id: token) {
                    store.configure(withToken: token, login: login)
                }
            } else {
                LoginView(authManager: authManager)
            }
        }
        .sheet(isPresented: $isProfilePresented) {
            ProfileSheet(authManager: authManager)
        }
        // Signing out elsewhere (Settings, an expired token) closes the sheet
        // too, so it can't reappear after the next sign-in.
        .onChange(of: authManager.isAuthenticated) { _, isAuthenticated in
            if !isAuthenticated { isProfilePresented = false }
        }
        // A chat dragged out of another window is held over this one.
        .overlay {
            if store.isReceivingPaneDrag {
                Color.accentColor.opacity(0.14)
                    .ignoresSafeArea()
                    .overlay {
                        Label("Move here", systemImage: "arrow.down.right.and.arrow.up.left")
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .glassEffect(.regular, in: .capsule)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: store.isReceivingPaneDrag)
        // Lets the menu bar commands (hotkeys) reach this window's store.
        .focusedSceneValue(\.channelStore, store)
        .onAppear {
            ChannelStore.current = store
            store.openNewWindow = { openWindow(id: "main") }
        }
        // Settings ▸ Layout ▸ Default Width applies immediately.
        .onChange(of: AppSettings.shared.defaultSidebarWidth) { _, newWidth in
            // Not for the echo of our own save of a dragged width.
            if abs(CGFloat(newWidth) - sidebarWidth) >= 1 {
                dockedColumn.request(width: CGFloat(newWidth))
            }
            sidebarWidth = CGFloat(newWidth)
            sidebarWidthAtDragStart = CGFloat(newWidth)
        }
        // Remembers the width as Settings ▸ Layout ▸ Default Width (what the
        // next launch starts from) once it stops changing: the system gives
        // no "resize ended" callback for its own divider.
        .task(id: sidebarWidth) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let width = Double(sidebarWidth.rounded())
            if AppSettings.shared.defaultSidebarWidth != width {
                AppSettings.shared.defaultSidebarWidth = width
            }
        }
        // "Add Channel" hotkey: raising this flag shows the floating sidebar
        // if needed (see `isFloatingSidebarShown`) and opens its channel alert.
        .onChange(of: store.addChannelRequestID) {
            guard authManager.isAuthenticated else { return }
            isSidebarChannelAlertPresented = true
        }
        .alert("Unable to add channel", isPresented: Binding(
            get: { store.channelAddError != nil },
            set: { isPresented in
                if !isPresented { store.channelAddError = nil }
            }
        )) {
            Button("OK", role: .cancel) { store.channelAddError = nil }
        } message: {
            Text(store.channelAddError ?? "Please try again.")
        }
        // Install the shared titlebar treatment before authentication as
        // well, so the traffic lights keep exactly the same inset, position
        // and behaviour on the sign-in screen and the chat screen.
        .background(WindowAccessor { window in
            store.hostWindow = window
            window?.useInsetTitlebar()
            window?.disableBackgroundDragging()
        })
    }

    /// The sidebar-toggle and split buttons, in the 54pt strip at the very top
    /// of the window, vertically centered on the same line as the traffic
    /// lights. They are hosted in the window's frame view rather than in this
    /// SwiftUI tree (see `TitlebarControls`) because the real titlebar band
    /// never delivers a press to SwiftUI content — which is also why this does
    /// not use SwiftUI's native `.toolbar()`, whose reserved bar scattered them.
    private var titlebarControls: some View {
        TitlebarControls(
            stripHeight: Self.topBarHeight,
            buttonSize: Self.toolbarButtonSize,
            leadingInset: sidebarToggleLeadingInset,
            isSidebarPinned: isSidebarPinned,
            isSidebarDocked: isSidebarPinned,
            toggleSidebar: {
                withAnimation(.easeInOut(duration: 0.18)) { isSidebarPinned.toggle() }
            },
            trailingWidth: Self.trailingControlsWidth,
            trailingInset: Self.controlEdgeInset,
            searchInChat: { [store] in store.performPaneCommand(.findInChat) },
            addSplit: { [store] in store.addSplitToLastRow() }
        )
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }

    private func addSplitToLastRow() {
        store.addSplitToLastRow()
    }

    /// Holds the floating sidebar open for a fraction of a second after the
    /// cursor leaves either of its two hover regions. This makes the edge
    /// reveal area and the sidebar behave like one continuous target rather
    /// than two controls separated by a flickering seam.
    private func updateFloatingSidebarVisibility(for isHovering: Bool) {
        floatingSidebarHideToken = UUID()
        let token = floatingSidebarHideToken
        if isHovering {
            isHoldingFloatingSidebarOpen = true
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) {
            guard floatingSidebarHideToken == token,
                  !isHoveringEdge,
                  !isHoveringSidebar,
                  !isResizingSidebar else { return }
            isHoldingFloatingSidebarOpen = false
        }
    }

    /// The sidebar when peeked open via hover while unpinned: a floating
    /// glass popover with a soft shadow that spans the *full* window
    /// height, top to bottom, exactly like the docked sidebar does, rather
    /// than leaving a gap above and below. It's flush against the window's
    /// left edge — no leading inset and no rounded corners — so it reads as
    /// a version of the same sidebar sliding in over the chat, not a
    /// separate floating card with a gap next to the window frame (photo 2,
    /// red).
    private var floatingSidebar: some View {
        SidebarView(store: store, authManager: authManager, isChannelEntryPresented: $isSidebarChannelAlertPresented, isProfilePresented: $isProfilePresented, isNewWhisperPresented: $isSidebarNewWhisperPresented, newWhisperError: $sidebarNewWhisperError)
            .frame(width: sidebarWidth)
            .frame(maxHeight: .infinity)
            .glassEffect(.regular, in: .rect())
            .background { SidebarSelectionShield() }
            .overlay(alignment: .trailing) { sidebarResizeHandle }
            .ignoresSafeArea(.container, edges: [.top, .bottom, .leading])
            .reportsSidebarFrame(to: store, as: .floating)
    }

    /// A thin draggable strip on the sidebar's own trailing edge — click and
    /// drag it left/right to resize, with the resize cursor shown on hover.
    /// Living directly on the sidebar (rather than as a separate element in
    /// an `HStack`, like before) means dragging it only ever changes the
    /// sidebar's own width — it doesn't reflow the chat panes behind it at
    /// all, which is what made resizing feel jittery previously.
    private var sidebarResizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 8)
            .contentShape(Rectangle())
            // Not `NSCursor.push()/pop()`: when this handle was removed while
            // hovered (docked → floating) the pop never ran and the resize
            // cursor stayed on the stack.
            .pointerStyle(.columnResize)
            .gesture(
                // Global space on purpose: this handle sits on the sidebar's
                // trailing edge and moves while the width changes. In the
                // default local space the translation is measured against
                // the moving handle, which feeds the change back into the
                // next sample and makes the edge shake.
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        if !isResizingSidebar {
                            // The docked column may have changed the width since.
                            sidebarWidthAtDragStart = sidebarWidth
                            isResizingSidebar = true
                        }
                        let proposed = sidebarWidthAtDragStart + value.translation.width
                        let clamped = min(max(proposed, minSidebarWidth), maxSidebarWidth)
                        // Skip sub-point changes; they only cost layout.
                        if abs(clamped - sidebarWidth) >= 1 {
                            var transaction = Transaction()
                            transaction.animation = nil
                            withTransaction(transaction) { sidebarWidth = clamped }
                        }
                    }
                    .onEnded { _ in
                        finishSidebarResize()
                        // The pointer may be past the sidebar's edge (drag
                        // beyond a limit): don't hide it instantly.
                        isHoldingFloatingSidebarOpen = true
                        updateFloatingSidebarVisibility(for: false)
                    }
            )
            // Safety net: if the handle goes away mid-drag (e.g. the sidebar
            // is toggled with its hotkey) no `onEnded` will come.
            .onDisappear {
                if isResizingSidebar { finishSidebarResize() }
            }
    }

    /// Ends a resize drag and remembers the width: it is stored as Settings ▸
    /// Layout ▸ Default Width, which is what the next launch starts from.
    private func finishSidebarResize() {
        sidebarWidthAtDragStart = sidebarWidth
        isResizingSidebar = false
        // The hidden native column takes the same width.
        dockedColumn.request(width: sidebarWidth)
        let width = Double(sidebarWidth.rounded())
        if AppSettings.shared.defaultSidebarWidth != width {
            AppSettings.shared.defaultSidebarWidth = width
        }
    }
}

private extension View {
    /// Reports the sidebar's frame (in the window content space) to the store,
    /// so a chat dragged out of a pane can be dropped on it, and outlines the
    /// sidebar while one is over it.
    func reportsSidebarFrame(to store: ChannelStore, as presentation: ChannelStore.SidebarPresentation) -> some View {
        self
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(ChannelStore.windowContentSpace)) } action: { frame in
                store.sidebarFrames[presentation] = frame
            }
            // Only this sidebar's own entry: the other one may already have
            // reported its frame.
            .onDisappear { store.sidebarFrames[presentation] = nil }
            .overlay {
                // A tint over the whole sidebar and a label, no border: a
                // border can't follow the window's rounded corners.
                if store.isPaneDragOverSidebar {
                    Color.accentColor.opacity(0.14)
                        .ignoresSafeArea()
                        .overlay {
                            Label("Remove from split", systemImage: "rectangle.badge.minus")
                                .font(.callout.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .glassEffect(.regular, in: .capsule)
                        }
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.12), value: store.isPaneDragOverSidebar)
    }
}
