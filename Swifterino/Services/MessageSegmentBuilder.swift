import Foundation

enum MessageSegment {
    case text(String)
    case emote(EmoteInfo)
}

enum MessageSegmentBuilder {
    /// Combines Twitch's native emote index ranges (exact, from the IRC tag)
    /// with word-based matching against third-party emote names (7TV/BTTV/FFZ)
    /// to produce a flat list of segments ready for rendering.
    static func segments(for message: TwitchMessage, emoteManager: EmoteManager) -> [MessageSegment] {
        // Native Twitch emotes are keyed by their start offset, counted in
        // Unicode scalars (Twitch's indices are code points, see
        // `IRCMessageParser.parseEmotePositions`), so we can match them
        // against each whitespace-separated word as we walk the text.
        let scalarView = message.text.unicodeScalars
        var nativeEmoteByStartOffset: [Int: String] = [:]
        for position in message.emotePositions {
            let offset = scalarView.distance(from: scalarView.startIndex, to: position.range.lowerBound)
            nativeEmoteByStartOffset[offset] = position.emoteID
        }

        var segments: [MessageSegment] = []
        var pendingTextWords: [String] = []
        var currentOffset = 0

        func flushPendingText() {
            guard !pendingTextWords.isEmpty else { return }
            segments.append(.text(pendingTextWords.joined(separator: " ")))
            pendingTextWords = []
        }

        let words = message.text.split(separator: " ", omittingEmptySubsequences: false)
        for wordSub in words {
            let word = String(wordSub)
            defer {
                // +1 accounts for the space separator between words.
                currentOffset += word.unicodeScalars.count + 1
            }
            guard !word.isEmpty else { continue }

            if let nativeID = nativeEmoteByStartOffset[currentOffset] {
                flushPendingText()
                // IRC positions identify the CDN asset; the actual word is
                // retained as the hover name (including in our own messages).
                segments.append(.emote(.twitchNative(id: nativeID, name: word)))
            } else if let thirdParty = emoteManager.lookup(word: word, inChannel: message.channel) {
                flushPendingText()
                segments.append(.emote(thirdParty))
            } else {
                pendingTextWords.append(word)
            }
        }
        flushPendingText()
        return segments
    }
}
