import SwiftUI

/// A single chat message, already parsed from raw IRC into something the UI can render directly.
struct TwitchMessage: Identifiable, Equatable {
    let id: String
    let channel: String
    let username: String
    let displayName: String
    let text: String
    var color: Color?
    var badges: [TwitchBadge]
    let isAction: Bool          // /me messages
    let isSystemMessage: Bool   // join/part/notices, rendered differently
    let timestamp: Date
    let emotePositions: [EmotePosition]
    /// Native Twitch reply metadata received in IRCv3 tags. It intentionally
    /// carries a preview of the parent so a reply can still render after the
    /// original has fallen out of this client's local scrollback buffer.
    let reply: TwitchReply?
    /// Twitch's stable numeric account ID from the IRC `user-id` tag. 7TV's
    /// current user API resolves active cosmetics by platform ID, not login.
    var twitchUserID: String? = nil
    /// True once Twitch tells us this message was deleted (CLEARMSG) or its
    /// author was timed out/banned (CLEARCHAT). Kept visible but struck
    /// through, rather than being removed from the scrollback.
    var isDeleted: Bool = false
    /// Set for rows Twitch marks as channel events (subscriptions, raids,
    /// announcements, cheers). Such rows get the purple highlight.
    var notice: TwitchNoticeKind? = nil
    /// Event line shown above the sender's own message: Twitch's
    /// `system-msg` for a resub with a message, or "Announcement".
    var noticeHeader: String? = nil
    /// Set for a channel-points "X redeemed Y" row (`notice == .redemption`,
    /// `isSystemMessage`). A reward's attached viewer text is a normal chat
    /// message that only carries `notice == .redemption` for its colour.
    var redemption: TwitchRedemption? = nil
    /// An announcement's `msg-param-color`, lowercased: `blue`, `green`,
    /// `orange` or `purple`; `nil` for the default (primary) announcement.
    var announcementColor: String? = nil

    /// A subscription or announcement line is not an ordinary chat message
    /// Twitch accepts as a reply parent.
    var acceptsReplies: Bool {
        !isSystemMessage && (notice == nil || notice == .bits
            || notice == .highlightedMessage || notice == .firstMessage
            || notice == .redemption)
    }

    /// An ordinary chat line a moderator can delete: no event notice, or the
    /// text a viewer attached to a reward redemption (a real chat message,
    /// unlike the "X redeemed Y" row, which is `isSystemMessage`).
    var isDeletableChatLine: Bool {
        notice == nil || (!isSystemMessage && notice == .redemption)
    }

    /// Emote occurrence within the raw message text, as sent by Twitch's `emotes` IRC tag.
    struct EmotePosition: Equatable {
        let emoteID: String
        let range: Range<String.Index>
    }
}

/// Channel events that are highlighted in chat: subscription / raid /
/// announcement / bits highlights.
enum TwitchNoticeKind: Equatable {
    case subscription
    case raid
    case announcement
    case bits
    /// A message sent with the channel-points "Highlight My Message" reward
    /// (PRIVMSG tag `msg-id=highlighted-message`).
    case highlightedMessage
    /// Viewer milestones such as watch streaks (`viewermilestone`).
    case milestone
    /// A chatter's very first message in this channel (`first-msg=1`).
    case firstMessage
    /// "X redeemed Y" for a channel-points reward, delivered by
    /// `TwitchPubSubClient` rather than chat.
    case redemption
}

/// What a channel-points redemption row shows after the redeemer's name.
struct TwitchRedemption: Equatable {
    let title: String
    let cost: Int
}

/// Twitch's `reply-parent-*` IRCv3 tags, normalized for both received and
/// locally-sent messages. `parentMessageID` is the value Twitch requires when
/// sending a reply; the other fields are display metadata, not parsed text.
struct TwitchReply: Equatable {
    let parentMessageID: String
    let parentLogin: String
    let parentDisplayName: String
    let parentMessageText: String

    init?(parentMessageID: String, parentLogin: String?, parentDisplayName: String?, parentMessageText: String?) {
        guard !parentMessageID.isEmpty else { return nil }
        self.parentMessageID = parentMessageID
        self.parentLogin = parentLogin ?? ""
        self.parentDisplayName = parentDisplayName ?? parentLogin ?? "Unknown"
        self.parentMessageText = parentMessageText ?? ""
    }

    init(message: TwitchMessage) {
        parentMessageID = message.id
        parentLogin = message.username
        parentDisplayName = message.displayName
        parentMessageText = message.text
    }
}

struct TwitchBadge: Identifiable, Equatable {
    var id: String { "\(setID)/\(version)" }
    let setID: String   // e.g. "broadcaster", "moderator", "subscriber"
    let version: String
}
