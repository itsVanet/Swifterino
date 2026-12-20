import Foundation

/// What a user card lists about a chatter: their messages in the chat the card
/// was opened from, and their badges gathered from every chat the app joined.
///
/// Both come from scanning message buffers for the chatter's username. The
/// scan is remembered per channel and, when messages arrive, only the new
/// ones are looked at, instead of walking every buffer of every joined channel
/// again each time the card re-evaluates (it does on each incoming message
/// and each change of its scroll state).
///
/// Not observable itself: it only holds caches. What it reads from the store
/// and the channels is tracked by the view that calls it.
final class UserCardContentModel {
    private let store: ChannelStore
    private let login: String
    private let channelID: String

    init(store: ChannelStore, login: String, channelID: String) {
        self.store = store
        self.login = login
        self.channelID = channelID
    }

    private struct Scan {
        var lastMessageID: String?
        var revision: UInt64
        /// The chatter's messages still in the buffer, oldest first.
        var mine: [TwitchMessage]
    }

    private var scans: [ObjectIdentifier: Scan] = [:]

    private func isChatter(_ message: TwitchMessage) -> Bool {
        message.username.caseInsensitiveCompare(login) == .orderedSame
    }

    /// The chatter's messages in `channel`, oldest first. Only messages after
    /// the last one scanned are examined, and any trimmed out of the buffer
    /// are dropped.
    private func chatterMessages(in channel: TwitchChannel) -> [TwitchMessage] {
        let key = ObjectIdentifier(channel)
        if let scan = scans[key], scan.revision == channel.messageRevision { return scan.mine }

        let messages = channel.messages
        var scan: Scan
        var fresh: ArraySlice<TwitchMessage>
        if let previous = scans[key],
           let lastID = previous.lastMessageID,
           let scanned = messages.lastIndex(where: { $0.id == lastID }) {
            scan = previous
            fresh = messages[(scanned + 1)...]
        } else {
            scan = Scan(lastMessageID: nil, revision: 0, mine: [])
            fresh = messages[...]
        }
        scan.mine.removeAll { !channel.containsMessage(id: $0.id) }
        scan.mine += fresh.filter(isChatter)
        scan.lastMessageID = messages.last?.id
        scan.revision = channel.messageRevision
        scans[key] = scan
        return scan.mine
    }

    /// The chatter's messages within the one channel the card was opened from.
    func messagesInChannel() -> [TwitchMessage] {
        store.channel(id: channelID).map(chatterMessages(in:)) ?? []
    }

    /// Every badge the chatter is known to have. Twitch reports badges per
    /// message and per channel (and offers no "all badges of a user" call),
    /// so this gathers them from the chatter's latest message in *every* chat
    /// the app has joined — this chat's first — and drops repeats by artwork.
    /// Then FrankerFaceZ, BetterTTV and 7TV, in the order chat rows use.
    func badgeItems(profile: TwitchUserProfile?) -> [BarItem] {
        var badges: [ChatBadge] = []
        var seenArt = Set<URL>()
        var userID: String? = profile?.id

        // This chat first, then the rest in their sidebar order.
        let channels = store.channels.sorted { lhs, rhs in
            (lhs.id == channelID ? 0 : 1) < (rhs.id == channelID ? 0 : 1)
        }
        for channel in channels {
            guard let latest = chatterMessages(in: channel).last else { continue }
            userID = userID ?? latest.twitchUserID
            for badge in latest.badges {
                guard let url = store.badgeImageURL(setID: badge.setID, version: badge.version, channel: channel.id),
                      seenArt.insert(url).inserted else { continue }
                // Channel-specific art (subscriber, VIP, moderator…) is named
                // after its channel when it comes from another chat.
                let isGlobalArt = store.globalBadges[badge.setID]?[badge.version] == url
                var title = store.badgeTitle(setID: badge.setID, version: badge.version, channel: channel.id)
                if !isGlobalArt, channel.id != channelID { title += " (\(channel.displayName))" }
                badges.append(ChatBadge(id: "twitch:\(url.absoluteString)", title: title, imageURL: url, backgroundHex: nil))
            }
        }
        badges += store.thirdPartyBadges(forUserID: userID)
        if let sevenTV = store.sevenTVBadge(for: login), let url = sevenTV.imageURL {
            badges.append(ChatBadge(id: "7tv:\(sevenTV.id)", title: sevenTV.tooltip, imageURL: url, backgroundHex: nil, isAnimated: true))
        }
        return badges.map { BarItem(badge: $0) }
    }
}
