import Foundation
import Observation

/// Manages a single Twitch IRC-over-WebSocket connection shared by every
/// joined channel. Twitch multiplexes all joined channels over one socket,
/// so this mirrors that: one client, many channel listeners.
@Observable
final class TwitchIRCClient: NSObject {
    private(set) var isConnected = false
    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession!

    private var oauthToken: String
    private var login: String
    private var reconnectAttempt = 0
    private var joinedChannels: Set<String> = []
    private var shouldReconnect = true

    /// Fired for every fully parsed chat message. The view layer / channel
    /// store subscribes to this and routes messages into the right channel buffer.
    var onMessage: ((TwitchMessage) -> Void)?
    /// Fires right after `onMessage` with the raw IRC line the message was
    /// parsed from, so it can be saved and replayed through the same parser.
    var onRawMessage: ((_ message: TwitchMessage, _ rawLine: String) -> Void)?
    var onSystemNotice: ((_ channel: String, _ text: String) -> Void)?
    /// A single message was deleted by a moderator (Twitch's CLEARMSG).
    var onMessageDeleted: ((_ channel: String, _ messageID: String) -> Void)?
    /// A user was timed out or banned (Twitch's CLEARCHAT with a target user) —
    /// retroactively deletes everything they've said. `banDuration` is nil for
    /// a permanent ban, or the timeout length in seconds.
    var onUserCleared: ((_ channel: String, _ username: String, _ banDuration: Int?) -> Void)?
    /// The whole chat was cleared (Twitch's CLEARCHAT with no target user).
    var onChatCleared: ((_ channel: String) -> Void)?
    /// Twitch sends `USERSTATE` right after joining (and after sending) a
    /// channel, describing *our own* identity there — our display name,
    /// chat color, and channel-specific badges. Without this, messages we
    /// send locally (Twitch never echoes our own PRIVMSGs back) have no way
    /// to know what our real name color or badges should be.
    var onSelfState: ((_ channel: String, _ colorHex: String?, _ badges: [TwitchBadge], _ displayName: String?) -> Void)?
    /// The socket dropped and a reconnect is being scheduled. Messages sent
    /// while disconnected never reach this client, so the owner can use this
    /// to backfill them once channels are rejoined.
    var onConnectionLost: (() -> Void)?
    /// Membership events (the `twitch.tv/membership` capability requested in
    /// `authenticate`): the logins already in a channel when we join (NAMES),
    /// and users joining / leaving afterwards. Twitch only sends these for
    /// smaller chats, so an absent list means "unknown", not "nobody here".
    var onChannelUsers: ((_ channel: String, _ logins: [String]) -> Void)?
    /// `MODE #channel +o/-o login`: someone gained or lost moderator status.
    var onModeChange: ((_ channel: String, _ login: String, _ isModerator: Bool) -> Void)?
    var onUserJoined: ((_ channel: String, _ login: String) -> Void)?
    var onUserParted: ((_ channel: String, _ login: String) -> Void)?

    init(oauthToken: String, login: String) {
        self.oauthToken = oauthToken
        self.login = login
        super.init()
        self.session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    /// A read-only anonymous (`justinfan`) connection mirroring this one's
    /// joins. Twitch does not deliver the CLEARCHAT about *our own* timeout
    /// on the authenticated connection, but it does on an anonymous one, so
    /// the owner uses it to learn that the
    /// signed-in user was timed out or banned.
    private(set) var companion: TwitchIRCClient?

    /// Creates, connects and returns the anonymous companion, replacing any
    /// previous one. Channels joined so far are joined on it too.
    @discardableResult
    func startAnonymousCompanion() -> TwitchIRCClient {
        companion?.disconnect()
        let anonymous = TwitchIRCClient(oauthToken: "SCHMOOPIIE", login: "justinfan\(Int.random(in: 100_000...999_999))")
        companion = anonymous
        anonymous.connect()
        for channel in joinedChannels { anonymous.join(channel: channel) }
        return anonymous
    }

    private var isAnonymous: Bool { login.hasPrefix("justinfan") }

    func connect() {
        shouldReconnect = true
        let task = session.webSocketTask(with: AppConfig.twitchIRCWebSocketURL)
        webSocketTask = task
        task.resume()
        authenticate()
        listen()
    }

    func disconnect() {
        shouldReconnect = false
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        isConnected = false
        companion?.disconnect()
        companion = nil
    }

    func join(channel: String, includingCompanion: Bool = true) {
        let channel = channel.lowercased()
        joinedChannels.insert(channel)
        send("JOIN #\(channel)")
        if includingCompanion { companion?.join(channel: channel) }
    }

    func part(channel: String, includingCompanion: Bool = true) {
        let channel = channel.lowercased()
        joinedChannels.remove(channel)
        send("PART #\(channel)")
        if includingCompanion { companion?.part(channel: channel) }
    }

    /// Twitch replies are native IRC `PRIVMSG`s with the parent message ID in
    /// an IRCv3 tag. The server supplies the remaining `reply-parent-*` tags
    /// to recipients, so no reply syntax is embedded in visible chat text.
    func sendMessage(_ text: String, to channel: String, replyingTo reply: TwitchReply? = nil) {
        if let parentID = reply?.parentMessageID, !parentID.isEmpty,
           parentID.rangeOfCharacter(from: .whitespacesAndNewlines) == nil {
            send("@reply-parent-msg-id=\(parentID) PRIVMSG #\(channel.lowercased()) :\(text)")
        } else {
            send("PRIVMSG #\(channel.lowercased()) :\(text)")
        }
    }

    // MARK: - Connection setup

    private func authenticate() {
        // Request the IRCv3 capabilities we need for tags (badges, colors, emotes) and membership events.
        send("CAP REQ :twitch.tv/tags twitch.tv/commands twitch.tv/membership")
        send(isAnonymous ? "PASS \(oauthToken)" : "PASS oauth:\(oauthToken)")
        send("NICK \(login.lowercased())")
    }

    private func send(_ raw: String) {
        webSocketTask?.send(.string(raw)) { error in
            if let error {
                print("IRC send error: \(error)")
            }
        }
    }

    private func listen() {
        webSocketTask?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                print("IRC receive error: \(error)")
                self.isConnected = false
                self.scheduleReconnectIfNeeded()
            case .success(let message):
                if case let .string(text) = message {
                    self.handleRawLines(text)
                }
                self.listen() // keep listening
            }
        }
    }

    private func scheduleReconnectIfNeeded() {
        guard shouldReconnect else { return }
        onConnectionLost?()
        reconnectAttempt += 1
        let delay = min(30.0, pow(2.0, Double(reconnectAttempt)))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.shouldReconnect else { return }
            self.connect()
            for channel in self.joinedChannels {
                self.send("JOIN #\(channel)")
            }
        }
    }

    // MARK: - Parsing

    private func handleRawLines(_ raw: String) {
        for line in raw.split(separator: "\r\n") where !line.isEmpty {
            handleLine(String(line))
        }
    }

    private func handleLine(_ line: String) {
        if line.hasPrefix("PING") {
            send("PONG :tmi.twitch.tv")
            return
        }

        guard let parsed = IRCMessageParser.parse(line) else { return }

        switch parsed.command {
        case "001": // RPL_WELCOME — successfully authenticated
            isConnected = true
            reconnectAttempt = 0

        case "PRIVMSG":
            if let message = IRCMessageParser.chatMessage(from: parsed) {
                onMessage?(message)
                onRawMessage?(message, line)
            }

        case "USERNOTICE":
            // Only the highlighted event types (subscriptions, raids,
            // announcements) are shown live.
            if let message = IRCMessageParser.userNotice(from: parsed), message.notice != nil {
                onMessage?(message)
                onRawMessage?(message, line)
            }

        case "NOTICE":
            let channel = parsed.params.first?.replacingOccurrences(of: "#", with: "") ?? ""
            if (parsed.trailing ?? "").localizedCaseInsensitiveContains("authentication failed") {
                // The server refused our token: have it checked and, if dead, signed out.
                NotificationCenter.default.post(name: .twitchTokenRejected, object: nil)
            }
            onSystemNotice?(channel, parsed.trailing ?? "")

        case "CLEARMSG":
            let channel = parsed.params.first?.replacingOccurrences(of: "#", with: "") ?? ""
            if let messageID = parsed.tags["target-msg-id"] {
                onMessageDeleted?(channel, messageID)
            }

        case "USERSTATE":
            let channel = parsed.params.first?.replacingOccurrences(of: "#", with: "") ?? ""
            let badges = IRCMessageParser.parseBadges(parsed.tags["badges"])
            onSelfState?(channel, parsed.tags["color"], badges, parsed.tags["display-name"])

        case "MODE": // ":jtv MODE #channel +o login"
            guard parsed.params.count >= 3, parsed.params[1] == "+o" || parsed.params[1] == "-o" else { break }
            let channel = parsed.params[0].replacingOccurrences(of: "#", with: "")
            onModeChange?(channel, parsed.params[2].lowercased(), parsed.params[1] == "+o")

        case "CLEARCHAT":
            let channel = parsed.params.first?.replacingOccurrences(of: "#", with: "") ?? ""
            if let username = parsed.trailing, !username.isEmpty {
                let banDuration = parsed.tags["ban-duration"].flatMap(Int.init)
                onUserCleared?(channel, username, banDuration)
            } else {
                onChatCleared?(channel)
            }

        case "353": // RPL_NAMREPLY: ":tmi.twitch.tv 353 me = #channel :a b c"
            guard let channelParam = parsed.params.last(where: { $0.hasPrefix("#") }) else { break }
            let channel = channelParam.replacingOccurrences(of: "#", with: "")
            let logins = (parsed.trailing ?? "").split(separator: " ").map { String($0).lowercased() }
            if !logins.isEmpty { onChannelUsers?(channel, logins) }

        case "JOIN", "PART":
            guard let channelParam = parsed.params.first else { break }
            let channel = channelParam.replacingOccurrences(of: "#", with: "")
            guard let login = parsed.prefix?.split(separator: "!").first.map(String.init) else { break }
            if parsed.command == "JOIN" {
                onUserJoined?(channel, login.lowercased())
            } else {
                onUserParted?(channel, login.lowercased())
            }

        default:
            break // ROOMSTATE etc. — extend here as features need them
        }
    }
}

extension TwitchIRCClient: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        // Connection opened at the transport level; IRC-level "connected" flips on RPL_WELCOME (001).
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        isConnected = false
        scheduleReconnectIfNeeded()
    }
}
