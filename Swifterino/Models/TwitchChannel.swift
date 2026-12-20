import Foundation
import Observation
import SwiftUI

/// A joined channel tab. Each channel keeps its own scrollback buffer,
/// independent of the underlying single IRC connection.
@Observable
final class TwitchChannel: Identifiable {
    let id: String            // lowercased login name, e.g. "shroud"
    let displayName: String
    /// Label the user gave this channel via the sidebar's "Rename Channel"
    /// (`nil` = none). Only changes what the app shows; the login `id` that
    /// chat, emotes and persistence key on is untouched.
    var customName: String?
    /// What the sidebar and the split pickers show for this channel.
    var title: String { customName ?? displayName }
    /// Bumped whenever the message buffer changes. List views use this to
    /// skip scanning the full scrollback on unrelated SwiftUI updates (for
    /// example, every scroll notification and live resize frame).
    private(set) var messageRevision: UInt64 = 0
    @ObservationIgnored private var messageIDs = Set<String>()
    /// Name colour of each buffered message's sender, by message ID. Not
    /// observed on purpose: a reply row looks up its parent's colour here, and
    /// scanning `messages` from a row's `body` made every reply row re-render
    /// on every incoming message.
    @ObservationIgnored private var senderColorByID: [String: Color] = [:]
    @ObservationIgnored private var isApplyingKnownMessageMutation = false
    var messages: [TwitchMessage] = [] {
        didSet {
            messageRevision &+= 1
            if !isApplyingKnownMessageMutation { rebuildMessageIndexes() }
        }
    }

    /// The sender's name colour of a message still in the buffer (`nil` when
    /// the message is gone or its author never picked one).
    func senderColor(ofMessageID id: String) -> Color? { senderColorByID[id] }

    private func rebuildMessageIndexes() {
        var ids = Set<String>(minimumCapacity: messages.count)
        var colors: [String: Color] = [:]
        for message in messages {
            ids.insert(message.id)
            if let color = message.color { colors[message.id] = color }
        }
        messageIDs = ids
        senderColorByID = colors
    }

    /// Runs one buffer mutation that leaves every message ID in place, without
    /// re-indexing the buffer afterwards.
    private func mutateMessagesKeepingIDs(_ change: (inout [TwitchMessage]) -> Void) {
        var updated = messages
        change(&updated)
        let wasApplying = isApplyingKnownMessageMutation
        isApplyingKnownMessageMutation = true
        messages = updated
        isApplyingKnownMessageMutation = wasApplying
    }

    var isConnected: Bool = false
    /// Lowercased logins Twitch reports as present in this chat right now
    /// (IRC NAMES / JOIN / PART). Feeds the @-mention list; empty when Twitch
    /// doesn't send membership for this chat (large channels).
    private(set) var presentLogins: Set<String> = []
    func setPresent(_ logins: [String]) { presentLogins.formUnion(logins) }
    func userJoined(_ login: String) { presentLogins.insert(login) }
    func userParted(_ login: String) { presentLogins.remove(login) }
    func clearPresence() { presentLogins.removeAll() }
    var unreadCount: Int = 0
    /// Whether the broadcaster is currently streaming, per Twitch's Helix
    /// "Get Streams" endpoint. Kept up to date by `ChannelStore`'s periodic
    /// live-status poll; drives the small red live indicator on the
    /// channel's header bubble.
    var isLive: Bool = false
    /// Whether whichever pane currently displays this channel (if any) is
    /// scrolled to the very bottom of its message list — kept in sync by
    /// `ChatView`. Drives whether a newly-arrived message bumps
    /// `unreadCount`: messages the user can already see arriving at the
    /// bottom of an open chat shouldn't count as unread, but ones they've
    /// scrolled up past should. Starts `false` since a channel isn't
    /// considered "seen" until some pane actually mounts its chat view.
    var isAtBottom: Bool = false

    /// Cap the scrollback so memory doesn't grow unbounded during long sessions.
    /// Set in Settings ▸ Chat (default 1,000).
    static var maxBufferedMessages: Int { AppSettings.shared.scrollbackLimit }

    /// A fixed cap that ignores the setting. Whisper threads use it: they are
    /// saved history, not channel scrollback, so the setting must not shorten them.
    var fixedBufferLimit: Int?
    var bufferLimit: Int { fixedBufferLimit ?? Self.maxBufferedMessages }

    /// Whether a message with this ID is still in the buffer (not trimmed away).
    func containsMessage(id: String) -> Bool {
        messageIDs.contains(id)
    }

    /// Drops the oldest messages beyond the current limit (used when the
    /// scrollback setting is lowered).
    func trimToLimit() {
        // Dropping the oldest row changes the height of the content the user
        // is looking at; at the top of the scrollback that makes the list
        // jump and shake. While they read history the trim is postponed (the
        // buffer may grow to twice the limit, a hard memory bound) and done
        // once they are back at the latest messages.
        let allowed = isReadingHistory ? bufferLimit * 2 : bufferLimit
        let excess = messages.count - allowed
        if excess > 0 {
            removeOldestMessages(isReadingHistory ? messages.count - bufferLimit : excess)
        }
    }

    /// Memory-pressure trim: keeps only the newest `limit` messages, below the
    /// scrollback setting. Skipped while the user reads history here, so the
    /// list under their eyes never shifts.
    func trimBuffer(to limit: Int) {
        guard !isReadingHistory, messages.count > limit else { return }
        removeOldestMessages(messages.count - limit)
        unreadCount = min(unreadCount, messages.count)
    }

    private func removeOldestMessages(_ count: Int) {
        for message in messages.prefix(count) {
            messageIDs.remove(message.id)
            senderColorByID[message.id] = nil
        }
        let wasApplying = isApplyingKnownMessageMutation
        isApplyingKnownMessageMutation = true
        messages.removeFirst(count)
        isApplyingKnownMessageMutation = wasApplying
    }

    /// `true` while a pane shows this channel scrolled away from the latest
    /// messages. Set by `ChatView`.
    var isReadingHistory = false

    // MARK: - Pinned message

    /// The message a moderator pinned in this channel, if any. Set by
    /// `ChannelStore` from the pin PubSub topic, GQL and Helix, and cleared when it
    /// is unpinned or expires.
    var pinnedMessage: PinnedChatMessage?
    /// The pin the user dismissed with the crossed-out eye. Keyed by pin ID,
    /// so a pin that is hidden stays hidden but the next one shows again.
    var hiddenPinID: String?
    /// Whether the pin card is shown in its large form. Kept here rather than
    /// in a pane so every pane showing this channel agrees.
    var isPinExpanded = false

    /// `pinnedMessage`, unless the user hid it.
    var visiblePinnedMessage: PinnedChatMessage? {
        guard let pin = pinnedMessage, pin.id != hiddenPinID else { return nil }
        return pin
    }

    init(loginName: String, displayName: String? = nil) {
        self.id = loginName.lowercased()
        self.displayName = displayName ?? loginName
    }

    /// Returns whether the message was actually added (`false` for a duplicate).
    @discardableResult
    func append(_ message: TwitchMessage) -> Bool {
        // API-sent messages are locally echoed with Twitch's real ID. If the
        // IRC connection later delivers the same message too, retain one row.
        guard !messageIDs.contains(message.id) else { return false }
        isApplyingKnownMessageMutation = true
        messageIDs.insert(message.id)
        if let color = message.color { senderColorByID[message.id] = color }
        messages.append(message)
        trimToLimit()
        isApplyingKnownMessageMutation = false
        return true
    }

    /// Merges recovered (history) messages into this buffer: duplicates by
    /// Twitch message ID are dropped, the result is ordered by send time, and
    /// the cap is re-applied. Used by the Mentions feed, which receives live
    /// messages and history snapshots from several channels.
    func merge(_ incoming: [TwitchMessage]) {
        let fresh = incoming.filter { !messageIDs.contains($0.id) }
        guard !fresh.isEmpty else { return }
        var seenIDs = Set<String>()
        let unique = (messages + fresh).enumerated().filter { seenIDs.insert($0.element.id).inserted }
        let ordered = unique.sorted { left, right in
            if left.element.timestamp == right.element.timestamp {
                return left.offset < right.offset
            }
            return left.element.timestamp < right.element.timestamp
        }
        messages = Array(ordered.suffix(bufferLimit).map(\.element))
    }

    // MARK: - Mentions feed helpers
    //
    // The Mentions feed holds copies of messages from many channels, so the
    // moderation events below must be scoped to the message's source channel.

    /// Marks every message `matches` accepts as deleted, in one mutation of
    /// the buffer (assigning `isDeleted` message by message published a change
    /// and re-indexed the whole buffer once per message).
    private func markDeleted(where matches: (TwitchMessage) -> Bool) {
        guard messages.contains(where: { !$0.isDeleted && matches($0) }) else { return }
        mutateMessagesKeepingIDs { buffer in
            for index in buffer.indices where matches(buffer[index]) {
                buffer[index].isDeleted = true
            }
        }
    }

    func markMessagesDeleted(inChannel channelID: String, fromUsername username: String? = nil) {
        let lowercased = username?.lowercased()
        markDeleted { message in
            guard message.channel == channelID else { return false }
            guard let lowercased else { return true }
            return message.username.lowercased() == lowercased
        }
    }

    func removeMessages(inChannel channelID: String) {
        messages.removeAll { $0.channel == channelID }
        unreadCount = min(unreadCount, messages.count)
    }

    /// Handles a Twitch CLEARMSG event: a single message was deleted by a mod.
    func markMessageDeleted(id: String) {
        markDeleted { $0.id == id }
    }

    /// Handles a Twitch CLEARCHAT event scoped to one user: a timeout or ban,
    /// which retroactively deletes everything that user has said.
    func markAllMessagesDeleted(fromUsername username: String) {
        let lowercased = username.lowercased()
        markDeleted { $0.username.lowercased() == lowercased }
    }

    /// Handles a Twitch CLEARCHAT event with no target user: a full chat clear.
    func markAllMessagesDeleted() {
        markDeleted { _ in true }
    }
}
