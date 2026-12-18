import SwiftUI

/// The Whispers list's search text, shared by `WhisperSearchBar` (which
/// edits it) and `WhisperListView` (which filters by it). Owned by the pane.
@Observable
final class WhisperSearchModel {
    var query = ""

    var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The Whispers pane: everyone this account has whispered with, newest
/// activity first. Choosing a person swaps the pane to that conversation;
/// "New Whisper" starts one with any username.
///
/// While the pane's search has text, the list shows only the conversations
/// whose person or messages match, like Messages: a row per conversation,
/// with its newest matching message as the preview.
struct WhisperListView: View {
    var store: ChannelStore
    let paneID: SplitPane.ID
    var search: WhisperSearchModel
    var topContentInset: CGFloat
    var bottomContentInset: CGFloat

    @State private var isNewWhisperPresented = false
    @State private var newWhisperError: String?

    private static let avatarSize: CGFloat = 44
    /// Horizontal padding of a row; the separators start after the avatar.
    fileprivate static let rowPadding: CGFloat = 12

    /// Room kept below the last row for the floating "New Whisper" pill, so
    /// the list can scroll its last conversation clear of it, and rows blur
    /// as they pass behind it.
    private var listBottomInset: CGFloat {
        bottomContentInset + ContentView.toolbarButtonSize + 8
    }

    /// Rows blur progressively (`.scrollTransition`) as they scroll under the
    /// header and the bottom inset, replacing the pane's old fade gradients.
    private var edgeBlur: ScrollEdgeBlurSpec {
        AppSettings.shared.chatEdgeBlur ? .pane(bottomInset: listBottomInset) : .off
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                let query = search.trimmedQuery
                let rows = query.isEmpty
                    ? store.whispers.conversations.map { WhisperListEntry(conversation: $0, match: nil) }
                    : searchResults(for: query)
                let lastID = rows.last?.id
                ForEach(rows) { row in
                    let conversation = row.conversation
                    WhisperListRow(conversation: conversation, store: store, match: row.match, query: query) {
                        open(row)
                    }
                    // iMessage-style separator under every row but the
                    // last, starting where the text starts. Part of the row,
                    // so it moves and blurs with it.
                    .overlay(alignment: .bottom) {
                        if conversation.id != lastID {
                            Divider()
                                .padding(.leading, Self.rowPadding + Self.avatarSize + 12)
                                .padding(.trailing, Self.rowPadding)
                        }
                    }
                    .scrollEdgeBlur()
                }

                if rows.isEmpty {
                    Text(query.isEmpty ? "No whispers yet" : "No Results")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                        .scrollEdgeBlur()
                }

                if let error = store.whispers.receiveError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .scrollEdgeBlur()
                }

                Color.clear.frame(height: max(0, listBottomInset))
            }
            // Rows glide to their new place when a conversation with new
            // activity moves to the top, and new ones ease in.
            .animation(.smooth(duration: 0.28), value: store.whispers.conversations.map(\.id))
        }
        .safeAreaInset(edge: .top) {
            Color.clear.frame(height: topContentInset)
        }
        .scrollEdgeBlurContainer(edgeBlur)
        .overlay(alignment: .bottom) {
            newWhisperButton
                .padding(.bottom, bottomContentInset)
        }
    }

    /// Conversations whose person (display name or login) or any message
    /// matches `query`, in the list's usual order. Each carries its newest
    /// matching message, if any, which the row previews and opening jumps to.
    private func searchResults(for query: String) -> [WhisperListEntry] {
        store.whispers.conversations.compactMap { conversation in
            let match = conversation.messages.last { message in
                !message.isSystemMessage && message.text.range(of: query, options: Self.matchOptions) != nil
            }
            let peer = ChannelStore.whisperPeerLogin(fromConversationID: conversation.id) ?? conversation.id
            let nameMatches = conversation.displayName.range(of: query, options: Self.matchOptions) != nil
                || peer.range(of: query, options: Self.matchOptions) != nil
            guard match != nil || nameMatches else { return nil }
            return WhisperListEntry(conversation: conversation, match: match)
        }
    }

    fileprivate static let matchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// A message match opens the conversation scrolled to that message (it
    /// flashes); otherwise the conversation opens at its latest messages.
    private func open(_ row: WhisperListEntry) {
        if let match = row.match {
            store.showWhisperMessage(conversationID: row.conversation.id, messageID: match.id, inPane: paneID)
        } else {
            store.setChannel(forPane: paneID, channelID: row.conversation.id)
            store.activePaneID = paneID
        }
    }

    /// Floating glass pill at the bottom of the pane, at the height of the
    /// app's other glass controls.
    private var newWhisperButton: some View {
        Button {
            isNewWhisperPresented = true
        } label: {
            Label {
                Text("New Whisper")
            } icon: {
                Image(systemName: "square.and.pencil")
                    .foregroundStyle(ChannelStore.mentionsIconColor)
                    .symbolEffect(.bounce, value: isNewWhisperPresented)
            }
        }
        .buttonStyle(.glassPill)
        .newWhisperPrompt(store: store, isPresented: $isNewWhisperPresented, error: $newWhisperError)
    }
}

extension View {
    /// The "New whisper" prompt, shared by the Whispers list's "New Whisper"
    /// row and the sidebar's compose menu so both start a conversation the
    /// same way (`ChannelStore.startWhisper`, which also opens it).
    func newWhisperPrompt(store: ChannelStore, isPresented: Binding<Bool>, error: Binding<String?>) -> some View {
        modifier(NewWhisperPrompt(store: store, isPresented: isPresented, error: error))
    }
}

private struct NewWhisperPrompt: ViewModifier {
    var store: ChannelStore
    @Binding var isPresented: Bool
    /// Why starting the whisper failed; shows the error alert while set.
    @Binding var error: String?
    @State private var name = ""

    func body(content: Content) -> some View {
        content
            .alert("New whisper", isPresented: $isPresented) {
                TextField("Username", text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Open", action: start)
            } message: {
                Text("Enter the Twitch username to whisper.")
            }
            .onChange(of: isPresented) { _, presented in
                if presented { name = "" }
            }
            // On a separate (background) view: two alerts on one view can
            // shadow each other.
            .background {
                Color.clear
                    .alert("Unable to start whisper", isPresented: Binding(
                        get: { error != nil },
                        set: { if !$0 { error = nil } }
                    )) {
                        Button("OK", role: .cancel) { error = nil }
                    } message: {
                        Text(error ?? "Please try again.")
                    }
            }
    }

    private func start() {
        let login = name
        Task { @MainActor in
            if let message = await store.startWhisper(with: login) {
                error = message
            }
        }
    }
}

/// One person in the list: their avatar on the left, name, and the last
/// message below it ("You: " when it was sent from this account).
/// One row of the list: a conversation and, while searching, its newest
/// message matching the search.
private struct WhisperListEntry: Identifiable {
    let conversation: TwitchChannel
    let match: TwitchMessage?
    var id: String { conversation.id }
}

private struct WhisperListRow: View {
    var conversation: TwitchChannel
    var store: ChannelStore
    /// While searching: the matching message shown instead of the last one,
    /// with `query` in bold.
    var match: TwitchMessage? = nil
    var query: String = ""
    let onOpen: () -> Void

    private var peer: String {
        ChannelStore.whisperPeerLogin(fromConversationID: conversation.id) ?? conversation.id
    }

    private var lastMessage: TwitchMessage? {
        match ?? conversation.messages.last(where: { !$0.isSystemMessage })
    }

    private var preview: AttributedString {
        guard let lastMessage else { return AttributedString("No messages yet") }
        let isMine = lastMessage.username.caseInsensitiveCompare(store.currentUserLogin ?? "") == .orderedSame
        var text = lastMessage.text.replacingOccurrences(of: "\n", with: " ")
        // Keep the match on the visible single line: a long message is
        // shown from shortly before it, like Messages does.
        if match != nil, !query.isEmpty,
           let range = text.range(of: query, options: WhisperListView.matchOptions),
           text.distance(from: text.startIndex, to: range.lowerBound) > Self.snippetLead {
            let start = text.index(range.lowerBound, offsetBy: -Self.snippetLead)
            text = "…" + String(text[start...])
        }
        var preview = AttributedString((isMine ? "You: " : "") + text)
        if match != nil, !query.isEmpty,
           let range = preview.range(of: query, options: WhisperListView.matchOptions) {
            preview[range].foregroundColor = .primary
            preview[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return preview
    }

    /// Characters kept before a match when the preview is cut.
    private static let snippetLead = 16

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                ProfileImageView(url: store.userProfile(for: peer)?.profileImageURL)
                .frame(width: 44, height: 44)
                .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(conversation.displayName)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    Text(preview)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 4) {
                    if let lastMessage {
                        Text(Self.timeLabel(for: lastMessage.timestamp))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if conversation.unreadCount > 0 {
                        Text("\(conversation.unreadCount)")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.purple, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(.horizontal, WhisperListView.rowPadding)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: peer) {
            store.loadUserProfileIfNeeded(login: peer)
        }
    }

    private static func timeLabel(for date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

/// The Whispers pane's search field, under the header like the chat's find
/// bar (`ChatSearchBar`) and styled the same. It only edits the query; the
/// list filters itself.
struct WhisperSearchBar: View {
    @Bindable var search: WhisperSearchModel
    /// Bumped by the pane when search is requested again while already open.
    let focusRequestID: UUID
    let onClose: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Search", text: $search.query)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onKeyPress(.escape) {
                    onClose()
                    return .handled
                }

            if !search.query.isEmpty {
                Button { search.query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close search")
            .accessibilityLabel("Close search")
        }
        .padding(.horizontal, 14)
        .frame(height: ContentView.toolbarButtonSize)
        .background {
            Color.clear
                .glassEffect(.regular.interactive(), in: .capsule)
        }
        .onAppear { isFocused = true }
        .onChange(of: focusRequestID) { isFocused = true }
    }
}
