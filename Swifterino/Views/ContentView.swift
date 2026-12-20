import SwiftUI
import AppKit

struct ContentView: View {
    var authManager: TwitchAuthManager
    @State private var store = ChannelStore()
    @Environment(\.openWindow) private var openWindow

    /// The sidebar's width and its floating copy's hover and resize logic
    /// (see `SidebarLayoutModel`).
    @State private var sidebar = SidebarLayoutModel()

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
    static let topBarHeight: CGFloat = 54
    /// Match the split control's right inset to its top inset.
    static var controlEdgeInset: CGFloat { (topBarHeight - toolbarButtonSize) / 2 }
    private static let trafficLightClearWidth: CGFloat = 101

    /// Whether the sidebar is docked open as a real, fixed column that the
    /// chat panes lay out around. This is the default, persisted state —
    /// the app should never open with the sidebar floating over the
    /// messages. Toggling this off doesn't just hide the sidebar outright;
    /// it switches to the "floating peek" behavior below.
    @AppStorage("swifterino.sidebarPinned") private var isSidebarPinned = true

    @State private var isSidebarChannelAlertPresented = false
    /// The account sheet opened by the sidebar's avatar button. Presented
    /// from here so it doesn't depend on a floating sidebar staying open.
    @State private var isProfilePresented = false
    @State private var isSidebarNewWhisperPresented = false
    @State private var sidebarNewWhisperError: String?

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
            sidebar.sidebarWidth - Self.toolbarButtonSize - Self.controlEdgeInset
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
                                    controller: sidebar.dockedColumn,
                                    minWidth: sidebar.minWidth,
                                    maxWidth: sidebar.maxWidth,
                                    onUserResize: { width in sidebar.dockedColumnResized(to: width) }
                                )
                            }
                            // Our own strip for the traffic lights and the
                            // search field sits at the very top, as before.
                            .ignoresSafeArea(.container, edges: .top)
                            .reportsSidebarFrame(to: store, as: .docked)
                            .navigationSplitViewColumnWidth(min: sidebar.minWidth, ideal: sidebar.dockedIdealWidth, max: sidebar.maxWidth)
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

                    // The floating sidebar and the slim hover hot-zone along
                    // the left edge that peeks it open (only while unpinned).
                    // A view of its own: hovering and resizing change state
                    // that only it reads, not this whole window.
                    FloatingSidebarLayer(
                        store: store,
                        authManager: authManager,
                        sidebar: sidebar,
                        isSidebarPinned: isSidebarPinned,
                        isChannelEntryPresented: $isSidebarChannelAlertPresented,
                        isProfilePresented: $isProfilePresented,
                        isNewWhisperPresented: $isSidebarNewWhisperPresented,
                        newWhisperError: $sidebarNewWhisperError
                    )
                    .zIndex(1)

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
            sidebar.defaultWidthChanged(to: newWidth)
        }
        // Remembers the width as Settings ▸ Layout ▸ Default Width (what the
        // next launch starts from) once it stops changing: the system gives
        // no "resize ended" callback for its own divider.
        .task(id: sidebar.sidebarWidth) {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            sidebar.persistWidth()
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


/// The floating copy of the sidebar, shown over the chat while the sidebar
/// is unpinned, and the slim hot-zone along the window's left edge that peeks
/// it open without needing a click. With a docked sidebar there's nothing to
/// peek and the zone would just steal hover events, so nothing is drawn.
private struct FloatingSidebarLayer: View {
    var store: ChannelStore
    var authManager: TwitchAuthManager
    var sidebar: SidebarLayoutModel
    let isSidebarPinned: Bool
    @Binding var isChannelEntryPresented: Bool
    @Binding var isProfilePresented: Bool
    @Binding var isNewWhisperPresented: Bool
    @Binding var newWhisperError: String?

    /// Also held open while one of the sidebar's own prompts is up, or it
    /// would take the prompt away with it.
    private var isShown: Bool {
        !isSidebarPinned && (sidebar.isRevealed || isChannelEntryPresented || isNewWhisperPresented || newWhisperError != nil)
    }

    var body: some View {
        if !isSidebarPinned {
            ZStack(alignment: .topLeading) {
                Color.clear
                    // A deliberately generous edge target: it is much easier
                    // to reveal a floating sidebar by brushing the left edge
                    // than by finding a thin 32pt strip.
                    .frame(width: 54)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onHover { sidebar.edgeHoverChanged($0) }
                    .allowsHitTesting(!sidebar.isHoveringSidebar && !sidebar.isResizing)

                if isShown {
                    floatingSidebar
                        .onHover { sidebar.sidebarHoverChanged($0) }
                        .transition(.move(edge: .leading).combined(with: .opacity))
                        .zIndex(1)
                }
            }
            .animation(.easeInOut(duration: 0.18), value: isShown)
        }
    }

    /// The sidebar when peeked open via hover while unpinned: a floating
    /// glass popover with a soft shadow that spans the *full* window
    /// height, top to bottom, exactly like the docked sidebar does, rather
    /// than leaving a gap above and below. It's flush against the window's
    /// left edge — no leading inset and no rounded corners — so it reads as
    /// a version of the same sidebar sliding in over the chat, not a
    /// separate floating card with a gap next to the window frame.
    private var floatingSidebar: some View {
        SidebarView(
            store: store,
            authManager: authManager,
            isChannelEntryPresented: $isChannelEntryPresented,
            isProfilePresented: $isProfilePresented,
            isNewWhisperPresented: $isNewWhisperPresented,
            newWhisperError: $newWhisperError
        )
            .frame(width: sidebar.sidebarWidth)
            .frame(maxHeight: .infinity)
            .glassEffect(.regular, in: .rect())
            .background { SidebarSelectionShield() }
            .overlay(alignment: .trailing) { resizeHandle }
            .ignoresSafeArea(.container, edges: [.top, .bottom, .leading])
            .reportsSidebarFrame(to: store, as: .floating)
    }

    /// A thin draggable strip on the sidebar's own trailing edge — click and
    /// drag it left/right to resize, with the resize cursor shown on hover.
    /// Living directly on the sidebar (rather than as a separate element in
    /// an `HStack`, like before) means dragging it only ever changes the
    /// sidebar's own width — it doesn't reflow the chat panes behind it at
    /// all, which is what made resizing feel jittery previously.
    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 8)
            .contentShape(Rectangle())
            // Not `NSCursor.push()/pop()`: when this handle was removed while
            // hovered (docked → floating) the pop never ran and the resize
            // cursor stayed on the stack.
            .pointerStyle(.columnResize)
            .gesture(
                // Global space on purpose (see `SidebarLayoutModel.resizeChanged`).
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { sidebar.resizeChanged(translationWidth: $0.translation.width) }
                    .onEnded { _ in sidebar.resizeEnded() }
            )
            .onDisappear { sidebar.handleDidDisappear() }
    }
}
