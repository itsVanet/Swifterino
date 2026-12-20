import SwiftUI

/// Everything that floats under the channel-name bubble: the pinned message,
/// the in-chat search bar, or both as one glass shape.
///
/// With a pin on show, ⌘F does not stack a second bar under the card: the
/// card's glass changes its shape into the search capsule, the pin's content
/// gives way to the search controls, and closing the search turns it back
/// into the card. Without a pin this is just the search bar, as before.
///
/// `ChatSearchBar` is always mounted in the same place in the tree, so its
/// query and matches survive the pin appearing or expiring while searching.
struct ChatTopAccessory: View {
    var channel: TwitchChannel
    var store: ChannelStore
    var emoteManager: EmoteManager
    /// Only real channel chats carry pins (not Mentions or whispers).
    var showsPin: Bool
    var isSearching: Bool
    let focusRequestID: UUID
    let onJump: (String) -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Corner radius of the pin card; the search form is a capsule.
    static let cardCornerRadius: CGFloat = 20

    private var pin: PinnedChatMessage? { showsPin ? channel.visiblePinnedMessage : nil }

    private var shapeRadius: CGFloat {
        (pin != nil && !isSearching) ? Self.cardCornerRadius : ContentView.toolbarButtonSize / 2
    }

    var body: some View {
        ZStack(alignment: .top) {
            if isSearching {
                ChatSearchBar(
                    channel: channel,
                    focusRequestID: focusRequestID,
                    onJump: onJump,
                    onClose: onClose,
                    drawsOwnGlass: false
                )
                .transition(.opacity)
            } else if let pin {
                PinnedMessageCard(pin: pin, channel: channel, store: store, emoteManager: emoteManager)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        // A background layer, like the search bar's own: glass on the content
        // itself would drag the text along while selecting it.
        .background {
            Color.clear
                .glassEffect(
                    isSearching ? Glass.regular.interactive() : Glass.regular,
                    in: .rect(cornerRadius: shapeRadius)
                )
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.28),
            value: isSearching
        )
    }
}

/// The pinned message in its small form (one line, truncated) or large form
/// (the whole message, who sent it and when), with a chevron to switch
/// between them and, when large, an eye that hides the pin for good.
private struct PinnedMessageCard: View {
    let pin: PinnedChatMessage
    var channel: TwitchChannel
    var store: ChannelStore
    var emoteManager: EmoteManager

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var settings: AppSettings { AppSettings.shared }
    private var textSize: CGFloat { CGFloat(settings.chatTextSize) }
    private var chatFont: Font { .system(size: textSize) }
    private var badgeSize: CGFloat { CGFloat(settings.badgeSize) }
    /// "Pinned by …" and "… sent at …": secondary information, set smaller
    /// than the message itself.
    private var metaTextSize: CGFloat { max(9, textSize - 3) }
    private var isExpanded: Bool { channel.isPinExpanded }

    /// A very long pin scrolls instead of pushing the chat off the pane.
    private static let maxMessageHeight: CGFloat = 200

    private var toggleAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.12) : .smooth(duration: 0.22)
    }

    var body: some View {
        Group {
            if isExpanded {
                expandedContent
            } else {
                collapsedContent
            }
        }
        // The text must not take part in the pane's window dragging or
        // selection; it is read-only apart from its links and buttons.
        .textSelection(.disabled)
    }

    // MARK: Small form

    private var collapsedContent: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                pinnedByLabel
                Text(collapsedText)
                    .font(chatFont)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if canUnpin {
                glyphButton("pin.slash", help: "Unpin this message", filled: true, action: unpin)
            }
            glyphButton("chevron.down", help: "Show the whole pinned message", filled: true, action: toggleExpanded)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
    }

    /// The message as one line of text. Emotes appear by name here; the large
    /// form draws them.
    private var collapsedText: AttributedString {
        var result = AttributedString()
        let words = pin.text.split(whereSeparator: \.isWhitespace)
        for (index, word) in words.enumerated() {
            let word = String(word)
            var piece = AttributedString(word)
            if let url = MessageRowView.detectedLink(in: word) {
                piece.link = url
                piece.foregroundColor = .accentColor
            }
            result += piece
            if index < words.count - 1 { result += AttributedString(" ") }
        }
        return result
    }

    // MARK: Large form

    private var expandedContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                pinnedByLabel
                Spacer(minLength: 8)
                if canUnpin {
                    glyphButton("pin.slash", help: "Unpin this message", filled: false, action: unpin)
                }
                glyphButton("eye.slash", help: "Hide this pinned message", filled: false, action: hide)
                glyphButton("chevron.up", help: "Show less", filled: false, action: toggleExpanded)
            }
            messageBody
            footer
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    /// The message at its own height, scrolling only once it is taller than
    /// `maxMessageHeight`. (`ViewThatFits` with a `ScrollView` inside was
    /// vertically flexible, so it always took the full cap and centred a short
    /// message in it, leaving big gaps above and below.)
    private var messageBody: some View {
        CappedHeightLayout(maxHeight: Self.maxMessageHeight) {
            ScrollView {
                messageFlow
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        // Right padding keeps the text clear of the buttons' column.
        .padding(.trailing, 6)
    }

    /// The message as words, links and emotes in a wrapping flow, built from
    /// the same segments a chat row uses (native and 7TV/BTTV/FFZ emotes).
    private var messageFlow: some View {
        let atoms = atoms(from: MessageSegmentBuilder.segments(for: pin.asChatMessage, emoteManager: emoteManager))
        // Same per-message animation cap as a chat row.
        var animatedOffsets: Set<Int> = []
        var emoteCount = 0
        for (offset, atom) in atoms.enumerated() {
            guard case .emote = atom else { continue }
            if emoteCount < EmoteLimits.maxAnimatedPerMessage { animatedOffsets.insert(offset) }
            emoteCount += 1
        }
        return FlowLayout(horizontalSpacing: 4, verticalSpacing: 2) {
            ForEach(Array(atoms.enumerated()), id: \.offset) { offset, atom in
                switch atom {
                case .word(let text):
                    Text(text)
                        .font(chatFont)
                case .link(let text, let url):
                    LinkText(text: text, url: url, font: chatFont)
                case .emote(let emote, let overlaysPrevious):
                    AnimatedEmoteView(emote: emote, isOverlay: overlaysPrevious, allowsAnimation: animatedOffsets.contains(offset))
                        .flowOverlay(overlaysPrevious)
                }
            }
        }
    }

    /// Badges, the sender's name in their colour, and when they sent it.
    private var footer: some View {
        HStack(spacing: 4) {
            ForEach(pin.badges) { badge in
                if let url = store.badgeImageURL(setID: badge.setID, version: badge.version, channel: pin.channel) {
                    BadgeImageView(url: url) { EmptyView() }
                        .frame(width: badgeSize, height: badgeSize)
                        .help(store.badgeTitle(setID: badge.setID, version: badge.version, channel: pin.channel))
                }
            }
            Text(pin.senderDisplayName)
                .font(.system(size: metaTextSize, weight: .semibold))
                .foregroundColor(pin.senderColor ?? .primary)
            if let sentAt = pin.sentAt {
                Text("sent at \(sentAt.formatted(date: .omitted, time: .shortened))")
                    .font(.system(size: metaTextSize))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
    }

    // MARK: Pieces

    private var pinnedByLabel: some View {
        HStack(spacing: 5) {
            Image(systemName: "pin")
                .foregroundStyle(.secondary)
            if pin.pinnedByDisplayName.isEmpty {
                Text("Pinned message")
                    .foregroundStyle(.secondary)
            } else {
                Text("Pinned by")
                    .foregroundStyle(.secondary)
                Text(pin.pinnedByDisplayName)
                    .fontWeight(.semibold)
            }
        }
        .font(.system(size: metaTextSize))
        .lineLimit(1)
    }

    private func glyphButton(_ symbol: String, help: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 28, height: 28)
                .background {
                    if filled { Circle().fill(.quaternary) }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    private func toggleExpanded() {
        withAnimation(toggleAnimation) { channel.isPinExpanded.toggle() }
    }

    /// Only the broadcaster and moderators can remove a pin for everyone.
    private var canUnpin: Bool { store.canModerate(in: pin.channel) }

    private func unpin() { store.unpinMessage(in: pin.channel) }

    /// Hides this pin only; the next pin in the channel shows again.
    private func hide() {
        withAnimation(toggleAnimation) { channel.hiddenPinID = pin.id }
    }

    // MARK: Atoms

    private enum Atom {
        case word(String)
        case link(text: String, url: URL)
        /// `overlaysPrevious`: a zero-width emote right after another emote,
        /// drawn on top of it, exactly as in a chat row.
        case emote(EmoteInfo, overlaysPrevious: Bool)
    }

    private func atoms(from segments: [MessageSegment]) -> [Atom] {
        var result: [Atom] = []
        for segment in segments {
            switch segment {
            case .emote(let emote):
                var overlaysPrevious = false
                if emote.isZeroWidth, case .emote? = result.last { overlaysPrevious = true }
                result.append(.emote(emote, overlaysPrevious: overlaysPrevious))
            case .text(let text):
                for word in text.split(whereSeparator: \.isWhitespace) {
                    let word = String(word)
                    if let url = MessageRowView.detectedLink(in: word) {
                        result.append(.link(text: word, url: url))
                    } else {
                        result.append(.word(word))
                    }
                }
            }
        }
        return result
    }
}


/// Sizes its one child to its natural height at the proposed width, but never
/// taller than `maxHeight`; a scrolling child then scrolls only when it must.
/// Unlike `.frame(maxHeight:)` around a `ScrollView`, it does not grow to the
/// cap for short content.
private struct CappedHeightLayout: Layout {
    var maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? natural.width, height: min(natural.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: bounds.height)
        )
    }
}
