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

    /// The tab, the search text and the indexed emote lists (see
    /// `EmotePickerViewModel`).
    @State private var viewModel: EmotePickerViewModel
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
        _viewModel = State(initialValue: EmotePickerViewModel(emoteManager: emoteManager, isWhisper: isWhisper))
    }

    private var tab: EmotePickerTab { viewModel.tab }
    private var isSearching: Bool { viewModel.isSearching }
    private var availableTabs: [EmotePickerTab] { EmotePickerViewModel.availableTabs(isWhisper: isWhisper) }

    private let columns = [GridItem(.adaptive(minimum: 36, maximum: 36), spacing: 6)]

    var body: some View {
        // Sorted and keyed once per change of the emote sets, not per evaluation.
        let index = viewModel.index(channelID: channelID, isWhisper: isWhisper)
        VStack(spacing: 0) {
            tabBar
            if tab != .emoji { searchBar(index) }

            Divider()

            ScrollView {
                if isSearching {
                    searchResults(index)
                } else {
                    switch tab {
                    case .channel:
                        if index.channel.isEmpty {
                            emptyState("No channel emotes found yet.")
                        } else {
                            emoteGrid(index.channel)
                        }
                    case .subs:
                        subsContent(index)
                    case .global:
                        globalContent(index)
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

    /// Looks through every emote list at once, whatever tab is selected, so
    /// "Kappa" is found without knowing which tab it lives in.
    @ViewBuilder
    private func searchResults(_ index: EmotePickerIndex) -> some View {
        let results = viewModel.search(in: index)
        if results.isEmpty {
            emptyState("No emotes match “\(viewModel.trimmedQuery)”.")
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !results.channel.isEmpty {
                    sectionHeader("Channel")
                    emoteGrid(results.channel)
                }
                ForEach(results.subscriptions) { group in
                    sectionHeader(group.ownerName.map { "Subs · \($0)" } ?? "Subs")
                    emoteGrid(group.items)
                }
                if !results.twitchGlobal.isEmpty || !results.thirdParty.isEmpty {
                    sectionHeader("Global")
                    emoteGrid(results.twitchGlobal + results.thirdParty)
                }
            }
        }
    }

    private func searchBar(_ index: EmotePickerIndex) -> some View {
        @Bindable var viewModel = viewModel
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search emotes", text: $viewModel.query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit {
                    // Return picks the first match, like a quick-insert.
                    if let first = viewModel.firstMatch(in: index) { onPick(first.name) }
                }
            if !viewModel.query.isEmpty {
                Button {
                    viewModel.query = ""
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

    @Namespace private var tabNamespace

    /// A compact Liquid Glass capsule that hugs its labels, with the selected
    /// one marked by a sliding lighter capsule (Telegram-style).
    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(availableTabs) { item in
                Button {
                    withAnimation(.snappy(duration: 0.22)) { viewModel.tab = item }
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

    private func subsContent(_ index: EmotePickerIndex) -> some View {
        Group {
            if !emoteManager.didLoadSubscriptionEmotes {
                emptyState("Loading subscriber emotes…")
            } else if index.subscriptions.isEmpty {
                emptyState("No subscriber emotes found.")
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(index.subscriptions) { group in
                        if let name = group.ownerName {
                            sectionHeader(name)
                        }
                        emoteGrid(group.items)
                    }
                }
            }
        }
    }

    /// Twitch's official emotes, plus the 7TV/BTTV/FFZ globals in regular
    /// chats (a whisper only carries Twitch emotes).
    private func globalContent(_ index: EmotePickerIndex) -> some View {
        Group {
            if index.twitchGlobal.isEmpty && index.thirdPartyGlobal.isEmpty {
                emptyState("Loading global emotes…")
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // The old ":)" / "<3" smileys are tiny low-res robot faces
                    // that would otherwise lead the list; keep them last.
                    if !isWhisper { sectionHeader("Twitch") }
                    emoteGrid(index.twitchModern)
                    if !index.twitchClassic.isEmpty {
                        sectionHeader("Classic smileys")
                        emoteGrid(index.twitchClassic)
                    }
                    if !index.thirdPartyGlobal.isEmpty {
                        sectionHeader("7TV · BTTV · FFZ")
                        emoteGrid(index.thirdPartyGlobal)
                    }
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.top, 8)
    }

    private func emoteGrid(_ items: [EmotePickerItem]) -> some View {
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(items) { item in
                Button {
                    onPick(item.emote.name)
                } label: {
                    EmoteThumbnail(url: item.emote.pickerImageURL)
                }
                .buttonStyle(.plain)
                .help(item.emote.name)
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
