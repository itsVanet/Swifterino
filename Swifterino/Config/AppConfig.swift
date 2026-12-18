import Foundation

/// Central place for app-wide configuration.
///
/// SETUP:
/// 1. Go to https://dev.twitch.tv/console/apps and register a new application.
/// 2. Set the OAuth Redirect URL to exactly: http://localhost:3000
///    (Twitch requires HTTPS for redirect URIs, with one exception: plain
///    http://localhost is allowed. A custom scheme like twitchchat://auth
///    can no longer be registered directly in the console.)
/// 3. Copy the generated Client ID below.
enum AppConfig {
    /// Your Twitch application's Client ID (from dev.twitch.tv/console/apps)
    static let twitchClientID = "0xeb7jqyeriz80b7edwb0imudkm582"

    /// Must exactly match the Redirect URL registered in the Twitch Developer Console.
    /// ASWebAuthenticationSession intercepts this itself (it watches the auth
    /// session's own navigations), so nothing actually needs to be listening
    /// on this port, and no Info.plist URL scheme registration is needed.
    static let redirectURI = "http://localhost:3000"

    /// Scopes requested at login. Extend this as we add moderation/API features.
    /// - chat:read / chat:edit -> IRC chat read+send
    /// - user:write:chat -> Send Chat Message API (including native replies)
    /// - moderator:manage:banned_users -> /ban and /timeout (Helix "Ban User")
    /// - channel:moderate -> mod-only chat commands
    /// - user:manage:whispers -> /whisper (Helix "Send Whisper")
    /// - channel:manage:moderators -> /mod (Helix "Add Channel Moderator")
    /// - channel:manage:vips -> /vip (Helix "Add Channel VIP")
    /// - user:read:emotes -> the picker's Subs tab (Helix "Get User Emotes")
    /// - user:read:moderated_channels -> notices at once when you are made (or
    ///   stop being) a moderator while the app is open (Helix "Get Moderated Channels")
    /// - moderator:manage:announcements -> /announce
    /// - moderator:manage:chat_settings -> /slow, /followers, /subscribers, /emoteonly, /uniquechat
    /// - moderator:manage:shield_mode -> /shield
    /// - moderator:manage:shoutouts -> /shoutout
    /// - moderator:manage:warnings -> /warn
    /// - user:manage:blocked_users -> /block, /unblock
    /// - user:manage:chat_color -> /color
    /// - moderation:read, channel:read:vips -> /mods, /vips
    static let oauthScopes = [
        "chat:read",
        "chat:edit",
        "user:write:chat",
        "channel:moderate",
        "moderator:manage:banned_users",
        "moderator:manage:chat_messages",
        "user:manage:whispers",
        "channel:manage:moderators",
        "channel:manage:vips",
        "user:read:emotes",
        "user:read:moderated_channels",
        "moderator:manage:announcements",
        "moderator:manage:chat_settings",
        "moderator:manage:shield_mode",
        "moderator:manage:shoutouts",
        "moderator:manage:warnings",
        "user:manage:blocked_users",
        "user:manage:chat_color",
        "moderation:read",
        "channel:read:vips"
    ]

    static let twitchIRCWebSocketURL = URL(string: "wss://irc-ws.chat.twitch.tv:443")!
    static let twitchHelixBaseURL = URL(string: "https://api.twitch.tv/helix")!
}
