import SwiftUI
import AppKit

/// See `ChatInputView.frames`.
private final class InputFrames {
    var field: CGRect = .zero
    var mentionPopup: CGRect = .zero
}

/// Tells the view model when the draft changed. A view of its own so that
/// reading `draft` here re-evaluates only this empty view on each keystroke,
/// not the whole input bar.
private struct DraftChangeObserver: View {
    var viewModel: ChatInputViewModel

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: viewModel.draft) { viewModel.draftDidChange() }
    }
}

struct ChatInputView: View {
    let channelID: String
    var store: ChannelStore
    var emoteManager: EmoteManager
    @State private var viewModel: ChatInputViewModel
    @State private var showEmotePicker = false
    /// Bumped on each click of the emote button to replay its symbol bounce.
    @State private var emoteButtonTick = 0
    @FocusState private var isFocused: Bool
    /// Frames (window coordinates) of the input field and the list, used to
    /// tell a click inside them from a click elsewhere. A class nothing
    /// observes: the geometry callbacks rewrite them on every frame of a
    /// window or sidebar resize, and as `@State` each write re-evaluated the
    /// whole input bar for values that are only read on a mouse click.
    @State private var frames = InputFrames()
    @State private var outsideClickMonitor: Any?

    init(channelID: String, store: ChannelStore, emoteManager: EmoteManager) {
        self.channelID = channelID
        self.store = store
        self.emoteManager = emoteManager
        _viewModel = State(initialValue: ChatInputViewModel(channelID: channelID, store: store, emoteManager: emoteManager))
    }

    var body: some View {
        @Bindable var viewModel = viewModel
        let replyTarget = viewModel.replyTarget
        let mentions = viewModel.suggestions.mentionList
        let emoteBar = viewModel.suggestions.emoteBar
        let isListOpen = viewModel.suggestions.isOpen
        let popupHeight = mentions.map { MentionPopup.height(for: $0.names.count) + MentionPopup.gap }
            ?? emoteBar.map { _ in EmoteSuggestionBar.blurExpansion } ?? 0
        VStack(alignment: .leading, spacing: MentionPopup.gap) {
            // The @-mention list is part of this view's layout (a child that
            // lies outside its parent's bounds gets no scroll or click
            // events). The chat list does not move: its inset follows only the
            // composer row below, whose height is measured separately.
            if let mentions {
                MentionPopup(names: mentions.names, details: mentions.details, selected: mentions.selected, onPick: { viewModel.pickMention(at: $0); isFocused = true })
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.mentionPopup = $0 }
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottom)))
            } else if let emoteBar {
                // No background of its own: just the emotes, floating above
                // the composer. It is drawn behind the field, so it pops out
                // from it and dives back in.
                EmoteSuggestionBar(
                    items: emoteBar.items,
                    selected: emoteBar.selected,
                    onPick: { viewModel.pickBarItem($0); isFocused = true }
                )
                // The composer is inset 8 pt from the pane; the bar runs to
                // the pane's edges.
                .padding(.horizontal, -8)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.mentionPopup = $0 }
                .transition(EmoteSuggestionBar.transition)
            }
            HStack(alignment: .bottom, spacing: 8) {
                // A real button (not an image with a tap gesture), so it can be
                // reached with the keyboard and activated through VoiceOver.
                Button {
                    emoteButtonTick += 1
                    showEmotePicker.toggle()
                } label: {
                    // Outline normally, filled while the picker is open.
                    Image(systemName: showEmotePicker ? "face.smiling.inverse" : "face.smiling")
                        .font(.system(size: 18, weight: .regular))
                        // Swaps instantly, with no transition.
                        .contentTransition(.identity)
                        .animation(nil, value: showEmotePicker)
                        .symbolEffect(.bounce, value: emoteButtonTick)
                        .frame(width: ContentView.toolbarButtonSize, height: ContentView.toolbarButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Emotes")
                .popover(isPresented: $showEmotePicker, arrowEdge: .top) {
                    EmotePickerView(
                        emoteManager: emoteManager,
                        channelID: channelID,
                        isWhisper: viewModel.isWhisper,
                        loadTwitchEmotes: { await store.loadTwitchEmotesForPicker() }
                    ) { insertion in
                        insert(insertion)
                    }
                }

                // The reply banner lives inside the glass field, above the
                // text, so the field grows to make room for it.
                VStack(alignment: .leading, spacing: 0) {
                    if let replyTarget {
                        replyBanner(replyTarget)
                            // Grows out of the top of the field, which grows
                            // with it (see the animation on this stack).
                            .transition(.opacity.combined(with: .scale(scale: 0.92, anchor: .top)))
                    }
                TextField(viewModel.placeholder, text: $viewModel.draft, selection: $viewModel.textSelection, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: ContentView.toolbarButtonSize, alignment: .leading)
                    .contentShape(Rectangle())
                    .focused($isFocused)
                    .onSubmit { viewModel.send(keepingDraft: false) }
                    .onKeyPress { handleReturnKey($0) }
                    .onKeyPress(.tab) {
                        viewModel.attemptAutocomplete()
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if viewModel.stepMentionSelection(-1) { return .handled }
                        viewModel.browseHistory(offset: -1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        if viewModel.stepMentionSelection(1) { return .handled }
                        viewModel.browseHistory(offset: 1)
                        return .handled
                    }
                    // Left/Right walk through the emote bar while it is open;
                    // otherwise (or with a modifier, e.g. extending the
                    // selection) they move the caret as usual.
                    .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                        guard press.modifiers.isDisjoint(with: [.shift, .command, .option, .control]),
                              viewModel.stepEmoteSelection(press.key == .leftArrow ? -1 : 1) else { return .ignored }
                        return .handled
                    }
                    // "Cancel Reply" hotkey (Esc by default). Handled here
                    // rather than as a menu item so a bare Esc never steals
                    // the key from popovers and alerts, and only claims it
                    // while a reply is actually pending.
                    .onKeyPress { press in
                        // Esc first closes an open suggestion list.
                        if press.key == .escape, viewModel.suggestions.isOpen {
                            viewModel.dismissSuggestions()
                            return .handled
                        }
                        guard replyTarget != nil,
                              HotkeyStore.shared.matches(press, action: .cancelReply) else { return .ignored }
                        viewModel.clearReply()
                        return .handled
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.field = $0 }
                // Interactive glass applied to the field itself also squishes
                // and drags its *content* along with the pointer, which made
                // the text shake while dragging to select it. As a background
                // layer the glass stays interactive, while the text view
                // above it handles its own mouse events and never moves.
                .background {
                    Color.clear
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: ContentView.toolbarButtonSize / 2))
                }

                // Appears only once there is something to send: the field
                // gives up the space from its right side. System accent
                // color on Liquid Glass.
                if viewModel.canSend {
                    Button { viewModel.send(keepingDraft: false) } label: {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: ContentView.toolbarButtonSize, height: ContentView.toolbarButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.tint(.accentColor).interactive(), in: .circle)
                    .accessibilityLabel("Send message")
                    .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.42, dampingFraction: 0.52), value: viewModel.canSend)
            .background(
                GeometryReader { geo in
                    // Report the composer row plus the bottom inset applied
                    // below. The mention list is deliberately not included.
                    Color.clear.preference(key: ChatInputHeightKey.self, value: geo.size.height + 8)
                }
            )
        }
        // Keep the multiline field at its content-driven height. The
        // surrounding pane is taller, and its proposal must not inflate the
        // height reported for this composer.
        .fixedSize(horizontal: false, vertical: true)
        .animation(.smooth(duration: 0.22), value: mentions != nil)
        .animation(.smooth(duration: 0.22), value: popupHeight)
        .animation(.smooth(duration: 0.22), value: replyTarget != nil)
        .preference(key: ChatInputPopupHeightKey.self, value: popupHeight)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { isFocused = true })
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .onAppear { isFocused = true }
        .background { DraftChangeObserver(viewModel: viewModel) }
        .onChange(of: channelID) { viewModel.channelID = channelID }
        .onChange(of: emoteManager.emoteRevision) { viewModel.emoteDataDidChange() }
        .onChange(of: isListOpen) { _, isOpen in
            if isOpen { startOutsideClickMonitor() } else { stopOutsideClickMonitor() }
        }
        .onChange(of: emoteBar != nil) { _, isOpen in
            if isOpen { viewModel.emoteBarDidOpen() }
        }
        .onAppear { if isListOpen { startOutsideClickMonitor() } }
        .onDisappear { stopOutsideClickMonitor() }
        .onChange(of: store.mentionRequestID) {
            guard store.mentionChannelID == channelID, let mention = store.mentionText else { return }
            insert(mention.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        .onChange(of: store.paneCommandRequest) { _, request in
            guard let request, request.channelID == channelID else { return }
            switch request.command {
            case .focusInput: isFocused = true
            case .toggleEmotePicker: showEmotePicker.toggle()
            case .scrollToLatest, .findInChat: break
            }
        }
        .onChange(of: store.replyRequestID) {
            guard store.replyChannelID == channelID else { return }
            isFocused = true
        }
    }

    /// "Replying to @name" with its cancel button, shown at the top of the
    /// input field itself.
    private func replyBanner(_ reply: TwitchReply) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left")
                .foregroundStyle(.secondary)
            Text("Replying to @\(reply.parentDisplayName)")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button {
                viewModel.clearReply()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Cancel reply")
            .accessibilityLabel("Cancel reply")
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
    }

    /// Return sends; Shift+Return is left to the field (a new line).
    /// Command+Return sends but keeps the draft, so the same message can be
    /// sent again right away. One press is one send: a held key must not
    /// machine-gun.
    private func handleReturnKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.key == .return else { return .ignored }
        guard !press.modifiers.contains(.shift) else { return .ignored }
        let keepDraft: Bool = press.modifiers.contains(.command)
        if keepDraft && press.phase == .repeat { return .handled }
        viewModel.send(keepingDraft: keepDraft)
        return .handled
    }

    /// While the list is open, a mouse-down anywhere outside the input field
    /// and the list closes it. The event is passed on untouched, so the click
    /// still does whatever it was aimed at.
    private func startOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        let frames = frames
        let viewModel = viewModel
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            MainActor.assumeIsolated {
                if let view = event.window?.contentView {
                    let point = view.convert(event.locationInWindow, from: nil)
                    // SwiftUI's global space has a top-left origin.
                    let y = view.isFlipped ? point.y : view.bounds.height - point.y
                    let location = CGPoint(x: point.x, y: y)
                    if !frames.field.contains(location), !frames.mentionPopup.contains(location) {
                        viewModel.dismissSuggestions()
                    }
                } else {
                    viewModel.dismissSuggestions()
                }
            }
            return event
        }
    }

    private func stopOutsideClickMonitor() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    /// Inserts an emote or emoji picked from the popover (or a requested
    /// @-mention) and puts the caret back in the field.
    private func insert(_ text: String) {
        viewModel.insert(text)
        showEmotePicker = false
        isFocused = true
    }
}

/// Reports `ChatInputView`'s actual rendered height so `SplitPaneView` can
/// keep the scrolling message list's bottom inset (and the "Latest messages"
/// button's offset) in sync as the field grows past one line — a fixed
/// constant would either clip a tall multi-line draft or leave a gap.
struct ChatInputHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = SplitPaneView.inputHeight
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Height of the @-mention list above the composer (0 when closed), so
/// `SplitPaneView` can grow the bottom blur with it without moving the chat.
struct ChatInputPopupHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Chatters matching what follows an `@`, or slash-commands matching what
/// follows a leading `/`.
private struct MentionPopup: View {
    let names: [String]
    /// Optional secondary text per row (a command's arguments).
    var details: [String?] = []
    let selected: Int
    let onPick: (Int) -> Void

    static let rowHeight: CGFloat = 32
    static let verticalPadding: CGFloat = 6
    static let maxVisibleRows = 5
    /// Space between the list and the composer.
    static let gap: CGFloat = 8

    static func height(for count: Int) -> CGFloat {
        CGFloat(min(count, maxVisibleRows)) * rowHeight + verticalPadding * 2
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Fixed-height rows in a plain VStack keep the content size
                // (and so the scroll indicator) exact; a lazy stack
                // re-estimates it while scrolling and makes the thumb jump.
                VStack(spacing: 0) {
                    ForEach(names.indices, id: \.self) { index in
                        HStack(spacing: 10) {
                            Text(names[index])
                                .lineLimit(1)
                            if details.indices.contains(index), let detail = details[index] {
                                Text(detail)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .frame(height: Self.rowHeight)
                            .background {
                                if index == selected {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.accentColor.opacity(0.4))
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { onPick(index) }
                            .id(index)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, Self.verticalPadding)
            }
            // Always show the indicator when there are more rows than fit.
            .scrollIndicators(.visible)
            .onChange(of: selected) { _, index in proxy.scrollTo(index) }
        }
        .frame(height: Self.height(for: names.count))
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}


/// Emotes (or emoji) matching the word being typed, as a single row of images with no
/// background. Scrolls sideways (trackpad/Magic Mouse swipe, or Shift+wheel
/// on a regular mouse); `selected` follows Left/Right and Tab. Emotes blur
/// and fade towards both ends, like the sidebar rows at its edges.
///
/// Also used by the user card (`UserCardView`) for a chatter's badges, at a
/// smaller `rowHeight`/`emoteHeight` and without picking.
struct EmoteSuggestionBar: View {
    let items: [BarItem]
    let selected: Int?
    var rowHeight: CGFloat
    var emoteHeight: CGFloat
    let onPick: ((BarItem) -> Void)?
    /// Padding before the first / after the last item. The user card sets it
    /// to 0 so the badges line up with the name and date above them.
    var contentInset: CGFloat
    /// Horizontal padding around each item (also drawn highlight area).
    var itemInset: CGFloat
    /// Edge treatment while scrolling: `false` = the chat input's blur and
    /// fade; `true` = items blur and shrink to nothing as they reach an end.
    /// Either way nothing is touched while the row is at rest.
    var shrinksAtEdges: Bool
    @State private var viewportWidth: CGFloat = 0

    init(
        items: [BarItem],
        selected: Int? = nil,
        rowHeight: CGFloat = EmoteSuggestionBar.height,
        emoteHeight: CGFloat = 32,
        contentInset: CGFloat = 14,
        itemInset: CGFloat = 4,
        shrinksAtEdges: Bool = false,
        onPick: ((BarItem) -> Void)? = nil
    ) {
        self.items = items
        self.selected = selected
        self.rowHeight = rowHeight
        self.emoteHeight = emoteHeight
        self.onPick = onPick
        self.contentInset = contentInset
        self.itemInset = itemInset
        self.shrinksAtEdges = shrinksAtEdges
    }

    static let height: CGFloat = 40
    /// How much taller the chat's bottom blur gets while the bar is open —
    /// roughly the bar plus its gap to the field.
    static let blurExpansion: CGFloat = 44
    private nonisolated static let spaceName = "emoteSuggestionBar"
    /// The sidebar's edge look, with the ramps at the left and right ends.
    private static let edgeBlur = ScrollEdgeBlurSpec(topZone: 28, bottomZone: 28, maxRadius: 3, minOpacity: 0.35, onsetPower: 2)
    /// Blur radius reached as a badge shrinks away at an end.
    private nonisolated static let shrinkMaxRadius: CGFloat = 4

    /// Scale (0...1) for an item at `midX` in a viewport `width` wide. An item
    /// that fits entirely inside is untouched (so a row at rest never changes);
    /// one crossing an end is scaled so that it always fits inside the visible
    /// area — down to 0 when its centre is on the end — and is therefore never
    /// cropped. `t * t` keeps the scaled item strictly inside that area.
    private nonisolated static func shrinkScale(midX: CGFloat, itemWidth: CGFloat, width: CGFloat) -> CGFloat {
        guard itemWidth > 0, width > 0 else { return 1 }
        let half = itemWidth / 2
        let fromLeading = min(1, max(0, midX / half))
        let fromTrailing = min(1, max(0, (width - midX) / half))
        let t = min(fromLeading, fromTrailing)
        return t * t
    }

    /// Pops up out of the field with a spring, dives back in when closing.
    static var transition: AnyTransition {
        let motion = AnyTransition.offset(x: 0, y: 30)
            .combined(with: .scale(scale: 0.4, anchor: .bottom))
            .combined(with: .opacity)
        return .asymmetric(
            insertion: motion.animation(.spring(response: 0.34, dampingFraction: 0.58)),
            removal: motion.animation(.easeIn(duration: 0.16))
        )
    }

    var body: some View {
        let spec = Self.edgeBlur
        let width = viewportWidth
        // Plain value for the `@Sendable` visual-effect closure below.
        let shrinks = shrinksAtEdges
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 4) {
                    // Identified by the item's own ID, which is also what
                    // `scrollTo` looks up: with the index as identity and a
                    // separate `.id`, a lazy row cannot find an item that has
                    // not been built yet, so a long list (emoji) did not scroll
                    // to the selected item and its highlight stayed out of view.
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        Button {
                            onPick?(item)
                        } label: {
                            BarItemView(item: item, emoteHeight: emoteHeight)
                                .padding(.horizontal, itemInset)
                                .frame(height: rowHeight)
                                .background {
                                    if index == selected {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color.accentColor.opacity(0.4))
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(item.name)
                        .visualEffect { effect, geometry in
                            let midX = geometry.frame(in: .named(Self.spaceName)).midX
                            // One chain for both looks (a closure must return a
                            // single effect type); the unused parts are identity.
                            let scale: CGFloat
                            let radius: CGFloat
                            let opacity: CGFloat
                            if shrinks {
                                scale = max(0.001, Self.shrinkScale(midX: midX, itemWidth: geometry.size.width, width: width))
                                radius = Self.shrinkMaxRadius * (1 - scale)
                                opacity = 1
                            } else {
                                let amount = spec.amount(midY: midX, viewportHeight: width)
                                scale = 1
                                radius = spec.radius(for: amount)
                                opacity = spec.opacity(for: amount)
                            }
                            return effect
                                .scaleEffect(scale)
                                .blur(radius: radius)
                                .opacity(opacity)
                        }
                    }
                }
                .frame(height: rowHeight)
                .padding(.horizontal, contentInset)
            }
            .scrollIndicators(.hidden)
            // Content is exactly as tall as the bar: no vertical give.
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: selected) { _, index in
                guard let index, items.indices.contains(index) else { return }
                withAnimation(.smooth(duration: 0.15)) {
                    proxy.scrollTo(items[index].id, anchor: .center)
                }
            }
        }
        .coordinateSpace(.named(Self.spaceName))
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
        .frame(height: rowHeight)
    }
}

/// One entry of the suggestion bar: a Twitch/third-party emote or an emoji.
struct BarItem: Identifiable {
    enum Kind {
        case emote(EmoteInfo)
        case emoji(String)
        case badge(ChatBadge)
    }
    let kind: Kind
    let name: String

    init(badge: ChatBadge) {
        kind = .badge(badge)
        name = badge.title
    }

    init?(emote: EmoteInfo?, emoji: String?, name: String) {
        if let emote {
            kind = .emote(emote)
        } else if let emoji {
            kind = .emoji(emoji)
        } else {
            return nil
        }
        self.name = name
    }

    var id: String {
        switch kind {
        case .emote(let emote): emote.listKey
        case .emoji(let character): "emoji:\(character)"
        case .badge(let badge): badge.id
        }
    }

    /// What clicking the item types into the draft.
    var insertion: String {
        switch kind {
        case .emote(let emote): emote.name
        case .emoji(let character): character
        case .badge: ""
        }
    }
}

struct BarItemView: View {
    let item: BarItem
    var emoteHeight: CGFloat = 32

    var body: some View {
        switch item.kind {
        case .emote(let emote):
            EmoteBarThumbnail(emote: emote, height: emoteHeight)
        case .badge(let badge):
            ChatBadgeImage(badge: badge, size: emoteHeight)
        case .emoji(let character):
            Text(character)
                .font(.system(size: emoteHeight * 26 / 32))
                .frame(width: emoteHeight, height: emoteHeight)
        }
    }
}

/// Draws the emote, animating through its frames when it has them (per
/// Settings ▸ Appearance ▸ Animated Emotes). `.task(id:)` starts the load and
/// keeps the asset from being evicted while shown; the row is lazy, so only
/// the emotes actually on screen read the shared animation clock.
struct EmoteBarThumbnail: View {
    let emote: EmoteInfo
    var height: CGFloat = 32
    @Environment(\.isChatPaneActive) private var isPaneActive
    private let animationClock = EmoteAnimationClock.shared

    private var animates: Bool {
        switch AppSettings.shared.animatedEmoteMode {
        case .always: return true
        case .activePane: return isPaneActive
        case .never: return false
        }
    }

    private struct LoadKey: Hashable {
        let asset: ObjectIdentifier
        let animated: Bool
    }

    private func frame(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: height * EmoteLayout.maxAspectRatio, maxHeight: height)
            .frame(height: height)
    }

    private static func frameIndex(at elapsed: TimeInterval, in frames: AnimatedImageFrames) -> Int {
        var accumulated: TimeInterval = 0
        for (index, duration) in frames.durations.enumerated() {
            accumulated += duration
            if elapsed < accumulated { return index }
        }
        return frames.images.count - 1
    }

    var body: some View {
        let asset = EmoteImageCache.shared.asset(for: emote)
        let animated = animates
        Group {
            if animated, let animation = asset.animation, animation.isAnimated {
                let elapsed = animationClock.now.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: max(animation.totalDuration, 0.01))
                frame(animation.images[Self.frameIndex(at: elapsed, in: animation)])
            } else if let image = asset.image {
                frame(image)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: height, height: height)
            }
        }
        .task(id: LoadKey(asset: ObjectIdentifier(asset), animated: animated)) {
            await EmoteImageCache.shared.hold(asset, animated: animated)
        }
    }
}
