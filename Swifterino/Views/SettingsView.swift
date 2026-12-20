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
    /// Recording state and the key monitor (see `KeyboardSettingsViewModel`).
    @State private var viewModel = KeyboardSettingsViewModel()
    @State private var isConfirmingReset = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                ForEach(HotkeyAction.Category.allCases) { category in
                    Section(category.rawValue) {
                        ForEach(HotkeyAction.allCases.filter { $0.category == category }) { action in
                            ShortcutRow(action: action, viewModel: viewModel)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Text(viewModel.message ?? KeyboardSettingsViewModel.hint)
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
                viewModel.resetAll()
            }
            Button("Cancel", role: .cancel) {}
        }
        .onDisappear { viewModel.stopRecording() }
    }
}

private struct ShortcutRow: View {
    let action: HotkeyAction
    var viewModel: KeyboardSettingsViewModel

    @ObservedObject private var hotkeys = HotkeyStore.shared

    private var isRecording: Bool { viewModel.isRecording(action) }

    var body: some View {
        HStack(spacing: 8) {
            Text(action.title)
            Spacer()

            Button { viewModel.toggleRecording(action) } label: {
                Text(label)
                    .monospacedDigit()
                    .foregroundStyle(isRecording || hotkeys.shortcut(for: action) == nil ? .secondary : .primary)
                    .frame(minWidth: 96)
            }
            .buttonStyle(.bordered)
            .tint(isRecording ? .accentColor : nil)

            Button {
                viewModel.clear(action)
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(hotkeys.shortcut(for: action) == nil ? 0 : 1)
            .disabled(hotkeys.shortcut(for: action) == nil)
            .help("Remove shortcut")

            Button {
                viewModel.reset(action)
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(hotkeys.isDefault(action) ? 0 : 1)
            .disabled(hotkeys.isDefault(action))
            .help("Restore default (\(action.defaultShortcut.displayString))")
        }
    }

    private var label: String {
        if isRecording { return "Press keys…" }
        return hotkeys.shortcut(for: action)?.displayString ?? "Not set"
    }
}
