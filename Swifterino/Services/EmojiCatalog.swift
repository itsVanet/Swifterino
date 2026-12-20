import Foundation

/// The emoji macOS knows, with `:shortcode:` names, for the emoji bar and
/// Tab completion. Built once from the Unicode database the system ships
/// (`Unicode.Scalar.Properties`): every single-character emoji, named after
/// its Unicode name ("smiling face with open mouth" -> `smiling_face_with_open_mouth`),
/// plus a handful of short everyday aliases (`smile`, `joy`, `fire`, ...).
/// Multi-character emoji (flags, skin tones, ZWJ families) are not included.
final class EmojiCatalog {
    static let shared = EmojiCatalog()

    struct Entry {
        let name: String
        let emoji: String
    }

    private let entries: [Entry]
    private let byName: [String: String]

    /// Compiled once: `expand` runs on every draft change that holds a colon.
    private static let shortcodeRegex = try? NSRegularExpression(pattern: ":([A-Za-z0-9_+\\-]+):")

    private static let aliases: [(String, String)] = [
        ("smile", "😄"), ("grin", "😁"), ("joy", "😂"), ("laughing", "😆"), ("wink", "😉"),
        ("blush", "😊"), ("heart_eyes", "😍"), ("kissing_heart", "😘"), ("sunglasses", "😎"),
        ("thinking", "🤔"), ("cry", "😢"), ("sob", "😭"), ("angry", "😠"), ("rage", "😡"),
        ("scream", "😱"), ("sleeping", "😴"), ("skull", "💀"), ("poop", "💩"), ("clown", "🤡"),
        ("heart", "❤️"), ("fire", "🔥"), ("100", "💯"), ("tada", "🎉"), ("rocket", "🚀"),
        ("thumbsup", "👍"), ("thumbsdown", "👎"), ("clap", "👏"), ("pray", "🙏"), ("wave", "👋"),
        ("ok_hand", "👌"), ("muscle", "💪"), ("eyes", "👀"), ("star", "⭐️"),
        ("check", "✅"), ("x", "❌")
    ]

    private init() {
        var list: [Entry] = []
        var seen = Set<String>()
        var names: [String: String] = [:]
        func add(_ name: String, _ emoji: String) {
            guard names[name] == nil else { return }
            names[name] = emoji
            // One entry per character: the first (alias or name) wins.
            if seen.insert(emoji).inserted { list.append(Entry(name: name, emoji: emoji)) }
        }
        for (name, emoji) in Self.aliases { add(name, emoji) }

        for value in UInt32(0xA9)...UInt32(0x1FAFF) {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let properties = scalar.properties
            guard properties.isEmoji,
                  !properties.isEmojiModifier,
                  !(0x1F1E6...0x1F1FF).contains(value),   // regional indicators (flag halves)
                  let rawName = properties.name else { continue }
            // Emoji presentation by default; the rest need VS16 to draw as emoji.
            var character = String(scalar)
            if !properties.isEmojiPresentation { character += "\u{FE0F}" }
            let name = rawName.lowercased()
                .replacingOccurrences(of: " ", with: "_")
                .replacingOccurrences(of: "-", with: "_")
            add(name, character)
        }
        entries = list
        byName = names
    }

    /// Emoji whose shortcode starts with `prefix`, then ones where a later
    /// word of the name does ("face" finds `grinning_face` after `face_...`).
    func matches(prefix: String, limit: Int = 200) -> [Entry] {
        let lower = prefix.lowercased()
        guard !lower.isEmpty, lower.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "+" || $0 == "-" }) else { return [] }
        var starts: [Entry] = []
        var words: [Entry] = []
        for entry in entries {
            if entry.name.hasPrefix(lower) {
                starts.append(entry)
            } else if entry.name.contains("_" + lower) {
                words.append(entry)
            }
            if starts.count >= limit { break }
        }
        return Array((starts + words).prefix(limit))
    }

    /// Replaces finished `:shortcode:` words in `text` with their emoji.
    /// With `limit` (the caret), only a shortcode followed by whitespace that
    /// lies before the caret counts — i.e. the space has just been typed.
    /// Without it (sending), a shortcode at the very end counts too.
    /// Returns `nil` when nothing changed.
    func expand(_ text: String, before limit: String.Index?) -> (text: String, removedBeforeCaret: Int)? {
        guard text.contains(":"), let regex = Self.shortcodeRegex else { return nil }
        var result = text
        var removed = 0
        var changed = false
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: text),
                  let nameRange = Range(match.range(at: 1), in: text),
                  let emoji = byName[text[nameRange].lowercased()] else { continue }
            let following = range.upperBound
            if let limit {
                guard following < text.endIndex, text[following].isWhitespace, following < limit else { continue }
            } else {
                guard following == text.endIndex || text[following].isWhitespace else { continue }
            }
            // `range` indexes `text`, which is what `result` still equals
            // left of the matches replaced so far (they are processed last to first).
            let lower = result.index(result.startIndex, offsetBy: text.distance(from: text.startIndex, to: range.lowerBound))
            let upper = result.index(lower, offsetBy: text.distance(from: range.lowerBound, to: range.upperBound))
            result.replaceSubrange(lower..<upper, with: emoji)
            removed += text.distance(from: range.lowerBound, to: range.upperBound) - 1
            changed = true
        }
        return changed ? (result, removed) : nil
    }
}
