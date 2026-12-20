import AppKit
import Observation

/// Records a new shortcut for one hotkey action at a time and reports how it
/// went. `KeyboardSettingsView` and its rows draw it.
///
/// One key-down monitor serves the whole list (a row used to own its own and
/// stop it when another row started recording). While recording it swallows
/// every key, so the keys never reach the menu bar or a control.
@Observable
final class KeyboardSettingsViewModel {
    @ObservationIgnored private let hotkeys = HotkeyStore.shared
    @ObservationIgnored private let monitor = KeyDownMonitor()

    /// The row currently waiting for a key press, if any.
    private(set) var recording: HotkeyAction?
    /// The outcome of the last action, shown under the list.
    private(set) var message: String?

    static let hint = "Click a shortcut, then press the new keys. Esc cancels."

    func isRecording(_ action: HotkeyAction) -> Bool { recording == action }

    // MARK: - Recording

    func toggleRecording(_ action: HotkeyAction) {
        if isRecording(action) {
            stopRecording()
            return
        }
        message = nil
        recording = action
        monitor.start { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func stopRecording() {
        monitor.stop()
        recording = nil
    }

    /// Runs for every key-down while a row records. Always swallows the
    /// event (returns nil).
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let action = recording else { return event }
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

    // MARK: - Editing

    func clear(_ action: HotkeyAction) {
        hotkeys.clear(action)
        message = nil
    }

    func reset(_ action: HotkeyAction) {
        if recording == action { stopRecording() }
        if let displaced = hotkeys.reset(action) {
            message = "“\(action.title)” restored; it took the shortcut from “\(displaced.title)”."
        } else {
            message = nil
        }
    }

    func resetAll() {
        stopRecording()
        hotkeys.resetAll()
        message = "All shortcuts restored to their defaults."
    }
}

/// Owns an `NSEvent` local key-down monitor and guarantees it is removed.
final class KeyDownMonitor {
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
