import Foundation
import Observation

/// Whisper conversations, one `TwitchChannel` per person.
///
/// Reusing `TwitchChannel` (with the reserved ID `ChannelStore.whisperConversationID`)
/// lets `ChatView`, `ChatInputView` and the pane machinery handle a whisper
/// thread exactly like any other chat: scroll-follow, unread counting, input
/// height insets. Each message's `username` is its *sender*, so a bubble is
/// "mine" when that equals the signed-in login.
///
/// Twitch has no API for whisper history, so the only history is what this
/// client has seen: incoming whispers (EventSub) and ones sent from here are
/// saved to disk per account and reloaded at launch. Whispers sent or
/// received while the app was not running or connected are not recoverable.
@Observable
final class WhisperStore {
    /// Most recently active first.
    private(set) var conversations: [TwitchChannel] = []
    /// Why incoming whispers can't be received right now, if they can't.
    var receiveError: String?

    var totalUnread: Int { conversations.reduce(0) { $0 + $1.unreadCount } }

    /// Whisper threads keep their own cap, independent of Settings ▸ Chat ▸ Scrollback.
    private static let whisperBufferLimit = 1000

    private var selfLogin: String?
    private var writeTask: Task<Void, Never>?

    // MARK: - Lookup

    func conversation(forID id: String) -> TwitchChannel? {
        conversations.first { $0.id == id }
    }

    /// Finds or creates the thread with `login`. A new, still-empty thread is
    /// listed immediately but only saved once it has a message.
    @discardableResult
    func openConversation(login: String, displayName: String?) -> TwitchChannel {
        let id = ChannelStore.whisperConversationID(for: login)
        if let existing = conversation(forID: id) { return existing }
        let conversation = TwitchChannel(loginName: id, displayName: displayName ?? login)
        conversation.fixedBufferLimit = Self.whisperBufferLimit
        conversations.insert(conversation, at: 0)
        return conversation
    }

    // MARK: - Messages

    /// Returns whether the whisper was new (`false` for a duplicate delivery).
    @discardableResult
    func receive(_ event: TwitchWhisperEvent) -> Bool {
        let conversation = openConversation(login: event.fromLogin, displayName: event.fromDisplayName)
        let message = TwitchMessage(
            id: event.id,
            channel: conversation.id,
            username: event.fromLogin.lowercased(),
            displayName: event.fromDisplayName,
            text: event.text,
            color: nil,
            badges: [],
            isAction: false,
            isSystemMessage: false,
            timestamp: event.receivedAt,
            emotePositions: [],
            reply: nil,
            twitchUserID: event.fromUserID
        )
        guard conversation.append(message) else { return false }
        if !conversation.isAtBottom { conversation.unreadCount += 1 }
        moveToFront(conversation)
        persist()
        return true
    }

    /// Adds a whisper this account just sent (Twitch confirmed it).
    func appendSent(_ text: String, to conversation: TwitchChannel, senderUserID: String?) {
        guard let selfLogin else { return }
        conversation.append(TwitchMessage(
            id: UUID().uuidString,
            channel: conversation.id,
            username: selfLogin.lowercased(),
            displayName: selfLogin,
            text: text,
            color: nil,
            badges: [],
            isAction: false,
            isSystemMessage: false,
            timestamp: Date(),
            emotePositions: [],
            reply: nil,
            twitchUserID: senderUserID
        ))
        moveToFront(conversation)
        persist()
    }

    /// A local, unsaved note in the thread (e.g. a failed send).
    func appendNotice(_ text: String, to conversation: TwitchChannel) {
        conversation.append(TwitchMessage(
            id: UUID().uuidString,
            channel: conversation.id,
            username: "",
            displayName: "",
            text: text,
            color: nil,
            badges: [],
            isAction: false,
            isSystemMessage: true,
            timestamp: Date(),
            emotePositions: [],
            reply: nil
        ))
    }

    private func moveToFront(_ conversation: TwitchChannel) {
        guard let index = conversations.firstIndex(where: { $0.id == conversation.id }), index != 0 else { return }
        conversations.insert(conversations.remove(at: index), at: 0)
    }

    // MARK: - Persistence

    private struct StoredMessage: Codable {
        let id: String
        let from: String
        let fromName: String
        let text: String
        let timestamp: Date
        let userID: String?
    }

    private struct StoredConversation: Codable {
        let peer: String
        let displayName: String
        let messages: [StoredMessage]
    }

    /// Loads the saved threads of `login`. Called on every sign-in, so a
    /// different account never sees another account's whispers.
    func configure(login: String) {
        selfLogin = login
        receiveError = nil
        conversations = []
        guard let url = Self.fileURL(login: login),
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([StoredConversation].self, from: data) else { return }
        conversations = stored.map { item in
            let id = ChannelStore.whisperConversationID(for: item.peer)
            let conversation = TwitchChannel(loginName: id, displayName: item.displayName)
            conversation.fixedBufferLimit = Self.whisperBufferLimit
            conversation.merge(item.messages.map { saved in
                TwitchMessage(
                    id: saved.id,
                    channel: id,
                    username: saved.from,
                    displayName: saved.fromName,
                    text: saved.text,
                    color: nil,
                    badges: [],
                    isAction: false,
                    isSystemMessage: false,
                    timestamp: saved.timestamp,
                    emotePositions: [],
                    reply: nil,
                    twitchUserID: saved.userID
                )
            })
            return conversation
        }
    }

    private func persist() {
        guard let selfLogin, let url = Self.fileURL(login: selfLogin) else { return }
        let stored: [StoredConversation] = conversations.compactMap { conversation in
            let messages = conversation.messages.filter { !$0.isSystemMessage }
            guard !messages.isEmpty,
                  let peer = ChannelStore.whisperPeerLogin(fromConversationID: conversation.id) else { return nil }
            return StoredConversation(
                peer: peer,
                displayName: conversation.displayName,
                messages: messages.map {
                    StoredMessage(id: $0.id, from: $0.username, fromName: $0.displayName,
                                  text: $0.text, timestamp: $0.timestamp, userID: $0.twitchUserID)
                }
            )
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        // Writes are chained so an older snapshot can never land after a
        // newer one.
        let previous = writeTask
        writeTask = Task.detached(priority: .utility) {
            await previous?.value
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func fileURL(login: String) -> URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) else { return nil }
        let directory = base.appendingPathComponent("Swifterino", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("whispers-\(login.lowercased()).json")
    }
}
