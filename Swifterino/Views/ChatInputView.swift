import SwiftUI
import AppKit

/// See `ChatInputView.frames`.
private final class InputFrames {
    var field: CGRect = .zero
    var mentionPopup: CGRect = .zero
}

struct ChatInputView: View {
    let channelID: String
    var store: ChannelStore
    var emoteManager: EmoteManager
    @State private var draft = ""
    /// `TextSelection` exposes the actual insertion point, allowing Tab to
    /// complete the word under the cursor rather than assuming the cursor is
    /// at the end of the entire draft.
    @State private var textSelection: TextSelection?
    @State private var showEmotePicker = false
    /// Bumped on each click of the emote button to replay its symbol bounce.
    @State private var emoteButtonTick = 0
    @FocusState private var isFocused: Bool

    /// Where we are while browsing sent-message history via the Up/Down
    /// arrows — nil means "not currently browsing" (i.e. editing a fresh draft).
    @State private var historyIndex: Int?
    @State private var draftBeforeHistoryBrowsing = ""
    @State private var autocompleteCycle: AutocompleteCycle?
    /// Highlighted row of the @-mention list while the user is still typing
    /// the token (before any Tab); during a Tab cycle the cycle's own index is used.
    @State private var mentionHighlight = 0
    /// The draft text at the moment the @-mention list was closed by picking
    /// a name or clicking elsewhere. The list stays closed while the draft
    /// is unchanged and returns as soon as the user edits it again.
    @State private var mentionDismissedDraft: String?
    /// Frames (window coordinates) of the input field and the list, used to
    /// tell a click inside them from a click elsewhere. A class nothing
    /// observes: the geometry callbacks rewrite them on every frame of a
    /// window or sidebar resize, and as `@State` each write re-evaluated the
    /// whole input bar for values that are only read on a mouse click.
    @State private var frames = InputFrames()
    @State private var outsideClickMonitor: Any?

    /// One thing Tab can insert. `text` replaces the typed token: emotes as
    /// they are, chatters as "Name, " (or "@Name, " after an explicit @).
    private struct Completion: Equatable {
        let text: String
        let label: String
        /// Argument hint shown beside a slash-command in the list.
        var detail: String? = nil
        /// Set for emote completions, so the emote bar can draw the image.
        var emote: EmoteInfo? = nil
        /// Set for emoji completions: the character itself (`text` is the
        /// `:shortcode:` that Tab types).
        var emoji: String? = nil
    }

    private struct AutocompleteCycle {
        let candidates: [Completion]
        let startOffset: Int
        var selectedIndex: Int
        /// Characters of the draft the current candidate occupies, so the next
        /// Tab can replace exactly that (the inserted ", " leaves no token
        /// under the caret to find).
        var insertedLength: Int

        var isList: Bool { candidates.first.map { $0.text.hasPrefix("@") || $0.text.hasPrefix("/") || $0.detail?.hasPrefix("#") == true } == true }
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// A whisper conversation's input: same field and emote button (with
    /// only the Twitch-official lists), but no third-party emote completion.
    private var isWhisper: Bool { ChannelStore.isWhisperConversationID(channelID) }

    private var placeholder: String {
        isWhisper
            ? "Whisper to \(store.channel(id: channelID)?.displayName ?? "user")"
            : "Message #\(channelID)"
    }

    private var replyTarget: TwitchReply? {
        store.replyChannelID == channelID ? store.replyTarget : nil
    }

    var body: some View {
        let mentions = mentionList()
        let emoteBar = mentions == nil ? emoteBarList() : nil
        let isListOpen = mentions != nil || emoteBar != nil
        let popupHeight = mentions.map { MentionPopup.height(for: $0.names.count) + MentionPopup.gap }
            ?? emoteBar.map { _ in EmoteSuggestionBar.blurExpansion } ?? 0
        VStack(alignment: .leading, spacing: MentionPopup.gap) {
            // The @-mention list is part of this view's layout (a child that
            // lies outside its parent's bounds gets no scroll or click
            // events). The chat list does not move: its inset follows only the
            // composer row below, whose height is measured separately.
            if let mentions {
                MentionPopup(names: mentions.names, details: mentions.details, selected: mentions.selected, onPick: pickMention)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.mentionPopup = $0 }
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottom)))
            } else if let emoteBar {
                // No background of its own: just the emotes, floating above
                // the composer. It is drawn behind the field, so it pops out
                // from it and dives back in.
                EmoteSuggestionBar(
                    items: emoteBar.items.map(\.item),
                    selected: emoteBar.selected,
                    onPick: pickBarItem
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
                        isWhisper: isWhisper,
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
                TextField(placeholder, text: $draft, selection: $textSelection, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(minHeight: ContentView.toolbarButtonSize, alignment: .leading)
                    .contentShape(Rectangle())
                    .focused($isFocused)
                    .onSubmit(send)
                    .onKeyPress { handleReturnKey($0) }
                    .onKeyPress(.tab) {
                        attemptAutocomplete()
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if stepMentionSelection(-1) { return .handled }
                        browseHistory(offset: -1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        if stepMentionSelection(1) { return .handled }
                        browseHistory(offset: 1)
                        return .handled
                    }
                    // Left/Right walk through the emote bar while it is open;
                    // otherwise (or with a modifier, e.g. extending the
                    // selection) they move the caret as usual.
                    .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                        guard press.modifiers.isDisjoint(with: [.shift, .command, .option, .control]),
                              stepEmoteSelection(press.key == .leftArrow ? -1 : 1) else { return .ignored }
                        return .handled
                    }
                    // "Cancel Reply" hotkey (Esc by default). Handled here
                    // rather than as a menu item so a bare Esc never steals
                    // the key from popovers and alerts, and only claims it
                    // while a reply is actually pending.
                    .onKeyPress { press in
                        // Esc first closes an open suggestion list.
                        if press.key == .escape, mentionList() != nil || emoteBarList() != nil {
                            mentionDismissedDraft = draft
                            return .handled
                        }
                        guard replyTarget != nil,
                              HotkeyStore.shared.matches(press, action: .cancelReply) else { return .ignored }
                        store.clearReply(in: channelID)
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
                if canSend {
                    Button(action: send) {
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
            .animation(.spring(response: 0.42, dampingFraction: 0.52), value: canSend)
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
        .onChange(of: draft) { _, newDraft in
            mentionHighlight = 0
            // Any edit ends the dismissal, so retyping the same text (erase
            // "@", type "@" again) opens the list again.
            if let dismissed = mentionDismissedDraft, dismissed != newDraft {
                mentionDismissedDraft = nil
            }
            expandTypedShortcodes(in: newDraft)
        }
        .onChange(of: isListOpen) { _, isOpen in
            if isOpen { startOutsideClickMonitor() } else { stopOutsideClickMonitor() }
        }
        .onChange(of: emoteBar != nil) { _, isOpen in
            // Twitch's own emote lists are fetched once, on first use; the
            // manager skips lists it already has.
            guard isOpen, emoteManager.twitchGlobalEmotes.isEmpty || !emoteManager.didLoadSubscriptionEmotes else { return }
            Task { await store.loadTwitchEmotesForPicker() }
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
                store.clearReply(in: channelID)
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

    private func send() {
        sendDraft(keepingDraft: false)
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
        sendDraft(keepingDraft: keepDraft)
        return .handled
    }

    private func sendDraft(keepingDraft: Bool) {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // Twitch chat is one line. A line break (Shift+Enter, or pasted text)
        // would otherwise travel inside a word, and a row draws such a word on
        // two lines, the second one over the text below.
        text = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty else { return }
        text = EmojiCatalog.shared.expand(text, before: nil)?.text ?? text
        let replyTarget = replyTarget
        store.sendMessage(text, to: channelID, replyingTo: replyTarget)
        // Keeping the draft keeps the pending reply too, so the resend is the
        // same message to the same parent.
        guard !keepingDraft else { return }
        if replyTarget != nil {
            store.clearReply(in: channelID)
        }
        draft = ""
        historyIndex = nil
    }

    /// Steps backward (`offset: -1`, Up) or forward (`offset: 1`, Down)
    /// through this channel's sent-message history, the way a shell prompt
    /// recalls previous commands. Stepping forward past the newest entry
    /// returns to whatever was being typed before history browsing started.
    private func browseHistory(offset: Int) {
        let history = store.sentMessageHistory(forChannel: channelID)
        guard !history.isEmpty else { return }

        guard let current = historyIndex else {
            guard offset < 0 else { return }
            draftBeforeHistoryBrowsing = draft
            historyIndex = history.count - 1
            draft = history[history.count - 1]
            return
        }

        let newIndex = current + offset
        if newIndex < 0 {
            return
        } else if newIndex >= history.count {
            historyIndex = nil
            draft = draftBeforeHistoryBrowsing
        } else {
            historyIndex = newIndex
            draft = history[newIndex]
        }
    }

    // MARK: - Tab completion

    /// Completes the token at the real insertion point. Subsequent Tab presses
    /// cycle through the candidate set built from the original prefix, so `kek`
    /// can cycle through `KEKW`, `KEKBomb`, and every other match.
    private func attemptAutocomplete() {
        if let cycle = activeCycle {
            applyCycle(cycle, index: (cycle.selectedIndex + 1) % cycle.candidates.count)
            return
        }
        guard let token = tokenAtCursor(), !token.text.isEmpty else { return }
        // With the emote bar open, Tab inserts the highlighted emote.
        if let bar = emoteBarList() {
            let all = completions(for: token.text, atDraftStart: token.startOffset == 0)
            let position = min(bar.selected ?? 0, bar.items.count - 1)
            startCycle(all, at: bar.items[position].index, replacing: token)
            return
        }
        var candidates = completions(for: token.text, atDraftStart: token.startOffset == 0)
        // Already exactly what was typed (same case): nothing to add.
        candidates.removeAll { $0.text == token.text }
        guard !candidates.isEmpty else {
            autocompleteCycle = nil
            return
        }
        let first = token.text.hasPrefix("@") || token.text.hasPrefix("/")
            ? min(mentionHighlight, candidates.count - 1) : 0
        startCycle(candidates, at: first, replacing: token)
    }

    private func startCycle(_ candidates: [Completion], at index: Int, replacing token: DraftToken) {
        let completion = candidates[index].text
        replace(range: token.range, startOffset: token.startOffset, with: completion)
        autocompleteCycle = AutocompleteCycle(
            candidates: candidates,
            startOffset: token.startOffset,
            selectedIndex: index,
            insertedLength: completion.count
        )
    }

    private func applyCycle(_ cycle: AutocompleteCycle, index: Int) {
        var cycle = cycle
        guard let range = range(startOffset: cycle.startOffset, length: cycle.insertedLength) else {
            autocompleteCycle = nil
            return
        }
        let completion = cycle.candidates[index].text
        replace(range: range, startOffset: cycle.startOffset, with: completion)
        cycle.selectedIndex = index
        cycle.insertedLength = completion.count
        autocompleteCycle = cycle
    }

    /// The running cycle, if the draft still holds exactly what it inserted
    /// and the caret sits right behind it (anything else means the user moved
    /// on, and the next Tab starts afresh).
    private var activeCycle: AutocompleteCycle? {
        guard let cycle = autocompleteCycle,
              let range = range(startOffset: cycle.startOffset, length: cycle.insertedLength),
              draft[range] == cycle.candidates[cycle.selectedIndex].text,
              cursorIndex == range.upperBound else { return nil }
        return cycle
    }

    private func range(startOffset: Int, length: Int) -> Range<String.Index>? {
        guard startOffset >= 0, length >= 0,
              let start = draft.index(draft.startIndex, offsetBy: startOffset, limitedBy: draft.endIndex),
              let end = draft.index(start, offsetBy: length, limitedBy: draft.endIndex) else { return nil }
        return start..<end
    }

    /// Emotes and chatters for a typed token. An explicit `@` means chatters
    /// only, inserted as "@Name, ". Otherwise exact (case-insensitive) matches
    /// come first — so `kekw` gives `KEKW` before anything merely starting
    /// with it — then the other emotes, then the other chatters. A chatter
    /// who shares a name with an emote yields both: the emote as it is, the
    /// chatter as "Name, ".
    private func completions(for token: String, atDraftStart: Bool) -> [Completion] {
        // Slash-commands only count as the very first word of the message
        // (and never in a whisper thread, where nothing typed is a command).
        if token.hasPrefix("/"), atDraftStart {
            guard !isWhisper else { return [] }
            let lower = token.lowercased()
            // Only what this account may use in this channel.
            return SlashCommand.commands(for: store.commandAccess(in: channelID))
                .filter { $0.name.hasPrefix(lower) }
                .map {
                    Completion(
                        text: $0.name + " ",
                        label: $0.name,
                        detail: ($0.usage.isEmpty ? "" : $0.usage + "  ·  ") + $0.summary
                    )
                }
        }
        if isColorArgument(token: token, atDraftStart: atDraftStart) {
            let typed = token.lowercased().filter { $0.isLetter }
            return SlashCommand.colors
                .filter { $0.name.filter { $0.isLetter }.hasPrefix(typed) }
                .map { Completion(text: $0.name, label: $0.name, detail: $0.hex) }
        }
        if token.hasPrefix("@") {
            return mentionCandidates(prefix: String(token.dropFirst()))
                .map { Completion(text: "@\($0), ", label: $0) }
        }
        // ":sm" lists emoji by shortcode. A word that is itself an emote
        // (":D", ":)") stays an emote, and ":)"-style tokens match no emoji.
        if token.hasPrefix(":"), token.count >= 2,
           !matchingEmotes(prefix: token).contains(where: { $0.name == token }) {
            let found = EmojiCatalog.shared.matches(prefix: String(token.dropFirst()))
            if !found.isEmpty {
                return found.map { Completion(text: ":\($0.name):", label: $0.name, emoji: $0.emoji) }
            }
        }
        let emotes = matchingEmotes(prefix: token).map { Completion(text: $0.name, label: $0.name, emote: $0) }
        let chatters = recentChatters(prefix: token)
            .map { Completion(text: "\($0), ", label: $0) }
        func isExact(_ completion: Completion) -> Bool {
            completion.label.caseInsensitiveCompare(token) == .orderedSame
        }
        return emotes.filter(isExact) + chatters.filter(isExact)
            + emotes.filter { !isExact($0) } + chatters.filter { !isExact($0) }
    }

    /// The word right after "/color ": offers Twitch's named colors.
    private func isColorArgument(token: String, atDraftStart: Bool) -> Bool {
        guard !atDraftStart, !isWhisper, !token.hasPrefix("#") else { return false }
        guard draft.lowercased().hasPrefix("/color ") else { return false }
        return tokenAtCursor()?.startOffset == "/color ".count
    }

    private struct DraftToken {
        let range: Range<String.Index>
        let text: String
        let startOffset: Int
    }

    /// `textSelection` can briefly hold an index from the *previous* draft
    /// (the TextField updates `draft` and the selection binding separately,
    /// and `body` re-evaluates in between — e.g. after sending, or when the
    /// draft is replaced from history). Using such an index on the new,
    /// shorter string traps, so it is clamped to the current bounds.
    private var cursorIndex: String.Index {
        if let textSelection, case let .selection(range) = textSelection.indices {
            let clamped = min(max(range.lowerBound, draft.startIndex), draft.endIndex)
            // A stale index can also land inside a multi-byte character of
            // the new draft; `index(before:)` traps on such an index.
            if clamped == draft.endIndex { return clamped }
            return draft.indices.last(where: { $0 <= clamped }) ?? draft.startIndex
        }
        return draft.endIndex
    }

    /// Finds the non-whitespace token containing the caret. When a range is
    /// selected, its lower bound acts as the caret so completing a selected
    /// word has the same predictable replacement behavior.
    private func tokenAtCursor() -> DraftToken? {
        let cursor = cursorIndex

        var start = cursor
        while start > draft.startIndex {
            let previous = draft.index(before: start)
            guard !draft[previous].isWhitespace else { break }
            start = previous
        }

        var end = cursor
        while end < draft.endIndex, !draft[end].isWhitespace {
            end = draft.index(after: end)
        }

        let range = start..<end
        return DraftToken(
            range: range,
            text: String(draft[range]),
            startOffset: draft.distance(from: draft.startIndex, to: start)
        )
    }

    private func replace(range: Range<String.Index>, startOffset: Int, with completion: String) {
        draft.replaceSubrange(range, with: completion)
        let insertion = draft.index(draft.startIndex, offsetBy: startOffset + completion.count)
        textSelection = TextSelection(insertionPoint: insertion)
    }

    /// Most-recent-first, so the active chatter comes first while the
    /// sequence remains deterministic. Used for plain (non-`@`) completion,
    /// which needs a non-empty prefix.
    private func recentChatters(prefix: String) -> [String] {
        guard !prefix.isEmpty, let channel = store.channel(id: channelID) else { return [] }
        let lowerPrefix = prefix.lowercased()
        var seen = Set<String>()
        var matches: [String] = []
        for message in channel.messages.reversed()
        where !message.isSystemMessage && !message.username.isEmpty
            && message.username.lowercased().hasPrefix(lowerPrefix) {
            guard seen.insert(message.displayName.lowercased()).inserted else { continue }
            matches.append(message.displayName)
        }
        return matches
    }

    /// The `@` list: everyone who has spoken in this chat plus everyone Twitch
    /// reports as currently in it (NAMES/JOIN/PART), alphabetical so it does
    /// not reshuffle as messages arrive. An empty prefix lists everyone.
    private func mentionCandidates(prefix: String) -> [String] {
        guard let channel = store.channel(id: channelID) else { return [] }
        let lowerPrefix = prefix.lowercased()
        // login -> display name; the newest message wins for the spelling.
        var displayNames: [String: String] = [:]
        for message in channel.messages where !message.isSystemMessage && !message.username.isEmpty {
            displayNames[message.username.lowercased()] = message.displayName
        }
        for login in channel.presentLogins where displayNames[login] == nil {
            displayNames[login] = login
        }
        return displayNames
            .filter { $0.key.hasPrefix(lowerPrefix) }
            .map { $0.value }
            .sorted { $0.caseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Every emote usable in this chat whose name starts with `prefix`:
    /// the channel's 7TV/BTTV/FFZ set, the global 7TV/BTTV/FFZ sets, Twitch's
    /// own global and subscription emotes, and native emotes seen in recent
    /// messages (their names come from Twitch's `emotes` ranges). A name that
    /// exists in several places resolves like `EmoteManager.lookup`: channel
    /// first, then global, then Twitch.
    private func matchingEmotes(prefix: String) -> [EmoteInfo] {
        guard !isWhisper, !prefix.isEmpty else { return [] }
        let lowerPrefix = prefix.lowercased()
        var byName: [String: EmoteInfo] = [:]
        func add(_ emote: EmoteInfo) {
            guard byName[emote.name] == nil, emote.name.lowercased().hasPrefix(lowerPrefix) else { return }
            byName[emote.name] = emote
        }
        emoteManager.channelEmotesByName[channelID]?.values.forEach(add)
        emoteManager.globalEmotesByName.values.forEach(add)
        emoteManager.twitchGlobalEmotes.forEach(add)
        for group in emoteManager.subscriptionEmoteGroups { group.emotes.forEach(add) }
        if let channel = store.channel(id: channelID) {
            for message in channel.messages {
                for position in message.emotePositions {
                    add(EmoteInfo.twitchNative(id: position.emoteID, name: String(message.text[position.range])))
                }
            }
        }
        return byName.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Emote bar

    private struct EmoteBarList {
        /// `index` is the emote's position in the full completion list, which
        /// is what Tab cycles through.
        let items: [(index: Int, item: BarItem)]
        let selected: Int?
    }

    /// The emotes to offer while a word of two or more characters is being
    /// typed (or while Tab is cycling through emotes), and the highlighted one.
    private func emoteBarList() -> EmoteBarList? {
        if let dismissed = mentionDismissedDraft, dismissed == draft { return nil }
        func items(of candidates: [Completion]) -> [(index: Int, item: BarItem)] {
            candidates.enumerated().compactMap { pair in
                BarItem(emote: pair.element.emote, emoji: pair.element.emoji, name: pair.element.label).map { (index: pair.offset, item: $0) }
            }
        }
        if let cycle = activeCycle {
            guard !cycle.isList else { return nil }
            let list = items(of: cycle.candidates)
            guard !list.isEmpty else { return nil }
            return EmoteBarList(items: list, selected: list.firstIndex { $0.index == cycle.selectedIndex })
        }
        guard let token = tokenAtCursor(), token.text.count >= 2,
              !token.text.hasPrefix("@"),
              !(token.text.hasPrefix("/") && token.startOffset == 0) else { return nil }
        let list = items(of: completions(for: token.text, atDraftStart: token.startOffset == 0))
        guard !list.isEmpty else { return nil }
        return EmoteBarList(items: list, selected: min(mentionHighlight, list.count - 1))
    }

    /// Left/Right inside the bar move the highlight. Returns `false` when no
    /// bar is open, so the arrow keeps moving the caret.
    private func stepEmoteSelection(_ offset: Int) -> Bool {
        guard let bar = emoteBarList() else { return false }
        let count = bar.items.count
        let next = (((bar.selected ?? 0) + offset) % count + count) % count
        if let cycle = activeCycle {
            applyCycle(cycle, index: bar.items[next].index)
        } else {
            mentionHighlight = next
        }
        return true
    }

    /// `:smiling_face:` followed by a space the user has just typed becomes
    /// the emoji. Only finished shortcodes before the caret are touched.
    private func expandTypedShortcodes(in text: String) {
        guard text.contains(":") else { return }
        let caret = cursorIndex
        guard let result = EmojiCatalog.shared.expand(text, before: caret) else { return }
        let caretOffset = text.distance(from: text.startIndex, to: caret) - result.removedBeforeCaret
        draft = result.text
        let index = draft.index(draft.startIndex, offsetBy: max(0, min(caretOffset, draft.count)))
        textSelection = TextSelection(insertionPoint: index)
        autocompleteCycle = nil
    }

    /// Clicking an emote or emoji swaps the typed letters for it and leaves
    /// the caret after a space, ready for the next word.
    private func pickBarItem(_ item: BarItem) {
        defer { isFocused = true }
        let replacement = item.insertion + " "
        if let cycle = activeCycle,
           let range = range(startOffset: cycle.startOffset, length: cycle.insertedLength) {
            replace(range: range, startOffset: cycle.startOffset, with: replacement)
        } else if let token = tokenAtCursor() {
            replace(range: token.range, startOffset: token.startOffset, with: replacement)
        }
        autocompleteCycle = nil
    }

    // MARK: - @-mention list

    /// The names to show above the input while an `@…` token is being typed
    /// (or while Tab is cycling through mentions), and the highlighted row.
    private func mentionList() -> (names: [String], details: [String?], selected: Int)? {
        if let dismissed = mentionDismissedDraft, dismissed == draft { return nil }
        if let cycle = activeCycle {
            return cycle.isList
                ? (cycle.candidates.map(\.label), cycle.candidates.map(\.detail), cycle.selectedIndex) : nil
        }
        guard let token = tokenAtCursor(),
              token.text.hasPrefix("@") || (token.text.hasPrefix("/") && token.startOffset == 0)
                || isColorArgument(token: token.text, atDraftStart: token.startOffset == 0) else { return nil }
        let items = completions(for: token.text, atDraftStart: token.startOffset == 0)
        guard !items.isEmpty else { return nil }
        return (items.map(\.label), items.map(\.detail), min(mentionHighlight, items.count - 1))
    }

    /// Up/Down inside the list moves the highlight. Returns `false` when no
    /// list is open, so the arrow keeps browsing sent-message history.
    private func stepMentionSelection(_ offset: Int) -> Bool {
        guard let list = mentionList() else { return false }
        let count = list.names.count
        let next = ((list.selected + offset) % count + count) % count
        if let cycle = activeCycle {
            applyCycle(cycle, index: next)
        } else {
            mentionHighlight = next
        }
        return true
    }

    private func pickMention(at index: Int) {
        defer {
            // A picked name closes the list; the draft now holds the name.
            mentionDismissedDraft = draft
            isFocused = true
        }
        if let cycle = activeCycle {
            guard cycle.candidates.indices.contains(index) else { return }
            applyCycle(cycle, index: index)
        } else if let token = tokenAtCursor() {
            let candidates = completions(for: token.text, atDraftStart: token.startOffset == 0)
            guard candidates.indices.contains(index) else { return }
            startCycle(candidates, at: index, replacing: token)
        }
    }

    /// While the list is open, a mouse-down anywhere outside the input field
    /// and the list closes it. The event is passed on untouched, so the click
    /// still does whatever it was aimed at.
    private func startOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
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
                        mentionDismissedDraft = draft
                    }
                } else {
                    mentionDismissedDraft = draft
                }
            }
            return event
        }
    }

    private func stopOutsideClickMonitor() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    /// Appends an emote name or emoji picked from the popover, keeping a
    /// single space around it so it doesn't glue onto whatever's already typed.
    private func insert(_ text: String) {
        if !draft.isEmpty && !draft.hasSuffix(" ") {
            draft += " "
        }
        draft += text + " "
        textSelection = TextSelection(insertionPoint: draft.endIndex)
        autocompleteCycle = nil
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
    private static let spaceName = "emoteSuggestionBar"
    /// The sidebar's edge look, with the ramps at the left and right ends.
    private static let edgeBlur = ScrollEdgeBlurSpec(topZone: 28, bottomZone: 28, maxRadius: 3, minOpacity: 0.35, onsetPower: 2)
    /// Blur radius reached as a badge shrinks away at an end.
    private static let shrinkMaxRadius: CGFloat = 4

    /// Scale (0...1) for an item at `midX` in a viewport `width` wide. An item
    /// that fits entirely inside is untouched (so a row at rest never changes);
    /// one crossing an end is scaled so that it always fits inside the visible
    /// area — down to 0 when its centre is on the end — and is therefore never
    /// cropped. `t * t` keeps the scaled item strictly inside that area.
    private static func shrinkScale(midX: CGFloat, itemWidth: CGFloat, width: CGFloat) -> CGFloat {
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


/// The emoji macOS knows, with `:shortcode:` names, for the emoji bar and
/// Tab completion. Built once from the Unicode database the system ships
/// (`Unicode.Scalar.Properties`): every single-character emoji, named after
/// its Unicode name ("smiling face with open mouth" -> `smiling_face_with_open_mouth`),
/// plus a handful of short everyday aliases (`smile`, `joy`, `fire`, ...).
/// Multi-character emoji (flags, skin tones, ZWJ families) are not included.
final class EmojiCatalog {
    static let shared = EmojiCatalog()

    struct Entry {
        let name: String
        let emoji: String
    }

    private let entries: [Entry]
    private let byName: [String: String]

    private static let aliases: [(String, String)] = [
        ("smile", "😄"), ("grin", "😁"), ("joy", "😂"), ("laughing", "😆"), ("wink", "😉"),
        ("blush", "😊"), ("heart_eyes", "😍"), ("kissing_heart", "😘"), ("sunglasses", "😎"),
        ("thinking", "🤔"), ("cry", "😢"), ("sob", "😭"), ("angry", "😠"), ("rage", "😡"),
        ("scream", "😱"), ("sleeping", "😴"), ("skull", "💀"), ("poop", "💩"), ("clown", "🤡"),
        ("heart", "❤️"), ("fire", "🔥"), ("100", "💯"), ("tada", "🎉"), ("rocket", "🚀"),
        ("thumbsup", "👍"), ("thumbsdown", "👎"), ("clap", "👏"), ("pray", "🙏"), ("wave", "👋"),
        ("ok_hand", "👌"), ("muscle", "💪"), ("eyes", "👀"), ("star", "⭐️"),
        ("check", "✅"), ("x", "❌")
    ]

    private init() {
        var list: [Entry] = []
        var seen = Set<String>()
        var names: [String: String] = [:]
        func add(_ name: String, _ emoji: String) {
            guard names[name] == nil else { return }
            names[name] = emoji
            // One entry per character: the first (alias or name) wins.
            if seen.insert(emoji).inserted { list.append(Entry(name: name, emoji: emoji)) }
        }
        for (name, emoji) in Self.aliases { add(name, emoji) }

        for value in UInt32(0xA9)...UInt32(0x1FAFF) {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let properties = scalar.properties
            guard properties.isEmoji,
                  !properties.isEmojiModifier,
                  !(0x1F1E6...0x1F1FF).contains(value),   // regional indicators (flag halves)
                  let rawName = properties.name else { continue }
            // Emoji presentation by default; the rest need VS16 to draw as emoji.
            var character = String(scalar)
            if !properties.isEmojiPresentation { character += "\u{FE0F}" }
            let name = rawName.lowercased()
                .replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: "-", with: "_")
            add(name, character)
        }
        entries = list
        byName = names
    }

    /// Emoji whose shortcode starts with `prefix`, then ones where a later
    /// word of the name does ("face" finds `grinning_face` after `face_...`).
    func matches(prefix: String, limit: Int = 200) -> [Entry] {
        let lower = prefix.lowercased()
        guard !lower.isEmpty, lower.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "-" }) else { return [] }
        var starts: [Entry] = []
        var words: [Entry] = []
        for entry in entries {
            if entry.name.hasPrefix(lower) {
                starts.append(entry)
            } else if entry.name.contains("_" + lower) {
                words.append(entry)
            }
            if starts.count >= limit { break }
        }
        return Array((starts + words).prefix(limit))
    }

    /// Replaces finished `:shortcode:` words in `text` with their emoji.
    /// With `limit` (the caret), only a shortcode followed by whitespace that
    /// lies before the caret counts — i.e. the space has just been typed.
    /// Without it (sending), a shortcode at the very end counts too.
    /// Returns `nil` when nothing changed.
    func expand(_ text: String, before limit: String.Index?) -> (text: String, removedBeforeCaret: Int)? {
        guard text.contains(":"),
              let regex = try? NSRegularExpression(pattern: ":([A-Za-z0-9_+\\-]+):") else { return nil }
        var result = text
        var removed = 0
        var changed = false
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: text),
                  let nameRange = Range(match.range(at: 1), in: text),
                  let emoji = byName[text[nameRange].lowercased()] else { continue }
            let following = range.upperBound
            if let limit {
                guard following < text.endIndex, text[following].isWhitespace, following < limit else { continue }
            } else {
                guard following == text.endIndex || text[following].isWhitespace else { continue }
            }
            // `range` indexes `text`, which is what `result` still equals
            // left of the matches replaced so far (they are processed last to first).
            let lower = result.index(result.startIndex, offsetBy: text.distance(from: text.startIndex, to: range.lowerBound))
            let upper = result.index(lower, offsetBy: text.distance(from: range.lowerBound, to: range.upperBound))
            result.replaceSubrange(lower..<upper, with: emoji)
            removed += text.distance(from: range.lowerBound, to: range.upperBound) - 1
            changed = true
        }
        return changed ? (result, removed) : nil
    }
}
