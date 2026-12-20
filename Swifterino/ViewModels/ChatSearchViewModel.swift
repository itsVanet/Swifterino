import Foundation
import Observation

/// The matches of an in-chat search: the query, the messages containing it
/// (newest first, so "1 of N" is the newest) and which one is current.
///
/// Searching compares every message's text and sender with a case- and
/// diacritic-insensitive match, three searches per message. So the work is
/// kept to what actually changed:
/// - extending the query ("ab" → "abc") re-tests only the previous matches,
///   since a message containing "abc" contains "ab";
/// - a new message while the query is open scans only the messages after the
///   last one scanned, and drops matches trimmed out of the buffer;
/// - anything else (a shorter or different query) scans the buffer once.
@Observable
final class ChatSearchViewModel {
    private(set) var query = ""

    /// Messages containing the query, newest first.
    private var matches: [TwitchMessage] = []
    private(set) var currentID: String?

    private struct Scan {
        let needle: String
        let revision: UInt64
        let lastMessageID: String?
    }

    @ObservationIgnored private var lastScan: Scan?

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var matchCount: Int { matches.count }

    /// Index of the current match, 0 = newest.
    var position: Int? {
        currentID.flatMap { id in matches.firstIndex { $0.id == id } }
    }

    var canGoOlder: Bool { position.map { $0 + 1 < matches.count } ?? false }
    var canGoNewer: Bool { position.map { $0 > 0 } ?? false }

    // MARK: - Updating

    /// Updates the query and its matches together, so the counter never shows
    /// "No results" for a frame while typing. The newest match becomes current.
    func setQuery(_ newValue: String, channel: TwitchChannel) {
        query = newValue
        refresh(channel: channel, keepingCurrent: false)
    }

    /// New messages can add matches (or trim the current one); the current
    /// match stays where it is and only the list and counter are updated.
    func messagesDidChange(channel: TwitchChannel) {
        guard !trimmedQuery.isEmpty else { return }
        refresh(channel: channel, keepingCurrent: true)
    }

    private func refresh(channel: TwitchChannel, keepingCurrent: Bool) {
        let needle = trimmedQuery
        guard !needle.isEmpty else {
            matches = []
            currentID = nil
            lastScan = nil
            return
        }
        let messages = channel.messages

        if let scan = lastScan, scan.needle == needle,
           let lastID = scan.lastMessageID,
           let scanned = messages.lastIndex(where: { $0.id == lastID }) {
            // Same query: only what arrived since, plus the old matches that
            // are still in the buffer.
            let fresh = messages[(scanned + 1)...].reversed().filter { Self.message($0, contains: needle) }
            matches = fresh + matches.filter { channel.containsMessage(id: $0.id) }
        } else if let scan = lastScan, scan.revision == channel.messageRevision,
                  needle.hasPrefix(scan.needle) {
            // The query was extended over an unchanged buffer.
            matches = matches.filter { Self.message($0, contains: needle) }
        } else {
            matches = messages.reversed().filter { Self.message($0, contains: needle) }
        }
        lastScan = Scan(needle: needle, revision: channel.messageRevision, lastMessageID: messages.last?.id)

        if keepingCurrent, let currentID, matches.contains(where: { $0.id == currentID }) { return }
        currentID = matches.first?.id
    }

    /// Case- and diacritic-insensitive, over the text and the sender's name.
    private static func message(_ message: TwitchMessage, contains needle: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return message.text.range(of: needle, options: options) != nil
            || message.displayName.range(of: needle, options: options) != nil
            || message.username.range(of: needle, options: options) != nil
    }

    // MARK: - Navigation

    /// Moves to the next older (`older == true`) or newer match and returns
    /// its ID, for the caller to scroll to. At either end it returns the
    /// current match again, which re-centers it: also what Return does for a
    /// single match after the user has scrolled away.
    func step(older: Bool) -> String? {
        guard let position else { return nil }
        let target = older ? position + 1 : position - 1
        let id = matches.indices.contains(target) ? matches[target].id : matches[position].id
        currentID = id
        return id
    }
}
