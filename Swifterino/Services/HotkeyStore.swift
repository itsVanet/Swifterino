import SwiftUI
import Combine

/// The user's current shortcut for every `HotkeyAction`, persisted in
/// `UserDefaults`. Shared by the menu bar commands, the shortcuts handled
/// inside the input field and the Settings window, so a change in Settings
/// takes effect everywhere immediately.
///
/// `ObservableObject` rather than `@Observable` because `Commands` (the menu
/// bar) re-evaluates through `@ObservedObject`, which is the documented way
/// to drive it.
final class HotkeyStore: ObservableObject {
    static let shared = HotkeyStore()

    enum AssignResult: Equatable {
        /// Saved. `displaced` is another action that had the same shortcut
        /// and was unassigned to resolve the conflict.
        case assigned(displaced: HotkeyAction?)
        /// Owned by macOS or the standard menus.
        case reserved
        /// Needs ⌘, ⌥ or ⌃ so it can't fire while typing.
        case needsModifier
    }

    @Published private(set) var shortcuts: [HotkeyAction: KeyShortcut]

    private static let defaultsKey = "swifterino.hotkeys.v1"

    /// Persisted form: only what differs from "everything at its default",
    /// plus which actions the user deliberately left unassigned — so an
    /// action added in a later version still gets its default.
    private struct Saved: Codable {
        var assignments: [String: KeyShortcut]
        var cleared: [String]
    }

    private init() {
        var result = Dictionary(uniqueKeysWithValues: HotkeyAction.allCases.map { ($0, $0.defaultShortcut) })
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            for action in HotkeyAction.allCases {
                if let shortcut = saved.assignments[action.rawValue] {
                    result[action] = shortcut
                } else if saved.cleared.contains(action.rawValue) {
                    result[action] = nil
                }
            }
        }
        shortcuts = result
    }

    // MARK: Reading

    func shortcut(for action: HotkeyAction) -> KeyShortcut? { shortcuts[action] }

    func keyboardShortcut(for action: HotkeyAction) -> KeyboardShortcut? {
        shortcuts[action]?.keyboardShortcut
    }

    func matches(_ press: KeyPress, action: HotkeyAction) -> Bool {
        shortcuts[action]?.matches(press) ?? false
    }

    func isDefault(_ action: HotkeyAction) -> Bool {
        shortcuts[action] == action.defaultShortcut
    }

    var areAllDefault: Bool {
        HotkeyAction.allCases.allSatisfy(isDefault)
    }

    // MARK: Changing

    func assign(_ shortcut: KeyShortcut, to action: HotkeyAction) -> AssignResult {
        guard !KeyShortcut.reserved.contains(shortcut) else { return .reserved }
        guard shortcut.modifiers.isCommandLike else { return .needsModifier }

        var displaced: HotkeyAction?
        if let other = shortcuts.first(where: { $0.value == shortcut && $0.key != action })?.key {
            shortcuts[other] = nil
            displaced = other
        }
        shortcuts[action] = shortcut
        save()
        return .assigned(displaced: displaced)
    }

    func clear(_ action: HotkeyAction) {
        shortcuts[action] = nil
        save()
    }

    /// Restores one action's default. If another action currently uses that
    /// shortcut, the other one is unassigned (returned) rather than leaving
    /// two actions on one key.
    @discardableResult
    func reset(_ action: HotkeyAction) -> HotkeyAction? {
        let shortcut = action.defaultShortcut
        var displaced: HotkeyAction?
        if let other = shortcuts.first(where: { $0.value == shortcut && $0.key != action })?.key {
            shortcuts[other] = nil
            displaced = other
        }
        shortcuts[action] = shortcut
        save()
        return displaced
    }

    func resetAll() {
        shortcuts = Dictionary(uniqueKeysWithValues: HotkeyAction.allCases.map { ($0, $0.defaultShortcut) })
        UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
    }

    private func save() {
        var saved = Saved(assignments: [:], cleared: [])
        for action in HotkeyAction.allCases {
            if let shortcut = shortcuts[action] {
                if shortcut != action.defaultShortcut { saved.assignments[action.rawValue] = shortcut }
            } else {
                saved.cleared.append(action.rawValue)
            }
        }
        if let data = try? JSONEncoder().encode(saved) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
