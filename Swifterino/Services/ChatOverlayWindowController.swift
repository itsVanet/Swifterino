import AppKit
import SwiftUI

/// Manages the borderless "Popup overlay" windows opened from a chat
/// header's right-click menu — one per channel, so a streamer can put a
/// couple of specific chats on screen at once without them fighting over a
/// single window.
///
/// Each window is a truly transparent, always-on-top `NSPanel` showing only
/// that channel's messages: no input bar, no interaction with the chat
/// itself (only dragging the window, resizing it and closing it), and
/// visible over full-screen apps/games, without a translucent backdrop
/// (see `ChatOverlayView`).
final class ChatOverlayWindowController: NSObject, NSWindowDelegate {
    static let shared = ChatOverlayWindowController()

    private var panelsByChannelID: [String: NSPanel] = [:]

    /// Key of the sample overlay opened from Settings in `panelsByChannelID`.
    /// Not a valid Twitch login, so it can never collide with a real channel.
    private static let testOverlayKey = "swifterino-overlay-preview"
    /// Posted whenever the test overlay opens or closes, so Settings can
    /// keep its button label in step.
    static let testOverlayVisibilityChanged = Notification.Name("swifterino.testOverlayVisibilityChanged")

    /// Distance kept between a corner-placed overlay and the screen edge.
    private static let screenMargin: CGFloat = 20

    var isTestOverlayVisible: Bool { panelsByChannelID[Self.testOverlayKey] != nil }

    private override init() {
        super.init()
        // Everything chosen in Settings ▸ Layout ▸ Popup Overlay applies to
        // overlays that are already open. (Text and background colour need
        // no handling here: the overlay's SwiftUI view reads them directly.)
        NotificationCenter.default.addObserver(
            forName: AppSettings.didChange, object: nil, queue: .main
        ) { [weak self] note in
            let key = note.userInfo?["key"] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                switch key {
                case AppSettings.Key.overlayOpacity.rawValue,
                     AppSettings.Key.overlayOverFullScreen.rawValue:
                    self.panelsByChannelID.values.forEach { self.applyAppearance(to: $0) }
                case AppSettings.Key.overlayWidth.rawValue,
                     AppSettings.Key.overlayHeight.rawValue,
                     AppSettings.Key.overlayCorner.rawValue:
                    self.panelsByChannelID.values.forEach { self.applyFrame(to: $0, isNew: false) }
                default:
                    break
                }
            }
        }
    }

    /// Opacity and Space/full-screen behavior from Settings ▸ Layout ▸ Popup Overlay.
    private func applyAppearance(to panel: NSPanel) {
        let settings = AppSettings.shared
        panel.alphaValue = CGFloat(settings.overlayOpacity)
        if settings.overlayOverFullScreen {
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        } else {
            // Still floats above ordinary windows, but stays in its own
            // Space instead of following into full-screen apps.
            panel.collectionBehavior = [.ignoresCycle]
        }
    }

    /// Size and position from Settings ▸ Layout ▸ Popup Overlay. With a
    /// corner chosen the overlay is pinned `screenMargin` from that corner of
    /// the screen's usable area; without one a new overlay is centred and an
    /// open one keeps its centre while resizing.
    private func applyFrame(to panel: NSPanel, isNew: Bool, preferredScreen: NSScreen? = nil) {
        let settings = AppSettings.shared
        let screen = panel.screen ?? preferredScreen ?? NSScreen.main
        let area = screen?.visibleFrame ?? panel.frame
        let margin = Self.screenMargin
        let size = NSSize(
            width: min(max(settings.overlayWidth, Double(OverlayMetrics.minSize.width)), max(Double(OverlayMetrics.minSize.width), area.width - 2 * margin)),
            height: min(max(settings.overlayHeight, Double(OverlayMetrics.minSize.height)), max(Double(OverlayMetrics.minSize.height), area.height - 2 * margin))
        )

        let origin: NSPoint
        switch settings.overlayCorner {
        case .topLeft: origin = NSPoint(x: area.minX + margin, y: area.maxY - margin - size.height)
        case .topRight: origin = NSPoint(x: area.maxX - margin - size.width, y: area.maxY - margin - size.height)
        case .bottomLeft: origin = NSPoint(x: area.minX + margin, y: area.minY + margin)
        case .bottomRight: origin = NSPoint(x: area.maxX - margin - size.width, y: area.minY + margin)
        case nil:
            let center = isNew ? NSPoint(x: area.midX, y: area.midY) : NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            origin = NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2)
        }
        let frame = NSRect(origin: origin, size: size)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    /// Opens a new overlay for `channelID`, or closes its existing one if
    /// one is already open — so re-selecting "Popup overlay" from the menu
    /// acts as an on/off switch rather than stacking duplicate windows.
    func toggleOverlay(channelID: String, store: ChannelStore, emoteManager: EmoteManager) {
        togglePanel(key: channelID, store: store) { onClose in
            ChatOverlayView(channelID: channelID, store: store, emoteManager: emoteManager, onClose: onClose)
        }
    }

    /// Settings ▸ Layout ▸ Popup Overlay ▸ Show Test Overlay: the same
    /// overlay window over a made-up chat, so colours, size and position can
    /// be judged (and changed — the open window follows) without a live channel.
    func toggleTestOverlay(store: ChannelStore, emoteManager: EmoteManager) {
        togglePanel(key: Self.testOverlayKey, store: store) { onClose in
            ChatOverlayView(
                channelID: Self.testOverlayKey,
                store: store,
                emoteManager: emoteManager,
                previewChannel: Self.makePreviewChannel(),
                onClose: onClose
            )
        }
    }

    private func togglePanel<Content: View>(
        key: String,
        store: ChannelStore,
        content makeContent: (_ onClose: @escaping () -> Void) -> Content
    ) {
        if let existing = panelsByChannelID[key] {
            existing.close()
            return
        }

        // No `.resizable`: size comes from Settings only.
        let panel = ChatOverlayPanel(
            contentRect: NSRect(
                x: 0, y: 0,
                width: AppSettings.shared.overlayWidth,
                height: AppSettings.shared.overlayHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.minSize = OverlayMetrics.minSize
        // Every overlay, the test one included, sits exactly where Settings
        // puts it, at the size set there: only Settings' controls move or
        // resize it, never the mouse.
        panel.isMovable = false
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        // A genuinely transparent window, not a translucent material: no
        // opaque backing, no background color, no drop shadow — the shadow
        // in particular would otherwise render as a soft dark rectangle
        // behind the (mostly empty) transparent area, giving the overlay a
        // "washed out" look.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        // Floating + able to join every Space, including over a full-screen
        // app/game, and never hidden by Cmd+H or losing focus elsewhere —
        // this exists specifically to stay visible while the user is doing
        // something else.
        panel.level = .floating
        applyAppearance(to: panel)
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true

        let content = makeContent { [weak self] in
            self?.panelsByChannelID[key]?.close()
        }

        let container = NSView()
        panel.contentView = container

        let hostingView = OverlayHostingView(rootView: content)
        hostingView.frame = container.bounds
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)


        applyFrame(to: panel, isNew: true, preferredScreen: store.hostWindow?.screen)
        panel.orderFrontRegardless()
        panelsByChannelID[key] = panel
        if key == Self.testOverlayKey {
            NotificationCenter.default.post(name: Self.testOverlayVisibilityChanged, object: nil)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel,
              let channelID = panelsByChannelID.first(where: { $0.value === panel })?.key else { return }
        panelsByChannelID.removeValue(forKey: channelID)
        if channelID == Self.testOverlayKey {
            NotificationCenter.default.post(name: Self.testOverlayVisibilityChanged, object: nil)
        }
    }

    // MARK: - Test overlay content

    /// A short made-up chat: coloured names, a /me line, a long line that
    /// wraps, and a notice, so every text style the overlay shows is visible.
    private static func makePreviewChannel() -> TwitchChannel {
        let channel = TwitchChannel(loginName: testOverlayKey, displayName: "Overlay preview")
        let samples: [(name: String, color: Color, text: String, isAction: Bool)] = [
            ("StreamFan", Color(red: 0.95, green: 0.35, blue: 0.35), "This is how the popup overlay looks", false),
            ("ModMaria", Color(red: 0.30, green: 0.75, blue: 0.45), "Change colors, size and position in Settings and this window follows", false),
            ("NightOwl", Color(red: 0.35, green: 0.60, blue: 0.95), "waves hello", true),
            ("ClipGoblin", Color(red: 0.90, green: 0.65, blue: 0.20), "A longer message, to show how a line wraps when it is wider than the overlay is", false),
            ("PixelPaul", Color(red: 0.70, green: 0.45, blue: 0.90), "gg", false),
            ("StreamFan", Color(red: 0.95, green: 0.35, blue: 0.35), "Drag the overlay to move it, drag an edge to resize it", false)
        ]
        let now = Date()
        for (index, sample) in samples.enumerated() {
            channel.append(TwitchMessage(
                id: "preview-\(index)",
                channel: channel.id,
                username: sample.name.lowercased(),
                displayName: sample.name,
                text: sample.text,
                color: sample.color,
                badges: [],
                isAction: sample.isAction,
                isSystemMessage: false,
                timestamp: now.addingTimeInterval(Double(index - samples.count) * 20),
                emotePositions: [],
                reply: nil
            ))
        }
        channel.append(TwitchMessage(
            id: "preview-notice",
            channel: channel.id,
            username: "",
            displayName: "",
            text: "This is a preview — nothing here is sent to Twitch",
            color: nil,
            badges: [],
            isAction: false,
            isSystemMessage: true,
            timestamp: now,
            emotePositions: [],
            reply: nil
        ))
        return channel
    }
}

// MARK: - Shared geometry

/// Sizes shared between the overlay's SwiftUI content and its window.
enum OverlayMetrics {
    static let minSize = NSSize(width: 240, height: 160)

    /// Frame of the close button inside `ChatOverlayView`. The panel has to
    /// know it: it swallows every other click in the window.
    static let closeButtonSize: CGFloat = 22
    static let closeButtonInset: CGFloat = 8

    /// Top-right corner of a (non-flipped) view of the window's size.
    static func closeButtonRect(in bounds: NSRect) -> NSRect {
        NSRect(
            x: bounds.maxX - closeButtonInset - closeButtonSize,
            y: bounds.maxY - closeButtonInset - closeButtonSize,
            width: closeButtonSize,
            height: closeButtonSize
        )
    }
}

// MARK: - Panel

/// The overlay window. It handles the mouse itself, in `sendEvent` — ahead of
/// any view, SwiftUI layer or first-mouse check — so the behavior is the same
/// wherever in the window the pointer is:
/// - the close button → left to SwiftUI, so it still receives its click;
/// - any other press → swallowed: the overlay can't be dragged or resized
///   (Settings sets its size and position);
/// - scroll wheel → swallowed, the chat only ever follows the newest message.
final class ChatOverlayPanel: NSPanel {
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if !isOnCloseButton(event) { return }
        case .scrollWheel:
            return
        default:
            break
        }
        super.sendEvent(event)
    }

    private func isOnCloseButton(_ event: NSEvent) -> Bool {
        guard let content = contentView else { return false }
        let point = content.convert(event.locationInWindow, from: nil)
        return OverlayMetrics.closeButtonRect(in: content.bounds).contains(point)
    }
}

// MARK: - Content views

/// A press on the overlay's close button has to work on the very first click
/// — the panel is never key — so the hosting view must accept it.
final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
