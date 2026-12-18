import SwiftUI

// The tabs of the Settings window (Swifterino ▸ Settings…, ⌘,) other than
// Keyboard, which lives in `SettingsView.swift`. All of them edit
// `AppSettings.shared`; see that type for what each value controls.

// MARK: - Shared rows

/// A "Restore Defaults…" bar under a tab's form, with confirmation.
private struct RestoreDefaultsFooter: ViewModifier {
    let tab: String
    let action: () -> Void
    @State private var isConfirming = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Spacer()
                    // Floats over the form's rows as they scroll under it:
                    // Liquid Glass keeps it legible against them.
                    Button("Restore Defaults…") { isConfirming = true }
                        .buttonStyle(.glassPill)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .confirmationDialog(
                "Restore all \(tab) settings to their defaults?",
                isPresented: $isConfirming,
                titleVisibility: .visible
            ) {
                Button("Restore Defaults", role: .destructive, action: action)
                Button("Cancel", role: .cancel) {}
            }
    }
}

private extension View {
    func restoreDefaultsFooter(_ tab: String, action: @escaping () -> Void) -> some View {
        modifier(RestoreDefaultsFooter(tab: tab, action: action))
    }
}

/// A labeled slider with a trailing value readout.
private struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    let format: (Double) -> String

    /// A slider with `step:` draws a tick for every step, which turns into a
    /// smear of dots over a wide range (width/height in 10 pt steps). Past this
    /// many steps the slider is continuous and the value is snapped instead.
    private static let maxTickedSteps = 24

    private var showsTicks: Bool {
        (range.upperBound - range.lowerBound) / step <= Double(Self.maxTickedSteps)
    }

    private var snappedValue: Binding<Double> {
        Binding(
            get: { value },
            set: { newValue in
                let snapped = (newValue / step).rounded() * step
                let clamped = min(max(snapped, range.lowerBound), range.upperBound)
                if clamped != value { value = clamped }
            }
        )
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Group {
                    if showsTicks {
                        Slider(value: $value, in: range, step: step)
                    } else {
                        Slider(value: snappedValue, in: range)
                    }
                }
                .frame(width: 180)
                Text(format(value))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .trailing)
            }
        }
    }
}

/// A sound menu with a play button to preview the choice.
private struct SoundPickerRow: View {
    let title: String
    @Binding var selection: String
    @State private var previewTick = 0

    /// The saved sound stays selectable even if it has since been removed
    /// from the Sounds folders.
    private var names: [String] {
        let all = AppSettings.availableSoundNames
        return all.contains(selection) ? all : (all + [selection]).sorted()
    }

    var body: some View {
        HStack {
            Picker(title, selection: $selection) {
                ForEach(names, id: \.self) { Text($0).tag($0) }
            }
            Button {
                previewTick += 1
                MentionSoundPlayer.shared.enqueue(soundName: selection, volume: AppSettings.shared.notificationVolume)
            } label: {
                Image(systemName: "speaker.wave.2.fill")
                    .symbolEffect(.bounce, value: previewTick)
            }
            .buttonStyle(.borderless)
            .disabled(AppSettings.shared.streamerMode)
            .help(AppSettings.shared.streamerMode ? "Sounds are off in Streamer Mode" : "Play this sound")
        }
    }
}

// MARK: - Appearance

struct AppearanceSettingsView: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section("Text and Images") {
                SliderRow(
                    title: "Chat text size",
                    value: $settings.chatTextSize,
                    range: AppSettings.chatTextSizeRange,
                    format: { "\(Int($0)) pt" }
                )
                EmoteSizeRow()
                SliderRow(
                    title: "Badge size",
                    value: $settings.badgeSize,
                    range: AppSettings.badgeSizeRange,
                    format: { "\(Int($0)) pt" }
                )
            }

            Section {
                Toggle("Blur at chat edges", isOn: $settings.chatEdgeBlur)
            } header: {
                Text("Chat Edges")
            } footer: {
                Text("Messages blur progressively as they scroll under the top and bottom of a chat. The sidebar is not affected.")
            }

            Section("Timestamps") {
                Toggle("Show timestamps", isOn: $settings.showTimestamps)
                Picker("Time format", selection: $settings.timestampFormat) {
                    ForEach(TimestampFormat.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!settings.showTimestamps)
            }

            Section {
                Toggle("Name paints", isOn: $settings.showSevenTVPaints)
                Toggle("Badges", isOn: $settings.showSevenTVBadges)
            } header: {
                Text("7TV Cosmetics")
            } footer: {
                Text("Both are costly to draw in busy chats. With both off, Swifterino also stops looking up chatters' cosmetics.")
            }

            Section {
                Toggle("FrankerFaceZ", isOn: $settings.showFFZBadges)
                Toggle("BetterTTV", isOn: $settings.showBTTVBadges)
            } header: {
                Text("Third-Party Badges")
            } footer: {
                Text("Badges FrankerFaceZ and BetterTTV give their developers and supporters. Turning one off also stops downloading its badge list.")
            }

            Section {
                ForEach(HighlightKind.allCases) { kind in
                    HStack {
                        ColorPicker(kind.title, selection: Binding(
                            get: { settings.color(for: kind) },
                            set: { settings.setColor($0, for: kind) }
                        ), supportsOpacity: true)
                        Button {
                            settings.resetColor(for: kind)
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        .buttonStyle(.borderless)
                        .opacity(settings.highlightColors[kind] == nil ? 0 : 1)
                        .disabled(settings.highlightColors[kind] == nil)
                        .help("Restore default color")
                    }
                }
            } header: {
                Text("Highlight Colors")
            } footer: {
                Text("Row background for each kind of event message. Opacity is part of the color. Mention highlighting can be switched off in Notifications.")
            }

            Section {
                Picker("Animate emotes", selection: $settings.animatedEmoteMode) {
                    ForEach(AnimatedEmoteMode.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Animated Emotes")
            } footer: {
                Text("Limiting animation reduces CPU use in large multi-pane layouts. Emotes that don't animate show their first frame.")
            }
        }
        .formStyle(.grouped)
        .restoreDefaultsFooter("Appearance") { AppSettings.shared.resetAppearance() }
    }
}

/// Emote size re-decodes every cached emote, so a drag is applied when it
/// ends rather than on every step.
private struct EmoteSizeRow: View {
    @State private var draft = AppSettings.shared.emoteSize
    @State private var isDragging = false

    var body: some View {
        LabeledContent("Emote size") {
            HStack(spacing: 8) {
                Slider(
                    value: $draft,
                    in: AppSettings.emoteSizeRange,
                    step: 1,
                    onEditingChanged: { editing in
                        isDragging = editing
                        if !editing { AppSettings.shared.emoteSize = draft }
                    }
                )
                .frame(width: 180)
                Text("\(Int(draft)) pt")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 56, alignment: .trailing)
            }
        }
        .onChange(of: draft) { _, newValue in
            // Keyboard adjustments arrive without a drag; apply those at once.
            if !isDragging { AppSettings.shared.emoteSize = newValue }
        }
    }
}

// MARK: - Notifications

struct NotificationSettingsView: View {
    @Bindable private var settings = AppSettings.shared
    @State private var keywordsText = ""
    @FocusState private var keywordsFocused: Bool

    var body: some View {
        Form {
            Section {
                Toggle("Play a sound", isOn: $settings.mentionSoundEnabled)
                SoundPickerRow(title: "Sound", selection: $settings.mentionSoundName)
                    .disabled(!settings.mentionSoundEnabled)
                Toggle("Bounce the Dock icon", isOn: $settings.mentionDockBounce)
                Toggle("Highlight mentions in chat", isOn: $settings.highlightMentions)
                TextField("Extra highlight words", text: $keywordsText, prompt: Text("word, another word"))
                    .focused($keywordsFocused)
                    .onSubmit(commitKeywords)
            } header: {
                Text("Mentions")
            } footer: {
                Text("A message that mentions you, or contains an extra word (whole word, any case), is listed in Mentions and triggers the sound and Dock alert. Separate words with commas.")
            }

            Section {
                Toggle("Play a sound", isOn: $settings.whisperSoundEnabled)
                SoundPickerRow(title: "Sound", selection: $settings.whisperSoundName)
                    .disabled(!settings.whisperSoundEnabled)
                Toggle("Bounce the Dock icon", isOn: $settings.whisperDockBounce)
            } header: {
                Text("Whispers")
            }

            Section {
                LabeledContent("Volume") {
                    HStack(spacing: 8) {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $settings.notificationVolume, in: 0...1)
                            .frame(width: 160)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    }
                }
                Picker("Dock icon bounces", selection: $settings.dockBounceStyle) {
                    ForEach(DockBounceStyle.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Disable Dock bounce", isOn: $settings.disableDockBounce)
            } header: {
                Text("Sound and Dock")
            } footer: {
                Text("Volume and bounce style apply to both mentions and whispers. The Dock only bounces while Swifterino isn't the active app. \"Disable Dock bounce\" turns every Dock bounce off; Streamer Mode does too.")
            }
        }
        .formStyle(.grouped)
        .restoreDefaultsFooter("Notification") { AppSettings.shared.resetNotifications(); keywordsText = "" }
        .onAppear { keywordsText = settings.highlightKeywords.joined(separator: ", ") }
        .onChange(of: keywordsFocused) { _, focused in
            if !focused { commitKeywords() }
        }
        .onDisappear(perform: commitKeywords)
    }

    /// Applied on Return or when the field loses focus, not on every
    /// keystroke, so half-typed words never flash highlights across chat.
    private func commitKeywords() {
        var seen = Set<String>()
        let words = keywordsText
            .split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        if words != settings.highlightKeywords { settings.highlightKeywords = words }
        keywordsText = words.joined(separator: ", ")
    }
}

// MARK: - Chat

struct ChatSettingsView: View {
    @Bindable private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Picker("Messages kept per channel", selection: $settings.scrollbackLimit) {
                    ForEach(AppSettings.scrollbackChoices, id: \.self) { Text($0.formatted()).tag($0) }
                }
            } header: {
                Text("Scrollback")
            } footer: {
                Text("A higher limit keeps more history but uses more memory. Lowering it trims open chats right away. Whisper conversations keep their own limit.")
            }

            Section {
                Toggle("Load recent messages when joining", isOn: $settings.loadRecentHistory)
            } header: {
                Text("History")
            } footer: {
                Text("Recent messages come from the community recent-messages service (recent-messages.robotty.de). When off, it is never contacted, including after a reconnect.")
            }

            Section {
                Toggle("Save chat history on this Mac", isOn: $settings.saveLocalHistory)
                Picker("Keep saved chat for", selection: $settings.localHistoryDays) {
                    ForEach(AppSettings.localHistoryDayChoices, id: \.self) { days in
                        Text(days == 1 ? "1 day" : "\(days) days").tag(days)
                    }
                }
                .disabled(!settings.saveLocalHistory)
                Button("Clear Saved History", role: .destructive) {
                    MessageStore.shared.clearAll()
                }
            } header: {
                Text("Saved History")
            } footer: {
                Text("Twitch keeps no chat history for apps, so Swifterino saves the messages it sees and shows them again when a channel opens. Messages sent while the app is closed can't be saved; the recent-messages service above can recover some of them.")
            }

            Section {
                Toggle("7TV", isOn: $settings.useSevenTV)
                Toggle("BetterTTV", isOn: $settings.useBTTV)
                Toggle("FrankerFaceZ", isOn: $settings.useFFZ)
            } header: {
                Text("Third-Party Emote Providers")
            } footer: {
                Text("Changing a provider reloads emotes in all open channels. Twitch's own emotes are always on.")
            }
        }
        .formStyle(.grouped)
        .restoreDefaultsFooter("Chat") { AppSettings.shared.resetChat() }
    }
}

// MARK: - Layout

struct LayoutSettingsView: View {
    @Bindable private var settings = AppSettings.shared
    @State private var isTestOverlayShown = ChatOverlayWindowController.shared.isTestOverlayVisible

    var body: some View {
        Form {
            Section {
                Toggle("Restore panes on launch", isOn: $settings.restoreLayout)
            } header: {
                Text("Startup")
            } footer: {
                Text("Reopens the same split panes, with the channel each one showed. A channel you have since removed leaves an empty pane.")
            }

            Section {
                Picker("On launch", selection: $settings.sidebarStartMode) {
                    ForEach(SidebarStartMode.allCases) { Text($0.title).tag($0) }
                }
                SliderRow(
                    title: "Default width",
                    value: $settings.defaultSidebarWidth,
                    range: AppSettings.sidebarWidthRange,
                    step: 10,
                    format: { "\(Int($0)) pt" }
                )
            } header: {
                Text("Sidebar")
            }

            Section {
                SliderRow(
                    title: "Width",
                    value: $settings.overlayWidth,
                    range: AppSettings.overlayWidthRange,
                    step: 10,
                    format: { "\(Int($0)) pt" }
                )
                SliderRow(
                    title: "Height",
                    value: $settings.overlayHeight,
                    range: AppSettings.overlayHeightRange,
                    step: 10,
                    format: { "\(Int($0)) pt" }
                )
                OverlayPositionPicker(corner: $settings.overlayCorner)
                // The reset button sits before the swatch, so the swatch
                // keeps the same trailing edge as the other color row.
                LabeledContent("Text color") {
                    HStack(spacing: 8) {
                        Button {
                            settings.overlayTextColor = nil
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                        }
                        .buttonStyle(.borderless)
                        .opacity(settings.overlayTextColor == nil ? 0 : 1)
                        .disabled(settings.overlayTextColor == nil)
                        .help("Use the default text color")
                        ColorPicker("Text color", selection: Binding(
                            get: { settings.overlayTextColor?.color ?? .primary },
                            set: { settings.overlayTextColor = StoredColor($0) }
                        ), supportsOpacity: false)
                        .labelsHidden()
                    }
                }
                ColorPicker("Background color", selection: Binding(
                    get: { settings.overlayBackgroundColor.color },
                    set: { settings.overlayBackgroundColor = StoredColor($0) ?? .black }
                ), supportsOpacity: false)
                SliderRow(
                    title: "Background opacity",
                    value: $settings.overlayBackgroundOpacity,
                    range: 0...1,
                    step: 0.05,
                    format: { "\(Int(($0 * 100).rounded()))%" }
                )
                SliderRow(
                    title: "Overall opacity",
                    value: $settings.overlayOpacity,
                    range: AppSettings.overlayOpacityRange,
                    step: 0.05,
                    format: { "\(Int(($0 * 100).rounded()))%" }
                )
                Toggle("Keep above full-screen apps", isOn: $settings.overlayOverFullScreen)
                Button(isTestOverlayShown ? "Hide Test Overlay" : "Show Test Overlay") {
                    guard let store = ChannelStore.current else { return }
                    ChatOverlayWindowController.shared.toggleTestOverlay(store: store, emoteManager: store.emoteManager)
                }
            } header: {
                Text("Popup Overlay")
            } footer: {
                Text("Every option here also updates overlays that are already open, so use Show Test Overlay to see the result. Text color applies to message text only (names keep their chat color). Background opacity at 0% keeps the overlay see-through; Overall opacity fades text and background together. Choosing a position moves open overlays back to that corner of the screen; tap the selected arrow again to center new overlays. When the full-screen option is off, the overlay still floats above normal windows but stays out of full-screen Spaces.")
            }
        }
        .formStyle(.grouped)
        .restoreDefaultsFooter("Layout") { AppSettings.shared.resetLayout() }
        .onReceive(NotificationCenter.default.publisher(for: ChatOverlayWindowController.testOverlayVisibilityChanged)) { _ in
            isTestOverlayShown = ChatOverlayWindowController.shared.isTestOverlayVisible
        }
    }
}

/// "Position" row: a small square standing for the screen, with an arrow
/// button in each corner. Tapping an arrow selects that corner; tapping the
/// selected one again goes back to the centre.
private struct OverlayPositionPicker: View {
    @Binding var corner: OverlayCorner?

    var body: some View {
        LabeledContent("Position") {
            HStack(spacing: 12) {
                Text(corner?.title ?? "Centered")
                    .foregroundStyle(.secondary)
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.secondary.opacity(0.5), lineWidth: 1.5)
                    VStack(spacing: 0) {
                        HStack {
                            arrowButton(.topLeft)
                            Spacer(minLength: 0)
                            arrowButton(.topRight)
                        }
                        Spacer(minLength: 0)
                        HStack {
                            arrowButton(.bottomLeft)
                            Spacer(minLength: 0)
                            arrowButton(.bottomRight)
                        }
                    }
                    .padding(4)
                }
                .frame(width: 76, height: 76)
            }
        }
    }

    private func arrowButton(_ target: OverlayCorner) -> some View {
        let isSelected = corner == target
        return Button {
            corner = isSelected ? nil : target
        } label: {
            Image(systemName: target.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isSelected ? Color.white : Color.secondary)
                .frame(width: 26, height: 26)
                .background(isSelected ? Color.accentColor : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(target.title)
        .accessibilityLabel(target.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Account

struct AccountSettingsView: View {
    var authManager: TwitchAuthManager
    @Bindable private var settings = AppSettings.shared

    @State private var isConfirmingSignOut = false
    @State private var isConfirmingClear = false
    @State private var cacheSize = EmoteImageCache.shared.diskUsageDescription
    @State private var clearedMessage: String?

    var body: some View {
        Form {
            Section {
                Toggle("Streamer Mode", isOn: $settings.streamerMode)
            } header: {
                Text("Streamer Mode")
            } footer: {
                Text("Replaces every profile picture with a gray placeholder and silences mention and whisper sounds and Dock bounces. Highlights still work.")
            }

            Section("Signed-in Account") {
                if authManager.isAuthenticated {
                    HStack(spacing: 12) {
                        ProfileImageView(url: authManager.profileImageURL)
                        .frame(width: 44, height: 44)
                        .clipShape(Circle())

                        VStack(alignment: .leading, spacing: 2) {
                            Text(authManager.displayName ?? authManager.loginName ?? "")
                                .font(.headline)
                            if let login = authManager.loginName {
                                Text("@\(login)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        Button("Sign Out…", role: .destructive) { isConfirmingSignOut = true }
                    }
                } else {
                    Text("Not signed in")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                LabeledContent("Downloaded emote images") { Text(cacheSize).foregroundStyle(.secondary) }
                HStack {
                    Button("Clear Cached Data…") { isConfirmingClear = true }
                    if let clearedMessage {
                        Text(clearedMessage)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Cached Data")
            } footer: {
                Text("Clears downloaded emote images and cached chatter profiles. Both are fetched again when needed.")
            }
        }
        .formStyle(.grouped)
        .restoreDefaultsFooter("Account") { AppSettings.shared.streamerMode = false }
        .confirmationDialog(
            "Sign out of Swifterino?",
            isPresented: $isConfirmingSignOut,
            titleVisibility: .visible
        ) {
            Button("Sign Out", role: .destructive) { authManager.signOut() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You'll need to sign in again to read and send chat.")
        }
        .confirmationDialog(
            "Clear cached emote and profile data?",
            isPresented: $isConfirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) {
                EmoteImageCache.shared.clearAll()
                NotificationCenter.default.post(name: AppSettings.clearCachesRequested, object: nil)
                cacheSize = EmoteImageCache.shared.diskUsageDescription
                clearedMessage = "Cleared."
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}
