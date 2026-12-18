import SwiftUI
import AppKit

/// Modifier keys of a shortcut, stored independently of SwiftUI/AppKit so the
/// persisted form never changes with a framework update.
struct KeyModifiers: OptionSet, Codable, Hashable {
    let rawValue: Int

    static let command = KeyModifiers(rawValue: 1 << 0)
    static let shift = KeyModifiers(rawValue: 1 << 1)
    static let option = KeyModifiers(rawValue: 1 << 2)
    static let control = KeyModifiers(rawValue: 1 << 3)

    init(rawValue: Int) { self.rawValue = rawValue }

    init(_ flags: NSEvent.ModifierFlags) {
        var result: KeyModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        self = result
    }

    init(_ modifiers: EventModifiers) {
        var result: KeyModifiers = []
        if modifiers.contains(.command) { result.insert(.command) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.control) { result.insert(.control) }
        self = result
    }

    var eventModifiers: EventModifiers {
        var result: EventModifiers = []
        if contains(.command) { result.insert(.command) }
        if contains(.shift) { result.insert(.shift) }
        if contains(.option) { result.insert(.option) }
        if contains(.control) { result.insert(.control) }
        return result
    }

    /// At least one of ⌘ ⌥ ⌃ — a shortcut with only ⇧ or nothing would fire
    /// while typing a message.
    var isCommandLike: Bool {
        !isDisjoint(with: [.command, .option, .control])
    }
}

/// One key plus modifiers. `key` is either a single lowercase character or
/// the name of a special key ("return", "escape", "up", …).
struct KeyShortcut: Codable, Hashable {
    var key: String
    var modifiers: KeyModifiers

    init(_ key: String, _ modifiers: KeyModifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    // MARK: Conversion

    var keyEquivalent: KeyEquivalent {
        switch key {
        case "return": return .return
        case "escape": return .escape
        case "tab": return .tab
        case "space": return .space
        case "delete": return .delete
        case "up": return .upArrow
        case "down": return .downArrow
        case "left": return .leftArrow
        case "right": return .rightArrow
        case "home": return .home
        case "end": return .end
        case "pageUp": return .pageUp
        case "pageDown": return .pageDown
        default: return KeyEquivalent(key.first ?? " ")
        }
    }

    var keyboardShortcut: KeyboardShortcut {
        KeyboardShortcut(keyEquivalent, modifiers: modifiers.eventModifiers)
    }

    /// Whether a SwiftUI key press (used for shortcuts handled inside a text
    /// field rather than by the menu bar) is this shortcut.
    func matches(_ press: KeyPress) -> Bool {
        press.key == keyEquivalent && KeyModifiers(press.modifiers) == modifiers
    }

    private static let specialKeyCodes: [UInt16: String] = [
        36: "return", 76: "return", 48: "tab", 49: "space", 51: "delete", 53: "escape",
        123: "left", 124: "right", 125: "down", 126: "up",
        115: "home", 119: "end", 116: "pageUp", 121: "pageDown"
    ]

    /// Builds a shortcut from a key-down event, or nil for keys that can't be
    /// used as a shortcut (function keys, dead keys, modifier-only presses).
    init?(event: NSEvent) {
        let modifiers = KeyModifiers(event.modifierFlags)
        if let special = Self.specialKeyCodes[event.keyCode] {
            self.init(special, modifiers)
            return
        }
        // The key's own character with no modifiers applied, so ⇧⌘[ records
        // as "[" rather than "{".
        guard let characters = event.characters(byApplyingModifiers: [])?.lowercased(),
              characters.unicodeScalars.count == 1,
              let scalar = characters.unicodeScalars.first,
              scalar.value >= 0x20, scalar.value != 0x7F,
              !(0xF700...0xF8FF).contains(scalar.value) else { return nil }
        self.init(characters, modifiers)
    }

    // MARK: Display

    var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        switch key {
        case "return": text += "↩"
        case "escape": text += "⎋"
        case "tab": text += "⇥"
        case "space": text += "Space"
        case "delete": text += "⌫"
        case "up": text += "↑"
        case "down": text += "↓"
        case "left": text += "←"
        case "right": text += "→"
        case "home": text += "↖"
        case "end": text += "↘"
        case "pageUp": text += "⇞"
        case "pageDown": text += "⇟"
        default: text += key.uppercased()
        }
        return text
    }

    /// Shortcuts macOS or the standard Edit/App menus already own.
    static let reserved: Set<KeyShortcut> = [
        KeyShortcut("q", [.command]), KeyShortcut("h", [.command]),
        KeyShortcut("h", [.command, .option]), KeyShortcut("m", [.command]),
        KeyShortcut(",", [.command]), KeyShortcut("n", [.command]),
        KeyShortcut("c", [.command]), KeyShortcut("v", [.command]),
        KeyShortcut("x", [.command]), KeyShortcut("a", [.command]),
        KeyShortcut("z", [.command]), KeyShortcut("z", [.command, .shift]),
        KeyShortcut("space", [.command]), KeyShortcut("tab", [.command])
    ]
}

/// Every customizable app action.
enum HotkeyAction: String, CaseIterable, Identifiable, Codable {
    // Channels & panes
    case addChannel, addSplit, closePane, toggleSidebar
    // Navigation
    case showMentions, showWhispers, nextChannel, previousChannel
    // Switch to channel N
    case showChannel1, showChannel2, showChannel3, showChannel4, showChannel5
    case showChannel6, showChannel7, showChannel8, showChannel9
    // Chat
    case focusInput, toggleEmotePicker, scrollToLatest, cancelReply, findInChat
    // Active channel
    case reconnect, reloadEmotes, popupOverlay, openStream

    var id: String { rawValue }

    enum Category: String, CaseIterable, Identifiable {
        case panes = "Channels & Panes"
        case navigation = "Navigation"
        case switching = "Switch to Channel"
        case chat = "Chat"
        case channel = "Active Channel"

        var id: String { rawValue }
    }

    var category: Category {
        switch self {
        case .addChannel, .addSplit, .closePane, .toggleSidebar: return .panes
        case .showMentions, .showWhispers, .nextChannel, .previousChannel: return .navigation
        case .focusInput, .toggleEmotePicker, .scrollToLatest, .cancelReply, .findInChat: return .chat
        case .reconnect, .reloadEmotes, .popupOverlay, .openStream: return .channel
        default: return .switching
        }
    }

    /// 1…9 for the "switch to channel N" actions.
    var channelNumber: Int? {
        guard rawValue.hasPrefix("showChannel") else { return nil }
        return Int(rawValue.dropFirst("showChannel".count))
    }

    /// Name shown in the Settings window.
    var title: String {
        if let number = channelNumber { return "Channel \(number)" }
        switch self {
        case .addChannel: return "Add Channel"
        case .addSplit: return "Add Split"
        case .closePane: return "Close Pane"
        case .toggleSidebar: return "Show/Hide Sidebar"
        case .showMentions: return "Show Mentions"
        case .showWhispers: return "Show Whispers"
        case .nextChannel: return "Next Channel"
        case .previousChannel: return "Previous Channel"
        case .focusInput: return "Focus Message Input"
        case .toggleEmotePicker: return "Emote Picker"
        case .scrollToLatest: return "Scroll to Latest Messages"
        case .cancelReply: return "Cancel Reply"
        case .findInChat: return "Find in Chat"
        case .reconnect: return "Reconnect"
        case .reloadEmotes: return "Reload Emotes"
        case .popupOverlay: return "Popup Overlay"
        case .openStream: return "Open Stream in Browser"
        default: return rawValue
        }
    }

    var defaultShortcut: KeyShortcut {
        if let number = channelNumber { return KeyShortcut(String(number), [.command]) }
        switch self {
        case .addChannel: return KeyShortcut("t", [.command])
        case .addSplit: return KeyShortcut("d", [.command])
        case .closePane: return KeyShortcut("w", [.command])
        case .toggleSidebar: return KeyShortcut("s", [.command, .control])
        case .showMentions: return KeyShortcut("m", [.command, .shift])
        case .showWhispers: return KeyShortcut("w", [.command, .shift])
        case .nextChannel: return KeyShortcut("]", [.command])
        case .previousChannel: return KeyShortcut("[", [.command])
        case .focusInput: return KeyShortcut("l", [.command])
        case .toggleEmotePicker: return KeyShortcut("e", [.command])
        case .scrollToLatest: return KeyShortcut("down", [.command])
        case .cancelReply: return KeyShortcut("escape", [])
        // ⌘F is the macOS "Find" key. ⌃F is deliberately not used: in a text
        // field it moves the cursor forward.
        case .findInChat: return KeyShortcut("f", [.command])
        case .reconnect: return KeyShortcut("r", [.command])
        case .reloadEmotes: return KeyShortcut("r", [.command, .option])
        case .popupOverlay: return KeyShortcut("p", [.command, .option])
        case .openStream: return KeyShortcut("o", [.command, .option])
        default: return KeyShortcut("1", [.command])
        }
    }
}
