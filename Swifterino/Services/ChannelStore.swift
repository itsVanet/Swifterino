import Foundation
import Observation
import AppKit
import SwiftUI

@Observable
final class ChannelStore {
    private(set) var channels: [TwitchChannel] = []
    var selectedChannelID: String?
    /// Set when a user-entered channel cannot be verified or added. The
    /// window presents this as a native alert regardless of which add control
    /// initiated the request.
    var channelAddError: String?
    let emoteManager = EmoteManager()

    /// Reserved ID of the Mentions feed. A Twitch login can't contain "@", so
    /// it can never collide with a real channel; panes store it in
    /// `SplitPane.channelID` like any other chat.
    static let mentionsChannelID = "@mentions"
    /// System accent color (the user's "Appearance › Accent color" choice),
    /// used for the Mentions bell. `controlAccentColor` is used instead of
    /// `Color.accentColor` so it always follows the system setting.
    static let mentionsIconColor = Color(nsColor: .controlAccentColor)
    /// Read-only feed of every message mentioning the signed-in user, from
    /// all joined channels. Reuses `TwitchChannel` so panes and `ChatView`
    /// render it exactly like a normal chat.
    let mentionsChannel = TwitchChannel(loginName: ChannelStore.mentionsChannelID, displayName: "Mentions")

    /// Reserved IDs for whispers; like `@mentions` they can't collide with a
    /// Twitch login. `@whispers` is the list of conversations, and
    /// `@whisper:<login>` one conversation (a `TwitchChannel` held by
    /// `whispers`). Panes store either in `SplitPane.channelID`.
    static let whispersChannelID = "@whispers"
    static let whispersIconName = "message"
    private nonisolated static let whisperConversationPrefix = "@whisper:"
    static func whisperConversationID(for login: String) -> String {
        whisperConversationPrefix + login.lowercased()
    }
    nonisolated static func isWhisperConversationID(_ id: String) -> Bool {
        id.hasPrefix(whisperConversationPrefix)
    }
    nonisolated static func whisperPeerLogin(fromConversationID id: String) -> String? {
        isWhisperConversationID(id) ? String(id.dropFirst(whisperConversationPrefix.count)) : nil
    }
    /// Whisper threads of the signed-in account (see `WhisperStore`).
    let whispers = WhisperStore()
    /// One-shot request to open a message's source chat scrolled to that
    /// message; consumed by the `ChatView` that mounts in the target pane.
    var messageJumpRequest: MessageJumpRequest?

    /// Multi-channel split layout: rows of side-by-side panes, each showing
    /// one channel, simplified to two levels (rows, and panes within a row)
    /// rather than fully recursive.
    var layoutRows: [SplitRow] = [SplitRow(panes: [SplitPane()])] {
        didSet { refreshLayoutStructure() }
    }
    /// `layoutRows` without the panes' `flex`. Dragging a divider rewrites
    /// `flex` on every event; anything that reads `layoutRows` is re-evaluated
    /// each time (every pane, the chat lists inside them, `ContentView`, the
    /// sidebar). Views that only need to know which panes exist and which
    /// channel each shows read this instead — it is only replaced when that
    /// actually changes, so a divider drag leaves them alone. Only
    /// `ResizableSplitRow`, which needs the weights, reads `layoutRows`.
    private(set) var layoutStructure: [[PaneSnapshot]] = []
    /// The pane last interacted with — new channels get assigned here first.
    var activePaneID: SplitPane.ID?
    /// One-shot request from a clicked chatter name to the corresponding
    /// channel's input view.
    var mentionChannelID: String?
    var mentionText: String?
    var mentionRequestID = UUID()
    /// One-shot native-reply request for the input attached to a channel.
    /// Kept separately from mentions so right-clicking a username retains its
    /// existing direct-mention behavior.
    var replyChannelID: String?
    var replyTarget: TwitchReply?
    var replyRequestID = UUID()
    /// One-shot hotkey request aimed at a specific pane's views (input focus,
    /// emote picker, scroll to latest). See `ChannelStoreHotkeys.swift`.
    var paneCommandRequest: PaneCommandRequest?
    /// Bumped by the "Add Channel" hotkey; `ContentView` presents the same
    /// channel-entry alert the sidebar's "+" button uses.
    var addChannelRequestID = UUID()
    let sevenTVPaintManager = SevenTVPaintManager()
    let thirdPartyBadgeManager = ThirdPartyBadgeManager()

    /// The current row's actual on-screen content width, kept up to date by
    /// `SplitLayoutView`'s own `GeometryReader`. `addPane` uses this to grow
    /// the window by however much room the existing panes were actually
    /// occupying, rather than just a bare minimum-width increment — which is
    /// what let a new split squeeze every pane in the row down to
    /// `paneMinWidth` instead of keeping them all at a comfortable, equal size.
    /// Not observed: it changes on every frame of a resize and no view reads it.
    @ObservationIgnored var lastRowContentWidth: CGFloat = 0

    /// The app's main window, so newly added splits can grow it instead of
    /// overflowing the existing layout. Set once by `WindowAccessor` in
    /// ContentView. Weak since the window owns the view hierarchy, not us.
    weak var hostWindow: NSWindow? {
        didSet {
            updateWindowMinSize()
        }
    }
    /// Matches `SplitPaneView`'s `.frame(minWidth:minHeight:)` — kept in sync
    /// here so window growth always adds exactly enough room for one more pane.
    static let paneMinWidth: CGFloat = 260
    static let paneMinHeight: CGFloat = 180
    /// The window's enforced floor while only one chat is open
    /// (see `updateWindowMinSize`).
    static let singleChatMinWindowWidth: CGFloat = 500
    private static let splitDividerAllowance: CGFloat = 8
    /// Layout persistence (see `persistLayout`/`restoreLayoutIfRequested`).
    private static let savedLayoutDefaultsKey = "swifterino.savedLayout.v1"
    private struct SavedPane: Codable {
        var channelID: String?
        var flex: Double
    }
    private struct SavedLayout: Codable {
        var rows: [[SavedPane]]
        var activeRow: Int?
        var activePane: Int?
    }
    private var didAttemptLayoutRestore = false

    /// Compiled from Settings ▸ Notifications ▸ Extra Highlight Words.
    /// Tracked on purpose: rows that call `isMention` re-render when it changes.
    private var keywordRegex: NSRegularExpression?
    @ObservationIgnored private var settingsObserver: NSObjectProtocol?
    @ObservationIgnored private var clearCachesObserver: NSObjectProtocol?
    @ObservationIgnored private var emoteReloadTask: Task<Void, Never>?

    init() {
        Self.liveStores.add(self)
        MemoryPressureMonitor.shared.register(self)
        layoutStructure = Self.structure(of: layoutRows)
        rebuildKeywordRegex()
        settingsObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.didChange, object: nil, queue: .main
        ) { [weak self] note in
            let key = note.userInfo?["key"] as? String
            MainActor.assumeIsolated { self?.settingDidChange(key: key) }
        }
        clearCachesObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.clearCachesRequested, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.userProfileByLogin.removeAll() }
        }
    }

    private var ircClient: TwitchIRCClient?
    /// Channel-points "X redeemed Y" events (not available over chat).
    private var pubSubClient: TwitchPubSubClient?
    /// One timer per channel that clears its pin when the pin expires.
    private var pinExpiryTasks: [String: Task<Void, Never>] = [:]
    /// When each channel's pin was last asked of Twitch, and when PubSub last
    /// delivered one (so a slow answer can not undo a newer live event).
    private var lastPinRefresh: [String: Date] = [:]
    private var lastPinEventAt: [String: Date] = [:]
    /// Re-checks the pin of every chat on screen, as a safety net for pin
    /// events PubSub (best-effort, deprecated by Twitch) did not deliver.
    private var pinPollTask: Task<Void, Never>?
    private var selfStatePollTask: Task<Void, Never>?
    /// Notices a promotion or demotion within seconds (see `syncModeratorRoles`).
    private var moderatorRolePollTask: Task<Void, Never>?
    private static let moderatorRolePollInterval: TimeInterval = 10
    private var activationObserver: NSObjectProtocol?
    private static let selfStatePollInterval: TimeInterval = 180
    private static let pinPollInterval: TimeInterval = 60
    /// Delivers incoming whispers (IRC doesn't).
    private var eventSubClient: TwitchEventSubClient?
    private var helixClient: HelixClient?
    /// The signed-in account's own numeric Twitch ID — Helix's moderation
    /// and whisper endpoints all key off IDs rather than login names, and
    /// several of them (ban, timeout) specifically require the *acting*
    /// moderator's own ID alongside the target's.
    private var selfUserID: String?
    /// Login -> numeric ID, filled in lazily as commands need them, so
    /// repeated commands against the same channel/target don't each cost a
    /// separate Helix round trip.
    private var userIDByLogin: [String: String] = [:]
    /// Twitch's IRC server never echoes your own PRIVMSG back to you (there's
    /// no `echo-message` support like standard IRCv3), which is why messages
    /// you send only show up once someone else's client — or a real Twitch
    /// chat — reflects them back. We mirror the official Twitch chat:
    /// keep the sender's own login around and immediately append a local
    /// copy of anything they send.
    private var currentLogin: String?
    /// Read-only account name for presentation-only features such as mention
    /// highlighting. Keeping the token and other auth details private.
    var currentUserLogin: String? { currentLogin }
    /// Compiled once per sign-in; matches the full login with or without "@",
    /// so e.g. `alex` never matches `alexander`.
    private var mentionRegex: NSRegularExpression?

    /// Whether the message mentions the signed-in user. Own messages and
    /// system rows never count. Single source of truth for the highlight,
    /// the dock/sound notification and the Mentions feed.
    func isMention(_ message: TwitchMessage) -> Bool {
        guard let login = currentLogin?.lowercased(),
              !message.isSystemMessage,
              message.username.lowercased() != login else { return false }
        let text = message.text
        let range = NSRange(text.startIndex..., in: text)
        if let mentionRegex, mentionRegex.firstMatch(in: text, range: range) != nil { return true }
        if let keywordRegex, keywordRegex.firstMatch(in: text, range: range) != nil { return true }
        return false
    }

    /// Whole-word, case-insensitive match of any word from Settings ▸
    /// Notifications ▸ Extra Highlight Words.
    private func rebuildKeywordRegex() {
        let words = AppSettings.shared.highlightKeywords
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else {
            keywordRegex = nil
            return
        }
        let alternatives = words.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        keywordRegex = try? NSRegularExpression(
            pattern: "(?:^|[^\\p{L}\\p{N}_])(?:\(alternatives))(?=$|[^\\p{L}\\p{N}_])",
            options: [.caseInsensitive]
        )
    }

    /// Our own display name, chat color and channel-specific badges, keyed by
    /// channel — filled in from Twitch's `USERSTATE` IRC message so locally
    /// echoed messages look identical to how they'd appear once reflected
    /// back through a real Twitch client, instead of falling back to gray
    /// text and no badges.
    private struct SelfChannelState {
        var color: Color?
        var badges: [TwitchBadge]
        var displayName: String?
    }
    private var selfStateByChannel: [String: SelfChannelState] = [:]
    /// When each channel's own-state refresh last ran, and the message we
    /// most recently sent there (see `refreshSelfState`).
    private var lastSelfStateRefresh: [String: Date] = [:]
    private var lastSentMessage: [String: (id: String, at: Date)] = [:]

    /// Text actually sent last in each channel, after `bypassingDuplicateFilter`.
    /// Twitch drops a message identical to the previous one, so the next send
    /// is compared with this.
    private var lastSentText: [String: String] = [:]
    /// Send times inside Twitch's 30 s window, one queue per rate-limit tier
    /// (see `allowsOutgoingChatMessage`), plus when each limit notice last
    /// showed so a burst of presses prints it once, not every time.
    private var regularSendTimes: [ContinuousClock.Instant] = []
    private var privilegedSendTimes: [ContinuousClock.Instant] = []
    private var lastTooQuicklyNotice: ContinuousClock.Instant?
    private var lastTooManyNotice: ContinuousClock.Instant?

    /// Channels currently mid-reconnect (see `reconnectChannel`), kept just
    /// long enough to turn the next `USERSTATE` for that channel into a
    /// "Reconnected." notice instead of a silent connection-state flip.
    private var pendingReconnectChannels: Set<String> = []

    /// Everything the user has personally sent, per channel — lets
    /// `ChatInputView` recall previous messages with the Up/Down arrows the
    /// way a shell history does.
    private var sentMessageHistoryByChannel: [String: [String]] = [:]

    /// Real Twitch badge artwork (Helix "Get Global/Channel Chat Badges"),
    /// keyed set-ID -> version-ID -> image URL. Channel-specific sets (e.g. a
    /// broadcaster's own custom subscriber badges) take priority over the
    /// global set with the same set-ID.
    private(set) var globalBadges: [String: [String: URL]] = [:] {
        didSet { NotificationCenter.default.post(name: .chatRenderInvalidated, object: nil) }
    }
    private var channelBadgesByChannel: [String: [String: [String: URL]]] = [:] {
        didSet { NotificationCenter.default.post(name: .chatRenderInvalidated, object: nil) }
    }
    /// Twitch's display names for the badges above ("Moderator", "3-Month
    /// Subscriber"), same keys. Always assigned *before* the art, whose
    /// `didSet` is what makes the chat list re-measure its rows.
    private var globalBadgeTitles: [String: [String: String]] = [:]
    private var channelBadgeTitlesByChannel: [String: [String: [String: String]]] = [:]

    private static let savedChannelsDefaultsKey = "swifterino.savedChannels"
    /// The channel shown in the active pane when the layout last changed, so a
    /// relaunch without Restore Layout still opens the chat last in use.
    private static let lastActiveChannelDefaultsKey = "swifterino.lastActiveChannel"
    /// Channel login -> name chosen with "Rename Channel".
    private static let channelAliasesDefaultsKey = "swifterino.channelAliases"
    private static var registeredTerminationFlush = false

    /// Channels whose recent-message history is currently being synced, and
    /// channels that asked for another pass while a sync was already running
    /// (see `requestHistorySync`).
    var historySyncInFlight: Set<String> = []
    var historySyncRerunRequested: Set<String> = []
    /// Channels that need a history refresh as soon as Twitch confirms the
    /// (re)join through `USERSTATE`. The history snapshot and the live IRC
    /// stream start at different moments; anything sent in between is only
    /// recoverable by asking the service again once IRC is really listening.
    private var pendingJoinHistorySync: Set<String> = []

    /// Drives the periodic live/offline refresh below. Cancelled/replaced
    /// only in the (currently theoretical) case `configure` runs again.
    private var liveStatusTask: Task<Void, Never>?
    @ObservationIgnored private var isRefreshingLiveStatuses = false
    @ObservationIgnored private var liveStatusRefreshRequested = false
    /// How often every open channel's live status is re-checked in one
    /// batched Helix call. Frequent enough that the indicator feels current
    /// without hammering the API.
    private static let liveStatusPollInterval: TimeInterval = 90

    func configure(withToken token: String, login: String) {
        currentLogin = login

        // Saved chat: drop what is past the retention window, and make sure
        // the last second of messages reaches disk when the app quits.
        MessageStore.shared.prune(olderThanDays: AppSettings.shared.localHistoryDays)
        if !Self.registeredTerminationFlush {
            Self.registeredTerminationFlush = true
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: nil
            ) { _ in
                MessageStore.shared.flushNow()
            }
        }
        let escapedLogin = NSRegularExpression.escapedPattern(for: login.lowercased())
        mentionRegex = nil
        if !login.isEmpty {
            mentionRegex = try? NSRegularExpression(
                pattern: "(?:^|[^a-z0-9_])@?\(escapedLogin)(?=$|[^a-z0-9_])",
                options: [.caseInsensitive]
            )
        }
        let client = TwitchIRCClient(oauthToken: token, login: login)
        client.onMessage = { [weak self] message in
            DispatchQueue.main.async {
                self?.enqueueLive(message)
            }
        }
        client.onRawMessage = { message, rawLine in
            DispatchQueue.main.async {
                guard AppSettings.shared.saveLocalHistory else { return }
                MessageStore.shared.record(
                    channel: message.channel, id: message.id,
                    timestamp: message.timestamp, raw: rawLine
                )
            }
        }
        client.onMessageDeleted = { [weak self] channel, messageID in
            DispatchQueue.main.async {
                self?.channel(id: channel)?.markMessageDeleted(id: messageID)
                self?.mentionsChannel.markMessageDeleted(id: messageID)
            }
        }
        // Twitch only re-sends our USERSTATE (badges) on join or when we send
        // through IRC, so a role change made while the app is open is picked
        // up from these signals instead of waiting for the next join.
        client.onModeChange = { [weak self] channel, login, isModerator in
            DispatchQueue.main.async {
                guard let self, login == self.currentLogin?.lowercased() else { return }
                // Twitch also sends this for us on every (re)join, so only a
                // MODE that disagrees with what we know is a change; anything
                // else would make the re-check below trigger itself forever.
                let knownBadges = self.selfStateByChannel[channel]?.badges ?? []
                let knownModerator = knownBadges.contains { $0.setID == "moderator" }
                guard isModerator != knownModerator else { return }
                self.refreshSelfState(for: channel, minimumInterval: 5)
            }
        }
        client.onSystemNotice = { [weak self] channel, text in
            DispatchQueue.main.async {
                guard let self, self.channel(id: channel) != nil, Self.looksLikeRoleChange(text) else { return }
                self.refreshSelfState(for: channel, minimumInterval: 5)
            }
        }
        client.onUserCleared = { [weak self] channel, username, banDuration in
            DispatchQueue.main.async {
                self?.handleUserCleared(channel: channel, username: username, banDuration: banDuration)
            }
        }
        // Twitch does not send our own timeout/ban to our authenticated
        // connection; an anonymous read-only one does, so it reports only
        // events about the signed-in user (everything else already arrives
        // above, and `handleUserCleared` drops the overlap).
        client.startAnonymousCompanion().onUserCleared = { [weak self] channel, username, banDuration in
            DispatchQueue.main.async {
                guard let self, username.lowercased() == self.currentLogin?.lowercased() else { return }
                self.handleUserCleared(channel: channel, username: username, banDuration: banDuration)
            }
        }
        client.onChannelUsers = { [weak self] channel, logins in
            DispatchQueue.main.async { self?.channel(id: channel)?.setPresent(logins) }
        }
        client.onUserJoined = { [weak self] channel, login in
            DispatchQueue.main.async { self?.channel(id: channel)?.userJoined(login) }
        }
        client.onUserParted = { [weak self] channel, login in
            DispatchQueue.main.async { self?.channel(id: channel)?.userParted(login) }
        }
        client.onChatCleared = { [weak self] channel in
            DispatchQueue.main.async {
                guard let self, let target = self.channel(id: channel) else { return }
                target.markAllMessagesDeleted()
                self.mentionsChannel.markMessagesDeleted(inChannel: channel)
                self.route(Self.systemMessage("Chat has been cleared by a moderator.", channel: channel))
            }
        }
        client.onSelfState = { [weak self] channel, colorHex, badges, displayName in
            DispatchQueue.main.async {
                guard let self else { return }
                let color = colorHex.flatMap { $0.isEmpty ? nil : Color(hex: $0) }
                let couldModerate = self.hasModeratorPrivileges(in: channel)
                self.selfStateByChannel[channel] = SelfChannelState(color: color, badges: badges, displayName: displayName)
                self.restampRecentSentMessage(in: channel)
                // A fresh join, a reconnect, or a role change (made a mod
                // while the app is open): pin events may have been missed.
                if self.pendingJoinHistorySync.contains(channel) || (!couldModerate && self.hasModeratorPrivileges(in: channel)) {
                    self.refreshPinnedMessage(for: channel)
                }
                // Twitch sends USERSTATE right after a channel is actually
                // joined, so it doubles as our per-channel "connected"
                // signal — including for `reconnectChannel` below, which
                // waits for exactly this to report success.
                self.channel(id: channel)?.isConnected = true
                if self.pendingJoinHistorySync.remove(channel) != nil {
                    self.requestHistorySync(for: channel)
                }
                if self.pendingReconnectChannels.remove(channel) != nil {
                    self.route(Self.systemMessage("Reconnected.", channel: channel))
                }
            }
        }
        client.onConnectionLost = { [weak self] in
            DispatchQueue.main.async {
                // Everything sent while the socket was down is missing from
                // the buffer. Once the rejoin is confirmed, backfill it from
                // the history service.
                guard let self else { return }
                self.pendingJoinHistorySync.formUnion(self.channels.map(\.id))
                // The rejoin sends a fresh NAMES list; drop the stale one.
                self.channels.forEach { $0.clearPresence() }
            }
        }
        self.ircClient = client
        self.helixClient = HelixClient(accessToken: token)
        client.connect()

        pubSubClient?.disconnect()
        let pubSub = TwitchPubSubClient()
        pubSub.onRedemption = { [weak self] redemption in
            guard let self, self.channel(id: redemption.channelLogin) != nil else { return }
            self.route(Self.redemptionMessage(redemption))
        }
        pubSub.onPinChange = { [weak self] event in self?.handlePinEvent(event) }
        self.pubSubClient = pubSub
        pubSub.connect()

        whispers.configure(login: login)
        eventSubClient?.disconnect()
        let eventSub = TwitchEventSubClient()
        eventSub.onWhisper = { [weak self] event in self?.receiveWhisper(event) }
        eventSub.onSessionWelcome = { [weak self] sessionID in
            guard let self else { return }
            Task { await self.subscribeToWhispers(sessionID: sessionID) }
        }
        self.eventSubClient = eventSub
        eventSub.connect()

        Task {
            guard let helixClient, let id = try? await helixClient.getUserID(login: login) else { return }
            await MainActor.run {
                self.selfUserID = id
                self.userIDByLogin[login.lowercased()] = id
            }
        }
        Task {
            await emoteManager.loadGlobalEmotesIfNeeded()
        }
        Task {
            guard let helixClient, let badges = try? await helixClient.getGlobalBadges() else { return }
            await MainActor.run {
                self.globalBadgeTitles = badges.titles
                self.globalBadges = badges.art
            }
        }
        thirdPartyBadgeManager.sync()

        // Periodically refreshes every open channel's live/offline
        // indicator. Runs independently of which panes/tabs currently
        // display a channel, so the sidebar and any pane showing that
        // channel's bubble stay in sync with each other.
        liveStatusTask?.cancel()
        liveStatusTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refreshLiveStatuses()
                try? await Task.sleep(nanoseconds: UInt64(Self.liveStatusPollInterval * 1_000_000_000))
            }
        }

        // Safety net for role changes no signal announced: re-check the chats
        // on screen every few minutes, and when the app comes to the front.
        selfStatePollTask?.cancel()
        selfStatePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.selfStatePollInterval))
                guard !Task.isCancelled, let self else { return }
                self.refreshVisibleSelfStates(minimumInterval: Self.selfStatePollInterval)
            }
        }
        moderatorRolePollTask?.cancel()
        moderatorRolePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.syncModeratorRoles()
                try? await Task.sleep(for: .seconds(Self.moderatorRolePollInterval))
            }
        }
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshVisibleSelfStates(minimumInterval: 60) }
        }

        pinPollTask?.cancel()
        pinPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.pinPollInterval))
                guard !Task.isCancelled, let self else { return }
                self.refreshVisiblePinnedMessages()
            }
        }

        // Restore whatever channels were joined last session — without this
        // the app always opens to an empty channel list, since nothing else
        // remembers what was added between launches.
        let savedNames = Self.loadSavedChannelNames()
        // Read before the channels are added: assigning them to panes
        // triggers `persistLayout`, which would overwrite it.
        let lastActiveChannelID = UserDefaults.standard.string(forKey: Self.lastActiveChannelDefaultsKey)
        let restoredLayout = restoreLayoutIfRequested(savedChannelNames: savedNames)
        for savedName in savedNames {
            addChannel(savedName, assignToPane: !restoredLayout)
        }
        if restoredLayout, let restoredChannelID = activePane?.channelID {
            selectedChannelID = restoredChannelID
        } else if !restoredLayout, let lastActiveChannelID, channel(id: lastActiveChannelID) != nil {
            // Without Restore Layout the first channel lands in the pane;
            // show the one that was last in use instead.
            showInActivePane(lastActiveChannelID)
        }
        // A chat dragged out of another window into this brand-new one.
        if let handoff = Self.pendingHandoffChannelID {
            Self.pendingHandoffChannelID = nil
            if channel(id: handoff) == nil { addChannel(handoff, assignToPane: false) }
            showInActivePane(handoff)
        }
    }

    // MARK: - Layout persistence

    /// Saves which channel each pane shows and the panes' proportions. Called
    /// by `SplitLayoutView` whenever `layoutRows` changes. Always saved, so
    /// turning on Settings ▸ Layout ▸ Restore Layout works from the next launch.
    func persistLayout() {
        var layout = SavedLayout(
            rows: layoutRows.map { row in
                row.panes.map { SavedPane(channelID: $0.channelID, flex: Double($0.flex)) }
            },
            activeRow: nil,
            activePane: nil
        )
        for (rowIndex, row) in layoutRows.enumerated() {
            if let paneIndex = row.panes.firstIndex(where: { $0.id == activePaneID }) {
                layout.activeRow = rowIndex
                layout.activePane = paneIndex
            }
        }
        if let data = try? JSONEncoder().encode(layout) {
            UserDefaults.standard.set(data, forKey: Self.savedLayoutDefaultsKey)
        }
        if let activeChannelID = layoutRows.lazy.flatMap(\.panes).first(where: { $0.id == activePaneID })?.channelID,
           channel(id: activeChannelID) != nil {
            UserDefaults.standard.set(activeChannelID, forKey: Self.lastActiveChannelDefaultsKey)
        }
    }

    /// Rebuilds the saved panes once per launch when Restore Layout is on.
    /// A pane keeps its channel only if that channel is still in the saved
    /// channel list (or is Mentions/Whispers/an existing whisper thread);
    /// a channel never ends up in two panes. Returns whether a layout was applied.
    private func restoreLayoutIfRequested(savedChannelNames: [String]) -> Bool {
        guard !didAttemptLayoutRestore else { return false }
        didAttemptLayoutRestore = true
        guard AppSettings.shared.restoreLayout,
              let data = UserDefaults.standard.data(forKey: Self.savedLayoutDefaultsKey),
              let saved = try? JSONDecoder().decode(SavedLayout.self, from: data) else { return false }

        let known = Set(savedChannelNames)
        var used = Set<String>()
        func restoredChannelID(_ id: String?) -> String? {
            guard let id, !used.contains(id) else { return nil }
            let valid: Bool
            if id == Self.mentionsChannelID || id == Self.whispersChannelID {
                valid = true
            } else if Self.isWhisperConversationID(id) {
                valid = whispers.conversation(forID: id) != nil
            } else {
                valid = known.contains(id)
            }
            guard valid else { return nil }
            used.insert(id)
            return id
        }

        let rows: [SplitRow] = saved.rows.compactMap { row in
            let panes = row.map { SplitPane(channelID: restoredChannelID($0.channelID), flex: max(0.1, CGFloat($0.flex))) }
            return panes.isEmpty ? nil : SplitRow(panes: panes)
        }
        guard !rows.isEmpty else { return false }

        layoutRows = rows
        if let row = saved.activeRow, let pane = saved.activePane,
           rows.indices.contains(row), rows[row].panes.indices.contains(pane) {
            activePaneID = rows[row].panes[pane].id
        }
        updateWindowMinSize()
        return true
    }

    // MARK: - Reacting to settings

    private func settingDidChange(key: String?) {
        guard let key, let setting = AppSettings.Key(rawValue: key) else { return }
        let settings = AppSettings.shared
        switch setting {
        case .highlightKeywords:
            rebuildKeywordRegex()
        case .scrollbackLimit:
            for channel in channels { channel.trimToLimit() }
            mentionsChannel.trimToLimit()
        case .useSevenTV, .useBTTV, .useFFZ:
            reloadAllEmoteSets()
        case .showFFZBadges, .showBTTVBadges:
            thirdPartyBadgeManager.sync()
        case .showSevenTVPaints, .showSevenTVBadges:
            // Turned back on after being off: chatters already on screen were
            // never looked up, so request them now (already-known ones are free).
            if settings.showSevenTVPaints || settings.showSevenTVBadges {
                for message in channels.flatMap(\.messages) { requestSevenTVPaint(for: message) }
            }
        default:
            break
        }
    }

    /// Re-fetches the global and every open channel's third-party emote sets,
    /// after a provider was switched on or off. Superseded by a newer change.
    private func reloadAllEmoteSets() {
        emoteReloadTask?.cancel()
        emoteReloadTask = Task { [weak self] in
            guard let self else { return }
            await emoteManager.reloadGlobalEmotes()
            for channelID in channels.map(\.id) {
                if Task.isCancelled { return }
                if let userID = await resolveUserID(channelID) {
                    await emoteManager.reloadChannelEmotes(channelLogin: channelID, twitchUserID: userID)
                }
            }
        }
    }

    func addChannel(_ name: String, resolvedUserID: String? = nil, assignToPane: Bool = true) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty, !channels.contains(where: { $0.id == name }) else { return }
        let channel = TwitchChannel(loginName: name)
        channel.customName = Self.savedChannelAliases()[name]
        channels.append(channel)
        selectedChannelID = channel.id
        ircClient?.join(channel: name)
        if assignToPane { assignChannelToAPane(name) }
        persistChannelNames()

        // Third-party emote sets and Helix's badge endpoints are both keyed
        // by numeric Twitch user ID, so resolve that once and reuse it for
        // both lookups instead of resolving it twice.
        Task {
            let userID: String
            if let resolvedUserID {
                userID = resolvedUserID
            } else {
                // Retried: a single failed lookup used to mean this channel
                // never got its 7TV/BTTV/FFZ emotes at all.
                guard let fetchedUserID = await resolveUserIDForNewChannel(name) else { return }
                userID = fetchedUserID
            }
            await MainActor.run { self.userIDByLogin[name] = userID }
            // Redemptions are keyed by the numeric channel ID, which is only
            // known now. Skip it if the channel was closed in the meantime.
            await MainActor.run {
                if self.channel(id: name) != nil {
                    self.pubSubClient?.listen(channelLogin: name, channelID: userID)
                }
            }
            // Own task: emote loading can wait on a slow provider and must
            // not hold up the badge request (or the other way round).
            Task { await self.emoteManager.loadChannelEmotes(channelLogin: name, twitchUserID: userID) }
            // The pin that was already up before we joined, for every viewer
            // (live changes come from PubSub, and the poll below).
            await MainActor.run { self.refreshPinnedMessage(for: name, minimumInterval: 0) }
            if let helixClient,
               let badges = try? await helixClient.getChannelBadges(broadcasterID: userID) {
                await MainActor.run {
                    self.channelBadgeTitlesByChannel[name] = badges.titles
                    self.channelBadgesByChannel[name] = badges.art
                }
            }
        }

        // Twitch's IRC/Helix APIs have no concept of chat history — once a
        // message scrolls by it's gone — so pull in recent scrollback from
        // the community "recent-messages" service and replay it through
        // the normal IRC parser. A second pass runs as soon as Twitch
        // confirms the IRC join (see `onSelfState`), which closes the gap
        // between the history snapshot and the live stream without
        // guessing a delay.
        pendingJoinHistorySync.insert(name)
        loadLocalHistory(for: name)
        requestHistorySync(for: name)

        // Give the newly-opened channel's live indicator a value right away
        // rather than leaving it "offline" until the next periodic poll.
        Task {
            await refreshLiveStatuses()
        }
    }

    /// Verifies a user-entered Twitch login before joining it. Saved
    /// channels continue using `addChannel(_:)` directly so session restore
    /// doesn't block on network availability.
    @MainActor
    func addChannelIfValid(_ rawName: String) async -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return false }
        // Keep the old behavior for a channel that is already open; the
        // empty-pane picker may still assign that channel to another pane.
        if channels.contains(where: { $0.id == name }) { return true }

        guard let client = helixClient else {
            channelAddError = "Swifterino couldn’t verify the channel. Check your connection and try again."
            return false
        }

        do {
            guard let userID = try await client.getUserID(login: name) else {
                channelAddError = "The Twitch channel “\(name)” doesn’t exist. Check the name and try again."
                return false
            }
            addChannel(name, resolvedUserID: userID)
            return true
        } catch {
            channelAddError = "Swifterino couldn’t verify “\(name)” with Twitch. Check your connection and try again."
            return false
        }
    }

    /// Refreshes `isLive` on every open channel in one batched Helix call.
    /// Channels not currently streaming simply don't appear in Twitch's
    /// response, so anything not returned is explicitly marked offline
    /// rather than left in a stale state.
    private func refreshLiveStatuses() async {
        // Restoring N saved channels asks for N refreshes at once, and each
        // would send the same batched request. Run one, then one more pass if
        // something asked meanwhile (such as a channel added while the request
        // was in flight), so every channel is still covered.
        if isRefreshingLiveStatuses {
            liveStatusRefreshRequested = true
            return
        }
        isRefreshingLiveStatuses = true
        defer { isRefreshingLiveStatuses = false }
        repeat {
            liveStatusRefreshRequested = false
            await performLiveStatusRefresh()
        } while liveStatusRefreshRequested
    }

    private func performLiveStatusRefresh() async {
        guard let helixClient else { return }
        let logins = await MainActor.run { channels.map(\.id) }
        guard !logins.isEmpty else { return }
        guard let liveLogins = try? await helixClient.getLiveChannels(logins: logins) else { return }
        await MainActor.run {
            for channel in channels {
                channel.isLive = liveLogins.contains(channel.id)
            }
        }
    }

    /// Reorders the sidebar's channel list — drives `SidebarView`'s
    /// drag-to-reorder rows. Persisted the same way as the list itself so
    /// the custom order survives a relaunch.
    func moveChannels(fromOffsets source: IndexSet, toOffset destination: Int) {
        channels.move(fromOffsets: source, toOffset: destination)
        persistChannelNames()
    }

    /// Gives a channel a name of the user's choosing in the sidebar and the
    /// split pickers. Blank text restores the channel's own name.
    func renameChannel(_ id: String, to newName: String) {
        guard let channel = channel(id: id) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (trimmed.isEmpty || trimmed == channel.displayName) ? nil : trimmed
        guard channel.customName != name else { return }
        channel.customName = name
        var aliases = Self.savedChannelAliases()
        aliases[id] = name
        UserDefaults.standard.set(aliases, forKey: Self.channelAliasesDefaultsKey)
    }

    /// Opens `channelID` as a new split next to the active pane: an empty pane
    /// is filled first, otherwise a pane is added to the active pane's row. A
    /// channel already showing in a pane is only brought into focus — it is
    /// never shown twice.
    func addChannelToSplit(_ channelID: String) {
        guard channel(id: channelID) != nil else { return }
        let panes = layoutRows.flatMap(\.panes)
        if let shown = panes.first(where: { $0.channelID == channelID }) {
            activePaneID = shown.id
        } else if let empty = panes.first(where: { $0.channelID == nil }) {
            assignChannel(channelID, toPane: empty.id)
            activePaneID = empty.id
        } else {
            let rowIndex = activePaneID.flatMap { activeID in
                layoutRows.firstIndex(where: { $0.panes.contains(where: { $0.id == activeID }) })
            } ?? (layoutRows.count - 1)
            addPane(toRowAt: rowIndex)
            if let newPane = layoutRows[rowIndex].panes.last {
                assignChannel(channelID, toPane: newPane.id)
            }
        }
        selectedChannelID = channelID
    }

    func removeChannel(_ id: String) {
        channels.removeAll { $0.id == id }
        if Self.savedChannelAliases()[id] != nil {
            var aliases = Self.savedChannelAliases()
            aliases[id] = nil
            UserDefaults.standard.set(aliases, forKey: Self.channelAliasesDefaultsKey)
        }
        mentionsChannel.removeMessages(inChannel: id)
        ircClient?.part(channel: id)
        pubSubClient?.unlisten(channelLogin: id)
        pinExpiryTasks[id]?.cancel()
        pinExpiryTasks[id] = nil
        lastPinRefresh[id] = nil
        lastPinEventAt[id] = nil
        emoteManager.forgetChannel(id)
        selfStateByChannel[id] = nil
        lastSentText[id] = nil
        if selectedChannelID == id {
            selectedChannelID = channels.first?.id
        }
        persistChannelNames()
        // Clear that channel out of any pane still showing it, rather than
        // leaving a dangling reference to a channel that no longer exists.
        for rowIndex in layoutRows.indices {
            for paneIndex in layoutRows[rowIndex].panes.indices where layoutRows[rowIndex].panes[paneIndex].channelID == id {
                layoutRows[rowIndex].panes[paneIndex].channelID = nil
            }
        }
    }

    func sendMessage(_ text: String, to channelID: String, replyingTo reply: TwitchReply? = nil) {
        guard !text.isEmpty else { return }

        // A whisper thread's input sends a whisper to its person; nothing
        // typed there is a chat command.
        if Self.isWhisperConversationID(channelID) {
            sendWhisper(text, toConversation: channelID)
            return
        }

        // Slash-commands (/ban, /timeout, /mod, /vip, /whisper) never touch
        // IRC — Twitch deprecated running moderation actions as chat text,
        // so these are routed to Helix instead. Anything else that starts
        // with "/" (like "/me", or a typo) falls straight through to the
        // normal send below exactly as before, since those are still plain
        // chat text as far as this client is concerned.
        if text.hasPrefix("/"), let command = Self.parseCommand(text) {
            runCommand(command, in: channelID)
            return
        }

        // From here on it is plain chat text. Pace it
        // ourselves so Twitch never has to reject it as "too quickly", and
        // alter an exact repeat so Twitch's duplicate filter lets it through.
        // Moderators, VIPs and the broadcaster are exempt from that filter.
        let privileged = hasHighRateLimit(in: channelID)
        guard allowsOutgoingChatMessage(privileged: privileged, in: channelID) else { return }
        let outgoing = privileged
            ? text
            : Self.bypassingDuplicateFilter(text, previous: lastSentText[channelID])
        lastSentText[channelID] = outgoing

        // Helix "Send Chat Message" treats "/me" as literal text, so an
        // action goes through IRC, which Twitch turns into an action. IRC
        // never echoes our own line back, so it is shown locally.
        if outgoing.lowercased().hasPrefix("/me "), let ircClient, let currentLogin {
            let body = outgoing.dropFirst(4).trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { return }
            ircClient.sendMessage("/me \(body)", to: channelID, replyingTo: reply)
            recordSentMessage(text, in: channelID)
            let selfState = selfStateByChannel[channelID]
            route(TwitchMessage(
                id: UUID().uuidString,
                channel: channelID,
                username: currentLogin,
                displayName: selfState?.displayName ?? currentLogin,
                text: body,
                color: selfState?.color,
                badges: selfState?.badges ?? [],
                isAction: true,
                isSystemMessage: false,
                timestamp: Date(),
                emotePositions: [],
                reply: reply,
                twitchUserID: selfUserID
            ))
            return
        }

        // IRC cannot confirm an outgoing message's server-assigned ID. Send
        // through Helix instead: its response tells us whether Twitch
        // accepted the message and gives the real ID required by replies.
        Task { [weak self] in
            guard let self,
                  let helixClient,
                  let senderID = await resolvedSelfUserID(),
                  let broadcasterID = await resolveUserID(channelID) else { return }
            do {
                let messageID = try await helixClient.sendChatMessage(
                    broadcasterID: broadcasterID,
                    senderID: senderID,
                    message: outgoing,
                    replyParentMessageID: reply?.parentMessageID
                )
                await MainActor.run {
                    guard let currentLogin = self.currentLogin else { return }
                    self.recordSentMessage(text, in: channelID)
                    let selfState = self.selfStateByChannel[channelID]
                    self.lastSentMessage[channelID] = (messageID, Date())
                    // Helix sends never make Twitch re-send our USERSTATE, so
                    // pick up a changed role (VIP → moderator, say) now.
                    self.refreshSelfState(for: channelID)
                    self.route(TwitchMessage(
                        id: messageID,
                        channel: channelID,
                        username: currentLogin,
                        displayName: selfState?.displayName ?? currentLogin,
                        text: outgoing,
                        color: selfState?.color,
                        badges: selfState?.badges ?? [],
                        isAction: false,
                        isSystemMessage: false,
                        timestamp: Date(),
                        emotePositions: [],
                        reply: reply,
                        twitchUserID: senderID
                    ))
                }
            } catch {
                await MainActor.run {
                    self.route(Self.systemMessage("Failed to send message: \(error.localizedDescription)", channel: channelID))
                }
            }
        }
    }

    /// Adds a sent message to the Up/Down recall history, skipping an exact
    /// repeat of the previous entry so resending one line does not bury the
    /// rest of the history.
    private func recordSentMessage(_ text: String, in channelID: String) {
        guard sentMessageHistoryByChannel[channelID]?.last != text else { return }
        sentMessageHistoryByChannel[channelID, default: []].append(text)
    }

    /// Whether the user is a moderator, VIP or the broadcaster here: Twitch
    /// gives them the higher chat rate limit and no duplicate-message filter.
    private func hasHighRateLimit(in channelID: String) -> Bool {
        let badges = selfStateByChannel[channelID]?.badges ?? []
        return badges.contains {
            ["broadcaster", "moderator", "lead_moderator", "vip"].contains($0.setID)
        }
    }

    /// Client-side send pacing: at least
    /// 1.1 s between messages and 19 per 30 s, or 100 ms and 99 per 30 s with
    /// a high rate limit. A message over the limit is not sent, and the
    /// reason is shown at most once every 30 s. The window is shared by all
    /// channels, as Twitch's limit is per account.
    private func allowsOutgoingChatMessage(privileged: Bool, in channelID: String) -> Bool {
        let now = ContinuousClock.now
        let minGap: Duration = privileged ? .milliseconds(100) : .milliseconds(1100)
        let maxCount = privileged ? 99 : 19
        let window: Duration = .seconds(32)
        let noticeInterval: Duration = .seconds(30)

        var times = privileged ? privilegedSendTimes : regularSendTimes
        times.removeAll { $0 + window < now }
        defer {
            if privileged { privilegedSendTimes = times } else { regularSendTimes = times }
        }

        if let last = times.last, last + minGap > now {
            if lastTooQuicklyNotice.map({ $0 + noticeInterval < now }) ?? true {
                lastTooQuicklyNotice = now
                route(Self.systemMessage("You are sending messages too quickly.", channel: channelID))
            }
            return false
        }
        if times.count >= maxCount {
            if lastTooManyNotice.map({ $0 + noticeInterval < now }) ?? true {
                lastTooManyNotice = now
                route(Self.systemMessage("You are sending too many messages.", channel: channelID))
            }
            return false
        }
        times.append(now)
        return true
    }

    /// Twitch silently drops (or, through Helix, rejects) a message identical
    /// to the one just before it. An exact repeat gets its
    /// first space doubled, or an invisible U+034F appended if there is none.
    /// A leading "/" or "." makes Twitch skip the first space, so the next
    /// one is used.
    static func bypassingDuplicateFilter(_ text: String, previous: String?) -> String {
        guard let previous, text == previous else { return text }
        var spaceIndex = text.firstIndex(of: " ")
        if let first = spaceIndex, text.first == "/" || text.first == "." {
            spaceIndex = text[text.index(after: first)...].firstIndex(of: " ")
        }
        guard let spaceIndex else { return text + " \u{034F}" }
        var result = text
        result.insert(" ", at: spaceIndex)
        return result
    }

    /// The messages the user has personally sent in this channel, oldest
    /// first — used to power Up/Down-arrow recall in `ChatInputView`.
    func sentMessageHistory(forChannel channelID: String) -> [String] {
        sentMessageHistoryByChannel[channelID] ?? []
    }

    func composeMention(for username: String, in channelID: String) {
        mentionChannelID = channelID
        mentionText = "@\(username) "
        mentionRequestID = UUID()
    }

    func composeReply(to message: TwitchMessage) {
        guard !message.isSystemMessage else { return }
        replyChannelID = message.channel
        replyTarget = TwitchReply(message: message)
        replyRequestID = UUID()
    }

    func clearReply(in channelID: String) {
        guard replyChannelID == channelID else { return }
        replyChannelID = nil
        replyTarget = nil
    }

    // MARK: - User card

    /// Cached Helix profile info (avatar, display name, account creation
    /// date) for the per-chatter user card, keyed by lowercased login so
    /// reopening a card for the same chatter doesn't refetch.
    private var userProfileByLogin: [String: TwitchUserProfile] = [:]
    private var userProfileFetchesInFlight: Set<String> = []

    // MARK: - Memory pressure

    /// Sheds what can be rebuilt. Channels shown in a pane keep their whole
    /// buffer; the Mentions feed and whisper threads are saved history and are
    /// never shortened.
    func trimMemory(_ level: MemoryTrimLevel) {
        if level >= .warning { userProfileByLogin.removeAll() }

        let shown = Set(layoutStructure.flatMap { $0.compactMap(\.channelID) })
        let hiddenLimit: Int? = switch level {
        case .idle: nil
        case .warning: 300
        case .critical: 100
        }
        if let hiddenLimit {
            for channel in channels where !shown.contains(channel.id) {
                channel.trimBuffer(to: hiddenLimit)
            }
        }

        // Dropping cosmetics means fetching them from 7TV again, so only under
        // real pressure, not when the app merely sat in the background.
        guard level >= .warning else { return }
        var logins = Set<String>()
        for channel in channels + whispers.conversations + [mentionsChannel] {
            for message in channel.messages { logins.insert(message.username.lowercased()) }
            if let pin = channel.pinnedMessage { logins.insert(pin.senderLogin.lowercased()) }
        }
        sevenTVPaintManager.prune(keepingLogins: logins)
    }

    // MARK: - Pinned messages

    private func handlePinEvent(_ event: TwitchPinEvent) {
        switch event {
        case .pinned(let pin):
            lastPinEventAt[pin.channel] = Date()
            setPinnedMessage(pin)
        case .expiryChanged(let channelID, let pinID, let endsAt):
            guard let channel = channel(id: channelID), let current = channel.pinnedMessage,
                  current.id == pinID else { return }
            let updated = PinnedChatMessage(
                id: current.id, messageID: current.messageID, channel: current.channel,
                senderLogin: current.senderLogin, senderDisplayName: current.senderDisplayName,
                senderColor: current.senderColor, badges: current.badges, text: current.text,
                emotePositions: current.emotePositions, pinnedByLogin: current.pinnedByLogin,
                pinnedByDisplayName: current.pinnedByDisplayName, sentAt: current.sentAt, endsAt: endsAt
            )
            setPinnedMessage(updated)
        case .unpinned(let channelID, let pinID):
            lastPinEventAt[channelID] = Date()
            clearPinnedMessage(channelID: channelID, pinID: pinID)
        }
    }

    /// Shows `incoming` as the channel's pin and schedules its expiry. A pin
    /// that has already expired is ignored.
    private func setPinnedMessage(_ incoming: PinnedChatMessage) {
        guard let channel = channel(id: incoming.channel) else { return }
        if let endsAt = incoming.endsAt, endsAt <= Date() { return }
        let pin = incoming.enriched(from: channel.messages.last { $0.id == incoming.messageID })
        // A different pin starts out small again, whatever the last one was.
        if channel.pinnedMessage?.id != pin.id { channel.isPinExpanded = false }
        guard channel.pinnedMessage != pin else { return }
        channel.pinnedMessage = pin
        schedulePinExpiry(channelID: channel.id, pin: pin)
    }

    /// Removes the pin. With a `pinID`, only if that is the pin on show (an
    /// unpin event for an older pin must not remove a newer one).
    private func clearPinnedMessage(channelID: String, pinID: String?) {
        guard let channel = channel(id: channelID), let current = channel.pinnedMessage else { return }
        if let pinID, current.id != pinID, current.messageID != pinID { return }
        channel.pinnedMessage = nil
        pinExpiryTasks[channelID]?.cancel()
        pinExpiryTasks[channelID] = nil
    }

    private func schedulePinExpiry(channelID: String, pin: PinnedChatMessage) {
        pinExpiryTasks[channelID]?.cancel()
        guard let endsAt = pin.endsAt else {
            pinExpiryTasks[channelID] = nil
            return
        }
        pinExpiryTasks[channelID] = Task { [weak self] in
            let delay = endsAt.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.clearPinnedMessage(channelID: channelID, pinID: pin.id)
        }
    }

    /// Asks Twitch what is pinned in a channel right now and shows it. Throttled
    /// per channel; `minimumInterval: 0` forces the request.
    func refreshPinnedMessage(for channelID: String, minimumInterval: TimeInterval = 10) {
        guard channel(id: channelID) != nil, let broadcasterID = userIDByLogin[channelID] else { return }
        let now = Date()
        if let last = lastPinRefresh[channelID], now.timeIntervalSince(last) < minimumInterval { return }
        lastPinRefresh[channelID] = now
        Task { await loadPinnedMessage(channelID: channelID, broadcasterID: broadcasterID) }
    }

    /// Two expiry times that differ only by the sources' rounding.
    private static func sameExpiry(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?): return abs(lhs.timeIntervalSince(rhs)) < 2
        default: return false
        }
    }

    /// Every real channel chat that is on screen in some pane.
    private func refreshVisiblePinnedMessages() {
        var seen: Set<String> = []
        for pane in layoutRows.flatMap(\.panes) {
            guard let id = pane.channelID, seen.insert(id).inserted else { continue }
            refreshPinnedMessage(for: id, minimumInterval: Self.pinPollInterval / 2)
        }
    }

    /// GQL answers for every viewer; Helix only for the broadcaster and
    /// moderators, so it is the fallback when GQL could not be read.
    private func loadPinnedMessage(channelID: String, broadcasterID: String) async {
        let startedAt = Date()
        var lookup = (try? await TwitchGQLClient.currentPin(channelID: broadcasterID, channel: channelID)) ?? .unknown
        if case .unknown = lookup, hasModeratorPrivileges(in: channelID),
           let helixClient, let moderatorID = await resolvedSelfUserID() {
            do {
                if let pin = try await helixClient.getPinnedChatMessage(
                    broadcasterID: broadcasterID, moderatorID: moderatorID, channel: channelID
                ) {
                    lookup = .pinned(pin)
                } else {
                    lookup = .nonePinned
                }
            } catch {}
        }
        guard let channel = channel(id: channelID) else { return }
        // A pin event PubSub delivered while the request ran is newer.
        if let eventAt = lastPinEventAt[channelID], eventAt > startedAt { return }
        switch lookup {
        case .pinned(let pin):
            // Already showing this pin (same message): leave it be, so a
            // poll does not collapse a card the user has opened.
            if let current = channel.pinnedMessage, !pin.messageID.isEmpty,
               current.messageID == pin.messageID, Self.sameExpiry(current.endsAt, pin.endsAt) { return }
            setPinnedMessage(pin)
        case .nonePinned:
            clearPinnedMessage(channelID: channelID, pinID: nil)
        case .unknown:
            break
        }
    }

    /// The cached profile for a chatter, if it's been loaded already.
    func userProfile(for login: String) -> TwitchUserProfile? {
        userProfileByLogin[login.lowercased()]
    }

    /// Fetches a chatter's Helix profile for the user card opened by
    /// clicking their name in chat. Safe to call every time the card
    /// appears — a cached or already-in-flight lookup is a no-op.
    func loadUserProfileIfNeeded(login: String) {
        let key = login.lowercased()
        guard userProfileByLogin[key] == nil, !userProfileFetchesInFlight.contains(key) else { return }
        userProfileFetchesInFlight.insert(key)
        Task {
            let profile = (try? await helixClient?.getUserInfo(login: key)) ?? nil
            await MainActor.run {
                self.userProfileFetchesInFlight.remove(key)
                if let profile { self.userProfileByLogin[key] = profile }
            }
        }
    }

    // MARK: - Chat commands

    private enum ChatCommand {
        case whisper(user: String, text: String)
        case ban(user: String, reason: String?)
        case timeout(user: String, seconds: Int, reason: String?)
        case mod(user: String)
        case vip(user: String)
        case unban(user: String)
        case untimeout(user: String)
        case unmod(user: String)
        case unvip(user: String)
        case clear
        case deleteMessage(id: String)
        case announce(message: String, color: String)
        case chatSettings([String: Any], description: String)
        case shield(active: Bool)
        case shoutout(user: String)
        case warn(user: String, reason: String)
        case userInfo(user: String)
        case block(user: String)
        case unblock(user: String)
        case color(name: String, hex: String)
        case help(String?)
        case listModerators
        case listVIPs
        /// A recognised command with unusable arguments: shows its usage.
        case usage(String)
    }

    /// "30", "30s", "10m", "1h30m", "2d", "1w" as seconds; a bare number uses
    /// `defaultUnit` seconds per step. `nil` for anything else.
    static func parseDuration(_ text: String, defaultUnit: Int) -> Int? {
        var total = 0
        var number = ""
        for character in text.lowercased() {
            if character.isNumber {
                number.append(character)
            } else {
                guard let value = Int(number) else { return nil }
                let unit: Int
                switch character {
                case "s": unit = 1
                case "m": unit = 60
                case "h": unit = 3600
                case "d": unit = 86_400
                case "w": unit = 604_800
                default: return nil
                }
                total += value * unit
                number = ""
            }
        }
        if !number.isEmpty {
            guard let value = Int(number) else { return nil }
            total += value * defaultUnit
        }
        return total
    }

    /// Recognizes the handful of slash-commands this client implements
    /// itself. Everything else — including `/me`, which Twitch's IRC
    /// server still understands natively — returns `nil` so `sendMessage`
    /// falls through and sends the text unchanged, the same as before.
    private static func parseCommand(_ text: String) -> ChatCommand? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let head = parts.first else { return nil }

        func stripAt(_ name: String) -> String {
            name.hasPrefix("@") ? String(name.dropFirst()) : name
        }

        switch head.lowercased() {
        case "/whisper", "/w":
            guard parts.count >= 3 else { return nil }
            return .whisper(user: stripAt(parts[1]), text: parts.dropFirst(2).joined(separator: " "))

        case "/ban":
            guard parts.count >= 2 else { return nil }
            let reason = parts.count > 2 ? parts.dropFirst(2).joined(separator: " ") : nil
            return .ban(user: stripAt(parts[1]), reason: reason)

        case "/timeout":
            guard parts.count >= 2 else { return .usage("/timeout [username] [duration] [reason]") }
            var seconds = 600
            var reasonStart = 2
            if parts.count > 2, let parsed = parseDuration(parts[2], defaultUnit: 1) {
                guard parsed > 0, parsed <= 1_209_600 else { return .usage("Timeout duration must be between 1 second and 2 weeks.") }
                seconds = parsed
                reasonStart = 3
            }
            let reason = parts.count > reasonStart ? parts.dropFirst(reasonStart).joined(separator: " ") : nil
            return .timeout(user: stripAt(parts[1]), seconds: seconds, reason: reason)

        case "/mod":
            guard parts.count >= 2 else { return nil }
            return .mod(user: stripAt(parts[1]))

        case "/vip":
            guard parts.count >= 2 else { return nil }
            return .vip(user: stripAt(parts[1]))

        case "/unban":
            guard parts.count >= 2 else { return nil }
            return .unban(user: stripAt(parts[1]))

        case "/untimeout":
            guard parts.count >= 2 else { return nil }
            return .untimeout(user: stripAt(parts[1]))

        case "/unmod":
            guard parts.count >= 2 else { return nil }
            return .unmod(user: stripAt(parts[1]))

        case "/unvip":
            guard parts.count >= 2 else { return nil }
            return .unvip(user: stripAt(parts[1]))

        case "/clear":
            return .clear

        case "/delete":
            guard parts.count >= 2 else { return nil }
            return .deleteMessage(id: parts[1])

        case "/announce", "/announceblue", "/announcegreen", "/announceorange", "/announcepurple":
            let color = head.lowercased().dropFirst("/announce".count)
            let message = parts.dropFirst().joined(separator: " ")
            guard !message.isEmpty else { return .usage("\(head.lowercased()) [message]") }
            return .announce(message: message, color: color.isEmpty ? "primary" : String(color))

        case "/emoteonly": return .chatSettings(["emote_mode": true], description: "Emote-only mode is on.")
        case "/emoteonlyoff": return .chatSettings(["emote_mode": false], description: "Emote-only mode is off.")
        case "/subscribers": return .chatSettings(["subscriber_mode": true], description: "Subscribers-only mode is on.")
        case "/subscribersoff": return .chatSettings(["subscriber_mode": false], description: "Subscribers-only mode is off.")
        case "/uniquechat": return .chatSettings(["unique_chat_mode": true], description: "Unique-chat mode is on.")
        case "/uniquechatoff": return .chatSettings(["unique_chat_mode": false], description: "Unique-chat mode is off.")
        case "/followersoff": return .chatSettings(["follower_mode": false], description: "Followers-only mode is off.")

        case "/followers":
            var minutes = 0
            if parts.count > 1 {
                guard let seconds = parseDuration(parts[1], defaultUnit: 60), seconds / 60 <= 129_600 else {
                    return .usage("/followers [duration] — e.g. 30m, 1h, 2w (up to 3 months); no duration means every follower.")
                }
                minutes = seconds / 60
            }
            let text = minutes == 0 ? "Followers-only mode is on (all followers)." : "Followers-only mode is on (followers for \(minutes) min or more)."
            return .chatSettings(["follower_mode": true, "follower_mode_duration": minutes], description: text)

        case "/slow":
            var seconds = 30
            if parts.count > 1 {
                guard let parsed = parseDuration(parts[1], defaultUnit: 1), (3...120).contains(parsed) else {
                    return .usage("/slow [duration] — 3 to 120 seconds (default 30).")
                }
                seconds = parsed
            }
            return .chatSettings(["slow_mode": true, "slow_mode_wait_time": seconds], description: "Slow mode is on (\(seconds)s).")
        case "/slowoff": return .chatSettings(["slow_mode": false], description: "Slow mode is off.")

        case "/shield": return .shield(active: true)
        case "/shieldoff": return .shield(active: false)

        case "/shoutout":
            guard parts.count >= 2 else { return .usage("/shoutout [username]") }
            return .shoutout(user: stripAt(parts[1]))

        case "/warn":
            guard parts.count >= 3 else { return .usage("/warn [username] [reason]") }
            return .warn(user: stripAt(parts[1]), reason: parts.dropFirst(2).joined(separator: " "))

        case "/user":
            guard parts.count >= 2 else { return .usage("/user [username]") }
            return .userInfo(user: stripAt(parts[1]))

        case "/block":
            guard parts.count >= 2 else { return .usage("/block [username]") }
            return .block(user: stripAt(parts[1]))

        case "/unblock":
            guard parts.count >= 2 else { return .usage("/unblock [username]") }
            return .unblock(user: stripAt(parts[1]))

        case "/color":
            guard parts.count >= 2 else { return .usage("/color [color]. " + SlashCommand.colorListText) }
            let typed = parts.dropFirst().joined(separator: " ")
            if let named = SlashCommand.namedColor(typed) { return .color(name: named.name, hex: named.hex) }
            if SlashCommand.isHexColor(typed) { return .color(name: typed.uppercased(), hex: typed.uppercased()) }
            return .usage("Unknown color \"\(typed)\". " + SlashCommand.colorListText)

        case "/help":
            return .help(parts.count > 1 ? parts[1] : nil)

        case "/mods": return .listModerators
        case "/vips": return .listVIPs

        default:
            return nil
        }
    }

    private func runCommand(_ command: ChatCommand, in channelID: String) {
        // Whispers aren't a moderation action — anyone can send one — so
        // only the four channel-moderation commands are gated on actually
        // holding mod/broadcaster status in *this* channel. Checked locally
        // against whatever USERSTATE already told us, so a command run in
        // the wrong channel is rejected immediately instead of round-
        // tripping to Twitch first just to get a permissions error back.
        switch command {
        case .whisper(let user, let text):
            Task { await performWhisper(to: user, text: text, in: channelID) }

        case .ban(let user, let reason):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performBan(user: user, reason: reason, in: channelID) }

        case .timeout(let user, let seconds, let reason):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performTimeout(user: user, seconds: seconds, reason: reason, in: channelID) }

        case .mod(let user):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performMod(user: user, in: channelID) }

        case .vip(let user):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performVip(user: user, in: channelID) }

        case .unban(let user), .untimeout(let user):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performUnban(user: user, in: channelID) }

        case .unmod(let user):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performUnmod(user: user, in: channelID) }

        case .unvip(let user):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performUnvip(user: user, in: channelID) }

        case .clear:
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performClearChat(in: channelID) }

        case .deleteMessage(let id):
            deleteMessage(id: id, in: channelID)

        case .announce(let message, let color):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performModAction("announce", in: channelID) { helix, broadcaster, moderator in
                try await helix.sendAnnouncement(broadcasterID: broadcaster, moderatorID: moderator, message: message, color: color)
            } }

        case .chatSettings(let settings, let description):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performModAction("change chat mode", in: channelID, success: description) { helix, broadcaster, moderator in
                try await helix.updateChatSettings(broadcasterID: broadcaster, moderatorID: moderator, settings: settings)
            } }

        case .shield(let active):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performModAction("change Shield Mode", in: channelID, success: active ? "Shield Mode is on." : "Shield Mode is off.") { helix, broadcaster, moderator in
                try await helix.setShieldMode(broadcasterID: broadcaster, moderatorID: moderator, active: active)
            } }

        case .shoutout(let user):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task {
                guard let targetID = await resolveUserID(user) else {
                    await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(user).", channel: channelID)) }
                    return
                }
                await performModAction("shout out \(user)", in: channelID, success: "Shouted out \(user).") { helix, broadcaster, moderator in
                    try await helix.sendShoutout(fromBroadcasterID: broadcaster, toBroadcasterID: targetID, moderatorID: moderator)
                }
            }

        case .warn(let user, let reason):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task {
                guard let targetID = await resolveUserID(user) else {
                    await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(user).", channel: channelID)) }
                    return
                }
                await performModAction("warn \(user)", in: channelID, success: "\(user) has been warned.") { helix, broadcaster, moderator in
                    try await helix.warnUser(broadcasterID: broadcaster, moderatorID: moderator, userID: targetID, reason: reason)
                }
            }

        case .userInfo(let user):
            guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
            Task { await performUserInfo(user: user, in: channelID) }

        case .block(let user):
            Task { await performBlock(user: user, block: true, in: channelID) }

        case .unblock(let user):
            Task { await performBlock(user: user, block: false, in: channelID) }

        case .color(let name, let hex):
            Task { await performColor(name: name, hex: hex, in: channelID) }

        case .help(let name):
            route(Self.systemMessage(helpText(for: name, in: channelID), channel: channelID))

        case .listModerators:
            Task { await performList(moderators: true, in: channelID) }

        case .listVIPs:
            Task { await performList(moderators: false, in: channelID) }

        case .usage(let text):
            route(Self.systemMessage(text.hasPrefix("/") ? "Usage: \(text)" : text, channel: channelID))
        }
    }

    /// What the composer offers the signed-in user in a channel: everything
    /// for the broadcaster, channel management for moderators, and the
    /// general commands for everyone else (VIPs included).
    func commandAccess(in channelID: String) -> SlashCommand.Access {
        let badges = selfStateByChannel[channelID]?.badges ?? []
        if badges.contains(where: { $0.setID == "broadcaster" }) { return .broadcaster }
        if hasModeratorPrivileges(in: channelID) { return .moderator }
        return .everyone
    }

    private func helpText(for name: String?, in channelID: String) -> String {
        let access = commandAccess(in: channelID)
        if let name {
            guard let command = SlashCommand.named(name), command.access <= access else {
                return "No command named \(name) is available to you here."
            }
            let usage = command.usage.isEmpty ? "" : " \(command.usage)"
            return "\(command.name)\(usage) — \(command.summary)"
        }
        let names = SlashCommand.commands(for: access).map(\.name).joined(separator: " ")
        return "Available commands: \(names). Type /help [command] for details."
    }

    /// Runs a Helix call as the signed-in moderator in `channelID`, with one
    /// failure notice (and an optional success notice) in chat.
    private func performModAction(
        _ what: String,
        in channelID: String,
        success: String? = nil,
        _ body: @escaping (HelixClient, _ broadcasterID: String, _ moderatorID: String) async throws -> Void
    ) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID(),
              let broadcasterID = await resolveUserID(channelID) else { return }
        do {
            try await body(helixClient, broadcasterID, moderatorID)
            if let success { await MainActor.run { route(Self.systemMessage(success, channel: channelID)) } }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to \(what): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performUserInfo(user: String, in channelID: String) async {
        guard let helixClient else { return }
        let profile = try? await helixClient.getUserInfo(login: user)
        await MainActor.run {
            guard let profile else {
                route(Self.systemMessage("Couldn't find a user named \(user).", channel: channelID))
                return
            }
            var text = "\(profile.displayName) (\(profile.login)), ID \(profile.id)"
            if let created = profile.createdAt {
                text += ", account created \(created.formatted(date: .abbreviated, time: .omitted))"
            }
            route(Self.systemMessage(text + ".", channel: channelID))
        }
    }

    private func performBlock(user: String, block: Bool, in channelID: String) async {
        guard let helixClient else { return }
        guard let targetID = await resolveUserID(user) else {
            await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(user).", channel: channelID)) }
            return
        }
        do {
            if block { try await helixClient.blockUser(targetUserID: targetID) } else { try await helixClient.unblockUser(targetUserID: targetID) }
            await MainActor.run { route(Self.systemMessage(block ? "You blocked \(user)." : "You unblocked \(user).", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to \(block ? "block" : "unblock") \(user): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performColor(name: String, hex: String, in channelID: String) async {
        guard let helixClient, let userID = await resolvedSelfUserID() else { return }
        // Named colors go by name; a hex code is sent as is.
        let sent = hex == name ? hex : name
        do {
            try await helixClient.setChatColor(userID: userID, color: sent)
            await MainActor.run {
                // The color is account-wide. USERSTATE would only bring it
                // back on a later rejoin, so apply it to every channel now:
                // the next message already shows it.
                let color = Color(hex: hex)
                for id in selfStateByChannel.keys { selfStateByChannel[id]?.color = color }
                if selfStateByChannel[channelID] == nil {
                    selfStateByChannel[channelID] = SelfChannelState(color: color, badges: [], displayName: nil)
                }
                route(Self.systemMessage("Your color has been changed to \(name.replacingOccurrences(of: "_", with: " ")).", channel: channelID))
            }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to change color: \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performList(moderators: Bool, in channelID: String) async {
        guard let helixClient, let broadcasterID = await resolveUserID(channelID) else { return }
        do {
            let names = moderators
                ? try await helixClient.getModeratorNames(broadcasterID: broadcasterID)
                : try await helixClient.getVIPNames(broadcasterID: broadcasterID)
            let label = moderators ? "moderators" : "VIPs"
            let text = names.isEmpty
                ? "This channel does not have any \(label)."
                : "The \(label) of this channel are: \(names.sorted { $0.lowercased() < $1.lowercased() }.joined(separator: ", "))"
            await MainActor.run { route(Self.systemMessage(text, channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Couldn't list \(moderators ? "moderators" : "VIPs"): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    /// Whether the signed-in account holds mod/broadcaster status in the
    /// channel (from the last USERSTATE), for showing moderator-only UI.
    func canModerate(in channelID: String) -> Bool {
        hasModeratorPrivileges(in: channelID)
    }

    /// Pins one message at the top of the chat (context menu).
    func pinMessage(id messageID: String, in channelID: String) {
        guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
        Task { await performPinMessage(id: messageID, in: channelID) }
    }

    /// Removes the channel's pin (button inside the pinned message).
    func unpinMessage(in channelID: String) {
        guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
        guard let pin = channel(id: channelID)?.pinnedMessage else { return }
        Task { await performUnpinMessage(pin, in: channelID) }
    }

    /// Deletes one message (context menu and `/delete <id>`).
    func deleteMessage(id messageID: String, in channelID: String) {
        guard hasModeratorPrivileges(in: channelID) else { return denyPermission(in: channelID) }
        Task { await performDeleteMessage(id: messageID, in: channelID) }
    }

    private func hasModeratorPrivileges(in channelID: String) -> Bool {
        let badges = selfStateByChannel[channelID]?.badges ?? []
        return badges.contains { $0.setID == "broadcaster" || $0.setID == "moderator" || $0.setID == "lead_moderator" }
    }

    private func denyPermission(in channelID: String) {
        // The permission check uses badges from our last USERSTATE, which can
        // be out of date if the role changed while the app was open. Look
        // again, so a second try a moment later sees the current role.
        refreshSelfState(for: channelID, minimumInterval: 15)
        route(Self.systemMessage("You don't have permission here. If your role just changed, try again in a few seconds.", channel: channelID))
    }

    /// Our own badges in a channel (and so whether we count as a moderator)
    /// only come from Twitch's USERSTATE, which is sent when we join and when
    /// we send through IRC. This app sends through Helix, which never
    /// triggers one, so a role change would stay invisible until the next
    /// join. Leaving and rejoining the room makes Twitch send a fresh
    /// USERSTATE; the history sync that follows every join fills the
    /// moment in between. Throttled per channel.
    func refreshSelfState(for channelID: String, minimumInterval: TimeInterval = 180) {
        guard channel(id: channelID) != nil, let ircClient else { return }
        let now = Date()
        if let last = lastSelfStateRefresh[channelID], now.timeIntervalSince(last) < minimumInterval { return }
        lastSelfStateRefresh[channelID] = now
        pendingJoinHistorySync.insert(channelID)
        ircClient.part(channel: channelID, includingCompanion: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.ircClient?.join(channel: channelID, includingCompanion: false)
        }
    }

    /// Compares the channels we are a moderator in (one Helix request) with
    /// what we believe, and applies a difference at once: the moderator badge
    /// is added or removed locally, so mod tools and the pinned message follow
    /// immediately, and a normal re-check then brings in the real badges.
    /// Twitch's chat connection does not announce role changes, and this
    /// app sends through Helix (which never makes Twitch re-send USERSTATE).
    private func syncModeratorRoles() async {
        guard let helixClient, let selfID = await resolvedSelfUserID(),
              let moderated = try? await helixClient.getModeratedChannelLogins(userID: selfID) else { return }
        let me = currentLogin?.lowercased()
        for channel in channels where channel.id != me {
            // Not joined yet: the first USERSTATE will say.
            guard var state = selfStateByChannel[channel.id] else { continue }
            let isModerator = moderated.contains(channel.id)
            let knownModerator = state.badges.contains { $0.setID == "moderator" || $0.setID == "lead_moderator" }
            guard isModerator != knownModerator else { continue }
            if isModerator {
                state.badges.append(TwitchBadge(setID: "moderator", version: "1"))
            } else {
                state.badges.removeAll { $0.setID == "moderator" || $0.setID == "lead_moderator" }
            }
            selfStateByChannel[channel.id] = state
            if isModerator { refreshPinnedMessage(for: channel.id) }
            refreshSelfState(for: channel.id, minimumInterval: 30)
        }
    }

    /// Re-checks our role in every channel shown in a pane.
    private func refreshVisibleSelfStates(minimumInterval: TimeInterval) {
        var seen: Set<String> = []
        for pane in layoutRows.flatMap(\.panes) {
            guard let id = pane.channelID, channels.contains(where: { $0.id == id }), seen.insert(id).inserted else { continue }
            refreshSelfState(for: id, minimumInterval: minimumInterval)
        }
    }

    /// Whether a NOTICE line is about the moderator / VIP status of someone
    /// (possibly us). Over-matching only costs one throttled role re-check.
    private static func looksLikeRoleChange(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("moderator") || lowered.contains(" vip")
    }

    /// A message we just sent carries the badges known at that moment. If a
    /// fresh USERSTATE arrives right after, show the up-to-date ones on it.
    private func restampRecentSentMessage(in channelID: String) {
        guard let sent = lastSentMessage[channelID], Date().timeIntervalSince(sent.at) < 15,
              let state = selfStateByChannel[channelID],
              let channel = channel(id: channelID),
              let index = channel.messages.lastIndex(where: { $0.id == sent.id }) else { return }
        channel.messages[index].badges = state.badges
        channel.messages[index].color = state.color
    }

    /// Login -> numeric ID, resolved once and cached in `userIDByLogin`
    /// afterward. Every moderation/whisper command needs at least one of
    /// these (usually two: the channel and the target).
    /// Like `resolveUserID`, but rides out transient failures (offline right
    /// after launch or wake, Helix throttling or a 5xx) with a growing
    /// delay. Gives up when Twitch says the user doesn't exist, or the
    /// channel was closed meanwhile.
    private func resolveUserIDForNewChannel(_ login: String) async -> String? {
        let login = login.lowercased()
        for attempt in 0..<6 {
            if let cached = userIDByLogin[login] { return cached }
            if channels.first(where: { $0.id == login }) == nil { return nil }
            if let helixClient {
                do {
                    if let id = try await helixClient.getUserID(login: login) {
                        userIDByLogin[login] = id
                        return id
                    }
                    return nil
                } catch {
                    // fall through to the delay below
                }
            }
            try? await Task.sleep(for: .seconds(min(30.0, 2.0 * pow(2.0, Double(attempt)))))
        }
        return nil
    }

    private func resolveUserID(_ login: String) async -> String? {
        let login = login.lowercased()
        if let cached = userIDByLogin[login] { return cached }
        guard let helixClient, let id = try? await helixClient.getUserID(login: login) else { return nil }
        await MainActor.run { self.userIDByLogin[login] = id }
        return id
    }

    /// The signed-in account's own numeric ID, resolving and caching it on
    /// first use if the lookup kicked off in `configure` hasn't finished
    /// yet — so a command typed right after launch doesn't just silently
    /// fail while that one-time request is still in flight.
    private func resolvedSelfUserID() async -> String? {
        if let selfUserID { return selfUserID }
        guard let currentLogin, let id = await resolveUserID(currentLogin) else { return nil }
        await MainActor.run { self.selfUserID = id }
        return id
    }

    /// Loads Twitch's own emotes (global + the user's subscription emotes)
    /// for the emote picker. Cheap to call repeatedly — `EmoteManager` only
    /// fetches what it doesn't have yet.
    func loadTwitchEmotesForPicker() async {
        guard let helixClient else { return }
        let userID = await resolvedSelfUserID()
        await emoteManager.loadTwitchEmotesIfNeeded(client: helixClient, userID: userID)
    }

    private func performWhisper(to targetLogin: String, text: String, in channelID: String) async {
        guard let helixClient else { return }
        guard let selfUserID = await resolvedSelfUserID() else {
            await MainActor.run { route(Self.systemMessage("Can't send a whisper — not fully signed in yet.", channel: channelID)) }
            return
        }
        guard let targetID = await resolveUserID(targetLogin) else {
            await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(targetLogin).", channel: channelID)) }
            return
        }
        do {
            try await helixClient.sendWhisper(fromUserID: selfUserID, toUserID: targetID, message: text)
            await MainActor.run {
                // Keep the thread in Inbox › Whispers complete when the whisper
                // is sent with /w from a channel's input.
                let conversation = self.whispers.openConversation(login: targetLogin, displayName: nil)
                self.whispers.appendSent(text, to: conversation, senderUserID: selfUserID)
                self.route(Self.systemMessage("Whisper sent to \(targetLogin).", channel: channelID))
            }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to whisper \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    // MARK: - Whispers

    private func receiveWhisper(_ event: TwitchWhisperEvent) {
        let login = event.fromLogin.lowercased()
        userIDByLogin[login] = event.fromUserID
        let isNew = whispers.receive(event)
        loadUserProfileIfNeeded(login: login)
        if isNew { notifyOfWhisper() }
    }

    /// Subscribes this EventSub session to the account's incoming whispers.
    /// Needs `user:manage:whispers` (or `user:read:whispers`), which the
    /// app's login already requests.
    private func subscribeToWhispers(sessionID: String) async {
        guard let helixClient, let userID = await resolvedSelfUserID() else {
            await MainActor.run { self.whispers.receiveError = "Can't receive whispers — not fully signed in yet." }
            return
        }
        do {
            try await helixClient.subscribeEventSub(
                type: "user.whisper.message",
                version: "1",
                condition: ["user_id": userID],
                sessionID: sessionID
            )
            await MainActor.run { self.whispers.receiveError = nil }
        } catch {
            await MainActor.run { self.whispers.receiveError = "Can't receive whispers: \(error.localizedDescription)" }
        }
    }

    private func sendWhisper(_ text: String, toConversation conversationID: String) {
        guard let conversation = whispers.conversation(forID: conversationID),
              let peer = Self.whisperPeerLogin(fromConversationID: conversationID) else { return }
        Task { [weak self] in
            guard let self, let helixClient else { return }
            guard let selfID = await resolvedSelfUserID() else {
                await MainActor.run { self.whispers.appendNotice("Can't send a whisper — not fully signed in yet.", to: conversation) }
                return
            }
            guard let peerID = await resolveUserID(peer) else {
                await MainActor.run { self.whispers.appendNotice("Couldn't find a user named \(peer).", to: conversation) }
                return
            }
            do {
                try await helixClient.sendWhisper(fromUserID: selfID, toUserID: peerID, message: text)
                await MainActor.run {
                    self.sentMessageHistoryByChannel[conversationID, default: []].append(text)
                    self.whispers.appendSent(text, to: conversation, senderUserID: selfID)
                }
            } catch {
                await MainActor.run {
                    self.whispers.appendNotice("Failed to whisper \(peer): \(error.localizedDescription)", to: conversation)
                }
            }
        }
    }

    /// Opens (creating if needed) the whisper thread with any Twitch user and
    /// shows it in the active pane. Returns an error message to present, or
    /// nil on success.
    @MainActor
    func startWhisper(with rawName: String) async -> String? {
        let name = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@#"))
            .lowercased()
        guard !name.isEmpty else { return nil }
        if name == currentLogin?.lowercased() { return "You can’t whisper yourself." }
        guard let client = helixClient else {
            return "Swifterino couldn’t verify the user. Check your connection and try again."
        }
        do {
            guard let profile = try await client.getUserInfo(login: name) else {
                return "The Twitch user “\(name)” doesn’t exist. Check the name and try again."
            }
            userProfileByLogin[profile.login.lowercased()] = profile
            userIDByLogin[profile.login.lowercased()] = profile.id
            whispers.openConversation(login: profile.login, displayName: profile.displayName)
            showInActivePane(Self.whisperConversationID(for: profile.login))
            return nil
        } catch {
            return "Swifterino couldn’t verify “\(name)” with Twitch. Check your connection and try again."
        }
    }

    private func performBan(user targetLogin: String, reason: String?, in channelID: String) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID() else { return }
        guard let broadcasterID = await resolveUserID(channelID),
              let targetID = await resolveUserID(targetLogin) else {
            await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(targetLogin).", channel: channelID)) }
            return
        }
        do {
            try await helixClient.banUser(broadcasterID: broadcasterID, moderatorID: moderatorID, userID: targetID, reason: reason)
            await MainActor.run { route(Self.systemMessage("\(targetLogin) has been banned.", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to ban \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performTimeout(user targetLogin: String, seconds: Int, reason: String?, in channelID: String) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID() else { return }
        guard let broadcasterID = await resolveUserID(channelID),
              let targetID = await resolveUserID(targetLogin) else {
            await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(targetLogin).", channel: channelID)) }
            return
        }
        do {
            try await helixClient.timeoutUser(broadcasterID: broadcasterID, moderatorID: moderatorID, userID: targetID, seconds: seconds, reason: reason)
            await MainActor.run { route(Self.systemMessage("\(targetLogin) has been timed out for \(Self.formatDuration(seconds)).", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to time out \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performMod(user targetLogin: String, in channelID: String) async {
        guard let helixClient else { return }
        guard let broadcasterID = await resolveUserID(channelID),
              let targetID = await resolveUserID(targetLogin) else {
            await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(targetLogin).", channel: channelID)) }
            return
        }
        do {
            try await helixClient.addModerator(broadcasterID: broadcasterID, userID: targetID)
            await MainActor.run { route(Self.systemMessage("\(targetLogin) is now a moderator.", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to mod \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performVip(user targetLogin: String, in channelID: String) async {
        guard let helixClient else { return }
        guard let broadcasterID = await resolveUserID(channelID),
              let targetID = await resolveUserID(targetLogin) else {
            await MainActor.run { route(Self.systemMessage("Couldn't find a user named \(targetLogin).", channel: channelID)) }
            return
        }
        do {
            try await helixClient.addVIP(broadcasterID: broadcasterID, userID: targetID)
            await MainActor.run { route(Self.systemMessage("\(targetLogin) is now a VIP.", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to VIP \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performUnban(user targetLogin: String, in channelID: String) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID(),
              let broadcasterID = await resolveUserID(channelID),
              let targetID = await resolveUserID(targetLogin) else { return }
        do {
            try await helixClient.unbanUser(broadcasterID: broadcasterID, moderatorID: moderatorID, userID: targetID)
            await MainActor.run { route(Self.systemMessage("Ban/timeout removed for \(targetLogin).", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to remove ban for \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    /// Success needs no message of its own: Twitch answers with a CLEARMSG
    /// that strikes the row through.
    private func performDeleteMessage(id messageID: String, in channelID: String) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID(),
              let broadcasterID = await resolveUserID(channelID) else { return }
        do {
            try await helixClient.deleteChatMessage(broadcasterID: broadcasterID, moderatorID: moderatorID, messageID: messageID)
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to delete message: \(error.localizedDescription)", channel: channelID)) }
        }
    }

    /// Success needs no message of its own: the pin card appears (Twitch
    /// announces the pin over PubSub; asking for it now shows it sooner and
    /// covers a missed event).
    private func performPinMessage(id messageID: String, in channelID: String) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID(),
              let broadcasterID = await resolveUserID(channelID) else { return }
        do {
            try await helixClient.pinChatMessage(broadcasterID: broadcasterID, moderatorID: moderatorID, messageID: messageID)
            await MainActor.run { refreshPinnedMessage(for: channelID, minimumInterval: 0) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to pin message: \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performUnpinMessage(_ pin: PinnedChatMessage, in channelID: String) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID(),
              let broadcasterID = await resolveUserID(channelID) else { return }
        do {
            try await helixClient.unpinChatMessage(broadcasterID: broadcasterID, moderatorID: moderatorID, messageID: pin.messageID)
            // Twitch also announces the unpin over PubSub; clearing now makes
            // the card go away at once and covers a missed event.
            await MainActor.run {
                lastPinEventAt[channelID] = Date()
                clearPinnedMessage(channelID: channelID, pinID: pin.id)
            }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to unpin message: \(error.localizedDescription)", channel: channelID)) }
        }
    }

    /// Success needs no message of its own: Twitch answers with a CLEARCHAT.
    private func performClearChat(in channelID: String) async {
        guard let helixClient, let moderatorID = await resolvedSelfUserID(),
              let broadcasterID = await resolveUserID(channelID) else { return }
        do {
            try await helixClient.clearChat(broadcasterID: broadcasterID, moderatorID: moderatorID)
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to clear chat: \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performUnmod(user targetLogin: String, in channelID: String) async {
        guard let helixClient, let broadcasterID = await resolveUserID(channelID),
              let targetID = await resolveUserID(targetLogin) else { return }
        do {
            try await helixClient.removeModerator(broadcasterID: broadcasterID, userID: targetID)
            await MainActor.run { route(Self.systemMessage("\(targetLogin) is no longer a moderator.", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to unmod \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    private func performUnvip(user targetLogin: String, in channelID: String) async {
        guard let helixClient, let broadcasterID = await resolveUserID(channelID),
              let targetID = await resolveUserID(targetLogin) else { return }
        do {
            try await helixClient.removeVIP(broadcasterID: broadcasterID, userID: targetID)
            await MainActor.run { route(Self.systemMessage("\(targetLogin) is no longer a VIP.", channel: channelID)) }
        } catch {
            await MainActor.run { route(Self.systemMessage("Failed to unvip \(targetLogin): \(error.localizedDescription)", channel: channelID)) }
        }
    }

    /// Looks up the real Twitch badge image for a badge a message carries,
    /// preferring a channel-specific version (e.g. a broadcaster's own
    /// custom subscriber art) over the equivalent global badge.
    func badgeImageURL(setID: String, version: String, channel: String) -> URL? {
        channelBadgesByChannel[channel]?[setID]?[version] ?? globalBadges[setID]?[version]
    }

    /// The name shown when hovering a Twitch badge. Twitch's own title
    /// (channel-specific first, so a custom subscriber badge keeps the
    /// broadcaster's tier names); the set ID, tidied, until the catalog loads.
    func badgeTitle(setID: String, version: String, channel: String) -> String {
        channelBadgeTitlesByChannel[channel]?[setID]?[version]
            ?? globalBadgeTitles[setID]?[version]
            ?? setID.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ").capitalized
    }

    func sevenTVPaint(for login: String) -> SevenTVNamePaint? {
        sevenTVPaintManager.paint(for: login)
    }

    func sevenTVBadge(for login: String) -> SevenTVBadge? {
        sevenTVPaintManager.badge(for: login)
    }

    /// FrankerFaceZ and BetterTTV badges of a chatter, by Twitch user ID.
    func thirdPartyBadges(forUserID userID: String?) -> [ChatBadge] {
        thirdPartyBadgeManager.badges(forUserID: userID)
    }

    func channel(id: String) -> TwitchChannel? {
        if id == Self.mentionsChannelID { return mentionsChannel }
        if Self.isWhisperConversationID(id) { return whispers.conversation(forID: id) }
        return channels.first(where: { $0.id == id })
    }

    // MARK: - Chat header context menu

    /// Re-subscribes to one channel's IRC room without touching the shared
    /// socket or any other open channel. Twitch multiplexes every joined
    /// channel over a single connection (see `TwitchIRCClient`), so there's
    /// no separate per-channel socket to tear down — leaving and rejoining
    /// just this channel's room is what "reconnecting" one chat actually
    /// means here, and it leaves every other open chat untouched.
    func reconnectChannel(_ channelID: String) {
        guard let channel = channel(id: channelID) else { return }
        channel.isConnected = false
        pendingReconnectChannels.insert(channelID)
        pendingJoinHistorySync.insert(channelID)
        route(Self.systemMessage("Disconnected.", channel: channelID))
        ircClient?.part(channel: channelID, includingCompanion: false)
        // A short delay before rejoining — sending JOIN for the same room
        // immediately after PART risks the server still processing the
        // part. `onSelfState` reports the rejoin's success as "Reconnected."
        // once Twitch's USERSTATE for it comes back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.ircClient?.join(channel: channelID, includingCompanion: false)
        }
    }

    /// Forces a fresh fetch of every third-party emote source (7TV, BTTV,
    /// FFZ) for this channel plus the global sets they all share, bypassing
    /// `EmoteManager`'s normal "already loaded" caching. Native Twitch
    /// emotes need no reload of their own — they arrive inline with every
    /// message via the IRC `emotes` tag rather than a fetched set (see
    /// `EmoteManager`).
    func reloadEmotes(forChannel channelID: String) {
        Task { [weak self] in
            guard let self else { return }
            let globalOK = await emoteManager.reloadGlobalEmotes()
            await sevenTVPaintManager.reload()
            thirdPartyBadgeManager.reload()
            var channelOK = false
            if let userID = await resolveUserID(channelID) {
                channelOK = await emoteManager.reloadChannelEmotes(channelLogin: channelID, twitchUserID: userID)
            }
            await MainActor.run {
                let text = (globalOK && channelOK)
                    ? "Emotes reloaded."
                    : "Some emotes couldn't be reloaded. Retrying in the background."
                self.route(Self.systemMessage(text, channel: channelID))
            }
        }
    }

    /// Puts the given channel into whichever pane is currently active
    /// (falling back to the very first pane), used when the user clicks a
    /// channel in the sidebar rather than picking one from a pane's own menu.
    func showInActivePane(_ channelID: String) {
        guard channelID == Self.whispersChannelID || channel(id: channelID) != nil else { return }
        let paneID = activePaneID.flatMap { activeID in
            layoutRows.lazy.flatMap(\.panes).first(where: { $0.id == activeID })?.id
        } ?? layoutRows.first?.panes.first?.id
        guard let paneID else { return }
        // `setChannel` swaps with another pane already showing this channel
        // rather than duplicating it.
        setChannel(forPane: paneID, channelID: channelID)
        activePaneID = paneID
        selectedChannelID = channelID
    }

    /// "Go to message" from the Mentions feed: replaces the Mentions chat in
    /// its pane with the message's source channel and asks that chat to
    /// scroll to the message. If the message has since left the channel's
    /// scrollback, the chat simply opens at the latest messages.
    func showMessage(_ message: TwitchMessage) {
        guard channels.contains(where: { $0.id == message.channel }) else { return }
        let panes = layoutRows.flatMap(\.panes)
        let paneID = panes.first(where: { $0.id == activePaneID && $0.channelID == Self.mentionsChannelID })?.id
            ?? panes.first(where: { $0.channelID == Self.mentionsChannelID })?.id
            ?? activePaneID
            ?? panes.first?.id
        guard let paneID else { return }
        messageJumpRequest = MessageJumpRequest(paneID: paneID, channelID: message.channel, messageID: message.id)
        setChannel(forPane: paneID, channelID: message.channel)
        activePaneID = paneID
        selectedChannelID = message.channel
    }

    /// A whisper search result: shows the conversation in `paneID` (the
    /// Whispers list's own pane) scrolled to the message, which flashes, the
    /// same way Mentions' "go to message" does. If the message has since left
    /// the conversation's buffer, it simply opens at the latest messages.
    func showWhisperMessage(conversationID: String, messageID: String, inPane paneID: SplitPane.ID) {
        guard whispers.conversation(forID: conversationID) != nil else { return }
        messageJumpRequest = MessageJumpRequest(paneID: paneID, channelID: conversationID, messageID: messageID)
        setChannel(forPane: paneID, channelID: conversationID)
        activePaneID = paneID
    }

    // MARK: - Split layout

    func addPane(toRowAt rowIndex: Int) {
        guard layoutRows.indices.contains(rowIndex) else { return }
        let pane = SplitPane()
        layoutRows[rowIndex].panes.append(pane)
        activePaneID = pane.id

        // Equal, "optimized" widths: every pane in the row — including the
        // brand-new one — gets reset to the same flex weight. Without this,
        // a divider dragged earlier left stale, uneven proportions behind,
        // and the new split just carved a slice out of whichever pane
        // happened to be widest instead of splitting the row evenly.
        for paneIndex in layoutRows[rowIndex].panes.indices {
            layoutRows[rowIndex].panes[paneIndex].flex = 1
        }

        // A split divides the available chat canvas instead of duplicating
        // the original pane's width and making the whole app wider. Closing
        // a split therefore immediately restores the remaining pane's width.
        updateWindowMinSize()
    }

    func closePane(_ paneID: SplitPane.ID) {
        // Where focus should land if this was the active pane: the pane that
        // sat next to it (previous one in its row, else the one that slides
        // into its place), not an arbitrary first pane.
        var neighbourID: SplitPane.ID?
        for row in layoutRows {
            guard let index = row.panes.firstIndex(where: { $0.id == paneID }) else { continue }
            if index > 0 {
                neighbourID = row.panes[index - 1].id
            } else if row.panes.count > 1 {
                neighbourID = row.panes[1].id
            }
            break
        }
        if neighbourID == nil {
            // It was alone in its row: fall back to the nearest other row.
            if let rowIndex = layoutRows.firstIndex(where: { $0.panes.contains(where: { $0.id == paneID }) }) {
                let other = rowIndex > 0 ? rowIndex - 1 : rowIndex + 1
                if layoutRows.indices.contains(other) { neighbourID = layoutRows[other].panes.first?.id }
            }
        }

        for rowIndex in layoutRows.indices {
            layoutRows[rowIndex].panes.removeAll { $0.id == paneID }
        }
        // Drop now-empty rows, but always leave at least one pane somewhere.
        layoutRows.removeAll { $0.panes.isEmpty }
        if layoutRows.isEmpty {
            layoutRows = [SplitRow(panes: [SplitPane()])]
        }

        let remaining = layoutRows.flatMap(\.panes)
        let activePaneStillExists = activePaneID.map { activeID in
            remaining.contains(where: { $0.id == activeID })
        } ?? false
        if !activePaneStillExists {
            let replacement = remaining.first(where: { $0.id == neighbourID }) ?? remaining.first
            activePaneID = replacement?.id
            selectedChannelID = replacement?.channelID
            // The closed pane's input held keyboard focus and vanished with
            // it; hand focus to the pane that is now active.
            if let replacement, replacement.channelID != nil {
                paneCommandRequest = PaneCommandRequest(
                    paneID: replacement.id,
                    channelID: replacement.channelID,
                    command: .focusInput
                )
            }
        }
        updateWindowMinSize()
    }

    /// Makes `paneID` the active pane, if it still exists. The close button's
    /// click also reaches its pane's own tap gesture, which can run *after*
    /// `closePane` has already removed that pane; activating by raw ID there
    /// is what left selection pointing at a pane that no longer exists.
    func activatePane(_ paneID: SplitPane.ID) {
        guard activePaneID != paneID,
              layoutRows.contains(where: { row in row.panes.contains(where: { $0.id == paneID }) })
        else { return }
        activePaneID = paneID
    }

    /// Name of the coordinate space rooted at the window's content; panes
    /// report their frames in it and header drags are measured in it.
    static let windowContentSpace = "Swifterino.WindowContent"

    /// Each pane's frame in `windowContentSpace`, reported by the panes.
    /// Not observed: only read while a header drag is under way.
    @ObservationIgnored var paneFrames: [SplitPane.ID: CGRect] = [:]
    /// The pane whose chat is being dragged by its header (see `paneDragSource`).
    @ObservationIgnored private var draggingPaneID: SplitPane.ID?
    /// The pane the dragged chat would land on right now; panes outline
    /// themselves while it is theirs.
    private(set) var dragTargetPaneID: SplitPane.ID?

    /// Where the pointer is during a header drag (in `windowContentSpace`) and
    /// what the dragged chat is called; `PaneDragGhost` draws a copy of the
    /// header bubble there. Only that view reads them.
    private(set) var dragLocation: CGPoint?
    /// The pointer in SwiftUI's global space (window content, origin top
    /// left), read from AppKit rather than from the gesture, so the ghost sits
    /// under the cursor whichever hosting view the dragged header is in.
    private(set) var dragGhostPoint: CGPoint?
    private(set) var dragGhostTitle: String?

    /// Tracks a header drag: which other pane is under the pointer.
    func updatePaneDrag(from sourcePaneID: SplitPane.ID, at location: CGPoint) {
        if draggingPaneID != sourcePaneID {
            draggingPaneID = sourcePaneID
            dragGhostTitle = headerTitle(ofPane: sourcePaneID)
        }
        // The gesture's own coordinates are not reliable here (the header
        // sits in the split view's hosting view, so they were offset by the
        // sidebar's width and a drop over the chat counted as over the
        // sidebar). The real pointer, in window content space, is what the
        // sidebar drag already compares with the same frames.
        var location = location
        if let window = hostWindow {
            let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            let height = window.contentView?.bounds.height ?? window.frame.height
            let point = CGPoint(x: inWindow.x, y: height - inWindow.y)
            dragGhostPoint = point
            location = point
        }
        dragLocation = location
        let overSidebar = sidebarFrames.values.contains { $0.contains(location) }
        if overSidebar != isPaneDragOverSidebar { isPaneDragOverSidebar = overSidebar }
        let target = overSidebar ? nil : paneFrames.first { $0.key != sourcePaneID && $0.value.contains(location) }?.key
        if target != dragTargetPaneID { dragTargetPaneID = target }
        updateCrossWindowDragCue(sourcePaneID: sourcePaneID)
    }

    // MARK: Sidebar drag to split

    /// Where on a pane a channel dragged out of the sidebar would land.
    enum SplitDropZone: CaseIterable {
        /// A new pane to the left of this one.
        case left
        /// Replaces this pane's chat.
        case center
        /// A new pane to the right of this one.
        case right
        /// A new pane at the very end of this pane's row: the strip along
        /// the window's right edge, for rows of three or more panes (which
        /// scroll sideways, so their last pane is often out of view).
        case endOfRow
    }

    struct SidebarDropTarget: Equatable {
        let paneID: SplitPane.ID
        let zone: SplitDropZone
    }

    /// How long a channel dragged from the sidebar has to hover over one
    /// pane before the drop zones appear.
    static let sidebarDropDwell: TimeInterval = 0.3
    /// Share of a pane's width taken by each edge zone (left 0.15, centre 0.70, right 0.15).
    static let edgeZoneFraction: CGFloat = 0.15
    /// Width of the window's right-edge strip that adds a pane at the end of a row.
    static let endOfRowZoneWidth: CGFloat = 44
    /// That strip, in `windowContentSpace`, while it is the drop target.
    private(set) var endOfRowStripFrame: CGRect?
    @ObservationIgnored private var sidebarHoverIsEndOfRow = false

    /// The right-edge strip under `location`, if it is inside a row of three
    /// or more panes: that row's last pane and the strip's frame.
    private func endOfRowZone(at location: CGPoint) -> (lastPaneID: SplitPane.ID, frame: CGRect)? {
        guard let width = hostWindow?.contentView?.bounds.width,
              location.x >= width - Self.endOfRowZoneWidth else { return nil }
        for row in layoutRows where row.panes.count >= 3 {
            guard let last = row.panes.last,
                  let rowFrame = row.panes.lazy.compactMap({ self.paneFrames[$0.id] }).first,
                  location.y >= rowFrame.minY, location.y <= rowFrame.maxY
            else { continue }
            return (last.id, CGRect(x: width - Self.endOfRowZoneWidth, y: rowFrame.minY, width: Self.endOfRowZoneWidth, height: rowFrame.height))
        }
        return nil
    }

    /// The zone the dragged channel would land in. Non-nil only once the
    /// pointer has dwelt on a pane; panes draw the zones while it is theirs.
    private(set) var sidebarDropTarget: SidebarDropTarget?
    @ObservationIgnored private var sidebarHoverPaneID: SplitPane.ID?
    @ObservationIgnored private var sidebarHoverSince: TimeInterval = 0
    @ObservationIgnored private var sidebarDraggedChannelID: String?
    @ObservationIgnored private var didWarnChannelAlreadyOpen = false

    /// Asks the pane(s) showing `channelID` to shake their header bubble and
    /// avatar (`SplitPaneView`).
    struct ShakeRequest: Equatable {
        let channelID: String
        let id = UUID()
    }
    private(set) var shakeRequest: ShakeRequest?

    /// Tracks a channel row being dragged out of the sidebar. `location` is
    /// the pointer in `windowContentSpace`, or nil while it is still over the
    /// sidebar. Called from the sidebar's drag tracker on every tick, so the
    /// dwell needs no timer of its own.
    func updateSidebarDrag(channelID: String, at location: CGPoint?, now: TimeInterval) {
        sidebarDraggedChannelID = channelID
        // Outside every window of the app, releasing leaves the channel
        // (`finishSidebarDrag`): say so next to the pointer.
        let mouse = NSEvent.mouseLocation
        if channel(id: channelID) != nil, Self.appWindow(at: mouse) == nil {
            NewWindowDragHint.shared.show("Release to leave channel", symbol: "rectangle.portrait.and.arrow.right", isDestructive: true, near: mouse)
        } else {
            NewWindowDragHint.shared.hide()
        }
        // A channel that is already open, dragged out of the sidebar: once per
        // drag, shake where it is open and play a sound.
        if location != nil, !didWarnChannelAlreadyOpen,
           let host = hostWindow, host.frame.contains(mouse),
           layoutRows.flatMap(\.panes).contains(where: { $0.channelID == channelID }) {
            didWarnChannelAlreadyOpen = true
            shakeRequest = ShakeRequest(channelID: channelID)
            // The system alert sound (the one chosen in System Settings ▸
            // Sound), as macOS plays for any action that isn't allowed.
            NSSound.beep()
        }
        guard let location else {
            resetSidebarHover()
            return
        }
        // The right-edge strip of a row with 3+ panes wins over the pane under it.
        let strip = endOfRowZone(at: location)
        let hitPaneID: SplitPane.ID
        let hitFrame: CGRect
        if let strip {
            hitPaneID = strip.lastPaneID
            hitFrame = strip.frame
        } else if let hit = paneFrames.first(where: { $0.value.contains(location) }) {
            hitPaneID = hit.key
            hitFrame = hit.value
        } else {
            resetSidebarHover()
            return
        }
        if sidebarHoverPaneID != hitPaneID || sidebarHoverIsEndOfRow != (strip != nil) {
            resetSidebarHover()
            sidebarHoverPaneID = hitPaneID
            sidebarHoverIsEndOfRow = strip != nil
            sidebarHoverSince = now
        }
        guard now - sidebarHoverSince >= Self.sidebarDropDwell else { return }
        let zone: SplitDropZone
        if strip != nil {
            zone = .endOfRow
        } else {
            let fraction = (location.x - hitFrame.minX) / max(hitFrame.width, 1)
            zone = fraction < Self.edgeZoneFraction ? .left : (fraction > 1 - Self.edgeZoneFraction ? .right : .center)
        }
        let target = SidebarDropTarget(paneID: hitPaneID, zone: zone)
        if target != sidebarDropTarget { sidebarDropTarget = target }
        let stripFrame = strip?.frame
        if stripFrame != endOfRowStripFrame { endOfRowStripFrame = stripFrame }
    }

    /// The button went up: drops the channel into the zone being shown, if any.
    func finishSidebarDrag() {
        let channelID = sidebarDraggedChannelID
        let target = sidebarDropTarget
        cancelSidebarDrag()
        guard let channelID else { return }
        if let target {
            dropChannel(channelID, on: target)
        } else if channel(id: channelID) != nil, Self.appWindow(at: NSEvent.mouseLocation) == nil {
            // Released outside every window of the app (desktop, other apps):
            // leave the channel, same as "Leave Channel" in the row's menu.
            removeChannel(channelID)
        }
    }

    func cancelSidebarDrag() {
        didWarnChannelAlreadyOpen = false
        NewWindowDragHint.shared.hide()
        resetSidebarHover()
        sidebarDraggedChannelID = nil
    }

    private func resetSidebarHover() {
        sidebarHoverPaneID = nil
        sidebarHoverIsEndOfRow = false
        if sidebarDropTarget != nil { sidebarDropTarget = nil }
        if endOfRowStripFrame != nil { endOfRowStripFrame = nil }
    }

    /// Drops `channelID` on a pane: the centre swaps it in (a channel is never
    /// shown twice, see `setChannel`); an edge inserts a new pane beside it.
    /// A channel already open elsewhere moves (its old pane is removed).
    private func dropChannel(_ channelID: String, on target: SidebarDropTarget) {
        guard channel(id: channelID) != nil else { return }
        let panes = layoutRows.flatMap(\.panes)
        guard panes.contains(where: { $0.id == target.paneID }) else { return }
        switch target.zone {
        case .center:
            setChannel(forPane: target.paneID, channelID: channelID)
            activePaneID = target.paneID
        case .left, .right, .endOfRow:
            // Dropping on the edge of the pane that already shows it: nothing to do.
            if panes.first(where: { $0.id == target.paneID })?.channelID == channelID { return }
            // A channel already open elsewhere moves: its old pane is removed
            // (target stays), not left behind as an empty "choose channel" pane.
            if let shown = panes.first(where: { $0.channelID == channelID }) {
                for index in layoutRows.indices {
                    layoutRows[index].panes.removeAll { $0.id == shown.id }
                }
                layoutRows.removeAll { $0.panes.isEmpty }
            }
            guard let rowIndex = layoutRows.firstIndex(where: { $0.panes.contains(where: { $0.id == target.paneID }) }),
                  let paneIndex = layoutRows[rowIndex].panes.firstIndex(where: { $0.id == target.paneID })
            else { return }
            var pane = SplitPane()
            pane.channelID = channelID
            layoutRows[rowIndex].panes.insert(pane, at: target.zone == .left ? paneIndex : paneIndex + 1)
            // Equal widths, as in `addPane`.
            for index in layoutRows[rowIndex].panes.indices { layoutRows[rowIndex].panes[index].flex = 1 }
            activePaneID = pane.id
            updateWindowMinSize()
        }
        selectedChannelID = channelID
    }

    // MARK: Windows

    /// Every window's store, to find the one under the pointer.
    nonisolated(unsafe) private static let liveStores = NSHashTable<ChannelStore>.weakObjects()
    /// Set just before a new window is opened for a dragged-out chat; the new
    /// window's store shows that chat and its window lands at the drop point.
    static var pendingHandoffChannelID: String?
    /// Where a chat dragged out of a window was released, for placing the
    /// new window it opens in (see `takeNewWindowTopLeft`).
    struct NewWindowDrop {
        /// The release point, in screen coordinates.
        let screenPoint: NSPoint
        /// The pointer's offset from the top centre of the dragged pane
        /// (x right, y down): where on the header bubble it was held.
        let offsetFromPaneTopCenter: CGSize
    }
    static var pendingNewWindowDrop: NewWindowDrop?

    /// The default placement of a new main window, used by the scene's
    /// `defaultWindowPlacement` — SwiftUI positions a new window itself, so
    /// moving it afterwards from the view was undone (it opened at the
    /// system's default spot). Nil, the system default, unless the window
    /// is being opened by dropping a chat outside every window: then its
    /// chat's header bubble lands under the pointer, held at the same spot
    /// it was grabbed, the way a dragged-out browser tab lands.
    ///
    /// Returns the window's top-left corner in SwiftUI's global display
    /// coordinates (origin at the top-left of the main display, y down).
    static func takeNewWindowTopLeft(windowSize: CGSize) -> CGPoint? {
        guard let drop = pendingNewWindowDrop else { return nil }
        pendingNewWindowDrop = nil
        // The new window opens with one pane beside the docked sidebar, if
        // the sidebar is pinned (`ContentView.isSidebarPinned`).
        let isSidebarPinned = UserDefaults.standard.object(forKey: "swifterino.sidebarPinned") as? Bool ?? true
        let paneLeft = isSidebarPinned ? CGFloat(AppSettings.shared.defaultSidebarWidth) : 0
        let paneTopCenterX = paneLeft + (windowSize.width - paneLeft) / 2
        // AppKit screen coordinates (y up, from the main display's bottom).
        let left = drop.screenPoint.x - drop.offsetFromPaneTopCenter.width - paneTopCenterX
        let top = drop.screenPoint.y + drop.offsetFromPaneTopCenter.height
        let mainDisplayHeight = NSScreen.screens.first?.frame.maxY ?? 0
        return CGPoint(x: left, y: mainDisplayHeight - top)
    }
    /// Opens another app window; installed by `ContentView` (`openWindow`).
    @ObservationIgnored var openNewWindow: (() -> Void)?

    /// The frontmost regular window of this app under a screen point.
    private static func appWindow(at screenPoint: NSPoint) -> NSWindow? {
        NSApp.orderedWindows.first {
            $0.isVisible && $0.styleMask.contains(.titled) && $0.frame.contains(screenPoint)
        }
    }

    /// Shows `channelID` in this window as a split (joining it if this
    /// window's list lacks it) and brings the window forward.
    private func receiveChannel(_ channelID: String) {
        if channel(id: channelID) == nil { addChannel(channelID, assignToPane: false) }
        addChannelToSplit(channelID)
        hostWindow?.makeKeyAndOrderFront(nil)
    }

    /// The chat of `paneID` was dropped outside this window: moves it to the
    /// other app window under the pointer, or into a new window if there is
    /// none there. The pane closes here; the channel stays in this list.
    private func handOffPane(_ paneID: SplitPane.ID, releasedAt location: CGPoint?) {
        let mouse = NSEvent.mouseLocation
        guard let host = hostWindow, !host.frame.contains(mouse),
              let channelID = layoutRows.flatMap(\.panes).first(where: { $0.id == paneID })?.channelID,
              channels.contains(where: { $0.id == channelID })
        else { return }
        if let window = Self.appWindow(at: mouse) {
            guard let other = Self.liveStores.allObjects.first(where: { $0.hostWindow === window }) else { return }
            other.receiveChannel(channelID)
        } else {
            guard let openNewWindow else { return }
            Self.pendingHandoffChannelID = channelID
            var offset = CGSize.zero
            if let location, let paneFrame = paneFrames[paneID] {
                offset = CGSize(width: location.x - paneFrame.midX, height: location.y - paneFrame.minY)
            }
            Self.pendingNewWindowDrop = NewWindowDrop(screenPoint: mouse, offsetFromPaneTopCenter: offset)
            openNewWindow()
        }
        closePane(paneID)
        closeWindowIfEmpty()
    }

    /// After its last chat was moved to another window, this window would be
    /// left with one empty pane: close it instead.
    private func closeWindowIfEmpty() {
        let panes = layoutRows.flatMap(\.panes)
        guard panes.count == 1, panes[0].channelID == nil, let window = hostWindow else { return }
        // Not synchronously: this runs inside the drag gesture's own end
        // callback, from a view of the window being closed.
        Task { @MainActor in window.close() }
    }

    /// Which of `ContentView`'s two sidebars reported a frame.
    enum SidebarPresentation: Hashable { case docked, floating }
    /// The frames of the sidebars currently shown, in `windowContentSpace`,
    /// reported by `ContentView`. One entry per sidebar, not one shared
    /// value: when one sidebar replaces the other (pinning a peeked floating
    /// sidebar), the leaving one's `onDisappear` can run after
    /// the arriving one has reported, and with a single value it wiped the
    /// new frame — dropping a pane on the sidebar then did nothing until the
    /// sidebar happened to resize.
    @ObservationIgnored var sidebarFrames: [SidebarPresentation: CGRect] = [:]
    /// True while a pane's chat is dragged over the sidebar (dropping there
    /// closes the pane). The sidebar outlines itself while it is.
    private(set) var isPaneDragOverSidebar = false
    /// True while a chat dragged out of another window is held over this one
    /// (dropping moves it here); the window tints itself while it is.
    private(set) var isReceivingPaneDrag = false
    @ObservationIgnored private weak var paneDragReceiver: ChannelStore?

    /// While a pane drag is outside its window: tints the other app window
    /// under the pointer, or - over no window of the app - shows a "New
    /// Window" hint at the pointer, since the in-window drag ghost can't
    /// draw outside the window.
    private func updateCrossWindowDragCue(sourcePaneID: SplitPane.ID) {
        let mouse = NSEvent.mouseLocation
        var receiver: ChannelStore?
        var showsNewWindowHint = false
        if let host = hostWindow, !host.frame.contains(mouse),
           let channelID = layoutRows.flatMap(\.panes).first(where: { $0.id == sourcePaneID })?.channelID,
           channels.contains(where: { $0.id == channelID }) {
            if let window = Self.appWindow(at: mouse) {
                receiver = Self.liveStores.allObjects.first { $0.hostWindow === window }
            } else {
                showsNewWindowHint = openNewWindow != nil
            }
        }
        if receiver !== paneDragReceiver {
            paneDragReceiver?.isReceivingPaneDrag = false
            receiver?.isReceivingPaneDrag = true
            paneDragReceiver = receiver
        }
        if showsNewWindowHint {
            NewWindowDragHint.shared.show("New Window", symbol: "macwindow.badge.plus", near: mouse)
        } else {
            NewWindowDragHint.shared.hide()
        }
    }

    private func clearCrossWindowDragCue() {
        paneDragReceiver?.isReceivingPaneDrag = false
        paneDragReceiver = nil
        NewWindowDragHint.shared.hide()
    }

    /// Drops the dragged chat on the pane under the pointer, onto the sidebar
    /// (closing the pane), or outside the window (moving it to another window).
    func finishPaneDrag() {
        let source = draggingPaneID
        let target = dragTargetPaneID
        let overSidebar = isPaneDragOverSidebar
        let location = dragLocation
        resetPaneDrag()
        guard let source else { return }
        if overSidebar {
            closePane(source)
        } else if let target {
            movePaneChannel(from: source, to: target)
        } else {
            handOffPane(source, releasedAt: location)
        }
    }

    /// Abandons a header drag of `paneID` without dropping it: its gesture
    /// was cancelled (so `finishPaneDrag` never comes) or its header went
    /// away. Without this the ghost, the target outline and the sidebar's
    /// "Remove from split" tint stayed up, and the next drag started from
    /// stale state.
    func cancelPaneDrag(from paneID: SplitPane.ID) {
        guard draggingPaneID == paneID else { return }
        resetPaneDrag()
    }

    private func resetPaneDrag() {
        draggingPaneID = nil
        dragTargetPaneID = nil
        dragLocation = nil
        dragGhostPoint = nil
        dragGhostTitle = nil
        isPaneDragOverSidebar = false
        clearCrossWindowDragCue()
    }

    /// The text of a pane's header bubble (what the drag ghost shows).
    private func headerTitle(ofPane paneID: SplitPane.ID) -> String? {
        guard let channelID = layoutRows.flatMap(\.panes).first(where: { $0.id == paneID })?.channelID else { return nil }
        if channelID == Self.mentionsChannelID { return "Mentions" }
        if channelID == Self.whispersChannelID { return "Whispers" }
        if Self.isWhisperConversationID(channelID) { return channel(id: channelID)?.displayName ?? channelID }
        return "#\(channelID)"
    }

    /// Drops the chat of `sourcePaneID` onto `targetPaneID`: the two panes
    /// swap chats (an empty target just receives it and leaves the source
    /// empty) and the target becomes the active pane.
    func movePaneChannel(from sourcePaneID: SplitPane.ID, to targetPaneID: SplitPane.ID) {
        let panes = layoutRows.flatMap(\.panes)
        guard sourcePaneID != targetPaneID,
              let movedChannelID = panes.first(where: { $0.id == sourcePaneID })?.channelID,
              panes.contains(where: { $0.id == targetPaneID })
        else { return }
        // `setChannel` hands the target's previous chat to the pane that
        // showed `movedChannelID`, i.e. the source.
        setChannel(forPane: targetPaneID, channelID: movedChannelID)
        activePaneID = targetPaneID
        selectedChannelID = movedChannelID
    }

    /// Shows `channelID` in the given pane. A channel is never shown in two
    /// panes at once: if another pane already shows it, the two panes swap
    /// channels, so the pane being changed hands its previous channel to
    /// the other one.
    func setChannel(forPane paneID: SplitPane.ID, channelID: String?) {
        let panes = layoutRows.flatMap(\.panes)
        if let channelID,
           let current = panes.first(where: { $0.id == paneID }),
           let other = panes.first(where: { $0.id != paneID && $0.channelID == channelID }) {
            assignChannel(current.channelID, toPane: other.id)
        }
        assignChannel(channelID, toPane: paneID)
    }

    private func assignChannel(_ channelID: String?, toPane paneID: SplitPane.ID) {
        for rowIndex in layoutRows.indices {
            if let paneIndex = layoutRows[rowIndex].panes.firstIndex(where: { $0.id == paneID }) {
                layoutRows[rowIndex].panes[paneIndex].channelID = channelID
                return
            }
        }
    }

    /// Used while dragging a divider in `SplitLayoutView`'s custom resizable
    /// split to shift width from one pane to its neighbor. Applies every
    /// weight in one mutation, so one drag event publishes one change.
    func setFlexes(_ flexes: [SplitPane.ID: CGFloat]) {
        var rows = layoutRows
        var didChange = false
        for rowIndex in rows.indices {
            for paneIndex in rows[rowIndex].panes.indices {
                let pane = rows[rowIndex].panes[paneIndex]
                if let flex = flexes[pane.id], pane.flex != flex {
                    rows[rowIndex].panes[paneIndex].flex = flex
                    didChange = true
                }
            }
        }
        if didChange { layoutRows = rows }
    }

    private static func structure(of rows: [SplitRow]) -> [[PaneSnapshot]] {
        rows.map { row in row.panes.map { PaneSnapshot(id: $0.id, channelID: $0.channelID) } }
    }

    /// Only replaces `layoutStructure` when it really differs, so a change
    /// to `flex` alone publishes nothing to its readers.
    private func refreshLayoutStructure() {
        let structure = Self.structure(of: layoutRows)
        if structure != layoutStructure { layoutStructure = structure }
    }

    /// Puts a freshly-added channel into the currently active pane if it's
    /// empty, otherwise the first empty pane anywhere, otherwise it's just
    /// left in the channel list for the user to assign to a pane manually.
    private func assignChannelToAPane(_ channelID: String) {
        if let activePaneID {
            for rowIndex in layoutRows.indices {
                if let paneIndex = layoutRows[rowIndex].panes.firstIndex(where: { $0.id == activePaneID && $0.channelID == nil }) {
                    layoutRows[rowIndex].panes[paneIndex].channelID = channelID
                    return
                }
            }
        }
        for rowIndex in layoutRows.indices {
            if let paneIndex = layoutRows[rowIndex].panes.firstIndex(where: { $0.channelID == nil }) {
                layoutRows[rowIndex].panes[paneIndex].channelID = channelID
                return
            }
        }
    }

    /// When each user's last timeout/ban notice was shown, so the same CLEARCHAT
    /// arriving on two connections produces one row.
    private var lastUserClearedAt: [String: Date] = [:]

    private func handleUserCleared(channel: String, username: String, banDuration: Int?) {
        guard let target = self.channel(id: channel) else { return }
        let key = "\(channel)|\(username.lowercased())"
        let now = Date()
        if let last = lastUserClearedAt[key], now.timeIntervalSince(last) < 1 { return }
        lastUserClearedAt[key] = now
        target.markAllMessagesDeleted(fromUsername: username)
        mentionsChannel.markMessagesDeleted(inChannel: channel, fromUsername: username)
        let text: String
        if let banDuration {
            text = "\(username) has been timed out for \(Self.formatDuration(banDuration))."
        } else {
            text = "\(username) has been banned."
        }
        route(Self.systemMessage(text, channel: channel))
    }

    /// Live chat lines waiting for the next batch. A busy chat delivers dozens
    /// of lines a second; adding each in its own main-queue turn re-evaluated
    /// every pane's list per line. One flush every few frames adds them all in
    /// one turn, so SwiftUI updates each list once per batch.
    @ObservationIgnored private var pendingLive: [TwitchMessage] = []
    @ObservationIgnored private var liveFlushScheduled = false
    private static let liveBatchDelay: TimeInterval = 0.05

    private func enqueueLive(_ message: TwitchMessage) {
        pendingLive.append(message)
        guard !liveFlushScheduled else { return }
        liveFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liveBatchDelay) { [weak self] in
            self?.flushLive()
        }
    }

    private func flushLive() {
        liveFlushScheduled = false
        guard !pendingLive.isEmpty else { return }
        let batch = pendingLive
        pendingLive.removeAll(keepingCapacity: true)
        for message in batch { deliver(message, notifyForMention: true) }
    }

    private func route(_ message: TwitchMessage, notifyForMention: Bool = false) {
        // Notices, echoes and history must not overtake lines still queued.
        if !pendingLive.isEmpty { flushLive() }
        deliver(message, notifyForMention: notifyForMention)
    }

    private func deliver(_ message: TwitchMessage, notifyForMention: Bool) {
        guard let channel = channels.first(where: { $0.id == message.channel }) else { return }
        requestSevenTVPaint(for: message)
        channel.append(message)
        // Live chat only (history is collected separately in
        // `loadRecentMessages`; our own echoes never reach this branch).
        if notifyForMention, isMention(message) {
            notifyOfMention()
            if mentionsChannel.append(message), !mentionsChannel.isAtBottom {
                mentionsChannel.unreadCount += 1
            }
        }
        // Only the one channel actually being routed into is touched here —
        // never a scan over every open channel — so one incoming message
        // costs one state update, not N.
        if !channel.isAtBottom {
            channel.unreadCount += 1
        }
    }

    func requestSevenTVPaint(for message: TwitchMessage) {
        guard !message.isSystemMessage else { return }
        // With both 7TV cosmetics off there is nothing to render, so skip the
        // per-chatter lookups too.
        let settings = AppSettings.shared
        guard settings.showSevenTVPaints || settings.showSevenTVBadges else { return }
        sevenTVPaintManager.requestPaint(for: message.username, twitchUserID: message.twitchUserID)
    }

    /// Invoked only for live incoming chat messages. Historical replay and
    /// our own locally echoed sends deliberately do not produce attention.
    private func notifyOfMention() {
        // Settings ▸ Notifications picks the bounce: `.criticalRequest` keeps
        // the Dock icon bouncing until the app becomes active (the default),
        // `.informationalRequest` is a single bounce. Either only has an
        // effect when the app is inactive, hidden, or minimized — activating
        // the app cancels the request automatically. Deliberately request
        // attention for every match — no foreground check, cooldown, or
        // debounce.
        let settings = AppSettings.shared
        if settings.mentionDockBounce, settings.dockBounceAllowed {
            NSApp.requestUserAttention(settings.dockBounceStyle.attentionType)
        }
        if settings.mentionSoundEnabled {
            MentionSoundPlayer.shared.enqueue(soundName: settings.mentionSoundName, volume: settings.notificationVolume)
        }
    }

    /// Sound and Dock alert for a newly received whisper (Settings ▸
    /// Notifications ▸ Whispers). Replayed or duplicate deliveries never get here.
    private func notifyOfWhisper() {
        let settings = AppSettings.shared
        if settings.whisperDockBounce, settings.dockBounceAllowed {
            NSApp.requestUserAttention(settings.dockBounceStyle.attentionType)
        }
        if settings.whisperSoundEnabled {
            MentionSoundPlayer.shared.enqueue(soundName: settings.whisperSoundName, volume: settings.notificationVolume)
        }
    }

    /// Builds a lightweight, non-attributable notice (no username/badges/
    /// color) for moderation events — e.g. "user has been timed out for
    /// 1m." — the way Twitch's own client surfaces CLEARCHAT events instead
    /// of silently deleting messages with no explanation.
    private static func systemMessage(_ text: String, channel: String) -> TwitchMessage {
        TwitchMessage(
            id: UUID().uuidString,
            channel: channel,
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
        )
    }

    /// The "X redeemed Y" row for a channel-points reward. A system row (no
    /// username), so it has no user card or message actions.
    private static func redemptionMessage(_ redemption: TwitchRewardRedemption) -> TwitchMessage {
        TwitchMessage(
            id: redemption.id,
            channel: redemption.channelLogin,
            username: "",
            displayName: redemption.userDisplayName,
            text: "\(redemption.userDisplayName) redeemed \(redemption.rewardTitle) \(redemption.cost)",
            color: nil,
            badges: [],
            isAction: false,
            isSystemMessage: true,
            timestamp: redemption.redeemedAt,
            emotePositions: [],
            reply: nil,
            notice: .redemption,
            redemption: TwitchRedemption(title: redemption.rewardTitle, cost: redemption.cost)
        )
    }

    // MARK: - Persistence

    private static func loadSavedChannelNames() -> [String] {
        UserDefaults.standard.stringArray(forKey: savedChannelsDefaultsKey) ?? []
    }

    private static func savedChannelAliases() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: channelAliasesDefaultsKey) as? [String: String] ?? [:]
    }

    private func persistChannelNames() {
        UserDefaults.standard.set(channels.map(\.id), forKey: Self.savedChannelsDefaultsKey)
    }

    private static func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        return "\(seconds / 3600)h"
    }

    /// Enforces a hard floor on the window's size equal to whatever the
    /// current split layout (plus the sidebar) actually needs, and grows the
    /// window immediately if it's currently smaller than that. Without this,
    /// nothing stopped the user from manually shrinking the window below the
    /// combined minimum size of every row/column of panes — especially with
    /// a *vertical* split (multiple rows), where only a single global
    /// `minHeight` was ever enforced regardless of how many rows existed —
    /// which is exactly what let panes spill outside the visible window.
    /// Content width the window needs once any row has two or more panes.
    private static let splitMinWindowWidth: CGFloat = 900
    /// How much wider opening a split made the window (nil if it was already
    /// wide enough). Closing the split takes that width off again from the
    /// window's *current* width, so a resize made in between is kept.
    @ObservationIgnored private var widthAddedBySplit: CGFloat?

    private func updateWindowMinSize() {
        guard let window = hostWindow else { return }

        // Horizontal split rows now scroll once there are three or more
        // panes. Do not enlarge the window for every new pane: that would
        // reveal all of them at once and defeat the intentional "two panes
        // plus a preview of the third" layout. The ordinary app minimum is
        // enough for the first pane; additional panes live in the row's
        // horizontal scroll content.
        let maxPanesInRow = layoutRows.map(\.panes.count).max() ?? 1
        // One chat can use the compact 432pt window. Once a second pane is
        // opened, keep enough width for two readable chats instead of
        // squeezing each to an unusably narrow column. Third and later panes
        // still use the intentional horizontal scroll layout.
        // This prevents the pinned sidebar from stealing width from the only
        // open chat when the user drags the window to its minimum size.
        let requiredWidth: CGFloat = maxPanesInRow >= 2 ? Self.splitMinWindowWidth : Self.singleChatMinWindowWidth

        let rowCount = layoutRows.count
        let requiredHeight = max(
            320,
            CGFloat(rowCount) * Self.paneMinHeight + CGFloat(max(0, rowCount - 1)) * Self.splitDividerAllowance
        )

        let newMinSize = NSSize(width: requiredWidth, height: requiredHeight)

        // Deferred so SwiftUI can finish committing the new pane layout first:
        // the frame math below must run against the window's *actual*
        // post-layout content size, not a stale one from mid-transaction.
        DispatchQueue.main.async { [weak self] in
            window.contentMinSize = newMinSize

            // The split that made the window wider is gone: give the width back.
            if let self, newMinSize.width < Self.splitMinWindowWidth, let added = self.widthAddedBySplit {
                self.widthAddedBySplit = nil
                var frame = window.frame
                frame.size.width = max(frame.width - added, window.minSize.width)
                window.setFrame(frame, display: true, animate: true)
                return
            }

            let currentContentSize = window.contentRect(forFrameRect: window.frame).size
            guard currentContentSize.width < newMinSize.width || currentContentSize.height < newMinSize.height else { return }

            let neededContentSize = NSSize(
                width: max(currentContentSize.width, newMinSize.width),
                height: max(currentContentSize.height, newMinSize.height)
            )
            let chromeWidth = window.frame.width - currentContentSize.width
            let chromeHeight = window.frame.height - currentContentSize.height
            let deltaHeight = neededContentSize.height - currentContentSize.height

            var frame = window.frame
            frame.size.width = neededContentSize.width + chromeWidth
            frame.size.height = neededContentSize.height + chromeHeight
            frame.origin.y -= deltaHeight

            if let screenFrame = window.screen?.visibleFrame {
                frame.size.width = min(frame.size.width, screenFrame.width)
                frame.size.height = min(frame.size.height, screenFrame.height)
                frame.origin.y = max(frame.origin.y, screenFrame.minY)
            }
            // Remember where the width came from, to restore it when the
            // split that required the extra width is closed.
            if frame.size.width > window.frame.width {
                self?.widthAddedBySplit = frame.size.width - window.frame.width
            }
            window.setFrame(frame, display: true, animate: true)
        }
    }
}

/// See `ChannelStore.messageJumpRequest`.
struct MessageJumpRequest: Equatable {
    let id = UUID()
    let paneID: SplitPane.ID
    let channelID: String
    let messageID: String
}
