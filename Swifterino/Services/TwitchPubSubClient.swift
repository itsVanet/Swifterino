import Foundation

/// A channel-points reward redeemed in a joined channel.
struct TwitchRewardRedemption {
    let id: String
    let channelLogin: String
    let userDisplayName: String
    let rewardTitle: String
    let cost: Int
    let redeemedAt: Date
}

/// Receives "X redeemed Y" events for channel-points rewards.
///
/// Twitch chat (IRC) never carries these for rewards without viewer text, and
/// EventSub only delivers them to the broadcaster. The legacy PubSub topic
/// `community-points-channel-v1.<channel id>` is the one that works for any
/// channel and needs no OAuth token. Twitch has announced the shutdown of
/// PubSub for third parties, so this is best-effort: if the topic stops
/// delivering, the rest of the app is unaffected.
///
/// The same socket also carries `pinned-chat-updates-v1.<channel id>`, which
/// announces pinned chat messages (Helix has no viewer-readable equivalent and
/// EventSub has no pin event). It is just as best-effort as the rewards topic.
///
/// Main-actor isolated like the rest of the app (the project's default).
/// Socket reads, pings and reconnects are plain `Task`s that suspend rather
/// than block, so nothing here touches another thread.
final class TwitchPubSubClient {
    /// Fired for every redemption in a channel we are listening to.
    var onRedemption: ((TwitchRewardRedemption) -> Void)?
    /// Fired when a moderator pins, updates or unpins a message in a channel
    /// we are listening to (topic `pinned-chat-updates-v1.<channel id>`).
    var onPinChange: ((TwitchPinEvent) -> Void)?

    private static let url = URL(string: "wss://pubsub-edge.twitch.tv")!
    private static let topicPrefix = "community-points-channel-v1."
    private static let pinTopicPrefix = "pinned-chat-updates-v1."
    /// Twitch rejects LISTENs beyond 50 topics on one connection.
    private static let maxTopics = 50
    /// Twitch requires a PING at least every 5 minutes.
    private static let pingInterval: TimeInterval = 4 * 60
    private static let pongTimeout: TimeInterval = 10

    private let session = URLSession(configuration: .default)
    private var task: URLSessionWebSocketTask?
    /// Bumped for every socket so late results from a dead one are ignored.
    private var generation = 0
    private var isRunning = false
    private var reconnectAttempt = 0
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var pongDeadlineTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    /// Channel login -> numeric channel ID.
    private var channelIDs: [String: String] = [:]
    /// Topics LISTENed on the current socket. A channel now takes two topics
    /// (rewards and pins) against Twitch's limit of `maxTopics` per socket.
    private var listenedTopics: Set<String> = []

    // MARK: - Public API

    func connect() {
        guard !isRunning else { return }
        isRunning = true
        openSocket()
    }

    func disconnect() {
        isRunning = false
        reconnectTask?.cancel()
        reconnectTask = nil
        closeSocket()
    }

    func listen(channelLogin: String, channelID: String) {
        let login = channelLogin.lowercased()
        guard channelIDs[login] != channelID else { return }
        channelIDs[login] = channelID
        if task != nil { subscribe(Self.topics(for: channelID)) }
    }

    func unlisten(channelLogin: String) {
        guard let id = channelIDs.removeValue(forKey: channelLogin.lowercased()) else { return }
        let dropped = Self.topics(for: id).filter { listenedTopics.remove($0) != nil }
        if task != nil, !dropped.isEmpty { sendTopics("UNLISTEN", dropped) }
    }

    // MARK: - Socket lifecycle

    private func openSocket() {
        generation += 1
        let current = generation
        let socket = session.webSocketTask(with: Self.url)
        task = socket
        socket.resume()

        // Rewards first for every channel, then pins, so a long channel list
        // that overflows the topic limit loses pins before it loses rewards.
        listenedTopics.removeAll()
        let ids = Array(channelIDs.values)
        subscribe(ids.map { Self.topicPrefix + $0 } + ids.map { Self.pinTopicPrefix + $0 })

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(on: socket, generation: current)
        }
        pingTask = Task { [weak self] in
            await self?.pingLoop(generation: current)
        }
    }

    private func closeSocket() {
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        pongDeadlineTask?.cancel()
        pongDeadlineTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        listenedTopics.removeAll()
    }

    private func handleDisconnect() {
        closeSocket()
        guard isRunning else { return }
        reconnectAttempt += 1
        let delay = min(120.0, pow(2.0, Double(reconnectAttempt))) + Double.random(in: 0...1)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.isRunning, self.task == nil else { return }
            self.openSocket()
        }
    }

    private func receiveLoop(on socket: URLSessionWebSocketTask, generation current: Int) async {
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                guard current == generation else { return }
                if case let .string(text) = message { handle(text) }
            } catch {
                if current == generation { handleDisconnect() }
                return
            }
        }
    }

    private func pingLoop(generation current: Int) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(Self.pingInterval))
            guard !Task.isCancelled, current == generation else { return }
            sendJSON(["type": "PING"])
            pongDeadlineTask?.cancel()
            pongDeadlineTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.pongTimeout))
                guard !Task.isCancelled, let self, current == self.generation else { return }
                self.handleDisconnect()
            }
        }
    }

    // MARK: - Sending

    /// LISTENs to the topics not yet listened to, as many as still fit.
    private func subscribe(_ topics: [String]) {
        let room = max(0, Self.maxTopics - listenedTopics.count)
        let accepted = topics.filter { !listenedTopics.contains($0) }.prefix(room)
        guard !accepted.isEmpty else { return }
        listenedTopics.formUnion(accepted)
        sendTopics("LISTEN", Array(accepted))
    }

    private func sendTopics(_ type: String, _ topics: [String]) {
        sendJSON([
            "type": type,
            "nonce": UUID().uuidString,
            "data": ["topics": topics]
        ])
    }

    private func sendJSON(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(text)) { _ in }
    }

    // MARK: - Parsing

    private static func topics(for channelID: String) -> [String] {
        [topicPrefix + channelID, pinTopicPrefix + channelID]
    }

    private func handle(_ text: String) {
        guard let envelope = Self.jsonObject(text), let type = envelope["type"] as? String else { return }
        switch type {
        case "PONG":
            pongDeadlineTask?.cancel()
            pongDeadlineTask = nil
            reconnectAttempt = 0
        case "RECONNECT":
            handleDisconnect()
        case "MESSAGE":
            guard let data = envelope["data"] as? [String: Any],
                  let topic = data["topic"] as? String,
                  let payload = data["message"] as? String else { return }
            if topic.hasPrefix(Self.topicPrefix) {
                handleCommunityPoints(channelID: String(topic.dropFirst(Self.topicPrefix.count)), payload: payload)
            } else if topic.hasPrefix(Self.pinTopicPrefix) {
                handlePin(channelID: String(topic.dropFirst(Self.pinTopicPrefix.count)), payload: payload)
            }
        default:
            break
        }
    }

    /// `pin-message`, `update-pin-message` and `unpin-message` events. Unknown
    /// event types and unreadable payloads are ignored.
    private func handlePin(channelID: String, payload: String) {
        guard let outer = Self.jsonObject(payload),
              let type = outer["type"] as? String,
              let login = channelIDs.first(where: { $0.value == channelID })?.key else { return }
        let data = outer["data"] as? [String: Any] ?? [:]
        switch type {
        case "pin-message", "update-pin-message":
            if let pin = PinnedChatMessage.fromPubSub(data: data, channel: login) {
                onPinChange?(.pinned(pin))
            } else if let pinID = data["id"] as? String {
                // An update that carries only the new expiry.
                onPinChange?(.expiryChanged(channel: login, pinID: pinID, endsAt: PinnedChatMessage.date(data["ends_at"])))
            }
        case "unpin-message":
            onPinChange?(.unpinned(channel: login, pinID: data["id"] as? String))
        default:
            break
        }
    }

    private func handleCommunityPoints(channelID: String, payload: String) {
        guard let outer = Self.jsonObject(payload),
              outer["type"] as? String == "reward-redeemed",
              let data = outer["data"] as? [String: Any],
              let redemption = data["redemption"] as? [String: Any],
              let reward = redemption["reward"] as? [String: Any],
              let title = reward["title"] as? String,
              let login = channelIDs.first(where: { $0.value == channelID })?.key else { return }

        let user = redemption["user"] as? [String: Any]
        let name = (user?["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (user?["login"] as? String)
            ?? ""
        guard !name.isEmpty else { return }

        let redeemedAt = (redemption["redeemed_at"] as? String).flatMap(Self.parseDate)
            ?? (data["timestamp"] as? String).flatMap(Self.parseDate)
            ?? Date()
        onRedemption?(TwitchRewardRedemption(
            id: (redemption["id"] as? String) ?? UUID().uuidString,
            channelLogin: login,
            userDisplayName: name,
            rewardTitle: title,
            cost: (reward["cost"] as? NSNumber)?.intValue ?? 0,
            redeemedAt: redeemedAt
        ))
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private nonisolated static func parseDate(_ string: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}
