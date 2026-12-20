import SwiftUI
import AppKit
import Observation

/// Renders one inline emote, animating through every decoded frame when the
/// source has more than one (GIF/animated WebP) and simply showing the
/// single frame otherwise.
///
/// Its size is fixed before the image arrives, so chat doesn't reflow (and
/// auto-scroll doesn't drift) when the placeholder is replaced: from the
/// dimensions the provider reported, else from the aspect ratio of a
/// previous decode of the same emote, else a square. An emote that cannot be
/// loaded at all falls back to its plain name as text.
///
/// The view observes only its own `EmoteAsset`. Loading is started from
/// `.task(id:)` (never from `body`), which also tells the cache the emote is
/// on screen, so it isn't evicted, and releases it when the row goes away.
struct AnimatedEmoteView: View {
    let emote: EmoteInfo
    /// A zero-width emote drawn on top of the previous one: it must not
    /// intercept the hover that belongs to the emote underneath.
    var isOverlay = false
    /// False once the message already holds `EmoteLimits.maxAnimatedPerMessage`
    /// emotes: this one then shows its first frame only.
    var allowsAnimation = true
    @Environment(\.isChatPaneActive) private var isPaneActive
    @Environment(\.isChatRowOnScreen) private var isRowOnScreen
    private let animationClock = EmoteAnimationClock.shared

    /// Whether this emote may animate, per Settings ▸ Appearance ▸ Animated Emotes.
    private var animates: Bool {
        guard allowsAnimation else { return false }
        switch AppSettings.shared.animatedEmoteMode {
        case .always: return true
        case .activePane: return isPaneActive
        case .never: return false
        }
    }

    private struct LoadKey: Hashable {
        let asset: ObjectIdentifier
        let animated: Bool
    }

    /// The size this emote occupies, known before its image has loaded.
    /// `nil` when nothing is known about its shape yet.
    private var reservedSize: CGSize? {
        let height = EmoteImageCache.shared.targetHeight
        if let width = emote.pixelWidth, let pixelHeight = emote.pixelHeight, width > 0, pixelHeight > 0 {
            return EmoteLayout.slotSize(aspect: CGFloat(width) / CGFloat(pixelHeight), height: height)
        }
        if let aspect = EmoteImageCache.shared.aspectRatio(for: emote.imageURL) {
            return EmoteLayout.slotSize(aspect: aspect, height: height)
        }
        return nil
    }

    @ViewBuilder
    private func frameView(_ image: NSImage) -> some View {
        if let size = reservedSize {
            // Same size as the placeholder, so nothing moves when it is swapped.
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: size.width, height: size.height)
        } else {
            Image(nsImage: image)
        }
    }

    var body: some View {
        let asset = EmoteImageCache.shared.asset(for: emote)
        let animated = animates
        // Frames are only pinned in memory while the row is on screen; a row
        // that is merely kept alive by the lazy stack lets them be trimmed.
        let keepsFrames = animated && isRowOnScreen
        Group {
            // A non-animating emote shows the single cached first frame and
            // never reads the shared animation clock, so it isn't redrawn 30
            // times a second. The same goes for one whose row is scrolled out
            // of view. Such frames stay cached only within the cache's small
            // dormant-animation budget, then are dropped (see `EmoteImageCache`).
            if keepsFrames, let animation = asset.animation, animation.isAnimated {
                let elapsed = animationClock.now.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: max(animation.totalDuration, 0.01))
                frameView(animation.images[Self.frameIndex(at: elapsed, in: animation)])
            } else if let image = asset.image {
                frameView(image)
            } else if asset.hasFailed {
                Text(emote.name)
                    .foregroundStyle(.secondary)
            } else {
                let size = reservedSize
                    ?? CGSize(width: EmoteImageCache.shared.targetHeight, height: EmoteImageCache.shared.targetHeight)
                Color.clear.frame(width: size.width, height: size.height)
            }
        }
        .task(id: LoadKey(asset: ObjectIdentifier(asset), animated: keepsFrames)) {
            await EmoteImageCache.shared.hold(asset, animated: keepsFrames)
        }
        .hoverNameBubble(emote.name)
        .allowsHitTesting(!isOverlay)
    }

    private static func frameIndex(at elapsed: TimeInterval, in frames: AnimatedImageFrames) -> Int {
        var accumulated: TimeInterval = 0
        for (index, duration) in frames.durations.enumerated() {
            accumulated += duration
            if elapsed < accumulated { return index }
        }
        return frames.images.count - 1
    }
}

/// Shows `name` in a small bubble above the view while the pointer is over it
/// — what hovering an inline emote or a badge in a SwiftUI row shows.
///
/// A real `.popover` here (as this used to be) competes with `UserCardView`'s
/// popover for AppKit's one-popover-at-a-time slot — showing this one was
/// silently closing an open user card. This draws the bubble directly as an
/// ordinary overlay view instead of a second popover, so it never touches that
/// mechanism at all.
private struct HoverNameBubble: ViewModifier {
    let name: String
    @State private var isHovering = false

    func body(content: Content) -> some View {
        content
            .onHover { isHovering = $0 }
            .overlay(alignment: .top) {
                if isHovering {
                    Text(name)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .fixedSize()
                        .offset(y: -22)
                        .allowsHitTesting(false)
                        .zIndex(1)
                }
            }
    }
}

extension View {
    func hoverNameBubble(_ name: String) -> some View {
        modifier(HoverNameBubble(name: name))
    }
}

/// Whether the pane showing a chat is the active one. `SplitPaneView` sets
/// it per pane; chats outside a pane (popup overlay, user cards) keep the
/// default `true`.
private struct ChatPaneActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var isChatPaneActive: Bool {
        get { self[ChatPaneActiveKey.self] }
        set { self[ChatPaneActiveKey.self] = newValue }
    }
}

/// Whether the chat row containing a view is currently on screen. Set per row
/// by `ChatRowOnScreenTracking`; everything outside a chat list keeps `true`.
///
/// Animated emotes and 7TV cosmetics read the shared 30 FPS clock inside
/// `body`, which invalidates every view that read it on every tick. Rows that
/// were realized by the lazy stack but are scrolled out of view have nothing
/// to draw, so they stop reading the clock (and stop being invalidated)
/// until they come back.
private struct ChatRowOnScreenKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var isChatRowOnScreen: Bool {
        get { self[ChatRowOnScreenKey.self] }
        set { self[ChatRowOnScreenKey.self] = newValue }
    }
}

/// Publishes a row's on-screen state through `isChatRowOnScreen`. Uses the
/// lazy stack's own appear/disappear events, so it adds no per-scroll-frame
/// work. Only views that read the environment value are re-evaluated when it
/// flips, not the row itself. Starts as `true`: if no event ever arrives the
/// row behaves exactly as before.
struct ChatRowOnScreenTracking: ViewModifier {
    @State private var isOnScreen = true

    func body(content: Content) -> some View {
        content
            .environment(\.isChatRowOnScreen, isOnScreen)
            .onAppear { if !isOnScreen { isOnScreen = true } }
            .onDisappear { if isOnScreen { isOnScreen = false } }
    }
}

/// A common frame clock animates every visible emote while avoiding hundreds
/// of independent `TimelineView` schedulers in a fast-moving chat.
@Observable
final class EmoteAnimationClock {
    static let shared = EmoteAnimationClock()
    var now = Date()
    private var timer: Timer?
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private var occlusionObserver: NSObjectProtocol?

    private init() {
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.now = Date()
        }
        timer.tolerance = 1.0 / 240.0
        // Default-mode timers pause while AppKit handles wheel/trackpad
        // scrolling and other event tracking, which made inline emotes stutter
        // precisely while browsing chat history.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        // While every window of the app is hidden, minimized or completely
        // covered nobody can see an emote, yet the clock would keep waking
        // the main thread 30 times a second and re-rendering every animated
        // emote. The app-wide occlusion state is `.visible` as long as any
        // window is on screen, so the popup overlay keeps the clock running.
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRunning() }
        }
    }

    private func updateRunning() {
        guard let timer else { return }
        let shouldRun = NSApp?.occlusionState.contains(.visible) ?? true
        guard shouldRun == isPaused else { return }
        isPaused = !shouldRun
        // Moving the fire date pauses/resumes the repeating timer without
        // tearing it down; the next tick after resuming is immediate.
        timer.fireDate = shouldRun ? Date() : .distantFuture
    }
}

/// Shared animated image renderer for non-emote 7TV assets (badges and URL
/// paints). It uses the same decoded frame cache and common 30 FPS clock as
/// inline emotes so animated cosmetics don't create their own timers.
struct AnimatedImageView: View {
    let url: URL
    var isVisible = true
    var contentMode: ContentMode = .fit
    @Environment(\.isChatRowOnScreen) private var isRowOnScreen
    private let animationClock = EmoteAnimationClock.shared

    private struct LoadKey: Hashable {
        let asset: ObjectIdentifier
        let isVisible: Bool
        let onScreen: Bool
    }

    var body: some View {
        let asset = EmoteImageCache.shared.asset(for: url)
        Group {
            if isVisible, isRowOnScreen, let animation = asset.animation, animation.isAnimated {
                let elapsed = animationClock.now.timeIntervalSinceReferenceDate
                    .truncatingRemainder(dividingBy: max(animation.totalDuration, 0.01))
                renderedImage(animation.images[Self.frameIndex(at: elapsed, in: animation)])
            } else if isVisible, let image = asset.image {
                renderedImage(image)
            } else {
                Color.clear
            }
        }
        .task(id: LoadKey(asset: ObjectIdentifier(asset), isVisible: isVisible, onScreen: isRowOnScreen)) {
            guard isVisible else { return }
            await EmoteImageCache.shared.hold(asset, animated: isRowOnScreen)
        }
    }

    private static func frameIndex(at elapsed: TimeInterval, in frames: AnimatedImageFrames) -> Int {
        var elapsedInFrames = elapsed
        for (index, duration) in frames.durations.enumerated() {
            if elapsedInFrames < duration { return index }
            elapsedInFrames -= duration
        }
        return frames.images.count - 1
    }

    @ViewBuilder
    private func renderedImage(_ image: NSImage) -> some View {
        if contentMode == .fill {
            Image(nsImage: image).resizable().scaledToFill()
        } else {
            Image(nsImage: image).resizable().scaledToFit()
        }
    }
}
