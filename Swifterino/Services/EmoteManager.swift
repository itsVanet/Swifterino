import Foundation
import Observation
import SwiftUI

/// Fetches and merges third-party emote sets (7TV, BTTV, FFZ) so chat text
/// can be matched word-by-word against known emote names.
///
/// Native Twitch emotes don't go through here — they arrive with exact index
/// ranges in the IRC `emotes` tag and are turned into `EmoteInfo` directly
/// via `EmoteInfo.twitchNative(id:)`.
///
/// Loading rules (the old version broke all of them):
/// - Each provider is fetched, parsed and applied on its own, so a slow or
///   failing provider never delays or wipes another one's emotes.
/// - "The request failed" is not "this provider has no emotes". A failed
///   provider keeps whatever it had before, is not marked as loaded, and is
///   retried in the background with a growing delay until it succeeds.
///   Only a definite "not found" (HTTP 404) means "no emotes".
@Observable
final class EmoteManager {
    /// Bumped whenever any emote list below changes. Lets a consumer cache
    /// something derived from the lists (the input bar's completion index)
    /// and rebuild it only when they actually moved.
    private(set) var emoteRevision: UInt64 = 0

    private(set) var globalEmotesByName: [String: EmoteInfo] = [:] {
        didSet {
            emoteRevision &+= 1
            NotificationCenter.default.post(name: .chatRenderInvalidated, object: nil)
        }
    }
    private(set) var channelEmotesByName: [String: [String: EmoteInfo]] = [:] {
        didSet {
            emoteRevision &+= 1
            NotificationCenter.default.post(name: .chatRenderInvalidated, object: nil)
        }
    }

    /// Per-provider results the merged dictionaries above are built from.
    @ObservationIgnored private var globalByProvider: [EmoteSource: [EmoteInfo]] = [:]
    @ObservationIgnored private var channelByProvider: [String: [EmoteSource: [EmoteInfo]]] = [:]

    @ObservationIgnored private var didLoadGlobal = false
    @ObservationIgnored private var isLoadingGlobal = false
    /// Bumped by every (re)load; a pass that was superseded stops applying
    /// results and stops retrying.
    @ObservationIgnored private var globalGeneration = 0
    @ObservationIgnored private var globalRetryTask: Task<Void, Never>?

    @ObservationIgnored private var loadedChannels: Set<String> = []
    @ObservationIgnored private var loadingChannels: Set<String> = []
    @ObservationIgnored private var channelGeneration: [String: Int] = [:]
    @ObservationIgnored private var channelRetryTasks: [String: Task<Void, Never>] = [:]

    // Live 7TV updates (EventAPI subscription). Each channel's
    // 7TV emote set is watched while the channel is open, so emotes the
    // streamer adds, removes or renames show up without "Reload Emotes".
    @ObservationIgnored private var sevenTVSetIDByLogin: [String: String] = [:]
    @ObservationIgnored private var sevenTVUserIDByLogin: [String: String] = [:]
    @ObservationIgnored private let liveClient = SevenTVEventClient()

    init() {
        liveClient.onChanges = { [weak self] setID, changes in
            self?.applyLiveChanges(setID: setID, changes: changes)
        }
        liveClient.onResync = { [weak self] in
            self?.resyncSevenTVChannels()
        }
    }

    /// Twitch's official global emotes (Helix), for the picker's Global tab.
    private(set) var twitchGlobalEmotes: [EmoteInfo] = [] {
        didSet { emoteRevision &+= 1 }
    }
    /// Emotes from the channels the user is subscribed to, grouped by
    /// channel, for the picker's Subs tab.
    private(set) var subscriptionEmoteGroups: [SubscriptionEmoteGroup] = [] {
        didSet { emoteRevision &+= 1 }
    }
    private(set) var didLoadSubscriptionEmotes = false
    private var isLoadingTwitchEmotes = false

    struct SubscriptionEmoteGroup: Identifiable {
        let id: String          // the channel's numeric user ID
        let ownerName: String?
        let emotes: [EmoteInfo]
    }

    /// Fetches the Helix emote lists the picker shows. Each list is loaded
    /// once; a failed fetch is retried the next time the picker opens.
    func loadTwitchEmotesIfNeeded(client: HelixClient, userID: String?) async {
        guard !isLoadingTwitchEmotes else { return }
        isLoadingTwitchEmotes = true
        defer { isLoadingTwitchEmotes = false }

        if twitchGlobalEmotes.isEmpty, let emotes = try? await client.getGlobalChatEmotes() {
            twitchGlobalEmotes = emotes
                .map { EmoteInfo.twitchNative(id: $0.id, name: $0.name) }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }

        guard !didLoadSubscriptionEmotes, let userID,
              let all = try? await client.getUserEmotes(userID: userID) else { return }
        let subs = all.filter { $0.type == "subscriptions" }
        let byOwner = Dictionary(grouping: subs, by: { $0.ownerID ?? "" })
        let names = (try? await client.getDisplayNames(userIDs: byOwner.keys.filter { !$0.isEmpty })) ?? [:]
        subscriptionEmoteGroups = byOwner
            .map { ownerID, emotes in
                SubscriptionEmoteGroup(
                    id: ownerID,
                    ownerName: names[ownerID],
                    emotes: emotes
                        .map { EmoteInfo.twitchNative(id: $0.id, name: $0.name) }
                        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                )
            }
            .sorted { ($0.ownerName ?? "").localizedCaseInsensitiveCompare($1.ownerName ?? "") == .orderedAscending }
        didLoadSubscriptionEmotes = true
    }

    func lookup(word: String, inChannel channel: String) -> EmoteInfo? {
        channelEmotesByName[channel]?[word] ?? globalEmotesByName[word]
    }

    // MARK: - Global sets

    func loadGlobalEmotesIfNeeded() async {
        guard !didLoadGlobal, !isLoadingGlobal, globalRetryTask == nil else { return }
        await reloadGlobalEmotes()
    }

    /// Forces a fresh fetch of the shared global 7TV/BTTV/FFZ set,
    /// bypassing the `didLoadGlobal` guard `loadGlobalEmotesIfNeeded` uses.
    /// Used by the chat header's "Reload Emotes" context-menu action, and
    /// by `loadGlobalEmotesIfNeeded` itself for the ordinary first load.
    /// Returns whether every enabled provider answered; providers that
    /// didn't are retried in the background.
    @discardableResult
    func reloadGlobalEmotes() async -> Bool {
        globalGeneration += 1
        let generation = globalGeneration
        globalRetryTask?.cancel()
        globalRetryTask = nil
        didLoadGlobal = false
        isLoadingGlobal = true
        defer { if generation == globalGeneration { isLoadingGlobal = false } }

        // Providers switched off in Settings ▸ Chat are not fetched at all,
        // and whatever they contributed earlier goes away.
        let enabled = Self.enabledProviders()
        let enabledSources = Self.sources(enabled)
        globalByProvider = globalByProvider.filter { enabledSources.contains($0.key) }
        rebuildGlobal()

        async let sevenTV = enabled.sevenTV ? loadGlobal(.sevenTV, generation: generation) : true
        async let bttv = enabled.bttv ? loadGlobal(.bttv, generation: generation) : true
        async let ffz = enabled.ffz ? loadGlobal(.ffz, generation: generation) : true

        var failed: [EmoteSource] = []
        if !(await sevenTV) { failed.append(.sevenTV) }
        if !(await bttv) { failed.append(.bttv) }
        if !(await ffz) { failed.append(.ffz) }

        guard generation == globalGeneration else { return false }
        if failed.isEmpty {
            didLoadGlobal = true
            return true
        }
        scheduleGlobalRetry(failed, generation: generation, attempt: 1)
        return false
    }

    /// True when the provider answered (or this pass was superseded), false
    /// when it needs another try.
    private func loadGlobal(_ source: EmoteSource, generation: Int) async -> Bool {
        // Nothing yet for this provider: show its last answer from disk (7-day
        // TTL) at once. It also stays as the fallback when the request below
        // fails, which is still reported as a failure so it gets retried.
        if globalByProvider[source] == nil, let cached = await EmoteProviders.cachedGlobal(source),
           generation == globalGeneration, globalByProvider[source] == nil {
            globalByProvider[source] = cached
            rebuildGlobal()
        }
        let result = await EmoteProviders.global(source)
        guard generation == globalGeneration else { return true }
        guard let emotes = result else { return false }
        globalByProvider[source] = emotes
        rebuildGlobal()
        return true
    }

    private func scheduleGlobalRetry(_ failed: [EmoteSource], generation: Int, attempt: Int) {
        globalRetryTask?.cancel()
        globalRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.retryDelay(attempt: attempt)))
            guard !Task.isCancelled, let self, generation == self.globalGeneration else { return }
            var stillFailing: [EmoteSource] = []
            for source in failed {
                if !(await self.loadGlobal(source, generation: generation)) { stillFailing.append(source) }
            }
            guard generation == self.globalGeneration else { return }
            if stillFailing.isEmpty {
                self.didLoadGlobal = true
                self.globalRetryTask = nil
            } else {
                self.scheduleGlobalRetry(stillFailing, generation: generation, attempt: attempt + 1)
            }
        }
    }

    private func rebuildGlobal() {
        globalEmotesByName = Self.merge(globalByProvider)
    }

    // MARK: - Channel sets

    func loadChannelEmotes(channelLogin: String, twitchUserID: String) async {
        guard !loadedChannels.contains(channelLogin),
              !loadingChannels.contains(channelLogin),
              channelRetryTasks[channelLogin] == nil else { return }
        await reloadChannelEmotes(channelLogin: channelLogin, twitchUserID: twitchUserID)
    }

    /// Forces a fresh fetch of one channel's 7TV/BTTV/FFZ set, bypassing
    /// the "already loaded" guard `loadChannelEmotes` uses. Returns whether
    /// every enabled provider answered; providers that didn't are retried in
    /// the background.
    @discardableResult
    func reloadChannelEmotes(channelLogin: String, twitchUserID: String) async -> Bool {
        let generation = (channelGeneration[channelLogin] ?? 0) + 1
        channelGeneration[channelLogin] = generation
        channelRetryTasks[channelLogin]?.cancel()
        channelRetryTasks[channelLogin] = nil
        loadedChannels.remove(channelLogin)
        loadingChannels.insert(channelLogin)
        defer { if channelGeneration[channelLogin] == generation { loadingChannels.remove(channelLogin) } }

        let enabled = Self.enabledProviders()
        let enabledSources = Self.sources(enabled)
        if let existing = channelByProvider[channelLogin] {
            channelByProvider[channelLogin] = existing.filter { enabledSources.contains($0.key) }
            rebuildChannel(channelLogin)
        }
        if !enabled.sevenTV {
            sevenTVSetIDByLogin[channelLogin] = nil
            syncLiveSubscriptions()
        }

        async let sevenTV = enabled.sevenTV
            ? loadChannel(.sevenTV, login: channelLogin, userID: twitchUserID, generation: generation) : true
        async let bttv = enabled.bttv
            ? loadChannel(.bttv, login: channelLogin, userID: twitchUserID, generation: generation) : true
        async let ffz = enabled.ffz
            ? loadChannel(.ffz, login: channelLogin, userID: twitchUserID, generation: generation) : true

        var failed: [EmoteSource] = []
        if !(await sevenTV) { failed.append(.sevenTV) }
        if !(await bttv) { failed.append(.bttv) }
        if !(await ffz) { failed.append(.ffz) }

        guard generation == channelGeneration[channelLogin] else { return false }
        if failed.isEmpty {
            loadedChannels.insert(channelLogin)
            return true
        }
        scheduleChannelRetry(failed, login: channelLogin, userID: twitchUserID, generation: generation, attempt: 1)
        return false
    }

    private func loadChannel(_ source: EmoteSource, login: String, userID: String, generation: Int) async -> Bool {
        // Same cached-first rule as `loadGlobal`.
        if channelByProvider[login]?[source] == nil,
           let cached = await EmoteProviders.cachedChannel(source, userID: userID),
           generation == channelGeneration[login], channelByProvider[login]?[source] == nil {
            applyChannel(cached, source: source, login: login, userID: userID)
        }
        let result = await EmoteProviders.channel(source, login: login, userID: userID)
        guard generation == channelGeneration[login] else { return true }
        guard let result else { return false }
        applyChannel(result, source: source, login: login, userID: userID)
        return true
    }

    private func applyChannel(_ result: EmoteProviders.ChannelResult, source: EmoteSource, login: String, userID: String) {
        channelByProvider[login, default: [:]][source] = result.emotes
        rebuildChannel(login)
        if source == .sevenTV {
            // `nil` (the streamer has no 7TV set) also ends an old subscription.
            sevenTVUserIDByLogin[login] = userID
            sevenTVSetIDByLogin[login] = result.sevenTVSetID
            syncLiveSubscriptions()
        }
    }

    private func scheduleChannelRetry(_ failed: [EmoteSource], login: String, userID: String, generation: Int, attempt: Int) {
        channelRetryTasks[login]?.cancel()
        channelRetryTasks[login] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.retryDelay(attempt: attempt)))
            guard !Task.isCancelled, let self, generation == self.channelGeneration[login] else { return }
            var stillFailing: [EmoteSource] = []
            for source in failed {
                if !(await self.loadChannel(source, login: login, userID: userID, generation: generation)) {
                    stillFailing.append(source)
                }
            }
            guard generation == self.channelGeneration[login] else { return }
            if stillFailing.isEmpty {
                self.loadedChannels.insert(login)
                self.channelRetryTasks[login] = nil
            } else {
                self.scheduleChannelRetry(stillFailing, login: login, userID: userID, generation: generation, attempt: attempt + 1)
            }
        }
    }

    private func rebuildChannel(_ login: String) {
        channelEmotesByName[login] = Self.merge(channelByProvider[login] ?? [:])
    }

    // MARK: - Live 7TV updates

    private func syncLiveSubscriptions() {
        liveClient.setWantedSets(Set(sevenTVSetIDByLogin.values))
    }

    /// Applies one `emote_set.update` to every open channel using that set.
    private func applyLiveChanges(setID: String, changes: EmoteProviders.SevenTVSetChanges) {
        for login in sevenTVSetIDByLogin.filter({ $0.value == setID }).map(\.key) {
            var emotes = channelByProvider[login]?[.sevenTV] ?? []

            for removal in changes.removed {
                emotes.removeAll { $0.id == removal.id && $0.name == removal.name }
            }
            for rename in changes.renamed {
                guard let index = emotes.firstIndex(where: { $0.id == rename.id && $0.name == rename.oldName }) else { continue }
                let old = emotes[index]
                emotes[index] = EmoteInfo(
                    id: old.id, name: rename.newName, imageURL: old.imageURL, source: old.source,
                    pixelWidth: old.pixelWidth, pixelHeight: old.pixelHeight,
                    frameCount: old.frameCount, fileSize: old.fileSize,
                    isZeroWidth: rename.zeroWidth ?? old.isZeroWidth
                )
            }
            for added in changes.added {
                emotes.removeAll { $0.name == added.name }
                emotes.append(added)
            }

            channelByProvider[login, default: [:]][.sevenTV] = emotes
            rebuildChannel(login)
        }
    }

    /// After the stream reconnected, changes made while it was down were
    /// missed, so fetch the sets again (without touching retry state).
    private func resyncSevenTVChannels() {
        for (login, userID) in sevenTVUserIDByLogin where sevenTVSetIDByLogin[login] != nil {
            let generation = channelGeneration[login] ?? 0
            Task { [weak self] in
                _ = await self?.loadChannel(.sevenTV, login: login, userID: userID, generation: generation)
            }
        }
    }

    /// Called when a channel is closed: stops watching its set and drops
    /// everything loaded for it, so opening it again starts clean.
    func forgetChannel(_ login: String) {
        channelGeneration[login] = (channelGeneration[login] ?? 0) + 1   // supersedes in-flight loads
        channelRetryTasks[login]?.cancel()
        channelRetryTasks[login] = nil
        loadedChannels.remove(login)
        loadingChannels.remove(login)
        channelByProvider[login] = nil
        channelEmotesByName[login] = nil
        sevenTVSetIDByLogin[login] = nil
        sevenTVUserIDByLogin[login] = nil
        syncLiveSubscriptions()
    }

    // MARK: - Shared helpers

    private static func enabledProviders() -> (sevenTV: Bool, bttv: Bool, ffz: Bool) {
        let settings = AppSettings.shared
        return (settings.useSevenTV, settings.useBTTV, settings.useFFZ)
    }

    private static func sources(_ enabled: (sevenTV: Bool, bttv: Bool, ffz: Bool)) -> Set<EmoteSource> {
        var sources: Set<EmoteSource> = []
        if enabled.sevenTV { sources.insert(.sevenTV) }
        if enabled.bttv { sources.insert(.bttv) }
        if enabled.ffz { sources.insert(.ffz) }
        return sources
    }

    /// Alias collision priority: Twitch (matched by IRC position, so it never
    /// reaches this table) → 7TV → BTTV → FFZ. Applied lowest first, so the
    /// provider written last wins a clash.
    private static func merge(_ byProvider: [EmoteSource: [EmoteInfo]]) -> [String: EmoteInfo] {
        var merged: [String: EmoteInfo] = [:]
        for source in [EmoteSource.ffz, .bttv, .sevenTV] {
            for emote in byProvider[source] ?? [] { merged[emote.name] = emote }
        }
        return merged
    }

    /// 10 s, 20 s, 40 s … capped at 5 minutes.
    static func retryDelay(attempt: Int) -> Double {
        min(300, 10 * pow(2, Double(max(0, attempt - 1))))
    }
}
