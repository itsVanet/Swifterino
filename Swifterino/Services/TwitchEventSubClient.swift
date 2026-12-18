import Foundation

/// A whisper received by the signed-in account (`user.whisper.message`).
struct TwitchWhisperEvent {
    let id: String
    let fromUserID: String
    let fromLogin: String
    let fromDisplayName: String
    let text: String
    let receivedAt: Date
}

/// Receives whispers through Twitch EventSub over WebSocket.
///
/// IRC never delivers whispers to third-party clients and the legacy PubSub
/// whisper topic is gone, so EventSub's `user.whisper.message` is the only
/// supported way to get them. A WebSocket session starts with a
/// `session_welcome` carrying a session ID; the owner must create the
/// subscription against that ID (`onSessionWelcome`) within ten seconds, or
/// Twitch closes the socket.
///
/// Twitch asks clients to follow `session_reconnect` by opening the supplied
/// URL *before* dropping the old socket; subscriptions carry over, so a
/// migrated session is not re-subscribed. Anything else that kills the
/// socket (network loss, keepalive timeout) reconnects from scratch with
/// backoff and asks for a new subscription.
///
/// Main-actor isolated like the rest of the app; reads and timers are plain
/// `Task`s that suspend rather than block.
final class TwitchEventSubClient {
    /// Fired for every whisper delivered to the account.
    var onWhisper: ((TwitchWhisperEvent) -> Void)?
    /// Fired for each brand-new session; the owner subscribes with this ID.
    var onSessionWelcome: ((String) -> Void)?

    private static let defaultURL = URL(string: "wss://eventsub.wss.twitch.tv/ws")!
    /// Added to the keepalive timeout the server announces before the
    /// connection is considered dead.
    private static let keepaliveGrace: TimeInterval = 5
    private static let seenMessageLimit = 200

    private let session = URLSession(configuration: .default)
    private var isRunning = false
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var keepaliveTimeout: TimeInterval = 15

    /// Every socket gets a fresh ID so results from a dead one are ignored.
    private var nextSocketID = 0
    private var activeID = 0
    private var activeSocket: URLSessionWebSocketTask?
    /// The replacement socket while following a `session_reconnect`.
    private var migratingID = 0
    private var migratingSocket: URLSessionWebSocketTask?

    /// EventSub may redeliver a message; remember recent IDs to drop repeats.
    private var seenMessageIDs: [String] = []
    private var seenMessageSet: Set<String> = []

    // MARK: - Public API

    func connect() {
        guard !isRunning else { return }
        isRunning = true
        openSocket(url: Self.defaultURL, migrating: false)
    }

    func disconnect() {
        isRunning = false
        reconnectTask?.cancel()
        reconnectTask = nil
        closeAll()
    }

    // MARK: - Socket lifecycle

    private func openSocket(url: URL, migrating: Bool) {
        nextSocketID += 1
        let id = nextSocketID
        let socket = session.webSocketTask(with: url)
        if migrating {
            migratingID = id
            migratingSocket = socket
        } else {
            activeID = id
            activeSocket = socket
        }
        socket.resume()
        Task { [weak self] in
            await self?.receiveLoop(on: socket, id: id)
        }
    }

    private func closeAll() {
        watchdogTask?.cancel()
        watchdogTask = nil
        activeSocket?.cancel(with: .goingAway, reason: nil)
        migratingSocket?.cancel(with: .goingAway, reason: nil)
        activeSocket = nil
        migratingSocket = nil
        activeID = 0
        migratingID = 0
    }

    private func handleDisconnect() {
        closeAll()
        guard isRunning else { return }
        reconnectAttempt += 1
        let delay = min(60.0, pow(2.0, Double(reconnectAttempt))) + Double.random(in: 0...1)
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.isRunning, self.activeSocket == nil else { return }
            self.openSocket(url: Self.defaultURL, migrating: false)
        }
    }

    private func socketFailed(id: Int) {
        if id == activeID {
            handleDisconnect()
        } else if id == migratingID {
            // The replacement never came up. The old socket stays in use
            // until Twitch closes it, which then triggers a normal reconnect.
            migratingSocket?.cancel(with: .goingAway, reason: nil)
            migratingSocket = nil
            migratingID = 0
        }
    }

    private func receiveLoop(on socket: URLSessionWebSocketTask, id: Int) async {
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                guard id == activeID || id == migratingID else { return }
                switch message {
                case .string(let text): handle(text, from: id)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) { handle(text, from: id) }
                @unknown default: break
                }
            } catch {
                socketFailed(id: id)
                return
            }
        }
    }

    /// Any traffic (including keepalives) proves the connection is alive;
    /// silence for longer than the announced timeout means it is not.
    private func armWatchdog() {
        watchdogTask?.cancel()
        let id = activeID
        let timeout = keepaliveTimeout
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self, id == self.activeID else { return }
            self.handleDisconnect()
        }
    }

    // MARK: - Parsing

    private func handle(_ text: String, from id: Int) {
        guard let envelope = Self.jsonObject(text),
              let metadata = envelope["metadata"] as? [String: Any],
              let type = metadata["message_type"] as? String else { return }
        let payload = envelope["payload"] as? [String: Any] ?? [:]

        if id == activeID { armWatchdog() }
        if let messageID = metadata["message_id"] as? String, !remember(messageID) { return }

        switch type {
        case "session_welcome":
            guard let session = payload["session"] as? [String: Any],
                  let sessionID = session["id"] as? String else { return }
            if id == migratingID {
                // The old socket is retired only now that the new one is
                // confirmed, so no whisper falls into the gap.
                let old = activeSocket
                activeSocket = migratingSocket
                activeID = migratingID
                migratingSocket = nil
                migratingID = 0
                old?.cancel(with: .goingAway, reason: nil)
                armWatchdog()
            } else if id == activeID {
                if let seconds = (session["keepalive_timeout_seconds"] as? NSNumber)?.doubleValue {
                    keepaliveTimeout = seconds + Self.keepaliveGrace
                }
                reconnectAttempt = 0
                armWatchdog()
                onSessionWelcome?(sessionID)
            }

        case "session_reconnect":
            guard id == activeID, migratingSocket == nil,
                  let session = payload["session"] as? [String: Any],
                  let urlString = session["reconnect_url"] as? String,
                  let url = URL(string: urlString) else { return }
            openSocket(url: url, migrating: true)

        case "notification":
            guard metadata["subscription_type"] as? String == "user.whisper.message" else { return }
            handleWhisper(metadata: metadata, payload: payload)

        default:
            // session_keepalive only needs the watchdog re-armed above;
            // revocation leaves nothing to do for a single subscription.
            break
        }
    }

    private func handleWhisper(metadata: [String: Any], payload: [String: Any]) {
        guard let event = payload["event"] as? [String: Any],
              let whisperID = event["whisper_id"] as? String,
              let fromID = event["from_user_id"] as? String,
              let fromLogin = event["from_user_login"] as? String,
              let whisper = event["whisper"] as? [String: Any],
              let text = whisper["text"] as? String,
              !fromLogin.isEmpty else { return }
        let name = (event["from_user_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fromLogin
        let receivedAt = (metadata["message_timestamp"] as? String).flatMap(Self.parseDate) ?? Date()
        onWhisper?(TwitchWhisperEvent(
            id: whisperID,
            fromUserID: fromID,
            fromLogin: fromLogin,
            fromDisplayName: name,
            text: text,
            receivedAt: receivedAt
        ))
    }

    /// Returns false for a message ID that was already processed.
    private func remember(_ messageID: String) -> Bool {
        guard seenMessageSet.insert(messageID).inserted else { return false }
        seenMessageIDs.append(messageID)
        if seenMessageIDs.count > Self.seenMessageLimit {
            seenMessageSet.remove(seenMessageIDs.removeFirst())
        }
        return true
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
