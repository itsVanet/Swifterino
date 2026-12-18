import Foundation
import Observation
import AppKit
import SwiftUI

// MARK: - Setting value types

/// A row background that can be recolored on its own in Settings ▸ Appearance.
enum HighlightKind: String, CaseIterable, Identifiable, Codable {
    case mention, subscription, raid, announcement, bits
    case highlightedMessage, milestone, firstMessage, redemption

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mention: return "Mentions"
        case .subscription: return "Subscriptions"
        case .raid: return "Raids"
        case .announcement: return "Announcements"
        case .bits: return "Cheers (Bits)"
        case .highlightedMessage: return "Highlighted Messages"
        case .milestone: return "Viewer Milestones"
        case .firstMessage: return "First Messages"
        case .redemption: return "Reward Redemptions"
        }
    }

    /// The colors the app used before they were adjustable.
    var defaultColor: Color {
        switch self {
        case .mention: return Color.orange.opacity(0.16)
        case .subscription, .raid, .announcement, .bits: return Color.purple.opacity(0.35)
        case .highlightedMessage: return Color(red: 0.50, green: 0.55, blue: 0.22).opacity(0.38)
        case .milestone: return Color(red: 0.25, green: 0.55, blue: 0.95).opacity(0.3)
        case .firstMessage: return Color.green.opacity(0.18)
        case .redemption: return Color(red: 0.18, green: 0.46, blue: 0.40).opacity(0.38)
        }
    }

    init?(notice: TwitchNoticeKind) {
        switch notice {
        case .subscription: self = .subscription
        case .raid: self = .raid
        case .announcement: self = .announcement
        case .bits: self = .bits
        case .highlightedMessage: self = .highlightedMessage
        case .milestone: self = .milestone
        case .firstMessage: self = .firstMessage
        case .redemption: self = .redemption
        }
    }
}

/// sRGB color with opacity, as saved in `UserDefaults`.
struct StoredColor: Codable, Equatable {
    var red: Double, green: Double, blue: Double, alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red; self.green = green; self.blue = blue; self.alpha = alpha
    }

    static let black = StoredColor(red: 0, green: 0, blue: 0)

    init?(_ color: Color) {
        guard let ns = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        red = Double(ns.redComponent); green = Double(ns.greenComponent)
        blue = Double(ns.blueComponent); alpha = Double(ns.alphaComponent)
    }

    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha) }
}

/// The screen corner a popup overlay is placed in (Settings ▸ Layout ▸ Popup
/// Overlay ▸ Position). No corner means the centre of the screen.
enum OverlayCorner: String, CaseIterable, Identifiable {
    case topLeft, topRight, bottomLeft, bottomRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .topLeft: return "Top left"
        case .topRight: return "Top right"
        case .bottomLeft: return "Bottom left"
        case .bottomRight: return "Bottom right"
        }
    }

    /// An arrow pointing into that corner.
    var symbol: String {
        switch self {
        case .topLeft: return "arrow.up.left"
        case .topRight: return "arrow.up.right"
        case .bottomLeft: return "arrow.down.left"
        case .bottomRight: return "arrow.down.right"
        }
    }
}

enum TimestampFormat: String, CaseIterable, Identifiable {
    /// The system's own short time format (12 or 24 hour, per Language & Region).
    case system
    case hour24
    case hour12

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Follow System"
        case .hour24: return "24-hour (13:45)"
        case .hour12: return "12-hour (1:45 PM)"
        }
    }
}

enum AnimatedEmoteMode: String, CaseIterable, Identifiable {
    case always
    case activePane
    case never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .always: return "Always"
        case .activePane: return "Only in the Active Pane"
        case .never: return "Never"
        }
    }
}

enum DockBounceStyle: String, CaseIterable, Identifiable {
    /// Bounces until the app is brought to the front.
    case continuous
    /// A single bounce.
    case once

    var id: String { rawValue }

    var title: String {
        switch self {
        case .continuous: return "Until I Open the App"
        case .once: return "Once"
        }
    }

    var attentionType: NSApplication.RequestUserAttentionType {
        switch self {
        case .continuous: return .criticalRequest
        case .once: return .informationalRequest
        }
    }
}

enum SidebarStartMode: String, CaseIterable, Identifiable {
    /// Open the way it was left (the original behavior).
    case remember
    case pinned
    case floating

    var id: String { rawValue }

    var title: String {
        switch self {
        case .remember: return "Remember Last State"
        case .pinned: return "Always Pinned"
        case .floating: return "Always Floating"
        }
    }
}

// MARK: - Store

/// Every user-adjustable preference, persisted in `UserDefaults`.
///
/// Each default equals what the app did before the setting existed, except
/// whisper notifications, which are new behavior. Views read these through
/// `AppSettings.shared` inside `body` (so `@Observable` re-renders them when
/// a value changes); services read them directly. Settings that a service
/// has to react to *as they change* also post `AppSettings.didChange` with
/// the changed key, see `ChannelStore` and `ChatOverlayWindowController`.
@Observable
final class AppSettings {
    static let shared = AppSettings()

    /// Posted on the main thread after a setting changes;
    /// `userInfo["key"]` holds the `Key` raw value.
    static let didChange = Notification.Name("swifterino.settingsDidChange")
    /// Posted by Settings ▸ Account ▸ Clear Cached Data; each `ChannelStore`
    /// drops its own in-memory caches in response.
    static let clearCachesRequested = Notification.Name("swifterino.clearCachesRequested")

    enum Key: String {
        case chatTextSize, emoteSize, badgeSize
        case showTimestamps, timestampFormat
        case chatEdgeBlur
        case showSevenTVPaints, showSevenTVBadges
        case showFFZBadges, showBTTVBadges
        case animatedEmoteMode
        case mentionSoundEnabled, mentionSoundName, notificationVolume
        case mentionDockBounce, dockBounceStyle, disableDockBounce
        case whisperSoundEnabled, whisperSoundName, whisperDockBounce
        case highlightMentions, highlightKeywords, highlightColors
        case streamerMode
        case scrollbackLimit, loadRecentHistory
        case saveLocalHistory, localHistoryDays
        case useSevenTV, useBTTV, useFFZ
        case restoreLayout, sidebarStartMode, defaultSidebarWidth
        case overlayWidth, overlayHeight, overlayOpacity, overlayOverFullScreen
        case overlayCorner, overlayTextColor, overlayBackgroundColor, overlayBackgroundOpacity

        var defaultsKey: String { "swifterino.settings." + rawValue }
    }

    // MARK: Ranges and choices (shared with the Settings UI)

    static let chatTextSizeRange: ClosedRange<Double> = 11...24
    static let emoteSizeRange: ClosedRange<Double> = 18...48
    static let badgeSizeRange: ClosedRange<Double> = 14...28
    static let sidebarWidthRange: ClosedRange<Double> = 180...260
    static let overlayWidthRange: ClosedRange<Double> = 240...800
    static let overlayHeightRange: ClosedRange<Double> = 160...1000
    static let overlayOpacityRange: ClosedRange<Double> = 0.3...1
    static let scrollbackChoices = [500, 1000, 2500, 5000]

    // MARK: Appearance

    var chatTextSize: Double {
        didSet {
            changed(.chatTextSize, chatTextSize)
            timestampColumnWidth = Self.measureTimestampColumnWidth(format: timestampFormat, textSize: chatTextSize)
        }
    }
    var emoteSize: Double {
        didSet {
            changed(.emoteSize, emoteSize)
            EmoteImageCache.shared.setTargetHeight(CGFloat(emoteSize))
        }
    }
    var badgeSize: Double { didSet { changed(.badgeSize, badgeSize) } }
    var showTimestamps: Bool { didSet { changed(.showTimestamps, showTimestamps) } }
    /// Progressive blur at the top and bottom edges of chat panes (not the sidebar).
    var chatEdgeBlur: Bool { didSet { changed(.chatEdgeBlur, chatEdgeBlur) } }
    var timestampFormat: TimestampFormat {
        didSet {
            changed(.timestampFormat, timestampFormat.rawValue)
            timestampColumnWidth = Self.measureTimestampColumnWidth(format: timestampFormat, textSize: chatTextSize)
        }
    }
    var showSevenTVPaints: Bool { didSet { changed(.showSevenTVPaints, showSevenTVPaints) } }
    var showSevenTVBadges: Bool { didSet { changed(.showSevenTVBadges, showSevenTVBadges) } }
    var showFFZBadges: Bool { didSet { changed(.showFFZBadges, showFFZBadges) } }
    var showBTTVBadges: Bool { didSet { changed(.showBTTVBadges, showBTTVBadges) } }
    var animatedEmoteMode: AnimatedEmoteMode { didSet { changed(.animatedEmoteMode, animatedEmoteMode.rawValue) } }

    /// Width reserved for the timestamp column at the current text size and
    /// format. Derived, not persisted; the original 34 pt (24-hour at the
    /// original 15 pt text) is the reference every other case scales from.
    private(set) var timestampColumnWidth: Double = 34

    // MARK: Notifications

    var mentionSoundEnabled: Bool { didSet { changed(.mentionSoundEnabled, mentionSoundEnabled) } }
    var mentionSoundName: String { didSet { changed(.mentionSoundName, mentionSoundName) } }
    /// 0...1, applied to mention and whisper sounds.
    var notificationVolume: Double { didSet { changed(.notificationVolume, notificationVolume) } }
    var mentionDockBounce: Bool { didSet { changed(.mentionDockBounce, mentionDockBounce) } }
    var dockBounceStyle: DockBounceStyle { didSet { changed(.dockBounceStyle, dockBounceStyle.rawValue) } }
    var whisperSoundEnabled: Bool { didSet { changed(.whisperSoundEnabled, whisperSoundEnabled) } }
    var whisperSoundName: String { didSet { changed(.whisperSoundName, whisperSoundName) } }
    var whisperDockBounce: Bool { didSet { changed(.whisperDockBounce, whisperDockBounce) } }
    /// Orange row background for messages that mention you (or match a keyword).
    var highlightMentions: Bool { didSet { changed(.highlightMentions, highlightMentions) } }
    /// Per-kind row background overrides; kinds not listed use their default.
    var highlightColors: [HighlightKind: StoredColor] {
        didSet {
            let raw = Dictionary(uniqueKeysWithValues: highlightColors.map { ($0.key.rawValue, $0.value) })
            changed(.highlightColors, (try? JSONEncoder().encode(raw)) ?? Data())
        }
    }
    func color(for kind: HighlightKind) -> Color { highlightColors[kind]?.color ?? kind.defaultColor }
    func setColor(_ color: Color, for kind: HighlightKind) {
        if let stored = StoredColor(color) { highlightColors[kind] = stored }
    }
    func resetColor(for kind: HighlightKind) { highlightColors[kind] = nil }

    /// Extra words that count as a mention.
    var highlightKeywords: [String] { didSet { changed(.highlightKeywords, highlightKeywords) } }

    /// Hides every profile picture (gray placeholder) and silences alert sounds.
    var streamerMode: Bool { didSet { changed(.streamerMode, streamerMode) } }

    /// Settings ▸ Notifications: no Dock bounce for mentions or whispers at
    /// all. Streamer Mode also always turns Dock bounces off.
    var disableDockBounce: Bool { didSet { changed(.disableDockBounce, disableDockBounce) } }

    /// Whether a Dock bounce may happen right now, on top of the
    /// per-notification toggles in Settings ▸ Notifications.
    var dockBounceAllowed: Bool { !disableDockBounce && !streamerMode }

    // MARK: Chat behavior

    var scrollbackLimit: Int { didSet { changed(.scrollbackLimit, scrollbackLimit) } }
    var loadRecentHistory: Bool { didSet { changed(.loadRecentHistory, loadRecentHistory) } }
    /// Keep chat on this Mac (see `MessageStore`) and replay it when a channel opens.
    var saveLocalHistory: Bool { didSet { changed(.saveLocalHistory, saveLocalHistory) } }
    /// How many days of saved chat are kept.
    var localHistoryDays: Int { didSet { changed(.localHistoryDays, localHistoryDays) } }
    static let localHistoryDayChoices = [1, 3, 7, 14, 30]
    var useSevenTV: Bool { didSet { changed(.useSevenTV, useSevenTV) } }
    var useBTTV: Bool { didSet { changed(.useBTTV, useBTTV) } }
    var useFFZ: Bool { didSet { changed(.useFFZ, useFFZ) } }

    // MARK: Layout and startup

    var restoreLayout: Bool { didSet { changed(.restoreLayout, restoreLayout) } }
    var sidebarStartMode: SidebarStartMode { didSet { changed(.sidebarStartMode, sidebarStartMode.rawValue) } }
    var defaultSidebarWidth: Double { didSet { changed(.defaultSidebarWidth, defaultSidebarWidth) } }
    var overlayWidth: Double { didSet { changed(.overlayWidth, overlayWidth) } }
    var overlayHeight: Double { didSet { changed(.overlayHeight, overlayHeight) } }
    var overlayOpacity: Double { didSet { changed(.overlayOpacity, overlayOpacity) } }
    var overlayOverFullScreen: Bool { didSet { changed(.overlayOverFullScreen, overlayOverFullScreen) } }
    /// `nil` centres the overlay on the screen.
    var overlayCorner: OverlayCorner? { didSet { changed(.overlayCorner, overlayCorner?.rawValue ?? "") } }
    /// Colour of the message text in the overlay; `nil` keeps the normal text colour.
    var overlayTextColor: StoredColor? { didSet { changed(.overlayTextColor, Self.encoded(overlayTextColor)) } }
    var overlayBackgroundColor: StoredColor { didSet { changed(.overlayBackgroundColor, Self.encoded(overlayBackgroundColor)) } }
    /// 0 keeps the overlay fully transparent behind the text, as before.
    var overlayBackgroundOpacity: Double { didSet { changed(.overlayBackgroundOpacity, overlayBackgroundOpacity) } }

    // MARK: Init

    private init() {
        chatTextSize = Self.double(.chatTextSize, 15, Self.chatTextSizeRange)
        emoteSize = Self.double(.emoteSize, 27, Self.emoteSizeRange)
        badgeSize = Self.double(.badgeSize, 20, Self.badgeSizeRange)
        showTimestamps = Self.bool(.showTimestamps, true)
        chatEdgeBlur = Self.bool(.chatEdgeBlur, true)
        timestampFormat = Self.enumValue(.timestampFormat, .hour24)
        showSevenTVPaints = Self.bool(.showSevenTVPaints, true)
        showSevenTVBadges = Self.bool(.showSevenTVBadges, true)
        showFFZBadges = Self.bool(.showFFZBadges, true)
        showBTTVBadges = Self.bool(.showBTTVBadges, true)
        animatedEmoteMode = Self.enumValue(.animatedEmoteMode, .always)

        mentionSoundEnabled = Self.bool(.mentionSoundEnabled, true)
        mentionSoundName = Self.string(.mentionSoundName, "Glass")
        notificationVolume = Self.double(.notificationVolume, 1, 0...1)
        mentionDockBounce = Self.bool(.mentionDockBounce, true)
        dockBounceStyle = Self.enumValue(.dockBounceStyle, .continuous)
        whisperSoundEnabled = Self.bool(.whisperSoundEnabled, true)
        whisperSoundName = Self.string(.whisperSoundName, "Ping")
        whisperDockBounce = Self.bool(.whisperDockBounce, true)
        highlightMentions = Self.bool(.highlightMentions, true)
        highlightKeywords = UserDefaults.standard.stringArray(forKey: Key.highlightKeywords.defaultsKey) ?? []
        let savedColors = UserDefaults.standard.data(forKey: Key.highlightColors.defaultsKey)
            .flatMap { try? JSONDecoder().decode([String: StoredColor].self, from: $0) } ?? [:]
        highlightColors = Dictionary(uniqueKeysWithValues: savedColors.compactMap { key, value in
            HighlightKind(rawValue: key).map { ($0, value) }
        })

        streamerMode = Self.bool(.streamerMode, false)
        disableDockBounce = Self.bool(.disableDockBounce, false)

        let savedLimit = UserDefaults.standard.object(forKey: Key.scrollbackLimit.defaultsKey) as? Int
        scrollbackLimit = savedLimit.flatMap { Self.scrollbackChoices.contains($0) ? $0 : nil } ?? 1000
        loadRecentHistory = Self.bool(.loadRecentHistory, true)
        saveLocalHistory = Self.bool(.saveLocalHistory, true)
        let savedDays = UserDefaults.standard.object(forKey: Key.localHistoryDays.defaultsKey) as? Int
        localHistoryDays = savedDays.flatMap { Self.localHistoryDayChoices.contains($0) ? $0 : nil } ?? 7
        useSevenTV = Self.bool(.useSevenTV, true)
        useBTTV = Self.bool(.useBTTV, true)
        useFFZ = Self.bool(.useFFZ, true)

        restoreLayout = Self.bool(.restoreLayout, false)
        sidebarStartMode = Self.enumValue(.sidebarStartMode, .remember)
        defaultSidebarWidth = Self.double(.defaultSidebarWidth, 240, Self.sidebarWidthRange)
        overlayWidth = Self.double(.overlayWidth, 360, Self.overlayWidthRange)
        overlayHeight = Self.double(.overlayHeight, 520, Self.overlayHeightRange)
        overlayOpacity = Self.double(.overlayOpacity, 1, Self.overlayOpacityRange)
        overlayOverFullScreen = Self.bool(.overlayOverFullScreen, true)
        overlayCorner = OverlayCorner(rawValue: Self.string(.overlayCorner, ""))
        overlayTextColor = Self.storedColor(.overlayTextColor)
        overlayBackgroundColor = Self.storedColor(.overlayBackgroundColor) ?? .black
        overlayBackgroundOpacity = Self.double(.overlayBackgroundOpacity, 0, 0...1)

        timestampColumnWidth = Self.measureTimestampColumnWidth(format: timestampFormat, textSize: chatTextSize)
    }

    /// Applies the settings that decide the state the window opens in.
    /// Called once at launch, before any view reads the sidebar's stored state.
    func applyLaunchDefaults() {
        switch sidebarStartMode {
        case .remember: break
        case .pinned: UserDefaults.standard.set(true, forKey: "swifterino.sidebarPinned")
        case .floating: UserDefaults.standard.set(false, forKey: "swifterino.sidebarPinned")
        }
    }

    // MARK: Restore defaults

    func resetAppearance() {
        chatTextSize = 15; emoteSize = 27; badgeSize = 20
        showTimestamps = true; timestampFormat = .hour24
        chatEdgeBlur = true
        showSevenTVPaints = true; showSevenTVBadges = true
        showFFZBadges = true; showBTTVBadges = true
        animatedEmoteMode = .always
        highlightColors = [:]
    }

    func resetNotifications() {
        mentionSoundEnabled = true; mentionSoundName = "Glass"
        notificationVolume = 1
        mentionDockBounce = true; dockBounceStyle = .continuous; disableDockBounce = false
        whisperSoundEnabled = true; whisperSoundName = "Ping"; whisperDockBounce = true
        highlightMentions = true; highlightKeywords = []
    }

    func resetChat() {
        scrollbackLimit = 1000; loadRecentHistory = true
        saveLocalHistory = true; localHistoryDays = 7
        useSevenTV = true; useBTTV = true; useFFZ = true
    }

    func resetLayout() {
        restoreLayout = false; sidebarStartMode = .remember
        defaultSidebarWidth = 240
        overlayWidth = 360; overlayHeight = 520; overlayOpacity = 1; overlayOverFullScreen = true
        overlayCorner = nil; overlayTextColor = nil
        overlayBackgroundColor = .black; overlayBackgroundOpacity = 0
    }

    // MARK: Persistence helpers

    private func changed(_ key: Key, _ value: Any) {
        UserDefaults.standard.set(value, forKey: key.defaultsKey)
        NotificationCenter.default.post(name: Self.didChange, object: nil, userInfo: ["key": key.rawValue])
    }

    private static func double(_ key: Key, _ fallback: Double, _ range: ClosedRange<Double>) -> Double {
        guard let value = UserDefaults.standard.object(forKey: key.defaultsKey) as? Double else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    private static func encoded(_ color: StoredColor?) -> Data {
        color.flatMap { try? JSONEncoder().encode($0) } ?? Data()
    }

    private static func storedColor(_ key: Key) -> StoredColor? {
        UserDefaults.standard.data(forKey: key.defaultsKey)
            .flatMap { try? JSONDecoder().decode(StoredColor.self, from: $0) }
    }

    private static func bool(_ key: Key, _ fallback: Bool) -> Bool {
        (UserDefaults.standard.object(forKey: key.defaultsKey) as? Bool) ?? fallback
    }

    private static func string(_ key: Key, _ fallback: String) -> String {
        UserDefaults.standard.string(forKey: key.defaultsKey) ?? fallback
    }

    private static func enumValue<T: RawRepresentable>(_ key: Key, _ fallback: T) -> T where T.RawValue == String {
        UserDefaults.standard.string(forKey: key.defaultsKey).flatMap(T.init(rawValue:)) ?? fallback
    }

    // MARK: Timestamps

    private static let formatter24: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let formatter12: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter
    }()

    private static let formatterSystem: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static func formatter(for format: TimestampFormat) -> DateFormatter {
        switch format {
        case .system: return formatterSystem
        case .hour24: return formatter24
        case .hour12: return formatter12
        }
    }

    func timestampString(for date: Date) -> String {
        Self.formatter(for: timestampFormat).string(from: date)
    }

    /// Measures the widest string the format can produce in the timestamp
    /// font, relative to the 24-hour string at the original 13 pt, so the
    /// default setup keeps its original 34 pt column exactly.
    private static func measureTimestampColumnWidth(format: TimestampFormat, textSize: Double) -> Double {
        func widest(_ format: TimestampFormat, fontSize: CGFloat) -> CGFloat {
            let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular)
            let calendar = Calendar.current
            let formatter = Self.formatter(for: format)
            return [0, 9, 11, 12, 13, 23]
                .compactMap { calendar.date(bySettingHour: $0, minute: 59, second: 0, of: Date()) }
                .map { (formatter.string(from: $0) as NSString).size(withAttributes: [.font: font]).width }
                .max() ?? 0
        }
        let reference = widest(.hour24, fontSize: 13)
        guard reference > 0 else { return 34 }
        return Double(34 * widest(format, fontSize: CGFloat(textSize - 2)) / reference).rounded(.up)
    }

    // MARK: Sounds

    /// Sound names `NSSound(named:)` can resolve: the system set plus any in
    /// the user's Sounds folders.
    static let availableSoundNames: [String] = {
        let directories = [
            "/System/Library/Sounds",
            "/Library/Sounds",
            NSHomeDirectory() + "/Library/Sounds"
        ]
        let extensions: Set<String> = ["aiff", "aif", "wav", "caf", "mp3", "m4a"]
        var names = Set<String>()
        for directory in directories {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
                let ext = (file as NSString).pathExtension.lowercased()
                if extensions.contains(ext) { names.insert((file as NSString).deletingPathExtension) }
            }
        }
        if names.isEmpty {
            names = ["Basso", "Blow", "Bottle", "Frog", "Funk", "Glass", "Hero",
                     "Morse", "Ping", "Pop", "Purr", "Sosumi", "Submarine", "Tink"]
        }
        return names.sorted()
    }()
}

/// A circular profile picture. In Streamer Mode it is a gray placeholder; the
/// branch (rather than `AsyncImage(url: nil)`) matters because `AsyncImage`
/// keeps showing its last loaded image when its URL becomes nil, whereas
/// switching branches discards it at once.
struct ProfileImageView: View {
    let url: URL?

    var body: some View {
        if AppSettings.shared.streamerMode {
            Circle().fill(Color.gray.opacity(0.35))
        } else {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else {
                    Circle().fill(.tertiary)
                }
            }
        }
    }
}
