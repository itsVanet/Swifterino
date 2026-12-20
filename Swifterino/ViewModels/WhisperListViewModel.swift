import SwiftUI

/// One row of the Whispers list: a conversation and, while searching, its
/// newest message matching the search.
struct WhisperListEntry: Identifiable {
    let conversation: TwitchChannel
    let match: TwitchMessage?
    var id: String { conversation.id }
}

/// Logic of the Whispers pane: which conversations the search keeps, and
/// opening one. `WhisperListView` draws it.
///
/// Searching looks through every message of every conversation, with a
/// case- and diacritic-insensitive comparison. It is remembered, so a
/// re-evaluation of the view (an inset change, an unrelated update) costs
/// nothing, and as the search text grows, only the conversations that matched
/// the shorter text are searched again: a message containing "abc" also
/// contains "ab".
@Observable
final class WhisperListViewModel {
    @ObservationIgnored private let store: ChannelStore
    @ObservationIgnored private let paneID: SplitPane.ID

    init(store: ChannelStore, paneID: SplitPane.ID) {
        self.store = store
        self.paneID = paneID
    }

    static let matchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    // MARK: - Rows

    /// What the list holds, so a remembered search is only reused while the
    /// conversations and their messages are unchanged.
    private struct ThreadState: Equatable {
        let conversation: ObjectIdentifier
        let revision: UInt64
    }

    private struct Remembered {
        let query: String
        let threads: [ThreadState]
        let rows: [WhisperListEntry]
    }

    @ObservationIgnored private var remembered: Remembered?

    /// Every conversation, newest activity first, or while searching only the
    /// ones whose person (display name or login) or any message matches
    /// `query`. Each carries its newest matching message, if any, which the
    /// row previews and opening jumps to.
    func rows(query: String) -> [WhisperListEntry] {
        let conversations = store.whispers.conversations
        guard !query.isEmpty else {
            return conversations.map { WhisperListEntry(conversation: $0, match: nil) }
        }
        let threads = conversations.map { ThreadState(conversation: ObjectIdentifier($0), revision: $0.messageRevision) }
        if let remembered, remembered.threads == threads, remembered.query == query {
            return remembered.rows
        }

        var candidates = conversations
        if let remembered, remembered.threads == threads, !remembered.query.isEmpty, query.hasPrefix(remembered.query) {
            let previous = Set(remembered.rows.map(\.id))
            candidates = conversations.filter { previous.contains($0.id) }
        }
        let rows = candidates.compactMap { entry(for: $0, query: query) }
        remembered = Remembered(query: query, threads: threads, rows: rows)
        return rows
    }

    private func entry(for conversation: TwitchChannel, query: String) -> WhisperListEntry? {
        let match = conversation.messages.last { message in
            !message.isSystemMessage && message.text.range(of: query, options: Self.matchOptions) != nil
        }
        let peer = ChannelStore.whisperPeerLogin(fromConversationID: conversation.id) ?? conversation.id
        let nameMatches = conversation.displayName.range(of: query, options: Self.matchOptions) != nil
            || peer.range(of: query, options: Self.matchOptions) != nil
        guard match != nil || nameMatches else { return nil }
        return WhisperListEntry(conversation: conversation, match: match)
    }

    // MARK: - Actions

    /// A message match opens the conversation scrolled to that message (it
    /// flashes); otherwise the conversation opens at its latest messages.
    func open(_ row: WhisperListEntry) {
        if let match = row.match {
            store.showWhisperMessage(conversationID: row.conversation.id, messageID: match.id, inPane: paneID)
        } else {
            store.setChannel(forPane: paneID, channelID: row.conversation.id)
            store.activePaneID = paneID
        }
    }
}
