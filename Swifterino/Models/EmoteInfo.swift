import Foundation

/// `nonisolated` (like `EmoteInfo`): emote sets are parsed on background
/// threads, and the module's default isolation is the main actor.
nonisolated enum EmoteSource: String {
    case twitchNative   // came with position ranges in the IRC `emotes` tag
    case sevenTV
    case bttv
    case ffz
}

/// A single emote, regardless of which provider it came from.
/// `name` is the literal text a user types (e.g. "Kappa", "PogChamp") —
/// used to match third-party emotes by word. Twitch-native emotes are matched
/// by IRC-provided index range instead, so `name` is mostly informational for those.
nonisolated struct EmoteInfo: Identifiable, Hashable {
    let id: String
    let name: String
    let imageURL: URL
    let source: EmoteSource

    // Optional metadata, filled in by providers that report it (7TV for all
    // of it, FFZ for the size). `nil` means "unknown", never "zero".
    /// Pixel size of the file `imageURL` points at. Only the aspect ratio is
    /// used, to reserve layout space before the image has loaded.
    var pixelWidth: Int? = nil
    var pixelHeight: Int? = nil
    /// Frames in `imageURL`'s file (1 = still image).
    var frameCount: Int? = nil
    /// Bytes of `imageURL`'s file.
    var fileSize: Int? = nil
    /// Drawn on top of the previous emote instead of taking its own slot.
    var isZeroWidth = false

    /// Unique per displayed entry. `id` alone is not: 7TV lets one emote sit
    /// in a set under several names (aliases), so the same `id` legitimately
    /// appears more than once in a list.
    var listKey: String { "\(source.rawValue):\(id):\(name)" }

    static func twitchNative(id: String, name: String? = nil) -> EmoteInfo {
        // Twitch's CDN serves emote images directly by ID — no API lookup needed.
        // Scale "2.0" gives a decent balance of sharpness vs. size for chat-line height.
        let url = URL(string: "https://static-cdn.jtvnw.net/emoticons/v2/\(id)/default/dark/2.0")!
        return EmoteInfo(id: id, name: name ?? id, imageURL: url, source: .twitchNative)
    }

    /// A sharper rendition for the picker's 32 pt thumbnails on Retina
    /// screens; Twitch's CDN serves the same emote at "3.0" too.
    var pickerImageURL: URL {
        guard source == .twitchNative,
              imageURL.absoluteString.hasSuffix("/2.0"),
              let url = URL(string: String(imageURL.absoluteString.dropLast(3)) + "3.0") else { return imageURL }
        return url
    }
}
