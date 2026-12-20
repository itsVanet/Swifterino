import SwiftUI

/// One entry of the emote bar. `index` is the emote's position in the full
/// completion list, which is what Tab cycles through.
struct ChatEmoteBarEntry {
    let index: Int
    let item: BarItem
}

/// What the input bar shows above the field. Computed when the draft, caret
/// or highlight changes, never inside `body`.
enum ChatInputSuggestions {
    case none
    case mentions(names: [String], details: [String?], selected: Int)
    case emotes(entries: [ChatEmoteBarEntry], selected: Int?)

    var isOpen: Bool {
        if case .none = self { return false }
        return true
    }

    var mentionList: (names: [String], details: [String?], selected: Int)? {
        if case let .mentions(names, details, selected) = self { return (names, details, selected) }
        return nil
    }

    var emoteBar: (items: [BarItem], selected: Int?)? {
        if case let .emotes(entries, selected) = self { return (entries.map(\.item), selected) }
        return nil
    }
}

/// State and logic of one chat's input bar: the draft, caret, sent-message
/// history, Tab-completion cycle and the suggestion lists.
///
/// `ChatInputView` only draws this. Suggestions are a stored result updated
/// by the events that can change them (typing, caret moves, arrow keys,
/// emote data changing), so the view's `body` does no searching, and
/// incoming chat messages do not re-run it.
@Observable
final class ChatInputViewModel {
    // MARK: - Dependencies

    @ObservationIgnored private let store: ChannelStore
    @ObservationIgnored private let emoteManager: EmoteManager
    @ObservationIgnored private let source: ChatCompletionSource

    /// The pane can switch to another channel without recreating the input
    /// bar (the draft is kept), so this follows the view's `channelID`.
    var channelID: String {
        didSet {
            guard channelID != oldValue else { return }
            source.channelID = channelID
            refreshSuggestions()
        }
    }

    init(channelID: String, store: ChannelStore, emoteManager: EmoteManager) {
        self.channelID = channelID
        self.store = store
        self.emoteManager = emoteManager
        self.source = ChatCompletionSource(channelID: channelID, store: store, emoteManager: emoteManager)
    }

    // MARK: - State the view binds to

    var draft = "" {
        didSet { updateCanSend() }
    }

    /// `TextSelection` exposes the actual insertion point, allowing Tab to
    /// complete the word under the cursor rather than assuming the cursor is
    /// at the end of the entire draft.
    var textSelection: TextSelection? {
        didSet { refreshSuggestions() }
    }

    private(set) var suggestions: ChatInputSuggestions = .none

    /// Stored (not computed from `draft`) so the send button, and the bar
    /// that owns it, only re-render when it flips, not on every keystroke.
    private(set) var canSend = false

    // MARK: - Internal state

    /// Where we are while browsing sent-message history via the Up/Down
    /// arrows; nil means "not currently browsing" (i.e. editing a fresh draft).
    @ObservationIgnored private var historyIndex: Int?
    @ObservationIgnored private var draftBeforeHistoryBrowsing = ""

    @ObservationIgnored private var autocompleteCycle: ChatAutocompleteCycle? {
        didSet { refreshSuggestions() }
    }

    /// Highlighted row of the suggestion list while the user is still typing
    /// the token (before any Tab); during a Tab cycle the cycle's own index is used.
    @ObservationIgnored private var mentionHighlight = 0 {
        didSet { refreshSuggestions() }
    }

    /// The draft text at the moment the suggestion list was closed by picking
    /// an entry or clicking elsewhere. The list stays closed while the draft
    /// is unchanged and returns as soon as the user edits it again.
    @ObservationIgnored private var mentionDismissedDraft: String? {
        didSet { refreshSuggestions() }
    }

    /// While above zero, `refreshSuggestions` waits, so an edit that changes
    /// several of the properties above recomputes once, at its end.
    @ObservationIgnored private var batchDepth = 0

    // MARK: - Derived from the store

    var isWhisper: Bool { source.isWhisper }

    var placeholder: String {
        isWhisper
            ? "Whisper to \(store.channel(id: channelID)?.displayName ?? "user")"
            : "Message #\(channelID)"
    }

    var replyTarget: TwitchReply? {
        store.replyChannelID == channelID ? store.replyTarget : nil
    }

    // MARK: - Updating

    private func batchEdits(_ edits: () -> Void) {
        batchDepth += 1
        edits()
        batchDepth -= 1
        if batchDepth == 0 { refreshSuggestions() }
    }

    private func updateCanSend() {
        let value = !draft.trimmingCharacters(in: .whitespaces).isEmpty
        if value != canSend { canSend = value }
    }

    private func refreshSuggestions() {
        guard batchDepth == 0 else { return }
        let updated = computeSuggestions()
        // Nothing open and nothing before: no write, so nothing re-renders.
        if !updated.isOpen, !suggestions.isOpen { return }
        suggestions = updated
    }

    /// Called by the view after the draft changed (it runs once the text and
    /// the selection have both settled).
    func draftDidChange() {
        batchEdits {
            mentionHighlight = 0
            // Any edit ends the dismissal, so retyping the same text (erase
            // "@", type "@" again) opens the list again.
            if let dismissed = mentionDismissedDraft, dismissed != draft {
                mentionDismissedDraft = nil
            }
            expandTypedShortcodes()
        }
    }

    /// The emote sets changed (a provider finished loading, a 7TV live
    /// update): an open emote bar should show them.
    func emoteDataDidChange() {
        refreshSuggestions()
    }

    /// Twitch's own emote lists are fetched once, on first use; the
    /// manager skips lists it already has.
    func emoteBarDidOpen() {
        guard emoteManager.twitchGlobalEmotes.isEmpty || !emoteManager.didLoadSubscriptionEmotes else { return }
        Task { await store.loadTwitchEmotesForPicker() }
    }

    // MARK: - Caret

    private var cursorIndex: String.Index {
        if let textSelection, case let .selection(range) = textSelection.indices {
            return ChatDraftText.clamped(range.lowerBound, in: draft)
        }
        return draft.endIndex
    }

    /// The running cycle, if the draft still holds exactly what it inserted
    /// and the caret sits right behind it (anything else means the user moved
    /// on, and the next Tab starts afresh).
    private func activeCycle(cursor: String.Index) -> ChatAutocompleteCycle? {
        guard let cycle = autocompleteCycle,
              let range = ChatDraftText.range(in: draft, startOffset: cycle.startOffset, length: cycle.insertedLength),
              draft[range] == cycle.candidates[cycle.selectedIndex].text,
              cursor == range.upperBound else { return nil }
        return cycle
    }

    private func completions(for token: ChatDraftToken, cursor: String.Index) -> [ChatCompletion] {
        source.completions(for: token.text, atDraftStart: token.startOffset == 0, draft: draft, cursor: cursor)
    }

    // MARK: - Suggestion lists

    private func computeSuggestions() -> ChatInputSuggestions {
        let cursor = cursorIndex
        if let dismissed = mentionDismissedDraft, dismissed == draft { return .none }
        let cycle = activeCycle(cursor: cursor)
        let token = cycle == nil ? ChatDraftText.token(in: draft, cursor: cursor) : nil
        if let list = mentionList(cursor: cursor, cycle: cycle, token: token) {
            return .mentions(names: list.names, details: list.details, selected: list.selected)
        }
        if let bar = emoteBarList(cursor: cursor, cycle: cycle, token: token) {
            return .emotes(entries: bar.entries, selected: bar.selected)
        }
        return .none
    }

    /// The names to show above the input while an `@…` token is being typed
    /// (or while Tab is cycling through mentions), and the highlighted row.
    private func mentionList(
        cursor: String.Index, cycle: ChatAutocompleteCycle?, token: ChatDraftToken?
    ) -> (names: [String], details: [String?], selected: Int)? {
        if let cycle {
            return cycle.isList
                ? (cycle.candidates.map(\.label), cycle.candidates.map(\.detail), cycle.selectedIndex) : nil
        }
        guard let token else { return nil }
        guard token.text.hasPrefix("@") || (token.text.hasPrefix("/") && token.startOffset == 0)
                || source.isColorArgument(token: token.text, atDraftStart: token.startOffset == 0, draft: draft, cursor: cursor)
        else { return nil }
        let items = completions(for: token, cursor: cursor)
        guard !items.isEmpty else { return nil }
        return (items.map(\.label), items.map(\.detail), min(mentionHighlight, items.count - 1))
    }

    private func barEntries(of candidates: [ChatCompletion]) -> [ChatEmoteBarEntry] {
        candidates.enumerated().compactMap { pair in
            BarItem(emote: pair.element.emote, emoji: pair.element.emoji, name: pair.element.label)
                .map { ChatEmoteBarEntry(index: pair.offset, item: $0) }
        }
    }

    /// The emotes to offer while a word of two or more characters is being
    /// typed (or while Tab is cycling through emotes), and the highlighted one.
    private func emoteBarList(
        cursor: String.Index, cycle: ChatAutocompleteCycle?, token: ChatDraftToken?
    ) -> (entries: [ChatEmoteBarEntry], selected: Int?)? {
        if let cycle {
            guard !cycle.isList else { return nil }
            let list = barEntries(of: cycle.candidates)
            guard !list.isEmpty else { return nil }
            return (list, list.firstIndex { $0.index == cycle.selectedIndex })
        }
        guard let token, token.text.count >= 2,
              !token.text.hasPrefix("@"),
              !(token.text.hasPrefix("/") && token.startOffset == 0) else { return nil }
        let list = barEntries(of: completions(for: token, cursor: cursor))
        guard !list.isEmpty else { return nil }
        return (list, min(mentionHighlight, list.count - 1))
    }

    // MARK: - Sending

    func send(keepingDraft: Bool) {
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

    func clearReply() {
        store.clearReply(in: channelID)
    }

    // MARK: - History

    /// Steps backward (`offset: -1`, Up) or forward (`offset: 1`, Down)
    /// through this channel's sent-message history, the way a shell prompt
    /// recalls previous commands. Stepping forward past the newest entry
    /// returns to whatever was being typed before history browsing started.
    func browseHistory(offset: Int) {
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
    func attemptAutocomplete() {
        batchEdits {
            let cursor = cursorIndex
            if let cycle = activeCycle(cursor: cursor) {
                applyCycle(cycle, index: (cycle.selectedIndex + 1) % cycle.candidates.count)
                return
            }
            let token = ChatDraftText.token(in: draft, cursor: cursor)
            guard !token.text.isEmpty else { return }
            // With the emote bar open, Tab inserts the highlighted emote.
            if let bar = emoteBarList(cursor: cursor, cycle: nil, token: token) {
                let all = completions(for: token, cursor: cursor)
                let position = min(bar.selected ?? 0, bar.entries.count - 1)
                startCycle(all, at: bar.entries[position].index, replacing: token)
                return
            }
            var candidates = completions(for: token, cursor: cursor)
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
    }

    private func startCycle(_ candidates: [ChatCompletion], at index: Int, replacing token: ChatDraftToken) {
        let completion = candidates[index].text
        replace(range: token.range, startOffset: token.startOffset, with: completion)
        autocompleteCycle = ChatAutocompleteCycle(
            candidates: candidates,
            startOffset: token.startOffset,
            selectedIndex: index,
            insertedLength: completion.count
        )
    }

    private func applyCycle(_ cycle: ChatAutocompleteCycle, index: Int) {
        var cycle = cycle
        guard let range = ChatDraftText.range(in: draft, startOffset: cycle.startOffset, length: cycle.insertedLength) else {
            autocompleteCycle = nil
            return
        }
        let completion = cycle.candidates[index].text
        replace(range: range, startOffset: cycle.startOffset, with: completion)
        cycle.selectedIndex = index
        cycle.insertedLength = completion.count
        autocompleteCycle = cycle
    }

    private func replace(range: Range<String.Index>, startOffset: Int, with completion: String) {
        draft.replaceSubrange(range, with: completion)
        let insertion = draft.index(draft.startIndex, offsetBy: startOffset + completion.count)
        textSelection = TextSelection(insertionPoint: insertion)
    }

    // MARK: - Suggestion list interaction

    /// Left/Right inside the bar move the highlight. Returns `false` when no
    /// bar is open, so the arrow keeps moving the caret.
    func stepEmoteSelection(_ offset: Int) -> Bool {
        let cursor = cursorIndex
        let cycle = activeCycle(cursor: cursor)
        let token = cycle == nil ? ChatDraftText.token(in: draft, cursor: cursor) : nil
        guard let bar = emoteBarList(cursor: cursor, cycle: cycle, token: token) else { return false }
        let count = bar.entries.count
        let next = (((bar.selected ?? 0) + offset) % count + count) % count
        batchEdits {
            if let cycle {
                applyCycle(cycle, index: bar.entries[next].index)
            } else {
                mentionHighlight = next
            }
        }
        return true
    }

    /// Up/Down inside the list moves the highlight. Returns `false` when no
    /// list is open, so the arrow keeps browsing sent-message history.
    func stepMentionSelection(_ offset: Int) -> Bool {
        let cursor = cursorIndex
        let cycle = activeCycle(cursor: cursor)
        let token = cycle == nil ? ChatDraftText.token(in: draft, cursor: cursor) : nil
        guard let list = mentionList(cursor: cursor, cycle: cycle, token: token) else { return false }
        let count = list.names.count
        let next = ((list.selected + offset) % count + count) % count
        batchEdits {
            if let cycle {
                applyCycle(cycle, index: next)
            } else {
                mentionHighlight = next
            }
        }
        return true
    }

    func pickMention(at index: Int) {
        batchEdits {
            // A picked name closes the list; the draft now holds the name.
            defer { mentionDismissedDraft = draft }
            let cursor = cursorIndex
            if let cycle = activeCycle(cursor: cursor) {
                guard cycle.candidates.indices.contains(index) else { return }
                applyCycle(cycle, index: index)
            } else {
                let token = ChatDraftText.token(in: draft, cursor: cursor)
                let candidates = completions(for: token, cursor: cursor)
                guard candidates.indices.contains(index) else { return }
                startCycle(candidates, at: index, replacing: token)
            }
        }
    }

    /// Clicking an emote or emoji swaps the typed letters for it and leaves
    /// the caret after a space, ready for the next word.
    func pickBarItem(_ item: BarItem) {
        batchEdits {
            let replacement = item.insertion + " "
            let cursor = cursorIndex
            if let cycle = activeCycle(cursor: cursor),
               let range = ChatDraftText.range(in: draft, startOffset: cycle.startOffset, length: cycle.insertedLength) {
                replace(range: range, startOffset: cycle.startOffset, with: replacement)
            } else {
                let token = ChatDraftText.token(in: draft, cursor: cursor)
                replace(range: token.range, startOffset: token.startOffset, with: replacement)
            }
            autocompleteCycle = nil
        }
    }

    /// Closes the list (Esc, or a click outside the field and the list)
    /// until the draft is edited again.
    func dismissSuggestions() {
        mentionDismissedDraft = draft
    }

    // MARK: - Editing

    /// `:smiling_face:` followed by a space the user has just typed becomes
    /// the emoji. Only finished shortcodes before the caret are touched.
    private func expandTypedShortcodes() {
        let text = draft
        guard text.contains(":") else { return }
        let caret = cursorIndex
        guard let result = EmojiCatalog.shared.expand(text, before: caret) else { return }
        let caretOffset = text.distance(from: text.startIndex, to: caret) - result.removedBeforeCaret
        draft = result.text
        let index = draft.index(draft.startIndex, offsetBy: max(0, min(caretOffset, draft.count)))
        textSelection = TextSelection(insertionPoint: index)
        autocompleteCycle = nil
    }

    /// Appends an emote name or emoji picked from the popover, keeping a
    /// single space around it so it doesn't glue onto whatever's already typed.
    func insert(_ text: String) {
        batchEdits {
            if !draft.isEmpty && !draft.hasSuffix(" ") {
                draft += " "
            }
            draft += text + " "
            textSelection = TextSelection(insertionPoint: draft.endIndex)
            autocompleteCycle = nil
        }
    }
}
