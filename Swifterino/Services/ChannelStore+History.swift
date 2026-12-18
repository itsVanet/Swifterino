import Foundation

/// Chat history: the saved copy on this Mac (`MessageStore`) and the community
/// recent-messages service, both replayed through the live IRC parser.
extension ChannelStore {
    // MARK: - Chat history

    private struct RecentMessagesResponse: Decodable {
        let messages: [String]
        let errorCode: String?

        private enum CodingKeys: String, CodingKey {
            case messages
            case errorCode = "error_code"
        }
    }

    private enum HistoryLoadOutcome {
        /// Finished, or nothing further can be gained by trying again.
        case done
        /// A transient failure (offline, server error, or the service has not
        /// started listening to this channel yet). Trying again later can
        /// still recover the messages.
        case retryLater
    }

    /// Runs one history sync for a channel, serialized per channel. A request
    /// that arrives while a sync is running is not dropped: it makes the
    /// running sync do one more pass, so a refresh asked for after IRC
    /// reconnects always sees a fetch that started after that moment.
    func requestHistorySync(for channelLogin: String) {
        // Settings ▸ Chat ▸ Load Recent Messages: off means the community
        // history service is never contacted.
        guard AppSettings.shared.loadRecentHistory else { return }
        if historySyncInFlight.contains(channelLogin) {
            historySyncRerunRequested.insert(channelLogin)
            return
        }
        historySyncInFlight.insert(channelLogin)
        Task { @MainActor [weak self] in
            guard let self else { return }
            repeat {
                historySyncRerunRequested.remove(channelLogin)
                await syncRecentMessages(for: channelLogin)
            } while historySyncRerunRequested.contains(channelLogin)
                && channel(id: channelLogin) != nil
            historySyncRerunRequested.remove(channelLogin)
            historySyncInFlight.remove(channelLogin)
        }
    }

    /// Fetches history, retrying transient failures with a capped backoff.
    /// Previously a failed first request (e.g. launching while the network
    /// was still coming up) left the channel without history for the whole
    /// session, because only the service's explicit "channel_not_joined"
    /// answer was ever retried.
    private func syncRecentMessages(for channelLogin: String) async {
        let backoff: [Double] = [2, 4, 8, 16, 30]
        var attempt = 0
        while channel(id: channelLogin) != nil {
            guard await loadRecentMessages(for: channelLogin) == .retryLater,
                  attempt < backoff.count else { return }
            try? await Task.sleep(for: .seconds(backoff[attempt]))
            attempt += 1
        }
    }

    /// Fetches this channel's recent scrollback (raw IRC lines, oldest
    /// first) and replays it through the same parser live messages go
    /// through, so joining a channel doesn't always start from a blank
    /// slate. A missing history is far less disruptive than surfacing a
    /// network error for what's a nice-to-have, so failures are reported to
    /// the caller for a quiet retry instead of being shown.
    private func loadRecentMessages(for channelLogin: String) async -> HistoryLoadOutcome {
        guard AppSettings.shared.loadRecentHistory else { return .done }
        guard let url = URL(string: "https://recent-messages.robotty.de/api/v2/recent-messages/\(channelLogin)?hide_moderation_messages=false&hide_moderated_messages=false") else { return .done }
        // This is a live snapshot. The shared URLSession persists responses
        // on disk across launches, so a cached copy from the previous session
        // would hide everything sent while the app was closed.
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                print("Recent messages fetch failed for \(channelLogin): HTTP \(http.statusCode)")
                let transient = http.statusCode >= 500 || http.statusCode == 429 || http.statusCode == 408
                return transient ? .retryLater : .done
            }
            let decoded = try JSONDecoder().decode(RecentMessagesResponse.self, from: data)
            guard let channel = channel(id: channelLogin) else { return .done }

            let historical = historicalMessages(from: decoded.messages, persist: true)
            mergeHistorical(historical, into: channel)
            return decoded.errorCode == "channel_not_joined" ? .retryLater : .done
        } catch {
            print("Recent messages fetch failed for \(channelLogin): \(error)")
            return .retryLater
        }
    }

    /// Parses raw IRC history lines (oldest first) into displayable messages.
    /// With `persist`, every line that parses is also saved to the local
    /// `MessageStore`, so messages recovered from the service stay available
    /// after the service forgets them.
    private func historicalMessages(from lines: [String], persist: Bool) -> [TwitchMessage] {
        let shouldPersist = persist && AppSettings.shared.saveLocalHistory
        return lines.compactMap { line in
            guard let parsed = IRCMessageParser.parse(line) else { return nil }
            let message: TwitchMessage
            switch parsed.command {
            case "PRIVMSG":
                guard let chatMessage = IRCMessageParser.chatMessage(from: parsed) else { return nil }
                message = chatMessage
            case "USERNOTICE":
                guard let noticeMessage = IRCMessageParser.userNotice(from: parsed) else { return nil }
                message = noticeMessage
            default:
                return nil
            }
            // Some historical lines replay as genuinely textless PRIVMSGs —
            // most commonly a duplicate message sent again with only an
            // invisible character appended, a trick some Twitch chatters
            // use to get around the "identical message" filter. Rendered
            // normally that's just a username with nothing after it,
            // which reads as a broken/empty row, so filter those out of
            // the replayed history specifically (live chat is left alone,
            // since suppressing them there would hide a message someone
            // can see arrive in real time).
            guard !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if shouldPersist {
                MessageStore.shared.record(
                    channel: message.channel, id: message.id,
                    timestamp: message.timestamp, raw: line
                )
            }
            return message
        }
    }

    /// Merges recovered messages with whatever the channel already holds.
    /// Preserves both streams, removes overlap by Twitch message ID, and
    /// sorts by original message time so delayed history cannot move newer
    /// live lines ahead of older recovered messages. Recovered mentions join
    /// the Mentions feed too (no unread bump, no notification — they're not
    /// new).
    private func mergeHistorical(_ historical: [TwitchMessage], into channel: TwitchChannel) {
        guard !historical.isEmpty else { return }
        historical.forEach(requestSevenTVPaint(for:))
        var seenIDs = Set<String>()
        let unique = (channel.messages + historical).enumerated().filter { indexed in
            seenIDs.insert(indexed.element.id).inserted
        }
        let ordered = unique.sorted { left, right in
            if left.element.timestamp == right.element.timestamp {
                return left.offset < right.offset
            }
            return left.element.timestamp < right.element.timestamp
        }
        channel.messages = Array(ordered.suffix(channel.bufferLimit).map(\.element))
        mentionsChannel.merge(historical.filter { isMention($0) })
    }

    /// Replays what this Mac saved for the channel, before the network
    /// history service answers. Safe to run alongside it: both merge by ID.
    func loadLocalHistory(for channelLogin: String) {
        guard AppSettings.shared.saveLocalHistory else { return }
        Task { @MainActor [weak self] in
            guard let self, let existing = channel(id: channelLogin) else { return }
            let lines = await MessageStore.shared.recentLines(channel: channelLogin, limit: existing.bufferLimit)
            guard !lines.isEmpty, let channel = self.channel(id: channelLogin) else { return }
            mergeHistorical(historicalMessages(from: lines, persist: false), into: channel)
        }
    }
}
