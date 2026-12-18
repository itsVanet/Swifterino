import SwiftUI
import AppKit

@main
struct TwitchChatClientApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var authManager = TwitchAuthManager()

    init() {
        // Settings ▸ Layout ▸ Sidebar On Launch must land before ContentView
        // reads the sidebar's stored pinned state.
        AppSettings.shared.applyLaunchDefaults()

        // Window tabbing makes no sense here (channels have their own
        // sidebar/splits, state is single-window) and its tab bar overlaps
        // the custom titlebar controls. Also removes View ▸ Show Tab Bar.
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    static let defaultWindowSize = CGSize(width: 900, height: 640)

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView(authManager: authManager)
                // One chat's 260pt minimum plus the 240pt fixed sidebar.
                .frame(minWidth: 500, minHeight: 480)
                .onOpenURL { url in
                    // Handles the twitchchat://auth callback if the OS routes it
                    // here instead of directly to ASWebAuthenticationSession.
                    _ = url
                }
        }
        // `.hiddenTitleBar` drops the "Swifterino" title text and the
        // titlebar bar entirely while keeping the traffic-light buttons —
        // the content view extends all the way to the top of the window, so
        // our own popover sidebar (see ContentView) can span full height and
        // the sidebar toggle can sit right next to the traffic lights.
        //
        // No `.windowToolbarStyle`/`.toolbar` here any more — `ContentView`
        // draws its own sidebar-toggle and split buttons as a plain overlay
        // instead of going through SwiftUI's native toolbar. The native
        // toolbar was reserving a large blank bar above the chat and
        // scattering the two buttons on top of each other instead of
        // placing them at opposite corners; a manually positioned overlay
        // sidesteps that entirely and gives pixel-exact control over where
        // they sit relative to the traffic lights.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: Self.defaultWindowSize.width, height: Self.defaultWindowSize.height)
        // A window opened by dropping a chat outside every window opens
        // under the pointer (see `ChannelStore.takeNewWindowTopLeft`);
        // every other window keeps the system's placement.
        .defaultWindowPlacement { _, _ in
            let size = Self.defaultWindowSize
            // Called on the main thread while the window is created.
            let topLeft = MainActor.assumeIsolated {
                ChannelStore.takeNewWindowTopLeft(windowSize: size)
            }
            guard let topLeft else { return WindowPlacement() }
            return WindowPlacement(topLeft, size: size)
        }
        .commands { AppCommands() }

        // Swifterino ▸ About Swifterino
        Window("About Swifterino", id: AppCommands.aboutWindowID) {
            AboutView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        // Swifterino ▸ Settings… (⌘,)
        Settings {
            SettingsView(authManager: authManager)
        }
    }
}


/// The Dock menu: quick ways into the app that don't need the window in
/// front first — Mentions, Whispers, each open channel, and adding a channel.
/// Everything goes through the same store actions as the menu bar.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let store = ChannelStore.current else { return nil }
        let menu = NSMenu()

        func add(_ title: String, symbol: String? = nil, _ action: @escaping () -> Void) {
            let item = DockMenuItem(title: title) {
                NSApp.activate(ignoringOtherApps: true)
                action()
            }
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(item)
        }

        add("Mentions", symbol: "bell") { store.showMentions() }
        add("Whispers", symbol: ChannelStore.whispersIconName) { store.showWhispers() }

        let channels = store.channels
        if !channels.isEmpty {
            menu.addItem(.separator())
            for (index, channel) in channels.prefix(10).enumerated() {
                add(channel.displayName) { store.showChannel(number: index + 1) }
            }
        }

        menu.addItem(.separator())
        add("Add Channel…") { store.requestAddChannel() }
        return menu
    }
}

private final class DockMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func fire() { handler() }
}
