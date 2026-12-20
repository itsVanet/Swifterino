import SwiftUI

/// The message a moderator pinned to the top of a channel's chat.
///
/// Twitch delivers pins through two channels, and neither is complete on its
/// own, so both feed this one model:
/// * the legacy PubSub topic `pinned-chat-updates-v1.<channel id>` — live
///   pin / update / unpin events for any viewer (see `TwitchPubSubClient`);
/// * Twitch GQL `GetPinnedChat` — the pin that is active right now, readable
///   by any viewer (see `TwitchGQLClient`);
/// * Helix "Get Pinned Chat Message" — the same, but only for the broadcaster
///   and their moderators, so it is only the fallback.
struct PinnedChatMessage: Equatable, Identifiable {
    /// Twitch's pin ID (falls back to the message ID when an event has none).
    let id: String
    let messageID: String
    /// Lowercased channel login the pin belongs to.
    let channel: String
    let senderLogin: String
    let senderDisplayName: String
    let senderColor: Color?
    let badges: [TwitchBadge]
    let text: String
    /// Native Twitch emotes inside `text`, in the same shape the IRC parser
    /// produces, so `MessageSegmentBuilder` can render the pin like a chat line.
    let emotePositions: [TwitchMessage.EmotePosition]
    let pinnedByLogin: String
    let pinnedByDisplayName: String
    /// When the pinned message was originally sent; `nil` when the source did
    /// not say (the footer then leaves out "sent at").
    let sentAt: Date?
    /// When the pin expires; `nil` = until the stream ends or it is unpinned.
    let endsAt: Date?

    /// The pin as a chat message, so the existing segment builder (native +
    /// 7TV/BTTV/FFZ emotes) can split its text.
    var asChatMessage: TwitchMessage {
        TwitchMessage(
            id: messageID,
            channel: channel,
            username: senderLogin,
            displayName: senderDisplayName,
            text: text,
            color: senderColor,
            badges: badges,
            isAction: false,
            isSystemMessage: false,
            timestamp: sentAt ?? Date(),
            emotePositions: emotePositions,
            reply: nil
        )
    }

    /// Fills what the event left out (name colour, badges, send time) from
    /// the same message in the channel's scrollback, when it is still there.
    func enriched(from message: TwitchMessage?) -> PinnedChatMessage {
        guard let message, message.id == messageID else { return self }
        return PinnedChatMessage(
            id: id,
            messageID: messageID,
            channel: channel,
            senderLogin: senderLogin,
            senderDisplayName: senderDisplayName,
            senderColor: senderColor ?? message.color,
            badges: badges.isEmpty ? message.badges : badges,
            text: text,
            emotePositions: emotePositions,
            pinnedByLogin: pinnedByLogin,
            pinnedByDisplayName: pinnedByDisplayName,
            sentAt: sentAt ?? message.timestamp,
            endsAt: endsAt
        )
    }

    // MARK: - Parsing

    /// One piece of a pinned message: plain text, or a native Twitch emote.
    private struct Fragment {
        var text: String
        var emoteID: String?
    }

    /// Joins fragments into the message text and records where the emotes sit.
    private static func assemble(_ fragments: [Fragment]) -> (text: String, emotes: [TwitchMessage.EmotePosition]) {
        var text = ""
        var scalarRanges: [(id: String, start: Int, end: Int)] = []
        var scalarCount = 0
        for fragment in fragments {
            let length = fragment.text.unicodeScalars.count
            if let id = fragment.emoteID, length > 0 {
                scalarRanges.append((id, scalarCount, scalarCount + length))
            }
            text += fragment.text
            scalarCount += length
        }
        let scalars = text.unicodeScalars
        let positions = scalarRanges.map { entry in
            TwitchMessage.EmotePosition(
                emoteID: entry.id,
                range: scalars.index(scalars.startIndex, offsetBy: entry.start)
                    ..< scalars.index(scalars.startIndex, offsetBy: entry.end)
            )
        }
        return (text, positions)
    }

    /// Reads the `data` object of a PubSub `pin-message` / `update-pin-message`.
    ///
    /// The payload is not documented by Twitch (PubSub is deprecated), so this
    /// is deliberately lenient about key spellings and value types; it returns
    /// `nil` only when there is no message text to show.
    static func fromPubSub(data: [String: Any], channel: String) -> PinnedChatMessage? {
        guard let message = data["message"] as? [String: Any] else { return nil }
        let content = message["content"] as? [String: Any]

        var fragments: [Fragment] = []
        for raw in (content?["fragments"] as? [[String: Any]]) ?? [] {
            guard let text = raw["text"] as? String else { continue }
            let emote = raw["content"] as? [String: Any]
            let emoteID = (emote?["emoteID"] ?? emote?["emote_id"] ?? emote?["id"]).flatMap(Self.string)
            fragments.append(Fragment(text: text, emoteID: emoteID))
        }
        if fragments.isEmpty, let text = content?["text"] as? String {
            fragments = [Fragment(text: text, emoteID: nil)]
        }
        let (text, emotes) = assemble(fragments)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let messageID = (message["id"] as? String) ?? ""
        let sender = message["sender"] as? [String: Any]
        let senderDisplay = (sender?["display_name"] as? String) ?? (sender?["login"] as? String) ?? ""
        let senderLogin = ((sender?["login"] as? String) ?? senderDisplay).lowercased()
        let senderColor = (sender?["chat_color"] as? String).flatMap { $0.isEmpty ? nil : Color(hex: $0) }
        let badges: [TwitchBadge] = ((sender?["badges"] as? [[String: Any]]) ?? []).compactMap { badge in
            guard let setID = badge["id"] as? String ?? badge["set_id"] as? String else { return nil }
            return TwitchBadge(setID: setID, version: (badge["version"] as? String) ?? "1")
        }

        let pinnedBy = data["pinned_by"] as? [String: Any]
        let pinnedByDisplay = (pinnedBy?["display_name"] as? String) ?? (pinnedBy?["login"] as? String) ?? ""
        let pinnedByLogin = ((pinnedBy?["login"] as? String) ?? pinnedByDisplay).lowercased()

        let pinID = (data["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (messageID.isEmpty ? UUID().uuidString : messageID)

        return PinnedChatMessage(
            id: pinID,
            messageID: messageID,
            channel: channel,
            senderLogin: senderLogin,
            senderDisplayName: senderDisplay.isEmpty ? senderLogin : senderDisplay,
            senderColor: senderColor,
            badges: badges,
            text: text,
            emotePositions: emotes,
            pinnedByLogin: pinnedByLogin,
            pinnedByDisplayName: pinnedByDisplay.isEmpty ? pinnedByLogin : pinnedByDisplay,
            sentAt: date(message["sent_at"]),
            endsAt: date(data["ends_at"])
        )
    }

    /// Reads one item of Helix "Get Pinned Chat Message" (`data[0]`).
    static func fromHelix(_ item: [String: Any], channel: String) -> PinnedChatMessage? {
        guard let message = item["message"] as? [String: Any] else { return nil }

        var fragments: [Fragment] = []
        for raw in (message["fragments"] as? [[String: Any]]) ?? [] {
            guard let text = raw["text"] as? String else { continue }
            let emoteID = (raw["emote"] as? [String: Any]).flatMap { $0["id"] as? String }
            fragments.append(Fragment(text: text, emoteID: emoteID))
        }
        if fragments.isEmpty, let text = message["text"] as? String {
            fragments = [Fragment(text: text, emoteID: nil)]
        }
        let (text, emotes) = assemble(fragments)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let messageID = (item["message_id"] as? String) ?? ""
        let senderLogin = ((item["sender_user_login"] as? String) ?? "").lowercased()
        let pinnedByLogin = ((item["pinned_by_user_login"] as? String) ?? "").lowercased()
        return PinnedChatMessage(
            id: messageID.isEmpty ? UUID().uuidString : messageID,
            messageID: messageID,
            channel: channel,
            senderLogin: senderLogin,
            senderDisplayName: (item["sender_user_name"] as? String) ?? senderLogin,
            senderColor: nil,
            badges: [],
            text: text,
            emotePositions: emotes,
            pinnedByLogin: pinnedByLogin,
            pinnedByDisplayName: (item["pinned_by_user_name"] as? String) ?? pinnedByLogin,
            // Helix only reports when the message was pinned, not when it was
            // sent; the scrollback supplies that when it still has the message.
            sentAt: nil,
            endsAt: date(item["ends_at"])
        )
    }

    /// Reads the response of the `GetPinnedChat` persisted query: either the
    /// batch array Twitch answers with or a single object.
    ///
    /// Undocumented like the PubSub payload, so key spellings are read
    /// leniently and only the message text is required. A response that does
    /// not have the expected shape is `.unknown`, never `.nonePinned`, so a
    /// changed query can not wipe a pin that PubSub delivered.
    static func fromGQL(response: Any, channel: String) -> PinLookup {
        let root = (response as? [[String: Any]])?.first ?? (response as? [String: Any])
        guard let data = root?["data"] as? [String: Any],
              let channelObject = data["channel"] as? [String: Any],
              let pins = channelObject["pinnedChatMessages"] as? [String: Any],
              let edges = pins["edges"] as? [[String: Any]] else { return .unknown }
        guard let first = edges.first else { return .nonePinned }
        guard let node = first["node"] as? [String: Any],
              let message = node["pinnedMessage"] as? [String: Any] else { return .unknown }

        let content = message["content"] as? [String: Any]
        var fragments: [Fragment] = []
        for raw in (content?["fragments"] as? [[String: Any]]) ?? [] {
            guard let text = raw["text"] as? String else { continue }
            fragments.append(Fragment(text: text, emoteID: emoteID(inFragmentContent: raw["content"] as? [String: Any])))
        }
        if fragments.isEmpty, let text = content?["text"] as? String {
            fragments = [Fragment(text: text, emoteID: nil)]
        }
        let (text, emotes) = assemble(fragments)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unknown }

        let messageID = (message["id"] as? String) ?? ""
        let sender = message["sender"] as? [String: Any]
        let senderDisplay = (sender?["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (sender?["login"] as? String) ?? ""
        let senderLogin = ((sender?["login"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? senderDisplay).lowercased()
        let senderColor = (sender?["chatColor"] as? String).flatMap { $0.isEmpty ? nil : Color(hex: $0) }
        let badges: [TwitchBadge] = ((sender?["displayBadges"] as? [[String: Any]]) ?? []).compactMap { badge in
            guard let setID = badge["setID"] as? String, !setID.isEmpty else { return nil }
            return TwitchBadge(setID: setID, version: (badge["version"] as? String) ?? "1")
        }

        let pinnedBy = node["pinnedBy"] as? [String: Any]
        let pinnedByDisplay = (pinnedBy?["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (pinnedBy?["login"] as? String) ?? ""
        let pinnedByLogin = ((pinnedBy?["login"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? pinnedByDisplay).lowercased()

        let pinID = (node["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (messageID.isEmpty ? UUID().uuidString : messageID)

        return .pinned(PinnedChatMessage(
            id: pinID,
            messageID: messageID,
            channel: channel,
            senderLogin: senderLogin,
            senderDisplayName: senderDisplay.isEmpty ? senderLogin : senderDisplay,
            senderColor: senderColor,
            badges: badges,
            text: text,
            emotePositions: emotes,
            pinnedByLogin: pinnedByLogin,
            pinnedByDisplayName: pinnedByDisplay.isEmpty ? pinnedByLogin : pinnedByDisplay,
            // Not part of the query's answer as far as we know; the
            // scrollback fills it in when it still has the message, and a
            // `sentAt` key is used if Twitch ever includes one.
            sentAt: date(message["sentAt"]),
            endsAt: date(node["endsAt"])
        ))
    }

    /// The emote ID inside a GQL fragment's `content`, however it is spelled.
    private static func emoteID(inFragmentContent content: [String: Any]?) -> String? {
        guard let content else { return nil }
        let nested = content["emote"] as? [String: Any]
        let raw = content["emoteID"] ?? content["emoteId"] ?? content["emote_id"] ?? nested?["id"] ?? content["id"]
        return raw.flatMap(Self.string)
    }

    // MARK: - Helpers

    private nonisolated static func string(_ value: Any) -> String? {
        if let string = value as? String { return string.isEmpty ? nil : string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    /// An RFC 3339 string, or a Unix time in seconds or milliseconds.
    static func date(_ value: Any?) -> Date? {
        switch value {
        case let string as String:
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return withFraction.date(from: string) ?? ISO8601DateFormatter().date(from: string)
        case let number as NSNumber:
            let raw = number.doubleValue
            guard raw > 0 else { return nil }
            return Date(timeIntervalSince1970: raw > 1e11 ? raw / 1000 : raw)
        default:
            return nil
        }
    }
}

/// The answer to "what is pinned in this channel right now?" from a request.
enum PinLookup {
    case pinned(PinnedChatMessage)
    /// Twitch said, in a response we understood, that nothing is pinned.
    case nonePinned
    /// The request failed or the answer could not be read: change nothing.
    case unknown
}

/// What the pin topic reports for one channel.
enum TwitchPinEvent {
    case pinned(PinnedChatMessage)
    /// The pin's expiry changed (`update-pin-message`).
    case expiryChanged(channel: String, pinID: String, endsAt: Date?)
    /// `pinID` is `nil` when the event does not say which pin went away.
    case unpinned(channel: String, pinID: String?)
}
