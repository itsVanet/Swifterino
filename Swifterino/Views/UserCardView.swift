import SwiftUI
import AppKit

/// The popover shown when left-clicking a chatter's username in
/// `MessageRowView` — their avatar, display name, account creation date,
/// and every message they've sent in *this* chat (not the whole app).
struct UserCardView: View {
    let login: String
    let displayName: String
    let channelID: String
    var store: ChannelStore
    var emoteManager: EmoteManager

    /// The chatter's messages and badges, scanned incrementally (see
    /// `UserCardContentModel`).
    @State private var content: UserCardContentModel

    init(login: String, displayName: String, channelID: String, store: ChannelStore, emoteManager: EmoteManager) {
        self.login = login
        self.displayName = displayName
        self.channelID = channelID
        self.store = store
        self.emoteManager = emoteManager
        _content = State(initialValue: UserCardContentModel(store: store, login: login, channelID: channelID))
    }

    private var profile: TwitchUserProfile? { store.userProfile(for: login) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            messagesList
        }
        .frame(width: 320, height: 420)
        .onAppear { store.loadUserProfileIfNeeded(login: login) }
    }

    /// Height of the badge row under the creation date and of the badges in
    /// it — sized so the row ends about where the avatar does.
    private static let badgeRowHeight: CGFloat = 20
    private static let badgeHeight: CGFloat = 18

    /// Avatar and channel-button sizing, shared so the button's own frame
    /// can match the avatar's height — that's what lets it center against
    /// the avatar within the header's top-aligned `HStack` (see `header`).
    private static let avatarSize: CGFloat = 56
    private static let channelButtonSize: CGFloat = 34

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            ProfileImageView(url: profile?.profileImageURL)
            .frame(width: Self.avatarSize, height: Self.avatarSize)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 4) {
                Text(displayName)
                    .font(.headline)
                    .lineLimit(1)

                if let createdAt = profile?.createdAt {
                    Text("Created \(Self.createdDateFormatter.string(from: createdAt))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Loading…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                // Every badge the chatter has, flush left with the name and
                // date. Scrolls sideways when there are many; badges blur and
                // shrink to nothing at the ends instead of being cut off.
                // Absent if they have none.
                let badges = content.badgeItems(profile: profile)
                if !badges.isEmpty {
                    EmoteSuggestionBar(
                        items: badges,
                        rowHeight: Self.badgeRowHeight,
                        emoteHeight: Self.badgeHeight,
                        contentInset: 0,
                        itemInset: 0,
                        shrinksAtEdges: true
                    )
                }
            }
            // Takes the free width before the Spacer does, so the badge row
            // spans the column up to the channel button.
            .layoutPriority(1)

            Spacer(minLength: 0)

            // Centered against the avatar's height rather than the whole
            // header row: the row's alignment is `.top` (so the avatar and
            // name/date block stay pinned to the top the way they were),
            // and a frame matching the avatar's own height is what makes
            // this button land in the middle of that height once `.top`
            // aligns its (now taller) frame alongside the avatar's.
            openChannelButton
                .frame(height: Self.avatarSize, alignment: .center)
        }
        .padding(12)
    }

    /// Opens the chatter's own Twitch channel in the default browser —
    /// same `NSWorkspace.shared.open` mechanism `LinkText` already uses for
    /// links inside chat messages, so there's no second way of opening a
    /// URL in this app. Styled like `SplitPaneView`'s "Latest messages"
    /// pill — same blue tint, same interactive Liquid Glass — just in a
    /// circle instead of a capsule.
    private var openChannelButton: some View {
        Button {
            guard let url = URL(string: "https://twitch.tv/\(login)") else { return }
            NSWorkspace.shared.open(url)
        } label: {
            Image(systemName: "arrow.up.forward")
                .font(.system(size: 14, weight: .semibold))
                // The label determines the native macOS button's hit area.
                // Keep its layout and shape here instead of on `Button`, or
                // `.plain` can leave only the image glyph clickable.
                .frame(width: Self.channelButtonSize, height: Self.channelButtonSize)
                .contentShape(Circle())
                .foregroundStyle(.white)
                .background(Color.blue.opacity(0.82), in: Circle())
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .help("Open \(displayName)'s channel")
        .onHover { isHovering in
            if isHovering {
                NSCursor.pointingHand.push()
            } else {
                NSCursor.pop()
            }
        }
    }

    /// How close to either end of the list (in points) its height gets pinned.
    private static let edgeZone: CGFloat = 200

    /// Which part of the list the scroll offset is in, with the content height
    /// seen at that moment. Computed from the scroll geometry, so it never
    /// touches the rows themselves.
    private nonisolated struct ScrollProximity: Equatable, Sendable {
        nonisolated enum Zone: Equatable, Sendable { case top, middle, bottom }
        var zone: Zone
        var contentHeight: CGFloat
    }

    /// The content height held constant while the list is near an end.
    private struct PinnedContent: Equatable {
        var height: CGFloat
        var zone: ScrollProximity.Zone
    }

    /// `LazyVStack` keeps swapping estimated and measured heights for rows
    /// entering/leaving its realized window, which resizes the scroll view's
    /// document by a few points at a time. Every resize makes AppKit's clip
    /// view re-clamp the offset to its resting position, which cuts the
    /// elastic bounce short — the list "teleports" back instead of settling.
    /// Pinning the reported height while the user is within reach of an end
    /// keeps the document size constant for the whole bounce (the same fix
    /// `ChatView` uses at the top of its scrollback). The card opens at the
    /// bottom, so unlike there the bottom is pinned too, with the rows
    /// anchored to that edge so the last message always stays reachable.
    @State private var pinnedContent: PinnedContent?

    @ViewBuilder
    private var messagesList: some View {
        let messages = content.messagesInChannel()
        let edgeZone = Self.edgeZone
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if messages.isEmpty {
                    Text("No messages from \(displayName) in this chat yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    ForEach(messages) { message in
                        MessageRowView(
                            message: message,
                            emoteManager: emoteManager,
                            store: store,
                            usernameInteractionEnabled: false
                        )
                    }
                }
            }
            .frame(height: pinnedContent?.height, alignment: pinnedContent?.zone == .bottom ? .bottom : .top)
        }
        // Starts at the latest message. Only the initial offset: short lists
        // stay at the top, and a scroll lookup by row ID is not needed (it
        // had to guess the position of rows that were not built yet).
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .onScrollGeometryChange(for: ScrollProximity.self) { geometry in
            let content = geometry.contentSize.height
            let visible = geometry.containerSize.height
            // Nothing to bounce against when everything fits.
            guard content > visible else { return ScrollProximity(zone: .middle, contentHeight: content) }
            let fromTop = geometry.contentOffset.y + geometry.contentInsets.top
            let fromBottom = content - (geometry.contentOffset.y + visible - geometry.contentInsets.bottom)
            let zone: ScrollProximity.Zone = fromBottom < edgeZone ? .bottom : (fromTop < edgeZone ? .top : .middle)
            return ScrollProximity(zone: zone, contentHeight: content)
        } action: { _, proximity in
            switch proximity.zone {
            case .middle:
                if pinnedContent != nil { pinnedContent = nil }
            case .top, .bottom:
                if pinnedContent?.zone != proximity.zone {
                    pinnedContent = PinnedContent(height: proximity.contentHeight, zone: proximity.zone)
                }
            }
        }
        // A new message changes the real height: let go of the old one.
        .onChange(of: messages.last?.id) {
            pinnedContent = nil
        }
    }

    /// Date-only (no time) — this is an account's creation date, not a
    /// chat event, so it doesn't need the HH:mm precision `MessageRowView`
    /// uses for message timestamps.
    private static let createdDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()
}
