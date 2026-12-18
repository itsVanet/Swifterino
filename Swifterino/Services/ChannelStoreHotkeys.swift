import SwiftUI
import AppKit

/// An action a hotkey asks of one specific pane's views (which own the
/// state involved: the input focus, the emote popover, the scroll position).
enum PaneCommand: Equatable {
    case focusInput
    case toggleEmotePicker
    case scrollToLatest
    case findInChat
}

/// One-shot request, consumed by whichever pane/input matches `paneID` /
/// `channelID`. A fresh `id` per request makes repeated presses distinct.
struct PaneCommandRequest: Equatable {
    let id = UUID()
    let paneID: SplitPane.ID
    let channelID: String?
    let command: PaneCommand
}

private struct ChannelStoreFocusedKey: FocusedValueKey {
    typealias Value = ChannelStore
}

extension FocusedValues {
    /// The main window's store, published so the menu bar commands can reach
    /// it. Nil while another window (e.g. Settings) is key.
    var channelStore: ChannelStore? {
        get { self[ChannelStoreFocusedKey.self] }
        set { self[ChannelStoreFocusedKey.self] = newValue }
    }
}

// MARK: - Hotkey actions

extension ChannelStore {
    /// The main window's store, for things that live outside any window (the
    /// Dock menu). Weak: it goes away with the window.
    static weak var current: ChannelStore?

    /// The pane hotkeys act on: the last one interacted with, else the first.
    var activePane: SplitPane? {
        let panes = layoutRows.flatMap(\.panes)
        return panes.first(where: { $0.id == activePaneID }) ?? panes.first
    }

    /// Whether `paneID` is the pane the user last interacted with (the first
    /// pane until they've interacted with any). Drives Settings ▸ Appearance ▸
    /// Animated Emotes ▸ Only in the Active Pane.
    ///
    /// Reads `layoutStructure`, not `layoutRows`: every pane asks this in its
    /// body, and `layoutRows` changes on every event of a divider drag.
    func isPaneActive(_ paneID: SplitPane.ID) -> Bool {
        let panes = layoutStructure.flatMap { $0 }
        let activeID = panes.first(where: { $0.id == activePaneID })?.id ?? panes.first?.id
        return activeID == paneID
    }

    /// The active pane's channel when it's a real Twitch channel (not
    /// Mentions, Whispers or a whisper conversation).
    var activeRegularChannelID: String? {
        guard let id = activePane?.channelID, channels.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    func requestAddChannel() {
        addChannelRequestID = UUID()
    }

    func addSplitToLastRow() {
        guard let lastIndex = layoutRows.indices.last else { return }
        addPane(toRowAt: lastIndex)
    }

    /// Closes the active pane when there's more than one; returns false (and
    /// does nothing) for the last remaining pane.
    @discardableResult
    func closeActivePaneIfSplit() -> Bool {
        guard layoutRows.reduce(0, { $0 + $1.panes.count }) > 1, let pane = activePane else { return false }
        closePane(pane.id)
        return true
    }

    func showChannel(number: Int) {
        let index = number - 1
        guard channels.indices.contains(index) else { return }
        showInActivePane(channels[index].id)
    }

    /// Steps the active pane through the channel list, wrapping around.
    func cycleChannel(by step: Int) {
        guard !channels.isEmpty else { return }
        let current = activePane?.channelID.flatMap { id in channels.firstIndex(where: { $0.id == id }) }
        let next: Int
        if let current {
            next = (current + step + channels.count) % channels.count
        } else {
            next = step > 0 ? 0 : channels.count - 1
        }
        showInActivePane(channels[next].id)
    }

    func showMentions() { showInActivePane(Self.mentionsChannelID) }
    func showWhispers() { showInActivePane(Self.whispersChannelID) }

    func performPaneCommand(_ command: PaneCommand) {
        guard let pane = activePane else { return }
        paneCommandRequest = PaneCommandRequest(paneID: pane.id, channelID: pane.channelID, command: command)
    }

    func reconnectActiveChannel() {
        guard let id = activeRegularChannelID else { return }
        reconnectChannel(id)
    }

    func reloadActiveChannelEmotes() {
        guard let id = activeRegularChannelID else { return }
        reloadEmotes(forChannel: id)
    }

    func toggleActivePopupOverlay() {
        guard let id = activeRegularChannelID else { return }
        ChatOverlayWindowController.shared.toggleOverlay(channelID: id, store: self, emoteManager: emoteManager)
    }

    /// Opens the active channel's stream — or, in a whisper conversation, the
    /// other person's channel (same as that header's own menu).
    func openActiveStreamInBrowser() {
        let login: String?
        if let id = activeRegularChannelID {
            login = id
        } else if let id = activePane?.channelID {
            login = Self.whisperPeerLogin(fromConversationID: id)
        } else {
            login = nil
        }
        guard let login, let url = URL(string: "https://twitch.tv/\(login)") else { return }
        NSWorkspace.shared.open(url)
    }
}
