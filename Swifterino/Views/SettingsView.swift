import SwiftUI
import AppKit

/// Content of the Settings window (Swifterino ▸ Settings…, ⌘,).
struct SettingsView: View {
    var authManager: TwitchAuthManager

    var body: some View {
        TabView {
            AppearanceSettingsView()
                .tabItem { Label("Appearance", systemImage: "textformat.size") }
            NotificationSettingsView()
                .tabItem { Label("Notifications", systemImage: "bell.badge") }
            ChatSettingsView()
                .tabItem { Label("Chat", systemImage: "bubble.left.and.bubble.right") }
            LayoutSettingsView()
                .tabItem { Label("Layout", systemImage: "rectangle.split.3x1") }
            AccountSettingsView(authManager: authManager)
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
            KeyboardSettingsView()
                .tabItem { Label("Keyboard", systemImage: "keyboard") }
        }
        .frame(width: 520, height: 620)
    }
}

private struct KeyboardSettingsView: View {
    @ObservedObject private var hotkeys = HotkeyStore.shared
    /// The row currently waiting for a key press, if any.
    @State private var recording: HotkeyAction?
    @State private var message: String?
    @State private var isConfirmingReset = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                ForEach(HotkeyAction.Category.allCases) { category in
                    Section(category.rawValue) {
                        ForEach(HotkeyAction.allCases.filter { $0.category == category }) { action in
                            ShortcutRow(action: action, recording: $recording, message: $message)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Text(message ?? "Click a shortcut, then press the new keys. Esc cancels.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button("Restore Defaults…") { isConfirmingReset = true }
                    .buttonStyle(.glassPill)
                    .disabled(hotkeys.areAllDefault)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .confirmationDialog(
            "Restore all keyboard shortcuts to their defaults?",
            isPresented: $isConfirmingReset,
            titleVisibility: .visible
        ) {
            Button("Restore Defaults", role: .destructive) {
                recording = nil
                hotkeys.resetAll()
                message = "All shortcuts restored to their defaults."
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct ShortcutRow: View {
    let action: HotkeyAction
    @Binding var recording: HotkeyAction?
    @Binding var message: String?

    @ObservedObject private var hotkeys = HotkeyStore.shared
    @State private var monitor = KeyDownMonitor()

    private var isRecording: Bool { recording == action }

    var body: some View {
        HStack(spacing: 8) {
            Text(action.title)
            Spacer()

            Button(action: toggleRecording) {
                Text(label)
                    .monospacedDigit()
                    .foregroundStyle(isRecording || hotkeys.shortcut(for: action) == nil ? .secondary : .primary)
                    .frame(minWidth: 96)
            }
            .buttonStyle(.bordered)
            .tint(isRecording ? .accentColor : nil)

            Button {
                hotkeys.clear(action)
                message = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(hotkeys.shortcut(for: action) == nil ? 0 : 1)
            .disabled(hotkeys.shortcut(for: action) == nil)
            .help("Remove shortcut")

            Button {
                stopRecording()
                if let displaced = hotkeys.reset(action) {
                    message = "“\(action.title)” restored; it took the shortcut from “\(displaced.title)”."
                } else {
                    message = nil
                }
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(hotkeys.isDefault(action) ? 0 : 1)
            .disabled(hotkeys.isDefault(action))
            .help("Restore default (\(action.defaultShortcut.displayString))")
        }
        .onChange(of: recording) { _, newValue in
            if newValue != action { monitor.stop() }
        }
        .onDisappear {
            monitor.stop()
            if recording == action { recording = nil }
        }
    }

    private var label: String {
        if isRecording { return "Press keys…" }
        return hotkeys.shortcut(for: action)?.displayString ?? "Not set"
    }

    private func toggleRecording() {
        if isRecording {
            stopRecording()
            return
        }
        message = nil
        recording = action
        monitor.start { event in handle(event) }
    }

    private func stopRecording() {
        monitor.stop()
        if recording == action { recording = nil }
    }

    /// Runs for every key-down while this row records. Always swallows the
    /// event (returns nil) so the keys never reach the menu bar or a control.
    private func handle(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53 { // Esc cancels
            stopRecording()
            return nil
        }
        guard let shortcut = KeyShortcut(event: event) else { return nil }

        switch hotkeys.assign(shortcut, to: action) {
        case .assigned(let displaced):
            if let displaced {
                message = "\(shortcut.displayString) was used by “\(displaced.title)”, which is now unassigned."
            }
            stopRecording()
        case .reserved:
            message = "\(shortcut.displayString) is reserved by macOS. Try another combination."
        case .needsModifier:
            message = "Include ⌘, ⌥ or ⌃ so the shortcut doesn't trigger while typing."
        }
        return nil
    }
}

/// Owns an `NSEvent` local key-down monitor and guarantees it is removed.
private final class KeyDownMonitor {
    private var token: Any?

    func start(_ handler: @escaping (NSEvent) -> NSEvent?) {
        stop()
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handler)
    }

    func stop() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }

    deinit {
        if let token { NSEvent.removeMonitor(token) }
    }
}
