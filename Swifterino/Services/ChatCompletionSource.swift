import Foundation

// Autocomplete logic for the chat input: what Tab and the suggestion lists
// can offer for the word under the caret. No SwiftUI in here; the caret is
// passed in as a plain `String.Index`.

/// One thing Tab can insert. `text` replaces the typed token: emotes as
/// they are, chatters as "Name, " (or "@Name, " after an explicit @).
struct ChatCompletion: Equatable {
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

struct ChatAutocompleteCycle {
    let candidates: [ChatCompletion]
    let startOffset: Int
    var selectedIndex: Int
    /// Characters of the draft the current candidate occupies, so the next
    /// Tab can replace exactly that (the inserted ", " leaves no token
    /// under the caret to find).
    var insertedLength: Int

    var isList: Bool {
        candidates.first.map { $0.text.hasPrefix("@") || $0.text.hasPrefix("/") || $0.detail?.hasPrefix("#") == true } == true
    }
}

struct ChatDraftToken {
    let range: Range<String.Index>
    let text: String
    let startOffset: Int
}

/// Pure string helpers over the draft.
enum ChatDraftText {
    /// A caret index can briefly belong to the *previous* draft (the
    /// TextField updates the text and the selection separately). Using such
    /// an index on the new, shorter string traps, so it is clamped to the
    /// current bounds and snapped to a character boundary (`index(before:)`
    /// traps on an index inside a multi-byte character).
    static func clamped(_ index: String.Index, in draft: String) -> String.Index {
        let clamped = min(max(index, draft.startIndex), draft.endIndex)
        if clamped == draft.endIndex { return clamped }
        return draft.indices.last(where: { $0 <= clamped }) ?? draft.startIndex
    }

    /// The non-whitespace token containing `cursor`.
    static func token(in draft: String, cursor: String.Index) -> ChatDraftToken {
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
        return ChatDraftToken(
            range: range,
            text: String(draft[range]),
            startOffset: draft.distance(from: draft.startIndex, to: start)
        )
    }

    static func range(in draft: String, startOffset: Int, length: Int) -> Range<String.Index>? {
        guard startOffset >= 0, length >= 0,
              let start = draft.index(draft.startIndex, offsetBy: startOffset, limitedBy: draft.endIndex),
              let end = draft.index(start, offsetBy: length, limitedBy: draft.endIndex) else { return nil }
        return start..<end
    }
}

/// Builds completion candidates for one chat. Everything derived from the
/// emote sets and the message buffer is cached here, so typing a word does
/// not re-scan them on every keystroke:
/// - the emote index is rebuilt only when `EmoteManager.emoteRevision` moves;
/// - chatters and native emotes are updated incrementally, ingesting only
///   the messages that arrived since the last query.
final class ChatCompletionSource {
    var channelID: String {
        didSet { if channelID != oldValue { resetCaches() } }
    }
    private let store: ChannelStore
    private let emoteManager: EmoteManager

    init(channelID: String, store: ChannelStore, emoteManager: EmoteManager) {
        self.channelID = channelID
        self.store = store
        self.emoteManager = emoteManager
    }

    var isWhisper: Bool { ChannelStore.isWhisperConversationID(channelID) }

    // MARK: - Caches

    private struct IndexedEmote {
        let lowerName: String
        let emote: EmoteInfo
    }

    private struct Chatter {
        var displayName: String
        /// Higher = spoke more recently.
        var order: Int
    }

    /// Channel, global, Twitch and subscription emotes, deduplicated by name
    /// in that order (the order `EmoteManager.lookup` resolves in).
    private var emoteIndex: [IndexedEmote] = []
    private var emoteIndexNames: Set<String> = []
    private var emoteIndexRevision: UInt64?

    /// Native Twitch emotes seen in this chat's messages, by name.
    private var nativeEmotes: [IndexedEmote] = []
    private var nativeEmoteNames: Set<String> = []

    /// Lowercased login -> the newest spelling and when they last spoke.
    private var chatters: [String: Chatter] = [:]
    private var chatterOrder = 0

    private var ingestedChannel: ObjectIdentifier?
    private var ingestedRevision: UInt64?
    private var lastIngestedMessageID: String?

    /// A very long session in a busy chat could otherwise grow the chatter
    /// table without bound; past this it is rebuilt from the current buffer.
    private static let maxChatters = 50_000

    private func resetCaches() {
        emoteIndex = []
        emoteIndexNames = []
        emoteIndexRevision = nil
        resetMessageCaches()
    }

    private func resetMessageCaches() {
        nativeEmotes = []
        nativeEmoteNames = []
        chatters = [:]
        chatterOrder = 0
        ingestedChannel = nil
        ingestedRevision = nil
        lastIngestedMessageID = nil
    }

    private func refreshEmoteIndex() {
        guard emoteIndexRevision != emoteManager.emoteRevision else { return }
        var byName: [String: EmoteInfo] = [:]
        func add(_ emote: EmoteInfo) {
            guard byName[emote.name] == nil else { return }
            byName[emote.name] = emote
        }
        emoteManager.channelEmotesByName[channelID]?.values.forEach(add)
        emoteManager.globalEmotesByName.values.forEach(add)
        emoteManager.twitchGlobalEmotes.forEach(add)
        for group in emoteManager.subscriptionEmoteGroups { group.emotes.forEach(add) }
        emoteIndex = byName.values.map { IndexedEmote(lowerName: $0.name.lowercased(), emote: $0) }
        emoteIndexNames = Set(byName.keys)
        emoteIndexRevision = emoteManager.emoteRevision
    }

    private func syncMessages() {
        guard let channel = store.channel(id: channelID) else { return }
        let identity = ObjectIdentifier(channel)
        if identity == ingestedChannel, channel.messageRevision == ingestedRevision { return }

        let messages = channel.messages
        var first = 0
        if identity == ingestedChannel,
           chatters.count <= Self.maxChatters,
           let lastID = lastIngestedMessageID,
           let found = messages.lastIndex(where: { $0.id == lastID }) {
            first = found + 1
        } else {
            resetMessageCaches()
        }

        for message in messages[first...] {
            if !message.isSystemMessage, !message.username.isEmpty {
                chatterOrder += 1
                chatters[message.username.lowercased()] = Chatter(displayName: message.displayName, order: chatterOrder)
            }
            for position in message.emotePositions {
                let name = String(message.text[position.range])
                guard nativeEmoteNames.insert(name).inserted else { continue }
                nativeEmotes.append(IndexedEmote(
                    lowerName: name.lowercased(),
                    emote: EmoteInfo.twitchNative(id: position.emoteID, name: name)
                ))
            }
        }
        ingestedChannel = identity
        ingestedRevision = channel.messageRevision
        lastIngestedMessageID = messages.last?.id
    }

    // MARK: - Queries

    /// Emotes and chatters for a typed token. An explicit `@` means chatters
    /// only, inserted as "@Name, ". Otherwise exact (case-insensitive) matches
    /// come first, so `kekw` gives `KEKW` before anything merely starting
    /// with it, then the other emotes, then the other chatters. A chatter
    /// who shares a name with an emote yields both: the emote as it is, the
    /// chatter as "Name, ".
    func completions(for token: String, atDraftStart: Bool, draft: String, cursor: String.Index) -> [ChatCompletion] {
        // Slash-commands only count as the very first word of the message
        // (and never in a whisper thread, where nothing typed is a command).
        if token.hasPrefix("/"), atDraftStart {
            guard !isWhisper else { return [] }
            let lower = token.lowercased()
            // Only what this account may use in this channel.
            return SlashCommand.commands(for: store.commandAccess(in: channelID))
                .filter { $0.name.hasPrefix(lower) }
                .map {
                    ChatCompletion(
                        text: $0.name + " ",
                        label: $0.name,
                        detail: ($0.usage.isEmpty ? "" : $0.usage + "  ·  ") + $0.summary
                    )
                }
        }
        if isColorArgument(token: token, atDraftStart: atDraftStart, draft: draft, cursor: cursor) {
            let typed = token.lowercased().filter { $0.isLetter }
            return SlashCommand.colors
                .filter { $0.name.filter { $0.isLetter }.hasPrefix(typed) }
                .map { ChatCompletion(text: $0.name, label: $0.name, detail: $0.hex) }
        }
        if token.hasPrefix("@") {
            return mentionCandidates(prefix: String(token.dropFirst()))
                .map { ChatCompletion(text: "@\($0), ", label: $0) }
        }
        let matchedEmotes = matchingEmotes(prefix: token)
        // ":sm" lists emoji by shortcode. A word that is itself an emote
        // (":D", ":)") stays an emote, and ":)"-style tokens match no emoji.
        if token.hasPrefix(":"), token.count >= 2,
           !matchedEmotes.contains(where: { $0.name == token }) {
            let found = EmojiCatalog.shared.matches(prefix: String(token.dropFirst()))
            if !found.isEmpty {
                return found.map { ChatCompletion(text: ":\($0.name):", label: $0.name, emoji: $0.emoji) }
            }
        }
        let emotes = matchedEmotes.map { ChatCompletion(text: $0.name, label: $0.name, emote: $0) }
        let chatters = recentChatters(prefix: token)
            .map { ChatCompletion(text: "\($0), ", label: $0) }
        func isExact(_ completion: ChatCompletion) -> Bool {
            completion.label.caseInsensitiveCompare(token) == .orderedSame
        }
        return emotes.filter(isExact) + chatters.filter(isExact)
            + emotes.filter { !isExact($0) } + chatters.filter { !isExact($0) }
    }

    /// The word right after "/color ": offers Twitch's named colors.
    func isColorArgument(token: String, atDraftStart: Bool, draft: String, cursor: String.Index) -> Bool {
        guard !atDraftStart, !isWhisper, !token.hasPrefix("#") else { return false }
        guard draft.lowercased().hasPrefix("/color ") else { return false }
        return ChatDraftText.token(in: draft, cursor: cursor).startOffset == "/color ".count
    }

    /// Most-recent-first, so the active chatter comes first while the
    /// sequence remains deterministic. Used for plain (non-`@`) completion,
    /// which needs a non-empty prefix.
    private func recentChatters(prefix: String) -> [String] {
        guard !prefix.isEmpty, store.channel(id: channelID) != nil else { return [] }
        syncMessages()
        let lowerPrefix = prefix.lowercased()
        return chatters
            .filter { $0.key.hasPrefix(lowerPrefix) }
            .sorted { $0.value.order > $1.value.order }
            .map { $0.value.displayName }
    }

    /// The `@` list: everyone who has spoken in this chat plus everyone Twitch
    /// reports as currently in it (NAMES/JOIN/PART), alphabetical so it does
    /// not reshuffle as messages arrive. An empty prefix lists everyone.
    private func mentionCandidates(prefix: String) -> [String] {
        guard let channel = store.channel(id: channelID) else { return [] }
        syncMessages()
        let lowerPrefix = prefix.lowercased()
        var names: [String] = []
        for (login, chatter) in chatters where login.hasPrefix(lowerPrefix) {
            names.append(chatter.displayName)
        }
        for login in channel.presentLogins where chatters[login] == nil && login.hasPrefix(lowerPrefix) {
            names.append(login)
        }
        return names.sorted { $0.caseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Every emote usable in this chat whose name starts with `prefix`:
    /// the channel's 7TV/BTTV/FFZ set, the global 7TV/BTTV/FFZ sets, Twitch's
    /// own global and subscription emotes, and native emotes seen in recent
    /// messages (their names come from Twitch's `emotes` ranges). A name that
    /// exists in several places resolves like `EmoteManager.lookup`: channel
    /// first, then global, then Twitch.
    private func matchingEmotes(prefix: String) -> [EmoteInfo] {
        guard !isWhisper, !prefix.isEmpty else { return [] }
        refreshEmoteIndex()
        syncMessages()
        let lowerPrefix = prefix.lowercased()
        var matches: [EmoteInfo] = []
        for entry in emoteIndex where entry.lowerName.hasPrefix(lowerPrefix) {
            matches.append(entry.emote)
        }
        for entry in nativeEmotes
        where entry.lowerName.hasPrefix(lowerPrefix) && !emoteIndexNames.contains(entry.emote.name) {
            matches.append(entry.emote)
        }
        return matches.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
