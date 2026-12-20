import SwiftUI
import AppKit

struct MessageRowView: View {
    let message: TwitchMessage
    var emoteManager: EmoteManager
    var store: ChannelStore
    /// False for messages rendered *inside* a user card's own message list
    /// (see `UserCardView`) — those already belong to one specific chatter,
    /// so their username isn't a second click target for opening another
    /// card or composing a mention.
    var usernameInteractionEnabled: Bool = true
    /// True for rows in the Mentions feed: shows the source channel, adds
    /// "Go to message" and drops actions that need that channel's input bar.
    var isMentionsFeed: Bool = false
    /// Set by `ChatView`: the context menu, right-click mention and user-card
    /// popover are then handled once for the whole list instead of by an
    /// AppKit-backed control on every row, which made scrolling slow. The
    /// row only reports hover and username taps. `nil` (user card) keeps the
    /// per-row controls.
    var listInteractions: ChatListInteractions? = nil
    /// True only for the row whose username opened the user card: that one
    /// username reports its frame so the card can stay attached to it.
    var isCardAnchor: Bool = false
    /// Set by `ChatView`: flashes this row's background when it is the
    /// message a reply click or "Go to message" just scrolled to.
    var jumpHighlight: JumpHighlightModel? = nil
    /// Message-text colour chosen for the popup overlay (nil everywhere else).
    @Environment(\.chatTextColorOverride) private var textColorOverride
    /// Drives the popover shown when left-clicking this row's username.
    @State private var showUserCard = false

    /// The chat list's text selection (`nil` in the user card and the popup
    /// overlay). Rows only tell it where their words are; see `ChatSelection.swift`.
    @Environment(\.chatSelection) private var selectionController
    /// This row's selectable items and where its words sit. Not observed.
    @State private var layoutBox = RowLayoutBox()

    /// Sizes, timestamp format and the 7TV toggles come from Settings ▸
    /// Appearance. Read inside `body`, so changing one re-renders the row.
    private var settings: AppSettings { AppSettings.shared }
    /// Base chat text size (default 15 pt); username/colon and message text
    /// share it, so they scale together.
    private var textSize: CGFloat { CGFloat(settings.chatTextSize) }
    private var chatFont: Font { .system(size: textSize) }
    private var usernameFont: Font { .system(size: textSize, weight: .semibold) }
    private var badgeSize: CGFloat { CGFloat(settings.badgeSize) }

    /// Timestamp text — a size down from the chat/username text, matching
    /// how muted metadata (see `systemNoticeRow`, badges) reads smaller than
    /// message content in this app.
    private var timestampFont: Font { .system(size: textSize - 2) }

    /// Fixed column width for the timestamp, measured for the chosen format
    /// and size (see `AppSettings.timestampColumnWidth`); zero when
    /// timestamps are hidden.
    private var timestampColumnWidth: CGFloat {
        settings.showTimestamps ? CGFloat(settings.timestampColumnWidth) : 0
    }

    /// Gap from the pane's left edge to the timestamp — also reused as the
    /// reply preview's left inset (see `replyPreview`) so it lines up under
    /// where the username starts on the row below it.
    private static let leadingInset: CGFloat = 6

    var body: some View {
        let row = Group {
            if message.isSystemMessage {
                systemNoticeRow
            } else {
                chatRow
            }
        }
        .padding(.vertical, 2)
        .padding(.leading, Self.leadingInset)
        .padding(.trailing, 10)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 5))
        .background {
            if let jumpHighlight {
                JumpHighlightBackground(messageID: message.id, model: jumpHighlight)
            }
        }
        .opacity(message.isDeleted ? 0.5 : 1)
        if let interactions = listInteractions {
            // Plain value updates, no observation: the list's single
            // right-click handler reads which row the pointer is over.
            row.onHover { isInside in
                if isInside {
                    interactions.hoveredMessage = message
                } else if interactions.hoveredMessage?.id == message.id {
                    interactions.hoveredMessage = nil
                }
            }
        } else {
            rowWithContextMenu(row)
        }
    }

    /// The row owns the message context menu. The username's embedded
    /// `RightClickCatcher` remains the hit-tested view for its own area,
    /// so right-clicking a name still inserts a mention instead.
    @ViewBuilder
    private func rowWithContextMenu<V: View>(_ row: V) -> some View {
        row.contextMenu {
            if !message.isSystemMessage {
                if isMentionsFeed {
                    Button("Go to message", systemImage: "arrow.right.circle") {
                        store.showMessage(message)
                    }
                }
                Button("Copy message", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.text, forType: .string)
                }
                if !isMentionsFeed, message.acceptsReplies {
                    Button("Reply to message", systemImage: "arrowshape.turn.up.left") {
                        store.composeReply(to: message)
                    }
                }
                if message.isDeletableChatLine, !message.isDeleted, store.canModerate(in: message.channel) {
                    Divider()
                    Button("Pin message", systemImage: "pin") {
                        store.pinMessage(id: message.id, in: message.channel)
                    }
                    Button("Delete message", systemImage: "trash", role: .destructive) {
                        store.deleteMessage(id: message.id, in: message.channel)
                    }
                }
            }
        }
    }

    /// Purple for channel events (subscriptions, raids, announcements,
    /// cheers) and light blue for viewer milestones such as watch streaks,
    /// dark green for a chatter's first message in the channel, and swampy
    /// olive / teal greens for a channel-points highlighted message and a
    /// reward redemption, all taking precedence over the mention highlight.
    private var rowBackground: Color {
        if message.notice == .announcement, let tint = Self.announcementTint(message.announcementColor) {
            return tint
        }
        if let notice = message.notice, let kind = HighlightKind(notice: notice) {
            return settings.color(for: kind)
        }
        return (isMention && settings.highlightMentions) ? settings.color(for: .mention) : .clear
    }

    /// Blue / green / orange announcements get their own tint; primary and
    /// purple keep the Settings ▸ Appearance announcement color.
    private static func announcementTint(_ name: String?) -> Color? {
        switch name {
        case "blue": return Color(red: 0.25, green: 0.55, blue: 0.95).opacity(0.35)
        case "green": return Color(red: 0.20, green: 0.70, blue: 0.35).opacity(0.35)
        case "orange": return Color(red: 1.0, green: 0.60, blue: 0.10).opacity(0.35)
        default: return nil
        }
    }

    /// Moderation notices (timeouts, bans, chat clears) — rendered plainly,
    /// with no username/badges, the way Twitch's own client shows them.
    @ViewBuilder
    private var systemNoticeRow: some View {
        let _ = prepareNoticeSelection()
        Group {
            if message.notice != nil {
                eventNoticeRow
            } else {
                Text(message.text)
                    .font(.callout.italic())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SelectionRowReporter(box: layoutBox, controller: selectionController, isNotice: true))
    }

    /// Notices select as one block (see `ChatSelectableText.noticeLayout`).
    private func prepareNoticeSelection() {
        guard selectionController != nil else { return }
        layoutBox.messageID = message.id
        layoutBox.items = ChatSelectableText.noticeLayout(for: message).items
    }

    /// The row's selectable items, from the same segments the row renders
    /// (so item order matches the flow's tagged children). `nil` without a
    /// selection controller.
    private func selectionLayout(segments: [MessageSegment]) -> SelectableLayout? {
        guard selectionController != nil else { return nil }
        let layout = ChatSelectableText.layout(for: message, segments: segments, isMentionsFeed: isMentionsFeed)
        layoutBox.messageID = message.id
        layoutBox.items = layout.items
        return layout
    }

    /// A subscription/raid line: "HH:mm", then the event sentence in muted
    /// text with the sender's name (which Twitch always puts first) tinted in
    /// their chat color. The sentence wraps as one text.
    private var eventNoticeRow: some View {
        let text = message.text
        let name = message.displayName
        let time = Text(settings.showTimestamps ? settings.timestampString(for: message.timestamp) + " " : "")
            .font(timestampFont)
            .monospacedDigit()
            .foregroundColor(.secondary)
        if let redemption = message.redemption {
            // "bzzvanet redeemed <reward> (o) 100": bold name and reward
            // title, point icon and cost.
            let redeemer = Text(name).font(chatFont).bold().foregroundColor(.primary)
            let verb = Text(" redeemed ").font(chatFont).foregroundColor(.primary)
            let reward = Text(redemption.title).font(chatFont).bold().foregroundColor(.primary)
            let pointIcon = Text(Image(systemName: "smallcircle.filled.circle"))
                .font(chatFont)
                .foregroundColor(.primary)
            let cost = Text(" \(redemption.cost)").font(chatFont).bold().foregroundColor(.primary)
            return Text("\(time)\(redeemer)\(verb)\(reward)  \(pointIcon)\(cost)")
        }
        if !name.isEmpty, text.hasPrefix(name) {
            let nameText = Text(name)
                .font(usernameFont)
                .foregroundColor(message.color ?? .primary)
            let rest = Text(String(text.dropFirst(name.count)))
                .font(chatFont)
                .foregroundColor(.secondary)
            return Text("\(time)\(nameText)\(rest)")
        }
        let body = Text(text)
            .font(chatFont)
            .foregroundColor(.secondary)
        return Text("\(time)\(body)")
    }

    /// Builds the message out of a wrapping `FlowLayout` of small pieces
    /// (timestamp, badges, username, then each text/link/emote atom) rather
    /// than one continuous `Text`. This is what lets emotes be real,
    /// independently-animating views (`AnimatedEmoteView`) instead of a
    /// static image baked into text, and lets plain words wrap individually
    /// instead of one long run of text overflowing the pane.
    ///
    /// The timestamp and badges are flow items too, not a separate `HStack`
    /// placed *before* the flow — a `Layout` only knows its own local
    /// coordinate space, so a wrapped line always restarts at that space's
    /// x origin. Putting them in an outer `HStack` moved the flow's origin
    /// to the right of the timestamp/badges, which meant every wrapped line
    /// restarted there too, indented under the username instead of the
    /// pane's true left edge. Folding them into the same flow makes that
    /// origin the row's actual left edge, so line 1 reads
    /// "12:10 🛡 user: hello" and any wrapped line 2+ starts flush left,
    /// like a normal paragraph.
    @ViewBuilder
    private var chatRow: some View {
        let segments = self.segments
        let atomList = atoms(from: segments)
        let flowBlocks = blocks(from: atomList)
        let selection = selectionLayout(segments: segments)
        VStack(alignment: .leading, spacing: 1) {
            if let header = message.noticeHeader {
                // Event line above the sender's own message (resub text,
                // "Announcement").
                Text(header)
                    .font(message.notice == .announcement
                          ? .system(size: textSize + 4)
                          : chatFont)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let reply = message.reply {
                if let interactions = listInteractions {
                    // Clicking the quoted line takes you to the message it
                    // answers, when that message is still in the scrollback.
                    replyPreview(reply)
                        .contentShape(Rectangle())
                        .onTapGesture { interactions.onReplyTap(reply.parentMessageID) }
                } else {
                    replyPreview(reply)
                }
            }

            FlowLayout(
                horizontalSpacing: 4,
                verticalSpacing: 2,
                recorder: selectionController == nil ? nil : layoutBox.recorder
            ) {
                if settings.showTimestamps {
                    timestampText
                        .flowSelectable(selection?.timestampTag ?? -1)
                }

                if isMentionsFeed {
                    Text("#\(message.channel)")
                        .font(timestampFont)
                        .foregroundStyle(.secondary)
                        .flowSelectable(selection?.channelTag ?? -1)
                }

                ForEach(message.badges) { badge in
                    badgeIcon(for: badge)
                }

                ForEach(store.thirdPartyBadges(forUserID: message.twitchUserID)) { badge in
                    thirdPartyBadgeIcon(badge)
                }

                if settings.showSevenTVBadges, let badge = store.sevenTVBadge(for: message.username), let url = badge.imageURL {
                    AnimatedImageView(url: url)
                        .frame(width: badgeSize, height: badgeSize)
                        .hoverNameBubble(badge.tooltip)
                }

                if usernameInteractionEnabled, let interactions = listInteractions {
                    usernamePrefix
                        .contentShape(Rectangle())
                        // No per-row geometry tracking in the pane's space: that
                        // space sits outside the scroll content, so a reader
                        // there is called for every realized row on every scroll
                        // tick. Only the card's anchor row reports its frame
                        // (`CardAnchorReporter`).
                        .onTapGesture(coordinateSpace: .named(ChatListInteractions.spaceName)) { point in
                            interactions.onUsernameTap(message, point)
                        }
                        .onHover { interactions.isOverUsername = $0 }
                        .modifier(CardAnchorReporter(isActive: isCardAnchor, interactions: interactions))
                        .help(isMentionsFeed
                              ? "Click for \(message.displayName)'s profile"
                              : "Click for \(message.displayName)'s profile • Right-click to mention")
                        .flowSelectable(selection?.usernameTag ?? -1)
                } else if usernameInteractionEnabled {
                    Button {
                        store.loadUserProfileIfNeeded(login: message.username)
                        showUserCard = true
                    } label: {
                        usernamePrefix
                    }
                    .buttonStyle(.plain)
                    .help(isMentionsFeed
                          ? "Click for \(message.displayName)'s profile"
                          : "Click for \(message.displayName)'s profile • Right-click to mention")
                    // A plain `.contextMenu` would pop up a menu on right
                    // click; here right click should *directly* insert the
                    // mention, so this catches only
                    // right-mouse events itself and lets the button above
                    // keep handling the left click/hover it already did.
                    // Not in the Mentions feed (no input bar there): a right
                    // click falls through to the row's context menu instead.
                    .overlay {
                        if !isMentionsFeed {
                            RightClickCatcher {
                                store.composeMention(for: message.displayName, in: message.channel)
                            }
                        }
                    }
                    .popover(isPresented: $showUserCard, arrowEdge: .bottom) {
                        UserCardView(
                            login: message.username,
                            displayName: message.displayName,
                            channelID: message.channel,
                            store: store,
                            emoteManager: emoteManager
                        )
                    }
                    .flowSelectable(selection?.usernameTag ?? -1)
                } else {
                    usernamePrefix
                        .flowSelectable(selection?.usernameTag ?? -1)
                }

                // Consecutive plain words are ONE view (a `FlowRun`), not one
                // `Text` each: a message is now a handful of flow items
                // (header, word runs, links, emotes) however long it is.
                ForEach(flowBlocks) { block in
                    switch block.kind {
                    case .words(let words):
                        let run = FlowRun(
                            words: words,
                            widths: words.map { ChatTextMetrics.width(of: $0, size: textSize) },
                            tagBase: selection.map { $0.atomBase + block.id } ?? -1,
                            lineHeight: ChatTextMetrics.lineHeight(size: textSize),
                            fontSize: textSize,
                            box: FlowRunBox()
                        )
                        ChatWordRunCanvas(
                            run: run,
                            font: chatFont,
                            color: message.isAction ? (message.color ?? textColorOverride ?? .primary) : (textColorOverride ?? .primary)
                        )
                        .flowRun(run)
                    case .link(let text, let url):
                        LinkText(text: text, url: url, font: chatFont)
                            .flowSelectable(selection.map { $0.atomBase + block.id } ?? -1)
                    case .emote(let emote, let overlaysPrevious):
                        AnimatedEmoteView(emote: emote, isOverlay: overlaysPrevious, allowsAnimation: block.animates)
                            .flowOverlay(overlaysPrevious)
                            .flowSelectable(selection.map { $0.atomBase + block.id } ?? -1)
                    }
                }
            }
            // Reports where the flow sits in the scroll content, so the
            // list's text selection can place the words above.
            .modifier(SelectionRowReporter(box: layoutBox, controller: selectionController, isNotice: false))
            // AppKit's text-selection view installs its own rich edit
            // context menu (Font, Spelling, Services, …) and consumes a
            // secondary click before this row's compact message menu can
            // see it. The row has an explicit Copy action, so leave the
            // message body non-selectable and reserve right click for it.
            // Click-and-drag selection across words and rows is done by the
            // list itself (`ChatSelectionController`), not by AppKit.
            .textSelection(.disabled)
            // Fills the row's full width (matching `replyPreview` below)
            // rather than shrink-wrapping to the flow's own content width,
            // so the mention highlight still spans the whole row even for
            // short messages that never wrap.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A one-line native-reply preview. The display name/body text draw only
    /// from Twitch's parent metadata, so those keep working even when the
    /// replied-to row was pruned from scrollback. Twitch's reply-parent IRCv3
    /// tags don't include the parent author's color, though, so that's
    /// looked up separately from local scrollback (falling back to a neutral
    /// color, never `message.color` — that's the *replier's* color, not the
    /// original author's).
    private func replyPreview(_ reply: TwitchReply) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.system(size: textSize - 3, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("\(Text("Replying to ").foregroundColor(.secondary))\(Text("@\(reply.parentDisplayName): ").fontWeight(.semibold).foregroundColor(replyParentColor(for: reply) ?? .primary))\(Text(reply.parentMessageText))")
            .font(.system(size: textSize - 2))
            .lineLimit(1)
            .truncationMode(.tail)
        }
        .padding(.leading, timestampColumnWidth + Self.leadingInset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The original author's name color, recovered from this channel's local
    /// scrollback by the parent message's ID. `nil` (falls back to
    /// `.primary`) if that message has since been pruned from the buffer, or
    /// never had a color (e.g. the author never set one on Twitch).
    ///
    /// Answered from the channel's own ID index, which is not observed: this
    /// used to scan the whole buffer from `body`, which re-rendered every
    /// reply row on every incoming message.
    private func replyParentColor(for reply: TwitchReply) -> Color? {
        store.channel(id: message.channel)?.senderColor(ofMessageID: reply.parentMessageID)
    }

    /// The message's send time, fixed to one line and one column width so
    /// it never wraps (a bare `Text` would otherwise break "11:42 PM" onto
    /// two lines when the row gets tight) and never shifts the badges/
    /// username that follow it.
    private var timestampText: some View {
        Text(settings.timestampString(for: message.timestamp))
            .font(timestampFont)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .frame(width: timestampColumnWidth, alignment: .leading)
    }

    private var segments: [MessageSegment] {
        MessageSegmentBuilder.segments(for: message, emoteManager: emoteManager)
    }

    private var isMention: Bool {
        store.isMention(message)
    }

    /// One renderable piece of the message body: a plain word, a clickable
    /// link, or an emote. Text segments from `MessageSegmentBuilder` (which
    /// can span several words at once) are split down to individual words
    /// here so `FlowLayout` wraps at each word boundary instead of treating
    /// a whole multi-word run as one unbreakable block — which is what let
    /// long messages spill past the edge of the window.
    private enum ChatAtom {
        case word(String)
        case link(text: String, url: URL)
        /// `overlaysPrevious`: a zero-width emote right after another emote,
        /// drawn on top of it. After plain text it is an
        /// ordinary emote.
        case emote(EmoteInfo, overlaysPrevious: Bool)
    }

    /// What the flow actually contains: atoms with each run of consecutive
    /// words merged. `id` is the index of the block's first atom, so atom
    /// indices (and the selection tags built from them) are unchanged.
    private struct ChatBlock: Identifiable {
        enum Kind {
            case words([String])
            case link(text: String, url: URL)
            case emote(EmoteInfo, overlaysPrevious: Bool)
        }
        let id: Int
        let kind: Kind
        /// Emotes beyond `EmoteLimits.maxAnimatedPerMessage` in one message
        /// are drawn as stills.
        var animates = true
    }

    private func blocks(from atoms: [ChatAtom]) -> [ChatBlock] {
        var result: [ChatBlock] = []
        var runStart = 0
        var emoteCount = 0
        var run: [String] = []
        func flush() {
            guard !run.isEmpty else { return }
            result.append(ChatBlock(id: runStart, kind: .words(run)))
            run = []
        }
        for (index, atom) in atoms.enumerated() {
            switch atom {
            case .word(let text):
                if run.isEmpty { runStart = index }
                run.append(text)
            case .link(let text, let url):
                flush()
                result.append(ChatBlock(id: index, kind: .link(text: text, url: url)))
            case .emote(let emote, let overlaysPrevious):
                flush()
                result.append(ChatBlock(
                    id: index,
                    kind: .emote(emote, overlaysPrevious: overlaysPrevious),
                    animates: emoteCount < EmoteLimits.maxAnimatedPerMessage
                ))
                emoteCount += 1
            }
        }
        flush()
        return result
    }

    private func atoms(from segments: [MessageSegment]) -> [ChatAtom] {
        var result: [ChatAtom] = []
        for segment in segments {
            switch segment {
            case .emote(let emote):
                var overlaysPrevious = false
                if emote.isZeroWidth, case .emote? = result.last { overlaysPrevious = true }
                result.append(.emote(emote, overlaysPrevious: overlaysPrevious))
            case .text(let text):
                for word in text.split(whereSeparator: \.isWhitespace) {
                    let word = String(word)
                    if let url = Self.detectedLink(in: word) {
                        result.append(.link(text: word, url: url))
                    } else {
                        result.append(.word(word))
                    }
                }
            }
        }
        return result
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    private final class LinkLookup {
        let url: URL?
        init(_ url: URL?) { self.url = url }
    }

    /// Verdicts of the link detector per word, so a row that is rebuilt
    /// (settings change, emote loaded, …) doesn't scan its words again.
    private static let linkCache: NSCache<NSString, LinkLookup> = {
        let cache = NSCache<NSString, LinkLookup>()
        cache.countLimit = 4000
        return cache
    }()

    /// Recognizes a whole word as a clickable URL — including bare domains
    /// like "example.com" or "www.example.com" that have no explicit
    /// scheme, matching how Twitch's own client auto-links chat messages.
    ///
    /// `NSDataDetector` is expensive and this runs for every word of every
    /// row, so the overwhelming majority (plain words and emote names) is
    /// rejected up front: whatever the detector can match as a link contains
    /// a "." (domains, addresses) or a ":" (explicit scheme, "mailto:").
    static func detectedLink(in word: String) -> URL? {
        guard word.utf8.contains(where: { $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: ":") }) else { return nil }
        let key = word as NSString
        if let cached = linkCache.object(forKey: key) { return cached.url }
        let url = scanForLink(in: word)
        linkCache.setObject(LinkLookup(url), forKey: key)
        return url
    }

    private static func scanForLink(in word: String) -> URL? {
        guard let linkDetector else { return nil }
        let range = NSRange(word.startIndex..., in: word)
        guard let match = linkDetector.firstMatch(in: word, options: [], range: range),
              match.range == range,
              var url = match.url else { return nil }
        if url.scheme == nil, let schemed = URL(string: "https://\(word)") {
            url = schemed
        }
        return url
    }

    /// The username (with a leading bullet for `/me` actions, or a trailing
    /// colon otherwise) as a single `Text`, so `FlowLayout`'s uniform
    /// inter-item spacing doesn't put an odd gap between the name and colon.
    @ViewBuilder
    private var usernamePrefix: some View {
        let value = message.isAction ? "• \(message.displayName)" : "\(message.displayName):"
        if settings.showSevenTVPaints, let paint = store.sevenTVPaint(for: message.username) {
            SevenTVPaintedName(text: value, paint: paint, font: usernameFont, fallback: message.color ?? .primary)
        } else {
            Text(value)
                .font(usernameFont)
                .foregroundColor(message.color ?? .primary)
        }
    }

    /// Real Twitch badge art, fetched via Helix and cached in `ChannelStore`
    /// (see `badgeImageURL(setID:version:channel:)`). Falls back to a plain
    /// glyph for the handful of common sets if the real artwork hasn't
    /// loaded yet — or isn't available for some reason — rather than
    /// showing nothing at all.
    @ViewBuilder
    private func badgeIcon(for badge: TwitchBadge) -> some View {
        let title = store.badgeTitle(setID: badge.setID, version: badge.version, channel: message.channel)
        if let url = store.badgeImageURL(setID: badge.setID, version: badge.version, channel: message.channel) {
            BadgeImageView(url: url) {
                fallbackBadgeIcon(for: badge)
            }
            .frame(width: badgeSize, height: badgeSize)
            .hoverNameBubble(title)
        } else {
            fallbackBadgeIcon(for: badge)
                .frame(width: badgeSize, height: badgeSize)
                .hoverNameBubble(title)
        }
    }

    /// A FrankerFaceZ or BetterTTV badge. Same cached image view as the
    /// Twitch badges; FFZ's art is white, so it sits on the colour FFZ
    /// assigns the badge.
    private func thirdPartyBadgeIcon(_ badge: ChatBadge) -> some View {
        ChatBadgeImage(badge: badge, size: badgeSize)
            .hoverNameBubble(badge.title)
    }

    @ViewBuilder
    private func fallbackBadgeIcon(for badge: TwitchBadge) -> some View {
        switch badge.setID {
        case "broadcaster":
            Image(systemName: "star.fill").foregroundStyle(.red)
        case "moderator":
            Image(systemName: "shield.fill").foregroundStyle(.green)
        case "vip":
            Image(systemName: "diamond.fill").foregroundStyle(.pink)
        case "subscriber":
            Image(systemName: "seal.fill").foregroundStyle(.purple)
        default:
            EmptyView()
        }
    }
}

/// Decoded Twitch badge images, shared by every row. `AsyncImage` (used here
/// before) fetched and decoded a badge again for every row that showed it,
/// and again each time the list recycled a cell, which also made the badge
/// flash its placeholder while scrolling. Here each badge URL is downloaded
/// once (the response also lands in the URL cache), held as one `NSImage`,
/// and returned synchronously on later requests, so a recycled row shows its
/// badges on the very first frame.
final class BadgeImageCache {
    static let shared = BadgeImageCache()

    private let images: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        // A few hundred distinct badges at most (global + per-channel sets).
        cache.countLimit = 400
        return cache
    }()
    /// Downloads in progress, so rows asking for the same badge at the same
    /// moment share one request.
    private var inFlight: [URL: Task<Data?, Never>] = [:]

    func image(for url: URL) -> NSImage? {
        images.object(forKey: url as NSURL)
    }

    func load(_ url: URL) async -> NSImage? {
        if let cached = image(for: url) { return cached }
        let download: Task<Data?, Never>
        if let running = inFlight[url] {
            download = running
        } else {
            download = Task {
                guard let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true
                else { return nil }
                return data
            }
            inFlight[url] = download
        }
        let data = await download.value
        inFlight[url] = nil
        // A row that was waiting on the same download may have built the image already.
        if let cached = image(for: url) { return cached }
        guard let data, let decoded = NSImage(data: data) else { return nil }
        // An SVG (BetterTTV badges) without width/height reports a zero size,
        // which SwiftUI would draw as nothing.
        if decoded.size.width <= 0 || decoded.size.height <= 0 {
            decoded.size = NSSize(width: 72, height: 72)
        }
        images.setObject(decoded, forKey: url as NSURL)
        return decoded
    }
}

/// One badge at `size` points square: animated 7TV art through the shared
/// animation clock, everything else as a cached still. FFZ's white art sits
/// on the colour FFZ assigns the badge. Used by chat rows and the user card.
struct ChatBadgeImage: View {
    let badge: ChatBadge
    let size: CGFloat

    var body: some View {
        Group {
            if badge.isAnimated {
                AnimatedImageView(url: badge.imageURL)
            } else {
                BadgeImageView(url: badge.imageURL) { Color.clear }
            }
        }
        .frame(width: size, height: size)
        .background {
            if let hex = badge.backgroundHex, let color = Color(hex: hex) {
                RoundedRectangle(cornerRadius: 3, style: .continuous).fill(color)
            }
        }
    }
}

/// A Twitch badge: the shared cached image once available, `fallback`
/// (the plain glyph) until then or if it can't be loaded.
struct BadgeImageView<Fallback: View>: View {
    let url: URL
    let fallback: Fallback
    @State private var image: NSImage?

    init(url: URL, @ViewBuilder fallback: () -> Fallback) {
        self.url = url
        self.fallback = fallback()
        _image = State(initialValue: BadgeImageCache.shared.image(for: url))
    }

    var body: some View {
        // `Color.clear` keeps a real view under `.task` at all times. For sets
        // with no fallback glyph `fallback` is `EmptyView`, and `.task` never
        // starts on an empty view, so those badges (Twitch Recap, event
        // badges, ...) were never downloaded and stayed invisible.
        ZStack {
            Color.clear
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                fallback
            }
        }
        .task(id: url) {
            if image == nil { image = await BadgeImageCache.shared.load(url) }
        }
    }
}

/// A username drawn with its 7TV paint (gradients, image layers, shadows);
/// shared by the SwiftUI row and the native chat list.
struct SevenTVPaintedName: View {
    let text: String
    let paint: SevenTVNamePaint
    let font: Font
    let fallback: Color

    var body: some View {
        if !paint.effectiveLayers.isEmpty {
            let mask = Text(text).font(font)
            Text(text)
                .font(font)
                .foregroundColor(.clear)
                .overlay {
                    GeometryReader { geometry in
                        ZStack {
                            if let color = paint.color {
                                paint.swiftUIColor(color)
                            }
                            ForEach(paint.effectiveLayers.indices.reversed(), id: \.self) { index in
                                SevenTVPaintLayerView(
                                    paint: paint,
                                    layer: paint.effectiveLayers[index],
                                    containerSize: geometry.size
                                )
                            }
                        }
                        .mask(mask)
                    }
                }
                .paintShadows(paint)
        } else {
            Text(text)
                .font(font)
                .foregroundColor(paint.color.map(paint.swiftUIColor) ?? fallback)
                .paintShadows(paint)
        }
    }
}

/// Renders one CSS-like 7TV paint background. 7TV can stack gradients and
/// animated image backgrounds, each with its own size and position.
private struct SevenTVPaintLayerView: View {
    let paint: SevenTVNamePaint
    let layer: SevenTVNamePaint.Layer
    let containerSize: CGSize

    private var layerSize: CGSize {
        let width = layer.size.count > 0 ? layer.size[0] : 1
        let height = layer.size.count > 1 ? layer.size[1] : 1
        return CGSize(width: containerSize.width * width, height: containerSize.height * height)
    }

    private var layerCenter: CGPoint {
        let pX = layer.position.count > 0 ? layer.position[0] : 0.5
        let pY = layer.position.count > 1 ? layer.position[1] : 0.5
        return CGPoint(
            x: containerSize.width / 2 + (containerSize.width - layerSize.width) * (pX - 0.5),
            y: containerSize.height / 2 + (containerSize.height - layerSize.height) * (pY - 0.5)
        )
    }

    @ViewBuilder
    var body: some View {
        if layer.function == "url", let imageURL = layer.imageURL {
            AnimatedImageView(url: imageURL, contentMode: .fill)
                .frame(width: layerSize.width, height: layerSize.height)
                .clipped()
                .position(layerCenter)
        } else if layer.function == "radial-gradient", !layer.stops.isEmpty {
            RadialGradient(
                gradient: Gradient(stops: paint.gradientStops(for: layer)),
                center: .center,
                startRadius: 0,
                endRadius: max(layerSize.width, layerSize.height) / 2
            )
            .frame(width: layerSize.width, height: layerSize.height)
            .position(layerCenter)
        } else if layer.function == "linear-gradient", !layer.stops.isEmpty {
            LinearGradient(
                gradient: Gradient(stops: paint.gradientStops(for: layer)),
                startPoint: paint.startPoint(in: layerSize, angle: layer.angle),
                endPoint: paint.endPoint(in: layerSize, angle: layer.angle)
            )
            .frame(width: layerSize.width, height: layerSize.height)
            .position(layerCenter)
        }
    }
}

private extension View {
    func paintShadows(_ paint: SevenTVNamePaint) -> some View {
        paint.dropShadows.reduce(AnyView(self)) { current, shadow in
            AnyView(current.shadow(
                color: paint.swiftUIColor(shadow.color),
                radius: CGFloat(shadow.radius),
                x: CGFloat(shadow.x_offset),
                y: CGFloat(shadow.y_offset)
            ))
        }
    }
}

/// Invisible overlay that reports only right-mouse-button clicks, leaving
/// every other event (left click, hover, drag-to-select) to pass straight
/// through to whatever SwiftUI view it's layered on top of.
///
/// SwiftUI has no secondary-click gesture of its own, and a `.contextMenu`
/// shows a menu rather than firing an action directly. `NSView.hitTest`
/// doesn't know the pending event's button, but `NSApp.currentEvent`
/// already does by the time AppKit hit-tests for it, so checking that here
/// is what lets this view "only exist" for right clicks — for anything
/// else it reports no hit, and hit-testing falls through to the sibling
/// view underneath (the username `Button`) exactly as if this weren't here.
struct RightClickCatcher: NSViewRepresentable {
    var onRightClick: () -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onRightClick = onRightClick
    }

    final class CatcherView: NSView {
        var onRightClick: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown || event.type == .rightMouseUp else {
                return nil
            }
            return super.hitTest(point)
        }

        override func rightMouseDown(with event: NSEvent) {
            onRightClick?()
        }
    }
}

/// A single clickable link word inside a chat message — underlined and
/// tinted like a normal hyperlink, opens in the user's default browser via
/// `NSWorkspace`, and swaps in the pointing-hand cursor on hover so it reads
/// as clickable before the user commits to the click.
///
/// This has to be a real `Button` rather than a plain `Text` with
/// `.onTapGesture` — the surrounding `FlowLayout` in `chatRow` has
/// `.textSelection(.enabled)` on it (so people can select/copy message
/// text), and a text-selectable container's own click-and-drag-to-select
/// recognizer swallows plain tap gestures on any `Text` nested inside it
/// before they ever fire, which is why links lit up blue but never actually
/// opened. A `Button` is backed by its own control, so AppKit routes its
/// clicks correctly regardless of the selectable text around it.
/// Paints one `FlowRun`: the words `FlowLayout` placed, in one drawing pass.
/// It takes no hits (links, emotes and the username are separate views) and
/// reads its positions from the run's box, which the layout filled in.
struct ChatWordRunCanvas: View {
    let run: FlowRun
    let font: Font
    let color: Color

    var body: some View {
        Canvas { context, _ in
            for piece in run.box.pieces {
                context.draw(
                    Text(piece.text).font(font).foregroundColor(color),
                    at: piece.origin,
                    anchor: .topLeading
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityLabel(run.words.joined(separator: " "))
    }
}

struct LinkText: View {
    let text: String
    let url: URL
    let font: Font

    var body: some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            Text(text)
                .font(font)
                .foregroundColor(.accentColor)
                .underline()
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
        .help(url.absoluteString)
    }
}


/// Shared, deliberately *not* observable state of one chat list: which row
/// and username the pointer is over (written by hover callbacks, read by the
/// list's right-click handler) and what a username tap should do.
final class ChatListInteractions {
    static let spaceName = "chatListPane"
    var hoveredMessage: TwitchMessage?
    var isOverUsername = false
    /// The anchor username's frame in `spaceName`, reported while a card is open.
    var onAnchorRect: (CGRect) -> Void = { _ in }
    /// A reply's quoted line was clicked; the argument is the parent message id.
    var onReplyTap: (String) -> Void = { _ in }
    var onUsernameTap: (TwitchMessage, CGPoint) -> Void = { _, _ in }
}


/// Reports a username's frame (in the chat pane's space) on every layout and
/// scroll change — but only while it is the anchor of an open user card, so
/// no other row pays for it. The view is rebuilt once when that flips.
private struct CardAnchorReporter: ViewModifier {
    let isActive: Bool
    let interactions: ChatListInteractions

    @ViewBuilder
    func body(content: Content) -> some View {
        if isActive {
            content.onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named(ChatListInteractions.spaceName))
            } action: { rect in
                interactions.onAnchorRect(rect)
            }
        } else {
            content
        }
    }
}


/// Which message was just jumped to. Rows only host a small
/// `JumpHighlightBackground`, so a jump re-evaluates those, not the rows.
@Observable
final class JumpHighlightModel {
    private(set) var messageID: String?
    /// Bumped on every request, so jumping to the same message twice flashes twice.
    private(set) var pulse = 0
    @ObservationIgnored private var clearTask: Task<Void, Never>?

    func show(_ id: String) {
        clearTask?.cancel()
        messageID = id
        pulse += 1
        clearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            self?.messageID = nil
        }
    }
}

/// A background that flashes lighter on a dark theme and darker on a light
/// one (`Color.primary` is white or black respectively), holds briefly, then
/// fades out.
private struct JumpHighlightBackground: View {
    let messageID: String
    let model: JumpHighlightModel
    @State private var intensity: Double = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(Color.primary.opacity(0.18 * intensity))
            .allowsHitTesting(false)
            .onAppear {
                // The row may only come on screen after the scroll finished.
                if model.messageID == messageID { flash() }
            }
            .onChange(of: model.pulse) {
                if model.messageID == messageID { flash() }
            }
    }

    private func flash() {
        if reduceMotion {
            // Reduce Motion: the same highlight, shown and removed without fading.
            intensity = 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { intensity = 0 }
            return
        }
        withAnimation(.easeOut(duration: 0.15)) { intensity = 1 }
        withAnimation(.easeOut(duration: 1.6).delay(0.7)) { intensity = 0 }
    }
}


/// ⌘ + horizontal scroll to the left over a message (Magic Mouse or trackpad):
/// the row follows, a reply arrow appears, and reaching the end starts a reply.
/// Like `JumpHighlightModel`, it is read by a per-row modifier, so only the
/// swiped row updates while the gesture moves.
@Observable
final class SwipeReplyModel {
    static let distance: CGFloat = 90
    /// Row movement per point of finger movement: below 1 so the reply isn't
    /// triggered by a short flick (90 pt of travel needs 150 pt of swipe).
    private static let tracking: CGFloat = 0.6

    private(set) var messageID: String?
    private(set) var offset: CGFloat = 0

    private enum Gesture {
        case idle
        /// Began over a message; the first movement decides the axis.
        case undecided(TwitchMessage)
        case swiping(TwitchMessage)
        /// Replied or cancelled: the rest, momentum included, is swallowed.
        case finished
    }
    @ObservationIgnored private var gesture = Gesture.idle

    /// Returns `true` when the event belongs to a swipe and must not scroll.
    func handle(_ event: NSEvent, hovered: TwitchMessage?, reply: (TwitchMessage) -> Void) -> Bool {
        if !event.momentumPhase.isEmpty {
            guard case .finished = gesture else { return false }
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                gesture = .idle
            }
            return true
        }
        // A plain scroll wheel has no gesture to follow.
        guard !event.phase.isEmpty else { return false }

        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            release()
            guard event.modifierFlags.contains(.command),
                  let hovered, hovered.acceptsReplies else {
                gesture = .idle
                return false
            }
            gesture = .undecided(hovered)
        }

        let isOver = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        // Positive when the fingers move left, with or without natural scrolling.
        let leftward = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaX : event.scrollingDeltaX

        switch gesture {
        case .idle:
            return false
        case .undecided(let message):
            if isOver {
                gesture = .idle
            } else if event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
                // Vertical or rightward movement stays an ordinary scroll.
                guard leftward > abs(event.scrollingDeltaY) else {
                    gesture = .idle
                    return false
                }
                messageID = message.id
                gesture = .swiping(message)
                move(by: leftward, message: message, reply: reply)
            }
            return true
        case .swiping(let message):
            if isOver || !event.modifierFlags.contains(.command) {
                release()
                gesture = .finished
            } else {
                move(by: leftward, message: message, reply: reply)
            }
            return true
        case .finished:
            return true
        }
    }

    private func move(by delta: CGFloat, message: TwitchMessage, reply: (TwitchMessage) -> Void) {
        offset = min(max(offset + delta * Self.tracking, 0), Self.distance)
        guard offset >= Self.distance else { return }
        gesture = .finished
        release()
        reply(message)
    }

    private func release() {
        guard offset != 0 else { return }
        withAnimation(.snappy(duration: 0.22)) { offset = 0 }
    }
}

/// Moves the swiped row left and draws the reply arrow in the space it frees.
struct SwipeReplyEffect: ViewModifier {
    let messageID: String
    let model: SwipeReplyModel

    func body(content: Content) -> some View {
        // `offset` is only read, and so observed, by the swiped row.
        let offset = model.messageID == messageID ? model.offset : 0
        let progress = offset / SwipeReplyModel.distance
        content
            .offset(x: -offset)
            .overlay(alignment: .trailing) {
                if offset > 0 {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.1), in: Circle())
                        .scaleEffect(0.6 + 0.4 * progress)
                        .opacity(progress)
                        .padding(.trailing, 12)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
    }
}
