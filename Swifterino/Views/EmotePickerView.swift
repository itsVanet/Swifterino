import SwiftUI
import AppKit

/// The popover shown from `ChatInputView`'s emote/emoji button. Combines the
/// channel's own 7TV/BTTV/FFZ emotes, the global sets from those same three
/// providers, and standard Unicode emoji, plus Twitch's official global
/// emotes and a Subs tab with the
/// emotes of every channel the user is subscribed to (Helix "Get User
/// Emotes"). In a whisper conversation only Subs, Global (Twitch's official
/// emotes only) and Emoji are shown.
struct EmotePickerView: View {
    var emoteManager: EmoteManager
    let channelID: String
    let isWhisper: Bool
    /// Fetches the Twitch emote lists the picker needs, when it opens.
    var loadTwitchEmotes: () async -> Void
    /// Called with the text to insert into the draft — an emote's name
    /// (typed as-is so Twitch/third-party lookup matches it later) or a
    /// literal emoji character.
    var onPick: (String) -> Void

    @State private var tab: Tab
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    init(
        emoteManager: EmoteManager,
        channelID: String,
        isWhisper: Bool,
        loadTwitchEmotes: @escaping () async -> Void,
        onPick: @escaping (String) -> Void
    ) {
        self.emoteManager = emoteManager
        self.channelID = channelID
        self.isWhisper = isWhisper
        self.loadTwitchEmotes = loadTwitchEmotes
        self.onPick = onPick
        _tab = State(initialValue: isWhisper ? .subs : .channel)
    }

    private var availableTabs: [Tab] {
        isWhisper ? [.subs, .global, .emoji] : [.channel, .subs, .global, .emoji]
    }

    private enum Tab: String, CaseIterable, Identifiable {
        case channel = "Channel"
        case subs = "Subs"
        case global = "Global"
        case emoji = "Emoji"
        var id: String { rawValue }
    }

    private let columns = [GridItem(.adaptive(minimum: 36, maximum: 36), spacing: 6)]

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            if tab != .emoji { searchBar }

            Divider()

            ScrollView {
                if isSearching {
                    searchResults
                } else {
                    switch tab {
                    case .channel:
                        let emotes = (emoteManager.channelEmotesByName[channelID] ?? [:]).values
                            .sorted { $0.name < $1.name }
                        if emotes.isEmpty {
                            emptyState("No channel emotes found yet.")
                        } else {
                            emoteGrid(emotes)
                        }
                    case .subs:
                        subsContent
                    case .global:
                        globalContent
                    case .emoji:
                        emojiGrid
                    }
                }
            }
        }
        .frame(width: 272, height: 320)
        .task { await loadTwitchEmotes() }
        .onAppear { searchFocused = true }
        .onDisappear { EmoteImageCache.shared.releasePickerImages() }
    }

    // MARK: Search

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }
    /// The Emoji tab is Unicode characters with no names to search.
    private var isSearching: Bool { tab != .emoji && !trimmedQuery.isEmpty }

    private func matches(_ emote: EmoteInfo) -> Bool {
        emote.name.localizedCaseInsensitiveContains(trimmedQuery)
    }

    /// Looks through every emote list at once, whatever tab is selected, so
    /// "Kappa" is found without knowing which tab it lives in.
    @ViewBuilder
    private var searchResults: some View {
        let channel = isWhisper ? [] : (emoteManager.channelEmotesByName[channelID] ?? [:]).values
            .filter(matches).sorted { $0.name < $1.name }
        let subs = emoteManager.subscriptionEmoteGroups.compactMap { group -> (SubscriptionGroupResult)? in
            let found = group.emotes.filter(matches)
            return found.isEmpty ? nil : SubscriptionGroupResult(id: group.id, ownerName: group.ownerName, emotes: found)
        }
        let twitchGlobal = emoteManager.twitchGlobalEmotes.filter(matches)
        let thirdParty = isWhisper ? [] : emoteManager.globalEmotesByName.values.filter(matches).sorted { $0.name < $1.name }

        if channel.isEmpty && subs.isEmpty && twitchGlobal.isEmpty && thirdParty.isEmpty {
            emptyState("No emotes match “\(trimmedQuery)”.")
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !channel.isEmpty {
                    sectionHeader("Channel")
                    emoteGrid(channel)
                }
                ForEach(subs) { group in
                    sectionHeader(group.ownerName.map { "Subs · \($0)" } ?? "Subs")
                    emoteGrid(group.emotes)
                }
                if !twitchGlobal.isEmpty || !thirdParty.isEmpty {
                    sectionHeader("Global")
                    emoteGrid(twitchGlobal + thirdParty)
                }
            }
        }
    }

    private struct SubscriptionGroupResult: Identifiable {
        let id: String
        let ownerName: String?
        let emotes: [EmoteInfo]
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search emotes", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit {
                    // Return picks the first match, like a quick-insert.
                    if let first = firstMatch { onPick(first.name) }
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    private var firstMatch: EmoteInfo? {
        guard isSearching else { return nil }
        if !isWhisper,
           let found = (emoteManager.channelEmotesByName[channelID] ?? [:]).values.filter(matches).min(by: { $0.name < $1.name }) {
            return found
        }
        if let found = emoteManager.subscriptionEmoteGroups.lazy.flatMap(\.emotes).first(where: matches) { return found }
        if let found = emoteManager.twitchGlobalEmotes.first(where: matches) { return found }
        guard !isWhisper else { return nil }
        return emoteManager.globalEmotesByName.values.filter(matches).min(by: { $0.name < $1.name })
    }

    @Namespace private var tabNamespace

    /// A compact Liquid Glass capsule that hugs its labels, with the selected
    /// one marked by a sliding lighter capsule (Telegram-style).
    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(availableTabs) { item in
                Button {
                    withAnimation(.snappy(duration: 0.22)) { tab = item }
                } label: {
                    Text(item.rawValue)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(tab == item ? Color.primary : Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background {
                            if tab == item {
                                Capsule()
                                    .fill(Color.primary.opacity(0.14))
                                    .matchedGeometryEffect(id: "selectedTab", in: tabNamespace)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
        .frame(maxWidth: .infinity)
        .padding(8)
    }

    private var subsContent: some View {
        Group {
            if !emoteManager.didLoadSubscriptionEmotes {
                emptyState("Loading subscriber emotes…")
            } else if emoteManager.subscriptionEmoteGroups.isEmpty {
                emptyState("No subscriber emotes found.")
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(emoteManager.subscriptionEmoteGroups) { group in
                        if let name = group.ownerName {
                            sectionHeader(name)
                        }
                        emoteGrid(group.emotes)
                    }
                }
            }
        }
    }

    /// Twitch's official emotes, plus the 7TV/BTTV/FFZ globals in regular
    /// chats (a whisper only carries Twitch emotes).
    private var globalContent: some View {
        let thirdParty = isWhisper ? [] : emoteManager.globalEmotesByName.values.sorted { $0.name < $1.name }
        return Group {
            if emoteManager.twitchGlobalEmotes.isEmpty && thirdParty.isEmpty {
                emptyState("Loading global emotes…")
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // The old ":)" / "<3" smileys are tiny low-res robot faces
                    // that would otherwise lead the list; keep them last.
                    let modern = emoteManager.twitchGlobalEmotes.filter { !Self.isClassicSmiley($0.name) }
                    let classic = emoteManager.twitchGlobalEmotes.filter { Self.isClassicSmiley($0.name) }
                    if !isWhisper { sectionHeader("Twitch") }
                    emoteGrid(modern)
                    if !classic.isEmpty {
                        sectionHeader("Classic smileys")
                        emoteGrid(classic)
                    }
                    if !thirdParty.isEmpty {
                        sectionHeader("7TV · BTTV · FFZ")
                        emoteGrid(thirdParty)
                    }
                }
            }
        }
    }

    /// Twitch's legacy smiley emotes are named with symbols (":)", "<3",
    /// "O_o", "R)"); every modern emote name is plain letters and digits.
    private static func isClassicSmiley(_ name: String) -> Bool {
        name.contains { !$0.isLetter && !$0.isNumber }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 8)
    }

    private func emoteGrid(_ emotes: [EmoteInfo]) -> some View {
        LazyVGrid(columns: columns, spacing: 6) {
            // `listKey`, not `id`: 7TV lets one emote sit in a set under
            // several names, so the same `id` can appear more than once.
            ForEach(emotes, id: \.listKey) { emote in
                Button {
                    onPick(emote.name)
                } label: {
                    EmoteThumbnail(url: emote.pickerImageURL)
                }
                .buttonStyle(.plain)
                .help(emote.name)
            }
        }
        .padding(8)
    }

    private var emojiGrid: some View {
        VStack(spacing: 4) {
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(Self.commonEmoji, id: \.self) { emoji in
                    Button {
                        onPick(emoji)
                    } label: {
                        Text(emoji).font(.system(size: 20))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)

            Divider()

            // The full macOS Emoji & Symbols viewer — covers everything the
            // curated grid above doesn't, without reimplementing it.
            Button {
                NSApp.orderFrontCharacterPalette(nil)
            } label: {
                Label("Open all emoji…", systemImage: "face.smiling")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
    }

    private func emptyState(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 200)
    }

    private static let commonEmoji = [
        "😀", "😂", "😅", "😊", "😍", "🤔", "😎", "😢", "😡", "😱",
        "👍", "👎", "👏", "🙏", "💪", "🔥", "💯", "🎉", "❤️", "💀",
        "😴", "🤯", "🥳", "😭", "🤡", "👀", "✅", "❌", "⭐️", "🚀"
    ]
}

/// Observes its own `EmoteAsset` (an `@Observable`), so it redraws by itself
/// once the image finishes downloading.
///
/// A lazy grid keeps every cell it has ever built, so a cell must not keep its
/// image once it scrolls out of view: scrolling the whole picker would
/// otherwise pin every emote's bitmap for as long as the picker is open,
/// whatever the cache evicts. An off-screen cell draws nothing and holds no
/// asset; scrolling back shows the cached image again (or reloads it from the
/// disk cache).
private struct EmoteThumbnail: View {
    let url: URL
    @State private var isOnScreen = false

    var body: some View {
        Group {
            if isOnScreen {
                let asset = EmoteImageCache.shared.asset(for: url)
                if let nsImage = asset.image {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView()
                        .controlSize(.mini)
                }
            } else {
                Color.clear
            }
        }
        .frame(width: 32, height: 32)
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
        .task(id: isOnScreen) {
            guard isOnScreen else { return }
            await EmoteImageCache.shared.hold(EmoteImageCache.shared.asset(for: url), animated: false, shortLived: true)
        }
    }
}
