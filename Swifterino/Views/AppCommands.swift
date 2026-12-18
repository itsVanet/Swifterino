import SwiftUI
import AppKit

/// Menu bar commands. Each item takes its shortcut from `HotkeyStore`, so
/// remapping in Settings updates the menus (and the key equivalents) live.
struct AppCommands: Commands {
    @ObservedObject private var hotkeys = HotkeyStore.shared
    @FocusedValue(\.channelStore) private var store
    @AppStorage("swifterino.sidebarPinned") private var isSidebarPinned = true
    @Environment(\.openWindow) private var openWindow

    static let aboutWindowID = "about"

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Swifterino") { openWindow(id: Self.aboutWindowID) }
        }

        // Replaces the standard "Close" (⌘W): closes the active split pane,
        // and falls back to closing the window when only one pane is left
        // (or a window other than the main one, like Settings, is key).
        CommandGroup(replacing: .saveItem) {
            item(.closePane) {
                if store?.closeActivePaneIfSplit() == true { return }
                NSApp.keyWindow?.performClose(nil)
            }
        }

        CommandGroup(after: .newItem) {
            item(.addChannel) { store?.requestAddChannel() }
                .disabled(store == nil)
            item(.addSplit) { store?.addSplitToLastRow() }
                .disabled(store == nil)
        }

        CommandGroup(replacing: .sidebar) {
            item(.toggleSidebar) {
                withAnimation(.easeInOut(duration: 0.18)) { isSidebarPinned.toggle() }
            }
            .disabled(store == nil)
        }

        CommandMenu("Chat") {
            item(.focusInput) { store?.performPaneCommand(.focusInput) }
                .disabled(store == nil)
            item(.toggleEmotePicker) { store?.performPaneCommand(.toggleEmotePicker) }
                .disabled(store == nil)
            item(.scrollToLatest) { store?.performPaneCommand(.scrollToLatest) }
                .disabled(store == nil)
            item(.findInChat) { store?.performPaneCommand(.findInChat) }
                .disabled(store == nil)

            Divider()

            item(.showMentions) { store?.showMentions() }
                .disabled(store == nil)
            item(.showWhispers) { store?.showWhispers() }
                .disabled(store == nil)

            Divider()

            item(.nextChannel) { store?.cycleChannel(by: 1) }
                .disabled(store == nil)
            item(.previousChannel) { store?.cycleChannel(by: -1) }
                .disabled(store == nil)
            Menu("Switch to Channel") {
                ForEach(HotkeyAction.allCases.filter { $0.channelNumber != nil }) { action in
                    if let number = action.channelNumber {
                        item(action, title: "Channel \(number)") { store?.showChannel(number: number) }
                    }
                }
            }
            .disabled(store == nil)

            Divider()

            item(.reconnect) { store?.reconnectActiveChannel() }
                .disabled(store == nil)
            item(.reloadEmotes) { store?.reloadActiveChannelEmotes() }
                .disabled(store == nil)
            item(.popupOverlay) { store?.toggleActivePopupOverlay() }
                .disabled(store == nil)
            item(.openStream) { store?.openActiveStreamInBrowser() }
                .disabled(store == nil)
        }
    }

    private func item(_ action: HotkeyAction, title: String? = nil, perform: @escaping () -> Void) -> some View {
        Button(title ?? action.title, action: perform)
            .keyboardShortcut(hotkeys.keyboardShortcut(for: action))
    }
}
