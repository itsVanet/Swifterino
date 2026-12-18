import SwiftUI

/// Parses raw IRCv3 lines (with Twitch's `@tag=value;...` prefix) into a
/// structured form, then into our app-level TwitchMessage model.
enum IRCMessageParser {
    struct ParsedLine {
        let tags: [String: String]
        let prefix: String?     // e.g. "username!username@username.tmi.twitch.tv"
        let command: String     // e.g. "PRIVMSG", "NOTICE", "001"
        let params: [String]    // e.g. ["#channelname"]
        let trailing: String?   // the part after the last " :"
    }

    static func parse(_ line: String) -> ParsedLine? {
        var remainder = Substring(line)
        var tags: [String: String] = [:]

        if remainder.hasPrefix("@") {
            guard let spaceIndex = remainder.firstIndex(of: " ") else { return nil }
            let tagString = remainder[remainder.index(after: remainder.startIndex)..<spaceIndex]
            tags = parseTags(tagString)
            remainder = remainder[remainder.index(after: spaceIndex)...]
        }

        var prefix: String?
        if remainder.hasPrefix(":") {
            guard let spaceIndex = remainder.firstIndex(of: " ") else { return nil }
            prefix = String(remainder[remainder.index(after: remainder.startIndex)..<spaceIndex])
            remainder = remainder[remainder.index(after: spaceIndex)...]
        }

        var trailing: String?
        if let trailingRange = remainder.range(of: " :") {
            trailing = String(remainder[trailingRange.upperBound...])
            remainder = remainder[..<trailingRange.lowerBound]
        }

        let parts = remainder.split(separator: " ").map(String.init)
        guard let command = parts.first else { return nil }
        let params = Array(parts.dropFirst())

        return ParsedLine(tags: tags, prefix: prefix, command: command, params: params, trailing: trailing)
    }

    private static func parseTags(_ raw: Substring) -> [String: String] {
        var result: [String: String] = [:]
        for pair in raw.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard let key = kv.first else { continue }
            let value = kv.count > 1 ? String(kv[1]) : ""
            result[String(key)] = unescapeTagValue(value)
        }
        return result
    }

    /// IRCv3 tag values escape a handful of characters.
    private static func unescapeTagValue(_ value: String) -> String {
        // Nearly every tag value (ids, colors, badges, timestamps, flags) has
        // no escape in it. Each `replacingOccurrences` below scans the whole
        // string and allocates, and a PRIVMSG carries ~25 tags, so skipping
        // them removes ~125 passes per line (live chat and history replay).
        guard value.utf8.contains(UInt8(ascii: "\\")) else { return value }
        return value
            .replacingOccurrences(of: "\\s", with: " ")
            .replacingOccurrences(of: "\\:", with: ";")
            .replacingOccurrences(of: "\\\\", with: "\\")
            .replacingOccurrences(of: "\\r", with: "\r")
            .replacingOccurrences(of: "\\n", with: "\n")
    }

    // MARK: - App-level conversion

    static func chatMessage(from parsed: ParsedLine) -> TwitchMessage? {
        guard let channelParam = parsed.params.first else { return nil }
        let channel = channelParam.replacingOccurrences(of: "#", with: "")
        // IRC allows the final parameter to omit its leading `:` when the
        // message contains no spaces. The recent-messages service preserves
        // that valid form (for example `PRIVMSG #channel LULW`), so recover
        // the body from the middle parameters when no trailing parameter was
        // explicitly marked. Otherwise history replay turns one-word chat
        // messages into empty rows and filters them out.
        var text = parsed.trailing ?? parsed.params.dropFirst().joined(separator: " ")

        var isAction = false
        if text.hasPrefix("\u{01}ACTION "), text.hasSuffix("\u{01}") {
            isAction = true
            text = String(text.dropFirst(8).dropLast(1))
        }

        let username = parsed.prefix?.split(separator: "!").first.map(String.init)
            ?? parsed.tags["display-name"]?.lowercased()
            ?? "unknown"
        let displayName = parsed.tags["display-name"] ?? username

        let color: Color? = parsed.tags["color"].flatMap { hex in
            guard !hex.isEmpty else { return nil }
            return Color(hex: hex)
        }

        let badges = parseBadges(parsed.tags["badges"])
        let emotePositions = parseEmotePositions(parsed.tags["emotes"], in: text)
        let reply = parsed.tags["reply-parent-msg-id"].flatMap {
            TwitchReply(
                parentMessageID: $0,
                parentLogin: parsed.tags["reply-parent-user-login"],
                parentDisplayName: parsed.tags["reply-parent-display-name"],
                parentMessageText: parsed.tags["reply-parent-msg-body"]
            )
        }

        // Twitch stamps every PRIVMSG with the exact time it was sent
        // (`tmi-sent-ts`, milliseconds since epoch) — using that instead of
        // "now" matters most for replayed chat history, where every message
        // would otherwise appear to have just been sent this instant.
        let timestamp = timestamp(from: parsed.tags)

        return TwitchMessage(
            id: parsed.tags["id"] ?? UUID().uuidString,
            channel: channel,
            username: username,
            displayName: displayName,
            text: text,
            color: color,
            badges: badges,
            isAction: isAction,
            isSystemMessage: false,
            timestamp: timestamp,
            emotePositions: emotePositions,
            reply: reply,
            twitchUserID: parsed.tags["user-id"],
            notice: chatNoticeKind(from: parsed.tags)
        )
    }

    /// Highlight for an ordinary PRIVMSG: cheers take priority, then the text
    /// of a channel-points reward redemption, then a channel-points highlighted message, then a first-ever message in the
    /// channel.
    private static func chatNoticeKind(from tags: [String: String]) -> TwitchNoticeKind? {
        if (tags["bits"].flatMap { Int($0) } ?? 0) > 0 { return .bits }
        // A reward redeemed with viewer text: Twitch sends the text as this
        // chat message, next to the "X redeemed Y" event, so both share the
        // redemption colour and read as one event.
        if let rewardID = tags["custom-reward-id"], !rewardID.isEmpty { return .redemption }
        if tags["msg-id"] == "highlighted-message" { return .highlightedMessage }
        if tags["first-msg"] == "1" { return .firstMessage }
        return nil
    }

    /// `msg-id` values of USERNOTICE lines that are subscription events.
    /// Follows are not delivered over chat IRC and are intentionally not
    /// part of this.
    private static let subscriptionNoticeIDs: Set<String> = [
        "sub", "resub", "subgift", "submysterygift", "giftpaidupgrade",
        "anongiftpaidupgrade", "primepaidupgrade", "extendsub",
        "standardpayforward", "communitypayforward"
    ]

    static func noticeKind(forMessageID messageID: String?) -> TwitchNoticeKind? {
        guard let messageID else { return nil }
        if subscriptionNoticeIDs.contains(messageID) { return .subscription }
        if messageID == "raid" { return .raid }
        if messageID == "announcement" { return .announcement }
        if messageID == "viewermilestone" { return .milestone }
        return nil
    }

    /// Converts a USERNOTICE line (subscriptions, raids, announcements, …)
    /// into a message. The sender is identified by tags — the line's prefix
    /// is `tmi.twitch.tv`, not the user. Used for both live IRC and replayed
    /// history so both render identically.
    ///
    /// - Events without a user-written message become a system row
    ///   (`isSystemMessage`) whose text is Twitch's own `system-msg`.
    /// - Events with a user message (a resub message, an announcement) keep
    ///   the sender's identity and carry the event line in `noticeHeader`.
    static func userNotice(from parsed: ParsedLine) -> TwitchMessage? {
        guard parsed.command == "USERNOTICE", let rawChannel = parsed.params.first else { return nil }
        let channel = rawChannel.replacingOccurrences(of: "#", with: "")
        guard !channel.isEmpty else { return nil }

        let kind = noticeKind(forMessageID: parsed.tags["msg-id"])
        let systemText = (parsed.tags["system-msg"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var body = (parsed.trailing ?? parsed.params.dropFirst().joined(separator: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var isAction = false
        if body.hasPrefix("\u{01}ACTION "), body.hasSuffix("\u{01}") {
            isAction = true
            body = String(body.dropFirst(8).dropLast(1))
        }

        let login = parsed.tags["login"] ?? parsed.tags["display-name"]?.lowercased() ?? ""
        let displayName = parsed.tags["display-name"].flatMap { $0.isEmpty ? nil : $0 } ?? login
        let color: Color? = parsed.tags["color"].flatMap { $0.isEmpty ? nil : Color(hex: $0) }
        let id = parsed.tags["id"] ?? UUID().uuidString
        let timestamp = timestamp(from: parsed.tags)
        let isDeleted = parsed.tags["rm-deleted"] == "1"

        // Not one of the highlighted event types: keep the old plain system
        // row (description, plus the user's message if any).
        guard let kind else {
            guard !systemText.isEmpty else { return nil }
            return TwitchMessage(
                id: id, channel: channel, username: "", displayName: "",
                text: body.isEmpty ? systemText : "\(systemText) — \(body)",
                color: nil, badges: [], isAction: false, isSystemMessage: true,
                timestamp: timestamp, emotePositions: [], reply: nil, isDeleted: isDeleted
            )
        }

        if body.isEmpty {
            // Pure event line. The username stays empty so the row is not
            // treated as something this person said (user cards, tab
            // completion, bans); the display name and color are only used to
            // tint the leading name inside the sentence.
            guard !systemText.isEmpty else { return nil }
            return TwitchMessage(
                id: id, channel: channel, username: "", displayName: displayName,
                text: systemText, color: color, badges: [], isAction: false,
                isSystemMessage: true, timestamp: timestamp, emotePositions: [],
                reply: nil, twitchUserID: nil, isDeleted: isDeleted, notice: kind
            )
        }

        return TwitchMessage(
            id: id, channel: channel,
            username: login.isEmpty ? "unknown" : login,
            displayName: displayName.isEmpty ? "unknown" : displayName,
            text: body, color: color, badges: parseBadges(parsed.tags["badges"]),
            isAction: isAction, isSystemMessage: false, timestamp: timestamp,
            emotePositions: parseEmotePositions(parsed.tags["emotes"], in: body),
            reply: nil, twitchUserID: parsed.tags["user-id"], isDeleted: isDeleted,
            notice: kind,
            noticeHeader: kind == .announcement ? "Announcement" : (systemText.isEmpty ? nil : systemText),
            announcementColor: kind == .announcement ? parsed.tags["msg-param-color"].flatMap { $0.isEmpty ? nil : $0.lowercased() } : nil
        )
    }

    /// The recent-message service stamps every historical IRC line with
    /// `rm-received-ts`; use Twitch's original send time when available and
    /// the service receive time for message types that lack `tmi-sent-ts`.
    static func timestamp(from tags: [String: String]) -> Date {
        for key in ["tmi-sent-ts", "rm-received-ts"] {
            if let raw = tags[key], let millis = Double(raw) {
                return Date(timeIntervalSince1970: millis / 1000)
            }
        }
        return Date()
    }

    /// Not marked `private` because `TwitchIRCClient` also needs it to parse
    /// the `badges` tag off of `USERSTATE` lines (our own badges in a channel).
    static func parseBadges(_ raw: String?) -> [TwitchBadge] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.split(separator: ",").compactMap { entry in
            let parts = entry.split(separator: "/")
            guard parts.count == 2 else { return nil }
            return TwitchBadge(setID: String(parts[0]), version: String(parts[1]))
        }
    }

    /// Twitch's `emotes` tag looks like: "25:0-4,6-10/1902:12-16"
    /// (emoteID:startIndex-endIndex[,startIndex-endIndex]/...).
    ///
    /// The indices count Unicode code points, NOT UTF-16 code units. Any
    /// character outside the Basic Multilingual Plane (most emoji) is one
    /// code point for Twitch but two UTF-16 units, so reading the indices as
    /// UTF-16 shifted every emote that follows an emoji and made it render as
    /// plain text. The ranges returned
    /// here are Unicode-scalar aligned `String.Index` values.
    private static func parseEmotePositions(_ raw: String?, in text: String) -> [TwitchMessage.EmotePosition] {
        guard let raw, !raw.isEmpty else { return [] }
        let scalars = text.unicodeScalars
        let scalarCount = scalars.count
        var positions: [TwitchMessage.EmotePosition] = []

        for emoteEntry in raw.split(separator: "/") {
            let idAndRanges = emoteEntry.split(separator: ":")
            guard idAndRanges.count == 2 else { continue }
            let emoteID = String(idAndRanges[0])

            for rangeString in idAndRanges[1].split(separator: ",") {
                let bounds = rangeString.split(separator: "-")
                guard bounds.count == 2,
                      let start = Int(bounds[0]), let end = Int(bounds[1]),
                      start >= 0, start <= end, end < scalarCount else { continue }

                let lower = scalars.index(scalars.startIndex, offsetBy: start)
                let upper = scalars.index(scalars.startIndex, offsetBy: end + 1)
                positions.append(.init(emoteID: emoteID, range: lower..<upper))
            }
        }
        return positions
    }
}

extension Color {
    /// Parses a "#RRGGBB" hex string from Twitch's `color` tag.
    init?(hex: String) {
        var hexString = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        hexString = hexString.replacingOccurrences(of: "#", with: "")
        guard hexString.count == 6, let rgb = UInt64(hexString, radix: 16) else { return nil }
        self.init(
            red: Double((rgb & 0xFF0000) >> 16) / 255,
            green: Double((rgb & 0x00FF00) >> 8) / 255,
            blue: Double(rgb & 0x0000FF) / 255
        )
    }
}
