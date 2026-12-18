import SwiftUI

/// A one-shot request for a chat list to scroll to (and flash) a message. A
/// fresh `id` per request makes asking for the same message twice distinct.
struct ChatJumpRequest: Equatable {
    let id = UUID()
    let messageID: String
}

/// The "find in this chat" field that floats under a pane's header.
///
/// It owns everything that changes while the user types (query, matches,
/// current match) so that neither `SplitPaneView` nor `ChatView` re-evaluates
/// per keystroke or — through `channel.messageRevision` — per incoming
/// message; only this small view does. Scrolling is delegated through
/// `onJump`, which ends in `ChatView`'s existing `jump(to:)` (the same scroll
/// and row flash a reply click uses).
///
/// Matches are ordered newest first: "1 of N" is the newest match, ↑ goes to
/// an older one and ↓ to a newer one.
struct ChatSearchBar: View {
    var channel: TwitchChannel
    /// Bumped by the pane when search is requested again while already open.
    let focusRequestID: UUID
    let onJump: (String) -> Void
    let onClose: () -> Void
    /// The bar sits inside a glass container someone else draws (the pinned
    /// message card morphing into the search bar), so it paints none itself.
    var drawsOwnGlass = true

    @State private var query = ""
    /// Bumped on each arrow click to replay that arrow's bounce.
    @State private var olderTick = 0
    @State private var newerTick = 0
    /// Message IDs containing the query, newest first.
    @State private var matchIDs: [String] = []
    @State private var currentID: String?
    @FocusState private var isFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var position: Int? {
        currentID.flatMap { matchIDs.firstIndex(of: $0) }
    }

    var body: some View {
        let currentPosition = position
        let canGoOlder = currentPosition.map { $0 + 1 < matchIDs.count } ?? false
        let canGoNewer = currentPosition.map { $0 > 0 } ?? false

        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Search", text: queryBinding)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onKeyPress { press in
                    guard press.key == .return else { return .ignored }
                    step(older: !press.modifiers.contains(.shift))
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    step(older: true)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    step(older: false)
                    return .handled
                }
                .onKeyPress(.escape) {
                    onClose()
                    return .handled
                }

            if !query.isEmpty {
                Button { setQuery("") } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }

            if let currentPosition {
                Text("\(currentPosition + 1) of \(matchIDs.count)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            } else if !trimmedQuery.isEmpty {
                Text("No results")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            // Half opacity when the arrow has nowhere to go: nothing typed,
            // no match, or already at the first/last match.
            arrowButton("chevron.up", label: "Older match", isEnabled: canGoOlder, tick: olderTick, effect: .bounce.up) {
                olderTick += 1
                step(older: true)
            }
            arrowButton("chevron.down", label: "Newer match", isEnabled: canGoNewer, tick: newerTick, effect: .bounce.down) {
                newerTick += 1
                step(older: false)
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
        // As a background layer, like the composer: glass on the field
        // itself would drag the text along while selecting it.
        .background {
            if drawsOwnGlass {
                Color.clear
                    .glassEffect(.regular.interactive(), in: .capsule)
            }
        }
        .onAppear { isFocused = true }
        .onChange(of: focusRequestID) { isFocused = true }
        // New messages can add matches (or trim the current one); keep the
        // current match where it is and only update the list and counter.
        .onChange(of: channel.messageRevision) {
            guard !trimmedQuery.isEmpty else { return }
            refreshMatches(selecting: .keepCurrent)
        }
        // While typing, scroll to the newest match once the user pauses, not
        // on every keystroke. Arrow/Return navigation jumps immediately.
        .task(id: query) {
            guard !trimmedQuery.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let currentID else { return }
            onJump(currentID)
        }
    }

    private func arrowButton(
        _ symbol: String,
        label: String,
        isEnabled: Bool,
        tick: Int,
        effect: BounceSymbolEffect,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            guard isEnabled else { return }
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .symbolEffect(effect, value: tick)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.5)
        .help(label)
        .accessibilityLabel(label)
    }

    // MARK: Matching

    /// Updates the query and its matches in the same transaction, so the
    /// counter never shows "No results" for a frame while typing.
    private var queryBinding: Binding<String> {
        Binding(get: { query }, set: { setQuery($0) })
    }

    private func setQuery(_ newValue: String) {
        query = newValue
        refreshMatches(selecting: .newest)
    }

    private enum Selection { case newest, keepCurrent }

    private func refreshMatches(selecting selection: Selection) {
        let needle = trimmedQuery
        guard !needle.isEmpty else {
            matchIDs = []
            currentID = nil
            return
        }
        let ids = channel.messages.reversed().compactMap { Self.message($0, contains: needle) ? $0.id : nil }
        matchIDs = ids
        if selection == .keepCurrent, let currentID, ids.contains(currentID) { return }
        currentID = ids.first
    }

    /// Case- and diacritic-insensitive, over the text and the sender's name.
    private static func message(_ message: TwitchMessage, contains needle: String) -> Bool {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return message.text.range(of: needle, options: options) != nil
            || message.displayName.range(of: needle, options: options) != nil
            || message.username.range(of: needle, options: options) != nil
    }

    // MARK: Navigation

    /// Moves to the next older (`older == true`) or newer match. At either
    /// end it re-centers the current match instead, which is also what
    /// Return does for a single match after the user has scrolled away.
    private func step(older: Bool) {
        guard let position else { return }
        let target = older ? position + 1 : position - 1
        let id = matchIDs.indices.contains(target) ? matchIDs[target] : matchIDs[position]
        currentID = id
        onJump(id)
    }
}
