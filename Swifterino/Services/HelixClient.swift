import Foundation

/// Minimal wrapper around Twitch's Helix API. Extend this as moderation
/// features and richer user/channel info are needed.
struct HelixClient {
    let accessToken: String

    /// Resolves a channel login (e.g. "shroud") to its numeric Twitch user ID,
    /// which 7TV/BTTV/FFZ all key their channel emote sets by.
    func getUserID(login: String) async throws -> String? {
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent("users"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "login", value: login)]

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")

        let (data, _) = try await URLSession.shared.data(for: request)
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return decoded.data.first?.id
    }

    private struct Response: Decodable {
        struct User: Decodable { let id: String }
        let data: [User]
    }

    /// Full profile info for the per-chatter user card — avatar, display
    /// name, and account creation date. Same "users" endpoint `getUserID`
    /// already calls, just decoding the extra fields that call ignores, so
    /// there's no second networking path to maintain.
    func getUserInfo(login: String) async throws -> TwitchUserProfile? {
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent("users"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "login", value: login)]

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")

        let (data, _) = try await URLSession.shared.data(for: request)
        let decoded = try JSONDecoder().decode(UserInfoResponse.self, from: data)
        guard let user = decoded.data.first else { return nil }
        return TwitchUserProfile(
            id: user.id,
            login: user.login,
            displayName: user.display_name ?? user.login,
            profileImageURL: user.profile_image_url.flatMap(URL.init(string:)),
            createdAt: user.created_at.flatMap(Self.parseISODate)
        )
    }

    // MARK: - Live status

    /// Which of the given channel logins are currently live, per Twitch's
    /// "Get Streams" endpoint — only channels with an active stream come
    /// back in `data`, so anything not in the result is offline. Twitch caps
    /// this endpoint at 100 `user_login` filters per call, which comfortably
    /// covers however many chats are open at once, so every open channel's
    /// status can be refreshed in one request instead of one per channel.
    func getLiveChannels(logins: [String]) async throws -> Set<String> {
        guard !logins.isEmpty else { return [] }
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent("streams"), resolvingAgainstBaseURL: false)!
        components.queryItems = logins.map { URLQueryItem(name: "user_login", value: $0) }

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")

        let (data, _) = try await URLSession.shared.data(for: request)
        let decoded = try JSONDecoder().decode(StreamsResponse.self, from: data)
        return Set(decoded.data.map { $0.user_login.lowercased() })
    }

    private struct StreamsResponse: Decodable {
        struct Stream: Decodable { let user_login: String }
        let data: [Stream]
    }

    // MARK: - Chat messages

    /// Sends a chat message through Twitch's supported Chat API. Unlike a
    /// raw IRC `PRIVMSG`, this returns Twitch's authoritative message ID,
    /// which is essential when the user later replies to one of their own
    /// messages.
    func sendChatMessage(
        broadcasterID: String,
        senderID: String,
        message: String,
        replyParentMessageID: String? = nil
    ) async throws -> String {
        var body: [String: Any] = [
            "broadcaster_id": broadcasterID,
            "sender_id": senderID,
            "message": message
        ]
        if let replyParentMessageID, !replyParentMessageID.isEmpty {
            body["reply_parent_message_id"] = replyParentMessageID
        }

        var request = URLRequest(url: AppConfig.twitchHelixBaseURL.appendingPathComponent("chat/messages"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let error = try? JSONDecoder().decode(ErrorBody.self, from: data)
            Self.reportIfUnauthorized((response as? HTTPURLResponse)?.statusCode ?? 0)
            throw APIError(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: error?.message ?? "")
        }

        let result = try JSONDecoder().decode(SendChatMessageResponse.self, from: data)
        guard let sent = result.data.first, sent.isSent, !sent.messageID.isEmpty else {
            let reason = result.data.first?.dropReason?.message ?? "Twitch did not send the message."
            throw APIError(status: http.statusCode, message: reason)
        }
        return sent.messageID
    }

    private struct SendChatMessageResponse: Decodable {
        struct SentMessage: Decodable {
            struct DropReason: Decodable { let message: String }
            let messageID: String
            let isSent: Bool
            let dropReason: DropReason?

            enum CodingKeys: String, CodingKey {
                case messageID = "message_id"
                case isSent = "is_sent"
                case dropReason = "drop_reason"
            }
        }
        let data: [SentMessage]
    }

    private struct UserInfoResponse: Decodable {
        struct User: Decodable {
            let id: String
            let login: String
            let display_name: String?
            let profile_image_url: String?
            let created_at: String?
        }
        let data: [User]
    }

    /// Twitch's `created_at` comes back as plain "2016-12-14T20:32:28Z" with
    /// no fractional seconds, but tolerate the fractional form too rather
    /// than assuming one exact shape.
    private static func parseISODate(_ string: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    // MARK: - Twitch emotes

    struct TwitchEmote {
        let id: String
        let name: String
        /// "subscriptions", "bitstier", "follower", ... (user emotes only).
        let type: String?
        let ownerID: String?
    }

    /// Twitch's official global emotes ("Get Global Emotes").
    func getGlobalChatEmotes() async throws -> [TwitchEmote] {
        let data = try await get(path: "chat/emotes/global", queryItems: [])
        let decoded = try JSONDecoder().decode(EmotesResponse.self, from: data)
        return decoded.data.map { TwitchEmote(id: $0.id, name: $0.name, type: $0.emote_type, ownerID: $0.owner_id) }
    }

    /// Every emote the signed-in user can use ("Get User Emotes", needs
    /// `user:read:emotes`), following the pagination cursor to the end.
    func getUserEmotes(userID: String) async throws -> [TwitchEmote] {
        var result: [TwitchEmote] = []
        var cursor: String?
        for _ in 0..<60 {
            var items = [URLQueryItem(name: "user_id", value: userID)]
            if let cursor { items.append(URLQueryItem(name: "after", value: cursor)) }
            let data = try await get(path: "chat/emotes/user", queryItems: items)
            let decoded = try JSONDecoder().decode(EmotesResponse.self, from: data)
            result += decoded.data.map { TwitchEmote(id: $0.id, name: $0.name, type: $0.emote_type, ownerID: $0.owner_id) }
            guard let next = decoded.pagination?.cursor, !next.isEmpty else { break }
            cursor = next
        }
        return result
    }

    /// Display names for numeric user IDs, 100 per request.
    func getDisplayNames(userIDs: [String]) async throws -> [String: String] {
        var names: [String: String] = [:]
        let unique = Array(Set(userIDs))
        for start in stride(from: 0, to: unique.count, by: 100) {
            let chunk = unique[start..<min(start + 100, unique.count)]
            let data = try await get(path: "users", queryItems: chunk.map { URLQueryItem(name: "id", value: $0) })
            let decoded = try JSONDecoder().decode(UserInfoResponse.self, from: data)
            for user in decoded.data { names[user.id] = user.display_name ?? user.login }
        }
        return names
    }

    // MARK: - Moderated channels

    /// Logins of every channel `userID` is a moderator in (Helix "Get Moderated
    /// Channels"; needs `user:read:moderated_channels`). One request tells the
    /// whole role picture, which is how a promotion or demotion made while the
    /// app is open is noticed: Twitch's chat connection does not announce it.
    func getModeratedChannelLogins(userID: String) async throws -> Set<String> {
        struct Page: Decodable {
            struct Channel: Decodable { let broadcaster_login: String }
            struct Pagination: Decodable { let cursor: String? }
            let data: [Channel]
            let pagination: Pagination?
        }
        var logins: Set<String> = []
        var cursor: String?
        for _ in 0..<10 {
            var items = [URLQueryItem(name: "user_id", value: userID), URLQueryItem(name: "first", value: "100")]
            if let cursor { items.append(URLQueryItem(name: "after", value: cursor)) }
            let page = try JSONDecoder().decode(Page.self, from: try await get(path: "moderation/channels", queryItems: items))
            logins.formUnion(page.data.map { $0.broadcaster_login.lowercased() })
            guard let next = page.pagination?.cursor, !next.isEmpty else { break }
            cursor = next
        }
        return logins
    }

    private func get(path: String, queryItems: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !queryItems.isEmpty { components.queryItems = queryItems }
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private struct EmotesResponse: Decodable {
        struct Emote: Decodable {
            let id: String
            let name: String
            let emote_type: String?
            let owner_id: String?
        }
        struct Pagination: Decodable { let cursor: String? }
        let data: [Emote]
        let pagination: Pagination?
    }

    // MARK: - Chat badges

    /// Badge art and display names, both keyed set-ID -> version-ID.
    nonisolated struct BadgeSets: Sendable {
        var art: [String: [String: URL]] = [:]
        /// Twitch's own names, e.g. "Moderator" or "3-Month Subscriber".
        var titles: [String: [String: String]] = [:]
    }

    /// Badges available to every channel (e.g. "staff", "turbo", the tiered
    /// "subscriber" fallback art).
    func getGlobalBadges() async throws -> BadgeSets {
        try await fetchBadges(path: "chat/badges/global", queryItems: [])
    }

    /// A specific broadcaster's own badge art — most notably their custom
    /// subscriber-tier badges, which override the global "subscriber" set
    /// for messages sent in their channel.
    func getChannelBadges(broadcasterID: String) async throws -> BadgeSets {
        try await fetchBadges(path: "chat/badges", queryItems: [URLQueryItem(name: "broadcaster_id", value: broadcasterID)])
    }

    private func fetchBadges(path: String, queryItems: [URLQueryItem]) async throws -> BadgeSets {
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !queryItems.isEmpty { components.queryItems = queryItems }

        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")

        let (data, _) = try await URLSession.shared.data(for: request)
        let decoded = try JSONDecoder().decode(BadgesResponse.self, from: data)

        var result = BadgeSets()
        for set in decoded.data {
            var versions: [String: URL] = [:]
            var titles: [String: String] = [:]
            for version in set.versions {
                if let url = URL(string: version.image_url_2x) {
                    versions[version.id] = url
                }
                if let title = version.title, !title.isEmpty {
                    titles[version.id] = title
                }
            }
            result.art[set.set_id] = versions
            result.titles[set.set_id] = titles
        }
        return result
    }

    private struct BadgesResponse: Decodable {
        struct BadgeSet: Decodable {
            let set_id: String
            let versions: [BadgeVersion]
        }
        struct BadgeVersion: Decodable {
            let id: String
            let image_url_2x: String
            let title: String?
        }
        let data: [BadgeSet]
    }

    // MARK: - Moderation / chat commands

    /// Bans a user permanently. `moderatorID` must be the numeric ID of the
    /// account the access token belongs to — Twitch's Helix API always
    /// requires the acting moderator's own ID here, not the target's.
    func banUser(broadcasterID: String, moderatorID: String, userID: String, reason: String?) async throws {
        var data: [String: Any] = ["user_id": userID]
        if let reason, !reason.isEmpty { data["reason"] = reason }
        try await post(path: "moderation/bans", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID)
        ], jsonBody: ["data": data])
    }

    /// Same underlying endpoint as `banUser` — Twitch's "Ban User" call
    /// doubles as a timeout the moment a `duration` is included.
    func timeoutUser(broadcasterID: String, moderatorID: String, userID: String, seconds: Int, reason: String?) async throws {
        var data: [String: Any] = ["user_id": userID, "duration": seconds]
        if let reason, !reason.isEmpty { data["reason"] = reason }
        try await post(path: "moderation/bans", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID)
        ], jsonBody: ["data": data])
    }

    /// Grants a user the moderator role. Twitch restricts this endpoint to
    /// the broadcaster's own token, so this only succeeds when `/mod` is run
    /// by the channel owner.
    func addModerator(broadcasterID: String, userID: String) async throws {
        try await post(path: "moderation/moderators", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "user_id", value: userID)
        ])
    }

    /// Grants a user the VIP role.
    func addVIP(broadcasterID: String, userID: String) async throws {
        try await post(path: "channels/vips", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "user_id", value: userID)
        ])
    }

    func unbanUser(broadcasterID: String, moderatorID: String, userID: String) async throws {
        try await delete(path: "moderation/bans", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID),
            URLQueryItem(name: "user_id", value: userID)
        ])
    }

    /// Deletes one chat message. Needs `moderator:manage:chat_messages`;
    /// Twitch then sends a CLEARMSG, which strikes the row through everywhere.
    func deleteChatMessage(broadcasterID: String, moderatorID: String, messageID: String) async throws {
        try await delete(path: "moderation/chat", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID),
            URLQueryItem(name: "message_id", value: messageID)
        ])
    }

    /// The message currently pinned in a chat, or `nil` when there is none.
    /// Twitch only answers the broadcaster and their moderators (anyone else
    /// gets a 403, which surfaces as a thrown error); it needs
    /// `moderator:read:chat_messages` or `moderator:manage:chat_messages`.
    func getPinnedChatMessage(broadcasterID: String, moderatorID: String, channel: String) async throws -> PinnedChatMessage? {
        let data = try await get(path: "chat/pins", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID)
        ])
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let first = (root["data"] as? [[String: Any]])?.first else { return nil }
        return PinnedChatMessage.fromHelix(first, channel: channel)
    }

    /// Pins one message until the stream ends or it is unpinned (Helix "Pin
    /// Chat Message", `PUT chat/pins`). Needs `moderator:manage:chat_messages`
    /// and a broadcaster or moderator token; Twitch then announces the pin.
    func pinChatMessage(broadcasterID: String, moderatorID: String, messageID: String) async throws {
        try await sendWithoutBody(method: "PUT", path: "chat/pins", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID),
            URLQueryItem(name: "message_id", value: messageID)
        ])
    }

    /// Removes the pin (Helix "Unpin Chat Message", `DELETE chat/pins`). Same
    /// scope and roles as pinning; `messageID` is the pinned message's ID.
    func unpinChatMessage(broadcasterID: String, moderatorID: String, messageID: String) async throws {
        try await delete(path: "chat/pins", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID),
            URLQueryItem(name: "message_id", value: messageID)
        ])
    }

    /// Clears the whole chat (same endpoint, no `message_id`). Twitch then
    /// sends a CLEARCHAT.
    func clearChat(broadcasterID: String, moderatorID: String) async throws {
        try await delete(path: "moderation/chat", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID)
        ])
    }

    func removeModerator(broadcasterID: String, userID: String) async throws {
        try await delete(path: "moderation/moderators", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "user_id", value: userID)
        ])
    }

    func removeVIP(broadcasterID: String, userID: String) async throws {
        try await delete(path: "channels/vips", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID),
            URLQueryItem(name: "user_id", value: userID)
        ])
    }

    /// Sends a whisper. Twitch requires the sender's account to have a
    /// verified phone number before this endpoint will actually deliver
    /// anything — a restriction enforced entirely server-side, so a 400
    /// here can mean that rather than anything wrong with the request.
    func sendWhisper(fromUserID: String, toUserID: String, message: String) async throws {
        try await post(path: "whispers", queryItems: [
            URLQueryItem(name: "from_user_id", value: fromUserID),
            URLQueryItem(name: "to_user_id", value: toUserID)
        ], jsonBody: ["message": message])
    }

    /// Creates a WebSocket EventSub subscription bound to `sessionID` (the ID
    /// from the socket's `session_welcome`). Twitch answers 202 on success.
    func subscribeEventSub(type: String, version: String, condition: [String: String], sessionID: String) async throws {
        try await post(path: "eventsub/subscriptions", queryItems: [], jsonBody: [
            "type": type,
            "version": version,
            "condition": condition,
            "transport": ["method": "websocket", "session_id": sessionID]
        ])
    }

    /// A non-2xx Helix response, carrying whatever human-readable message
    /// Twitch included so it can be surfaced directly in a chat notice
    /// instead of a bare status code.
    struct APIError: LocalizedError {
        let status: Int
        let message: String
        var errorDescription: String? { message.isEmpty ? "Twitch API error (\(status))" : message }
    }

    private struct ErrorBody: Decodable {
        let message: String?
    }

    /// Shared POST helper for the write-only moderation/whisper endpoints
    /// above — all of them take their real payload as `data`-wrapped JSON
    /// (or no body at all) and reply with a bare 204 on success, so there's
    /// nothing pane-specific to decode; only a possible error body matters.
    private func post(path: String, queryItems: [URLQueryItem], jsonBody: [String: Any]? = nil) async throws {
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems.isEmpty ? nil : queryItems

        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")
        if let jsonBody {
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        let body = try? JSONDecoder().decode(ErrorBody.self, from: data)
        Self.reportIfUnauthorized(http.statusCode)
        throw APIError(status: http.statusCode, message: body?.message ?? "")
    }

    private func delete(path: String, queryItems: [URLQueryItem]) async throws {
        try await sendWithoutBody(method: "DELETE", path: path, queryItems: queryItems)
    }

    /// A request whose answer is only its status (204 on success).
    private func sendWithoutBody(method: String, path: String, queryItems: [URLQueryItem]) async throws {
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        let body = try? JSONDecoder().decode(ErrorBody.self, from: data)
        Self.reportIfUnauthorized(http.statusCode)
        throw APIError(status: http.statusCode, message: body?.message ?? "")
    }

    // MARK: - Chat settings, announcements and other slash-command endpoints

    /// Any Helix call with an optional JSON body; returns the response body
    /// (empty for the 204 answers). Throws `APIError` with Twitch's message.
    @discardableResult
    private func call(method: String, path: String, queryItems: [URLQueryItem] = [], jsonBody: [String: Any]? = nil) async throws -> Data {
        var components = URLComponents(url: AppConfig.twitchHelixBaseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(AppConfig.twitchClientID, forHTTPHeaderField: "Client-Id")
        if let jsonBody {
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return data }
        let body = try? JSONDecoder().decode(ErrorBody.self, from: data)
        Self.reportIfUnauthorized(http.statusCode)
        throw APIError(status: http.statusCode, message: body?.message ?? "")
    }

    private func moderationQuery(_ broadcasterID: String, _ moderatorID: String) -> [URLQueryItem] {
        [URLQueryItem(name: "broadcaster_id", value: broadcasterID), URLQueryItem(name: "moderator_id", value: moderatorID)]
    }

    /// `color`: primary, blue, green, orange or purple.
    func sendAnnouncement(broadcasterID: String, moderatorID: String, message: String, color: String) async throws {
        try await call(method: "POST", path: "chat/announcements",
                       queryItems: moderationQuery(broadcasterID, moderatorID),
                       jsonBody: ["message": message, "color": color])
    }

    /// Updates chat modes (`emote_mode`, `follower_mode`,
    /// `follower_mode_duration` in minutes, `slow_mode`,
    /// `slow_mode_wait_time` in seconds, `subscriber_mode`, `unique_chat_mode`).
    func updateChatSettings(broadcasterID: String, moderatorID: String, settings: [String: Any]) async throws {
        try await call(method: "PATCH", path: "chat/settings",
                       queryItems: moderationQuery(broadcasterID, moderatorID), jsonBody: settings)
    }

    func setShieldMode(broadcasterID: String, moderatorID: String, active: Bool) async throws {
        try await call(method: "PUT", path: "moderation/shield_mode",
                       queryItems: moderationQuery(broadcasterID, moderatorID), jsonBody: ["is_active": active])
    }

    func sendShoutout(fromBroadcasterID: String, toBroadcasterID: String, moderatorID: String) async throws {
        try await call(method: "POST", path: "chat/shoutouts", queryItems: [
            URLQueryItem(name: "from_broadcaster_id", value: fromBroadcasterID),
            URLQueryItem(name: "to_broadcaster_id", value: toBroadcasterID),
            URLQueryItem(name: "moderator_id", value: moderatorID)
        ])
    }

    func warnUser(broadcasterID: String, moderatorID: String, userID: String, reason: String) async throws {
        try await call(method: "POST", path: "moderation/warnings",
                       queryItems: moderationQuery(broadcasterID, moderatorID),
                       jsonBody: ["data": ["user_id": userID, "reason": reason]])
    }

    func blockUser(targetUserID: String) async throws {
        try await call(method: "PUT", path: "users/blocks", queryItems: [URLQueryItem(name: "target_user_id", value: targetUserID)])
    }

    func unblockUser(targetUserID: String) async throws {
        try await call(method: "DELETE", path: "users/blocks", queryItems: [URLQueryItem(name: "target_user_id", value: targetUserID)])
    }

    /// `color`: one of Twitch's named colors (`blue_violet`, …) or `#rrggbb`
    /// (hex needs Turbo or Prime).
    func setChatColor(userID: String, color: String) async throws {
        try await call(method: "PUT", path: "chat/color", queryItems: [
            URLQueryItem(name: "user_id", value: userID), URLQueryItem(name: "color", value: color)
        ])
    }

    /// Display names of the channel's moderators (first 100).
    func getModeratorNames(broadcasterID: String) async throws -> [String] {
        let data = try await call(method: "GET", path: "moderation/moderators", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID), URLQueryItem(name: "first", value: "100")
        ])
        let rows = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return rows.compactMap { $0["user_name"] as? String }
    }

    /// Display names of the channel's VIPs (first 100).
    func getVIPNames(broadcasterID: String) async throws -> [String] {
        let data = try await call(method: "GET", path: "channels/vips", queryItems: [
            URLQueryItem(name: "broadcaster_id", value: broadcasterID), URLQueryItem(name: "first", value: "100")
        ])
        let rows = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["data"] as? [[String: Any]] ?? []
        return rows.compactMap { $0["user_name"] as? String }
    }

    /// A 401 means Twitch no longer accepts the token. The auth manager
    /// checks it against Twitch and signs out if it really is dead.
    private static func reportIfUnauthorized(_ status: Int) {
        guard status == 401 else { return }
        NotificationCenter.default.post(name: .twitchTokenRejected, object: nil)
    }
}
