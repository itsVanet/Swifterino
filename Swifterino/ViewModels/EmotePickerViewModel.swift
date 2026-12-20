import Foundation
import Observation

enum EmotePickerTab: String, CaseIterable, Identifiable {
    case channel = "Channel"
    case subs = "Subs"
    case global = "Global"
    case emoji = "Emoji"
    var id: String { rawValue }
}

/// One emote of the picker, with everything the picker needs about it worked
/// out once: the grid's identity (`listKey` builds a string on every read,
/// which the grid used to do for every emote on every evaluation) and the
/// lowercased name the search compares against.
nonisolated struct EmotePickerItem: Identifiable {
    /// 7TV lets one emote sit in a set under several names, so `EmoteInfo.id`
    /// alone can repeat; `listKey` can't.
    let id: String
    let lowerName: String
    let emote: EmoteInfo

    init(_ emote: EmoteInfo) {
        self.id = emote.listKey
        self.lowerName = emote.name.lowercased()
        self.emote = emote
    }
}

struct EmotePickerSubscriptionGroup: Identifiable {
    let id: String
    let ownerName: String?
    let items: [EmotePickerItem]
}

/// Everything the picker lists, sorted and keyed once. Rebuilt only when the
/// emote sets change (`EmoteManager.emoteRevision`), not on every keystroke,
/// tab switch or evaluation of the view.
struct EmotePickerIndex {
    /// The channel's own 7TV/BTTV/FFZ emotes, by name. Empty in a whisper.
    var channel: [EmotePickerItem] = []
    var subscriptions: [EmotePickerSubscriptionGroup] = []
    /// Twitch's official emotes, in Twitch's order.
    var twitchGlobal: [EmotePickerItem] = []
    /// The same, split for the Global tab so the old ":)" / "<3" smileys
    /// (tiny low-res faces that would otherwise lead the list) come last.
    var twitchModern: [EmotePickerItem] = []
    var twitchClassic: [EmotePickerItem] = []
    /// The global 7TV/BTTV/FFZ emotes, by name. Empty in a whisper.
    var thirdPartyGlobal: [EmotePickerItem] = []
}

struct EmotePickerSearchResults {
    var channel: [EmotePickerItem] = []
    var subscriptions: [EmotePickerSubscriptionGroup] = []
    var twitchGlobal: [EmotePickerItem] = []
    var thirdParty: [EmotePickerItem] = []

    var isEmpty: Bool {
        channel.isEmpty && subscriptions.isEmpty && twitchGlobal.isEmpty && thirdParty.isEmpty
    }
}

/// State and logic of the emote/emoji picker popover: the selected tab, the
/// search text, and the emote lists, which are indexed once per change of the
/// emote sets.
@Observable
final class EmotePickerViewModel {
    @ObservationIgnored private let emoteManager: EmoteManager

    var tab: EmotePickerTab
    var query = ""

    init(emoteManager: EmoteManager, isWhisper: Bool) {
        self.emoteManager = emoteManager
        self.tab = isWhisper ? .subs : .channel
    }

    // MARK: - Tabs and search text

    static func availableTabs(isWhisper: Bool) -> [EmotePickerTab] {
        isWhisper ? [.subs, .global, .emoji] : [.channel, .subs, .global, .emoji]
    }

    var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    /// The Emoji tab is Unicode characters with no names to search.
    var isSearching: Bool { tab != .emoji && !trimmedQuery.isEmpty }

    // MARK: - Index

    private struct IndexKey: Equatable {
        let channelID: String
        let isWhisper: Bool
        let revision: UInt64
    }

    @ObservationIgnored private var cached: (key: IndexKey, index: EmotePickerIndex)?

    /// The lists for this chat. Reading `emoteRevision` is what lets a view
    /// calling this refresh when a provider finishes loading.
    func index(channelID: String, isWhisper: Bool) -> EmotePickerIndex {
        let key = IndexKey(channelID: channelID, isWhisper: isWhisper, revision: emoteManager.emoteRevision)
        if let cached, cached.key == key { return cached.index }
        let index = buildIndex(channelID: channelID, isWhisper: isWhisper)
        cached = (key, index)
        return index
    }

    private func buildIndex(channelID: String, isWhisper: Bool) -> EmotePickerIndex {
        func sortedItems(_ emotes: some Sequence<EmoteInfo>) -> [EmotePickerItem] {
            emotes.sorted { $0.name < $1.name }.map(EmotePickerItem.init)
        }
        var index = EmotePickerIndex()
        if !isWhisper {
            index.channel = sortedItems((emoteManager.channelEmotesByName[channelID] ?? [:]).values)
            index.thirdPartyGlobal = sortedItems(emoteManager.globalEmotesByName.values)
        }
        index.subscriptions = emoteManager.subscriptionEmoteGroups.map {
            EmotePickerSubscriptionGroup(id: $0.id, ownerName: $0.ownerName, items: $0.emotes.map(EmotePickerItem.init))
        }
        for emote in emoteManager.twitchGlobalEmotes {
            let item = EmotePickerItem(emote)
            index.twitchGlobal.append(item)
            if Self.isClassicSmiley(emote.name) {
                index.twitchClassic.append(item)
            } else {
                index.twitchModern.append(item)
            }
        }
        return index
    }

    /// Twitch's legacy smiley emotes are named with symbols (":)", "<3",
    /// "O_o", "R)"); every modern emote name is plain letters and digits.
    private static func isClassicSmiley(_ name: String) -> Bool {
        name.contains { !$0.isLetter && !$0.isNumber }
    }

    // MARK: - Search

    /// Looks through every emote list at once, whatever tab is selected, so
    /// "Kappa" is found without knowing which tab it lives in. The lists are
    /// already in display order, so filtering keeps it.
    func search(in index: EmotePickerIndex) -> EmotePickerSearchResults {
        let needle = trimmedQuery.lowercased()
        guard !needle.isEmpty else { return EmotePickerSearchResults() }
        func hits(_ items: [EmotePickerItem]) -> [EmotePickerItem] {
            items.filter { $0.lowerName.contains(needle) }
        }
        return EmotePickerSearchResults(
            channel: hits(index.channel),
            subscriptions: index.subscriptions.compactMap { group in
                let found = hits(group.items)
                return found.isEmpty ? nil : EmotePickerSubscriptionGroup(id: group.id, ownerName: group.ownerName, items: found)
            },
            twitchGlobal: hits(index.twitchGlobal),
            thirdParty: hits(index.thirdPartyGlobal)
        )
    }

    /// Return picks the first match, like a quick-insert: the channel's
    /// emotes first, then subs, Twitch's, and the global third-party ones.
    func firstMatch(in index: EmotePickerIndex) -> EmoteInfo? {
        guard isSearching else { return nil }
        let needle = trimmedQuery.lowercased()
        func first(_ items: [EmotePickerItem]) -> EmoteInfo? {
            items.first { $0.lowerName.contains(needle) }?.emote
        }
        if let found = first(index.channel) { return found }
        for group in index.subscriptions {
            if let found = first(group.items) { return found }
        }
        if let found = first(index.twitchGlobal) { return found }
        return first(index.thirdPartyGlobal)
    }
}
