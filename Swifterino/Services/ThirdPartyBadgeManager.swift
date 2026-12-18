import Foundation
import Observation

/// One chat badge, from any provider: FrankerFaceZ and BetterTTV (parsed into
/// catalogs below), Twitch and 7TV (wrapped by the user card). `nonisolated`
/// (like `EmoteInfo`): catalogs are parsed on background threads, and the
/// module's default isolation is the main actor.
nonisolated struct ChatBadge: Identifiable, Hashable, Sendable {
    /// Unique across providers, e.g. "ffz:3".
    let id: String
    let title: String
    let imageURL: URL
    /// "#RRGGBB" FFZ draws behind its badge art (the art itself is white).
    /// `nil` for every other provider, whose badges are complete images.
    let backgroundHex: String?
    /// 7TV badges can be animated and go through the shared animation clock.
    var isAnimated = false
}

/// Everything one provider publishes: its distinct badges, and which of them
/// each Twitch user ID has. Users point at a badge by position so the few
/// thousand supporters of one badge share a single copy of it.
nonisolated struct BadgeCatalog: Sendable {
    var badges: [ChatBadge] = []
    var badgeIndexesByUser: [String: [Int]] = [:]

    var isEmpty: Bool { badgeIndexesByUser.isEmpty }

    /// Empty (without allocating) for the vast majority of chatters.
    func badges(forUserID userID: String) -> [ChatBadge] {
        guard let indexes = badgeIndexesByUser[userID] else { return [] }
        return indexes.map { badges[$0] }
    }
}

/// FrankerFaceZ and BetterTTV badges, looked up by a chatter's Twitch user
/// ID (the IRC `user-id` tag).
///
/// Each provider's whole catalog is downloaded once and kept in memory, so
/// drawing a message is a dictionary lookup — unlike 7TV cosmetics, nothing
/// is requested per chatter. A provider that fails to answer is retried in
/// the background with a growing delay; one switched off in Settings ▸
/// Appearance is neither fetched nor kept.
@Observable
final class ThirdPartyBadgeManager {
    private(set) var ffz = BadgeCatalog() {
        didSet { NotificationCenter.default.post(name: .chatRenderInvalidated, object: nil) }
    }
    private(set) var bttv = BadgeCatalog() {
        didSet { NotificationCenter.default.post(name: .chatRenderInvalidated, object: nil) }
    }

    private nonisolated enum Provider: Hashable {
        case ffz, bttv
    }

    @ObservationIgnored private var loaded: Set<Provider> = []
    /// Bumped by every (re)load and by switching a provider off; a load that
    /// was superseded stops applying results and stops retrying.
    @ObservationIgnored private var generations: [Provider: Int] = [:]
    @ObservationIgnored private var tasks: [Provider: Task<Void, Never>] = [:]

    /// FFZ badges, then BTTV badges.
    func badges(forUserID userID: String?) -> [ChatBadge] {
        guard let userID, !userID.isEmpty else { return [] }
        let fromFFZ = ffz.badges(forUserID: userID)
        let fromBTTV = bttv.badges(forUserID: userID)
        if fromBTTV.isEmpty { return fromFFZ }
        if fromFFZ.isEmpty { return fromBTTV }
        return fromFFZ + fromBTTV
    }

    /// Brings the catalogs in line with the settings: a provider that is on
    /// and not loaded yet starts loading, one that is off is dropped.
    /// Cheap to call whenever a setting changes.
    func sync() {
        let settings = AppSettings.shared
        sync(.ffz, enabled: settings.showFFZBadges)
        sync(.bttv, enabled: settings.showBTTVBadges)
    }

    /// Fetches the enabled catalogs again ("Reload Emotes"). The old catalog
    /// stays on screen until the new one arrives.
    func reload() {
        let settings = AppSettings.shared
        if settings.showFFZBadges { load(.ffz) }
        if settings.showBTTVBadges { load(.bttv) }
    }

    private func sync(_ provider: Provider, enabled: Bool) {
        if enabled {
            guard !loaded.contains(provider), tasks[provider] == nil else { return }
            load(provider)
        } else {
            generations[provider, default: 0] += 1   // supersedes an in-flight load
            tasks[provider]?.cancel()
            tasks[provider] = nil
            loaded.remove(provider)
            switch provider {
            case .ffz: if !ffz.isEmpty { ffz = BadgeCatalog() }
            case .bttv: if !bttv.isEmpty { bttv = BadgeCatalog() }
            }
        }
    }

    private func load(_ provider: Provider) {
        let generation = (generations[provider] ?? 0) + 1
        generations[provider] = generation
        tasks[provider]?.cancel()
        tasks[provider] = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                let catalog: BadgeCatalog?
                switch provider {
                case .ffz: catalog = await EmoteProviders.ffzBadgeCatalog()
                case .bttv: catalog = await EmoteProviders.bttvBadgeCatalog()
                }
                guard let self, self.generations[provider] == generation else { return }
                if let catalog {
                    switch provider {
                    case .ffz: self.ffz = catalog
                    case .bttv: self.bttv = catalog
                    }
                    self.loaded.insert(provider)
                    self.tasks[provider] = nil
                    return
                }
                attempt += 1
                try? await Task.sleep(for: .seconds(EmoteManager.retryDelay(attempt: attempt)))
            }
        }
    }
}
