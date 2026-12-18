import Foundation

/// One slash-command the composer knows about, with who may use it. The
/// composer's suggestion list, `/help` and the role filtering all read this
/// one table; `ChannelStore.parseCommand` implements the behaviour (keep in
/// sync). `/me` is sent as plain chat text.
struct SlashCommand {
    /// Who the command is offered to. Twitch gives VIPs no commands of their
    /// own, so they see the same list as everyone else.
    enum Access: Int, Comparable {
        case everyone, moderator, broadcaster
        static func < (lhs: Access, rhs: Access) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let name: String
    let usage: String
    let summary: String
    let access: Access

    private init(_ name: String, _ usage: String = "", _ summary: String, _ access: Access = .moderator) {
        self.name = name
        self.usage = usage
        self.summary = summary
        self.access = access
    }

    static let all: [SlashCommand] = [
        // Twitch (everyone)
        SlashCommand("/me", "[message]", "Express an action in the third person.", .everyone),
        SlashCommand("/w", "[user] [message]", "Send a whisper.", .everyone),
        SlashCommand("/whisper", "[user] [message]", "Send a whisper.", .everyone),
        SlashCommand("/block", "[username]", "Block a user from interacting with you on Twitch", .everyone),
        SlashCommand("/unblock", "[username]", "Remove user from your block list", .everyone),
        SlashCommand("/color", "[color]", "Change your username color, i.e. blue, green, etc.", .everyone),
        SlashCommand("/help", "[command]", "Get detailed information on using a chat command", .everyone),
        SlashCommand("/mods", "", "Display a list of moderators for this channel", .everyone),
        SlashCommand("/vips", "", "Display a list of VIPs for this channel", .everyone),
        // Channel management (moderators and the broadcaster)
        SlashCommand("/announce", "[message]", "Call attention to your message with a highlight."),
        SlashCommand("/announceblue", "[message]", "Call attention to your message with a blue highlight."),
        SlashCommand("/announcegreen", "[message]", "Call attention to your message with a green highlight."),
        SlashCommand("/announceorange", "[message]", "Call attention to your message with an orange highlight."),
        SlashCommand("/announcepurple", "[message]", "Call attention to your message with a purple highlight."),
        SlashCommand("/ban", "[username] [reason]", "Permanently ban a user from Chat"),
        SlashCommand("/unban", "[username]", "Remove a timeout or a permanent ban on a user"),
        SlashCommand("/clear", "", "Clear chat history for non-Moderator viewers"),
        SlashCommand("/delete", "[message id]", "Delete one chat message"),
        SlashCommand("/emoteonly", "", "Restrict Chat to emote-only messages"),
        SlashCommand("/emoteonlyoff", "", "Turn off emote-only mode"),
        SlashCommand("/followers", "[duration]", "Restrict Chat to followers based on their follow duration"),
        SlashCommand("/followersoff", "", "Turn off followers-only mode"),
        SlashCommand("/mod", "[username]", "Grant moderator status to a user", .broadcaster),
        SlashCommand("/unmod", "[username]", "Revoke moderator status from a user", .broadcaster),
        SlashCommand("/shield", "", "Restrict chat and ban harassing chatters"),
        SlashCommand("/shieldoff", "", "Deactivate Shield Mode"),
        SlashCommand("/shoutout", "[username]", "Highlight a channel for viewers to follow"),
        SlashCommand("/slow", "[duration]", "Limit how frequently users can send messages in Chat"),
        SlashCommand("/slowoff", "", "Turn off slow mode"),
        SlashCommand("/subscribers", "", "Restrict Chat to subscribers"),
        SlashCommand("/subscribersoff", "", "Turn off subscribers-only mode"),
        SlashCommand("/timeout", "[username] [duration] [reason]", "Temporarily ban a user from Chat"),
        SlashCommand("/untimeout", "[username]", "Remove a timeout on a user"),
        SlashCommand("/uniquechat", "", "Prevent users from sending duplicate messages in Chat"),
        SlashCommand("/uniquechatoff", "", "Turn off unique-chat mode"),
        SlashCommand("/user", "[username]", "Display profile information about a user on this channel"),
        SlashCommand("/vip", "[username]", "Grant VIP status to a user", .broadcaster),
        SlashCommand("/unvip", "[username]", "Revoke VIP status from a user", .broadcaster),
        SlashCommand("/warn", "[username] [reason]", "Issue a warning to a user that they must acknowledge before chatting again in this channel.")
    ]

    static func commands(for access: Access) -> [SlashCommand] {
        all.filter { $0.access <= access }
    }

    static func named(_ name: String) -> SlashCommand? {
        let lower = name.lowercased()
        let withSlash = lower.hasPrefix("/") ? lower : "/" + lower
        return all.first { $0.name == withSlash }
    }

    /// Twitch's named chat colors (any account) with the hex each one shows.
    /// Other `#rrggbb` values need Turbo or Prime.
    static let colors: [(name: String, hex: String)] = [
        ("blue", "#0000FF"), ("blue_violet", "#8A2BE2"), ("cadet_blue", "#5F9EA0"),
        ("chocolate", "#D2691E"), ("coral", "#FF7F50"), ("dodger_blue", "#1E90FF"),
        ("firebrick", "#B22222"), ("golden_rod", "#DAA520"), ("green", "#008000"),
        ("hot_pink", "#FF69B4"), ("orange_red", "#FF4500"), ("red", "#FF0000"),
        ("sea_green", "#2E8B57"), ("spring_green", "#00FF7F"), ("yellow_green", "#9ACD32")
    ]

    /// The named color a typed value means ("Hot Pink", "hot-pink", "hotpink"),
    /// or `nil`.
    static func namedColor(_ typed: String) -> (name: String, hex: String)? {
        func key(_ text: String) -> String {
            text.lowercased().filter { $0.isLetter }
        }
        let wanted = key(typed)
        return colors.first { key($0.name) == wanted }
    }

    static func isHexColor(_ text: String) -> Bool {
        text.count == 7 && text.hasPrefix("#") && text.dropFirst().allSatisfy(\.isHexDigit)
    }

    static var colorListText: String {
        "Available colors: " + colors.map(\.name).joined(separator: ", ")
            + ". Turbo and Prime users can also use a hex code like #9146FF."
    }
}
