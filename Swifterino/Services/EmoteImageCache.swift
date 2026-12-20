import AppKit
import CryptoKit
import Observation
import os

// MARK: - Limits

nonisolated enum EmoteLimits {
    /// Animated emotes whose file is larger than this are shown as a still
    /// frame: decoding every frame of a multi-megabyte WebP costs far more
    /// than the emote is worth in a chat line. Tune here.
    static let maxAnimatedFileSize = 2 * 1024 * 1024
    /// Time-to-live of everything in `EmoteDiskCache` (emote files and the
    /// cached provider emote lists). Older entries are dropped at launch and
    /// are never used as a fallback.
    static let diskTTL: TimeInterval = 7 * 24 * 60 * 60
    /// At most this many emotes in one chat message animate; the rest show
    /// their first frame. Bounds decoded frames and redraws for emote spam.
    static let maxAnimatedPerMessage = 6
}

/// How an emote's shape maps to space in a chat line. Every emote gets a slot
/// `height` tall; its width follows the image's aspect ratio, but is capped.
/// Without the cap a hairline like a 384×4 divider asked for 96 line-heights
/// of width, which the line then squeezed back, stretching the image.
nonisolated enum EmoteLayout {
    /// Widest slot, as a multiple of the emote height.
    static let maxAspectRatio: CGFloat = 4

    /// The slot reserved in a line for an image of `aspect` (width / height).
    static func slotSize(aspect: CGFloat, height: CGFloat) -> CGSize {
        CGSize(width: height * min(max(aspect, 0.01), maxAspectRatio), height: height)
    }

    /// The image itself: aspect-fit inside its slot (so a very wide, thin
    /// image stays thin instead of filling the slot's height).
    static func imageSize(aspect: CGFloat, height: CGFloat) -> CGSize {
        let slot = slotSize(aspect: aspect, height: height)
        guard aspect > 0 else { return slot }
        return CGSize(width: slot.width, height: min(height, slot.width / aspect))
    }

    /// Largest rect with `aspect` that fits `bounds`, centred in it.
    static func fit(aspect: CGFloat, in bounds: CGRect) -> CGRect {
        guard aspect > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let width = min(bounds.width, bounds.height * aspect)
        let height = width / aspect
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }
}

/// Whether this Mac's ImageIO can read AVIF, and whether *animated* AVIF
/// has proven unreadable here. 7TV serves both AVIF and WebP; AVIF is only
/// requested when it is known to work, and every AVIF load can fall back to
/// the WebP file (see `EmoteImageLoader.load`).
nonisolated enum AVIFSupport {
    static let decodes: Bool = {
        (CGImageSourceCopyTypeIdentifiers() as? [String])?.contains("public.avif") ?? false
    }()

    /// Remembered per macOS version, so a failing system isn't probed again
    /// (download + decode + WebP fallback) for every animated emote on every
    /// launch, while an OS update gets a fresh chance.
    private static let defaultsKey = "emoteAnimatedAVIFFailedOnOS"
    private static let animatedFailed = OSAllocatedUnfairLock<Bool>(
        initialState: UserDefaults.standard.string(forKey: defaultsKey) == ProcessInfo.processInfo.operatingSystemVersionString
    )

    static var animatedWorks: Bool { decodes && !animatedFailed.withLock { $0 } }

    static func markAnimatedFailed() {
        animatedFailed.withLock { $0 = true }
        UserDefaults.standard.set(ProcessInfo.processInfo.operatingSystemVersionString, forKey: defaultsKey)
    }
}

/// A first frame that left the main cache for lack of budget, parked in an
/// `NSCache` so scrolling back doesn't need a disk read and a decode.
fileprivate final class SpilledStill {
    let image: NSImage
    let cost: Int
    let sourceFrameCount: Int
    let animationBlocked: Bool

    init(image: NSImage, cost: Int, sourceFrameCount: Int, animationBlocked: Bool) {
        self.image = image
        self.cost = cost
        self.sourceFrameCount = sourceFrameCount
        self.animationBlocked = animationBlocked
    }
}

/// What the provider told us about a file before it was downloaded.
fileprivate struct EmoteMediaHint {
    let frameCount: Int?
    let fileSize: Int?
}

// MARK: - Asset (one image per URL)

/// One emote image, identified by its URL.
///
/// Views observe only the asset they display, so an emote finishing its
/// download redraws exactly the views showing that emote. The old cache kept
/// every image in one observed dictionary, which made *every* emote view in
/// every chat redraw whenever *any* emote finished loading.
@Observable
final class EmoteAsset {
    let url: URL
    /// First frame at the current emote height. `nil` until it has loaded.
    fileprivate(set) var image: NSImage?
    /// Every frame, once decoded, for animated sources.
    fileprivate(set) var animation: AnimatedImageFrames?
    /// The server said the image doesn't exist, or the bytes can't be decoded.
    fileprivate(set) var hasFailed = false

    /// Views currently showing this asset (and how many of them animate it).
    /// Assets that are being shown are never evicted.
    @ObservationIgnored fileprivate var viewers = 0
    @ObservationIgnored fileprivate var animatedViewers = 0
    @ObservationIgnored fileprivate var sourceFrameCount = 1
    /// Provider-reported frame count / file size, when it gave any.
    @ObservationIgnored fileprivate var hint: EmoteMediaHint?
    /// The downloaded file turned out too heavy to animate.
    @ObservationIgnored fileprivate var animationBlocked = false
    /// The load now running was asked to decode every frame.
    @ObservationIgnored fileprivate var requestedFrames = false
    @ObservationIgnored fileprivate var cost = 0
    /// Bytes of the first frame alone: what `cost` falls back to when the
    /// other animation frames are dropped.
    @ObservationIgnored fileprivate var stillCost = 0
    @ObservationIgnored fileprivate var lastUsed: UInt64 = 0
    /// When the asset was last shown or released (`systemUptime`); drives expiry.
    @ObservationIgnored fileprivate var lastUsedAt: TimeInterval = 0
    /// Only ever shown by the emote picker, so it expires quickly once the
    /// picker is closed or scrolled away. Showing it in a chat clears this.
    @ObservationIgnored fileprivate var shortLived = false
    @ObservationIgnored fileprivate var usedByChat = false
    @ObservationIgnored fileprivate var state = EmoteLoadState.idle
    @ObservationIgnored fileprivate var failureCount = 0
    @ObservationIgnored fileprivate var failedAt: Date?

    init(url: URL) {
        self.url = url
    }

    /// An asset revived from the second-tier cache: its first frame is ready.
    fileprivate init(url: URL, restoring still: SpilledStill) {
        self.url = url
        self.image = still.image
        self.cost = still.cost
        self.stillCost = still.cost
        self.sourceFrameCount = still.sourceFrameCount
        self.animationBlocked = still.animationBlocked
    }

    /// False for files over `EmoteLimits.maxAnimatedFileSize` (known from the
    /// provider up front, or from the download itself).
    fileprivate var animationAllowed: Bool {
        !animationBlocked && (hint?.fileSize ?? 0) <= EmoteLimits.maxAnimatedFileSize
    }

    /// Memory held only by the extra animation frames (0 without an animation).
    fileprivate var animationExtraCost: Int {
        animation == nil ? 0 : max(0, cost - stillCost)
    }
}

fileprivate enum EmoteLoadState {
    case idle, queued, loading
}

// MARK: - Cache

/// Loads emote images once, keeps them decoded at chat-line height, and
/// shares them between every view that shows them.
///
/// Pipeline for one image: persistent disk cache → (miss) network download →
/// decode + resize on a background thread → publish on the main actor. Only
/// the final publish touches the main thread. Everything before it used to
/// run there, because the module's default isolation is the main actor and a
/// `Task {}` inherits it.
@Observable
final class EmoteImageCache {
    static let shared = EmoteImageCache()

    /// Height inline emote images are decoded at, from Settings ▸ Appearance
    /// (default 27 pt). Changed only through `setTargetHeight(_:)`.
    private(set) var targetHeight: CGFloat = CGFloat(AppSettings.shared.emoteSize)

    @ObservationIgnored private var assets: [URL: EmoteAsset] = [:]
    /// Bumped whenever the caches are emptied, so a download or decode that
    /// started earlier can't store a result at the old size afterwards.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var useCounter: UInt64 = 0
    /// URLs waiting for a download slot. Last in, first out: the emote a
    /// view asked for most recently is the one most likely still on screen.
    @ObservationIgnored private var pendingLoads: [URL] = []
    @ObservationIgnored private var activeLoads = 0
    @ObservationIgnored private var memoryUsed = 0
    /// width / height of every emote image decoded so far. Tiny, never
    /// evicted: it lets a view reserve the exact size of an emote (e.g. a
    /// Twitch or BTTV one, whose API reports no dimensions) the next time it
    /// is shown, even after its bitmap left the memory cache.
    @ObservationIgnored private var aspectByURL: [URL: CGFloat] = [:]
    /// Second tier: first frames evicted for budget reasons. `NSCache` keyed
    /// by the emote's file URL (which contains the emote ID, provider and
    /// size, so a different size never matches). The system purges it on its
    /// own under memory pressure; hard limits keep it small regardless.
    @ObservationIgnored private let spillover: NSCache<NSURL, SpilledStill> = {
        let cache = NSCache<NSURL, SpilledStill>()
        cache.name = "Swifterino.EmoteStills"
        cache.totalCostLimit = 8 * 1024 * 1024
        cache.countLimit = 300
        return cache
    }()
    /// Pixels per point images are decoded at: the sharpest *window* of the
    /// app (not every attached display). `nil` until the first decode.
    @ObservationIgnored private var pixelScale: CGFloat?

    // Deliberately modest: cdn.7tv.app is slow (100-250 ms per request for most of
    // the world) and flooding it makes requests time out together. A few at a
    // time finish faster overall, and never exceed the session's connection limit.
    private let maxConcurrentLoads = 8
    /// Decoded pixels kept in memory (assets in view don't count against
    /// eviction, they are simply never evicted).
    private let memoryBudget = 48 * 1024 * 1024
    /// Decoded animation frames kept for emotes nobody is animating right now
    /// (scrolled out of view, or in an inactive pane), so scrolling back
    /// resumes at once. Beyond this the least recently used frames are
    /// dropped and only the first frame stays. Emotes being animated are
    /// never touched.
    private let dormantAnimationBudget = 12 * 1024 * 1024
    @ObservationIgnored private var dormantAnimationBytes = 0
    /// Unused decoded images expire by age, not only when the budget is
    /// exceeded. The sweep timer only runs while something unused is cached.
    @ObservationIgnored private var sweepTask: Task<Void, Never>?
    private static let sweepInterval: Duration = .seconds(30)
    private static let idleLifetime: TimeInterval = 180
    private static let shortLivedLifetime: TimeInterval = 20

    init() {
        Task.detached(priority: .background) { EmoteDiskCache.shared.prune() }
        MemoryPressureMonitor.shared.register(self)
        // A window moved to a display of another density: re-decode at the
        // density it now needs (sharper, or without wasted pixels).
        for name in [NSWindow.didChangeBackingPropertiesNotification, NSWindow.didChangeScreenNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshPixelScale() }
            }
        }
    }

    // MARK: Public API

    /// The asset for a URL. Cheap and side-effect free (no loading), so views
    /// may call it from `body`. Show it with `hold(_:animated:)`.
    func asset(for url: URL) -> EmoteAsset {
        if let existing = assets[url] { return existing }
        let asset: EmoteAsset
        if let still = spillover.object(forKey: url as NSURL) {
            spillover.removeObject(forKey: url as NSURL)
            asset = EmoteAsset(url: url, restoring: still)
            memoryUsed += still.cost
            touch(asset)
            // Nobody holds it yet; make sure it can still expire.
            scheduleExpirySweep()
        } else {
            asset = EmoteAsset(url: url)
        }
        assets[url] = asset
        return asset
    }

    /// Same as `asset(for:)`, and remembers what the provider reported about
    /// the file (frame count, size) so the cache can skip needless work.
    func asset(for emote: EmoteInfo) -> EmoteAsset {
        let asset = asset(for: emote.imageURL)
        if asset.hint == nil, emote.frameCount != nil || emote.fileSize != nil {
            asset.hint = EmoteMediaHint(frameCount: emote.frameCount, fileSize: emote.fileSize)
            if asset.image == nil, let frames = emote.frameCount { asset.sourceFrameCount = max(1, frames) }
        }
        return asset
    }

    /// width / height of an emote image seen before, if any.
    func aspectRatio(for url: URL) -> CGFloat? {
        aspectByURL[url]
    }

    /// Keeps `asset` loaded, and protected from eviction, for as long as the
    /// calling task lives. Views run this from `.task(id:)`: SwiftUI cancels
    /// the task when the view disappears or the id changes, which releases it.
    func hold(_ asset: EmoteAsset, animated: Bool, shortLived: Bool = false) async {
        retain(asset, animated: animated, shortLived: shortLived)
        defer { release(asset, animated: animated) }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    /// Re-decodes every emote at a new height. Downloaded bytes stay in the
    /// disk cache, so images only need decoding again, not downloading.
    func setTargetHeight(_ height: CGFloat) {
        guard abs(height - targetHeight) >= 0.5 else { return }
        targetHeight = height
        resetMemoryCaches()
    }

    /// Settings ▸ Account ▸ Clear Cached Data: forgets every decoded image
    /// and every downloaded emote file.
    func clearAll() {
        EmoteDiskCache.shared.removeAll()
        // Emote files downloaded by older builds lived in a URLCache.
        URLCache(memoryCapacity: 0, diskCapacity: 200 * 1024 * 1024, directory: nil).removeAllCachedResponses()
        resetMemoryCaches()
    }

    /// Size of the downloaded-image cache, for Settings.
    var diskUsageDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(EmoteDiskCache.shared.usage()), countStyle: .file)
    }

    // MARK: Viewers

    func retain(_ asset: EmoteAsset, animated: Bool, shortLived: Bool = false) {
        if shortLived {
            if !asset.usedByChat { asset.shortLived = true }
        } else {
            asset.usedByChat = true
            asset.shortLived = false
        }
        asset.viewers += 1
        if animated {
            // Its frames are in use again: no longer a trim candidate.
            if asset.animatedViewers == 0 { dormantAnimationBytes -= asset.animationExtraCost }
            asset.animatedViewers += 1
        }
        touch(asset)
        requestLoad(asset)
    }

    func release(_ asset: EmoteAsset, animated: Bool) {
        asset.viewers = max(0, asset.viewers - 1)
        var animationBecameDormant = false
        if animated, asset.animatedViewers > 0 {
            asset.animatedViewers -= 1
            if asset.animatedViewers == 0, asset.animation != nil {
                dormantAnimationBytes += asset.animationExtraCost
                animationBecameDormant = true
            }
        }
        touch(asset)
        if animationBecameDormant { trimDormantAnimations() }
        if asset.viewers == 0 {
            trimIfNeeded()
            scheduleExpirySweep()
        }
    }

    private func touch(_ asset: EmoteAsset) {
        useCounter &+= 1
        asset.lastUsed = useCounter
        asset.lastUsedAt = ProcessInfo.processInfo.systemUptime
    }

    // MARK: Loading

    private func needsLoad(_ asset: EmoteAsset) -> Bool {
        if asset.image == nil { return true }
        return asset.animatedViewers > 0 && asset.animationAllowed
            && asset.sourceFrameCount > 1 && asset.animation == nil
    }

    private func requestLoad(_ asset: EmoteAsset) {
        guard asset.state == .idle, needsLoad(asset) else { return }
        // A missing/undecodable image is only tried again after a cool-down.
        if asset.hasFailed, let failedAt = asset.failedAt, Date().timeIntervalSince(failedAt) < 300 { return }
        asset.state = .queued
        pendingLoads.append(asset.url)
        pumpQueue()
    }

    private func pumpQueue() {
        while activeLoads < maxConcurrentLoads, let url = pendingLoads.popLast() {
            guard let asset = assets[url], asset.state == .queued else { continue }
            // Scrolled out of view before its turn came: don't fetch it.
            guard asset.viewers > 0 else {
                asset.state = .idle
                continue
            }
            start(asset)
        }
    }

    private func start(_ asset: EmoteAsset) {
        asset.state = .loading
        activeLoads += 1
        let generation = self.generation
        let height = targetHeight
        let pixelHeight = max(1, Int((height * currentPixelScale()).rounded()))
        // Still emotes are decoded once: the first pass learns the frame
        // count, so a still never gets a second pass. An emote whose
        // frame count is not known yet gets two: the still frame first (fast,
        // so it appears at once), then the full animation. An emote the
        // provider already reported as animated skips the extra pass and
        // decodes everything at once (its space is reserved meanwhile). Files
        // over `EmoteLimits.maxAnimatedFileSize` never decode frames.
        let wantFrames = asset.animatedViewers > 0 && asset.animationAllowed
            && (asset.image != nil || asset.sourceFrameCount > 1)
        asset.requestedFrames = wantFrames
        let url = asset.url
        let expectsAnimation = (asset.hint?.frameCount ?? 1) > 1

        Task { [weak self, asset] in
            let result = await EmoteImageLoader.load(
                url, pixelHeight: pixelHeight, wantFrames: wantFrames, expectsAnimation: expectsAnimation
            )
            self?.finish(asset, generation: generation, height: height, result: result)
        }
    }

    private func finish(
        _ asset: EmoteAsset,
        generation: Int,
        height: CGFloat,
        result: Result<DecodedEmoteImage, EmoteImageLoader.Failure>
    ) {
        activeLoads = max(0, activeLoads - 1)
        defer { pumpQueue() }
        // The caches were emptied (new emote size, or cleared) while this
        // ran; `resetMemoryCaches` already queued whatever is still visible.
        guard generation == self.generation else { return }
        asset.state = .idle

        switch result {
        case .success(let decoded):
            asset.failureCount = 0
            asset.hasFailed = false
            asset.failedAt = nil
            apply(decoded, to: asset, height: height)
            // E.g. an animated view appeared while the still frame loaded.
            if asset.viewers > 0 { requestLoad(asset) }
            trimDormantAnimations()
            trimIfNeeded()
            // Finished after its viewer left: it still has to expire.
            if asset.viewers == 0 { scheduleExpirySweep() }
        case .failure(.transient):
            asset.failureCount += 1
            if asset.viewers > 0 { scheduleRetry(for: asset) }
        case .failure(.notFound), .failure(.undecodable):
            asset.hasFailed = true
            asset.failedAt = Date()
        }
    }

    /// Network/CDN hiccups: 2 s, 4 s, 8 s … at most a minute apart, for as
    /// long as the emote is on screen. (The old code retried every failure
    /// forever, even a 404, and any view redraw skipped its delay.)
    private func scheduleRetry(for asset: EmoteAsset) {
        let delay = min(60.0, 2.0 * pow(2.0, Double(max(0, asset.failureCount - 1))))
        let generation = self.generation
        Task { [weak self, weak asset] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, let asset, generation == self.generation, asset.viewers > 0 else { return }
            self.requestLoad(asset)
        }
    }

    private func apply(_ decoded: DecodedEmoteImage, to asset: EmoteAsset, height: CGFloat) {
        let size = Self.pointSize(of: decoded.first, height: height)
        var bytes = AnimatedImageDecoder.byteCost(of: decoded.first)
        asset.sourceFrameCount = decoded.frameCount
        // Too heavy, or frames were asked for and none came back (damaged
        // file): stop here instead of asking again forever.
        if decoded.sourceByteCount > EmoteLimits.maxAnimatedFileSize
            || (asset.requestedFrames && decoded.frames.isEmpty && decoded.frameCount > 1) {
            asset.animationBlocked = true
        }
        if decoded.first.height > 0 {
            aspectByURL[asset.url] = CGFloat(decoded.first.width) / CGFloat(decoded.first.height)
        }

        // Whatever animation the asset held before is replaced (or kept):
        // take its extra bytes out of the dormant total, add them back below.
        if asset.animatedViewers == 0 { dormantAnimationBytes -= asset.animationExtraCost }
        asset.stillCost = AnimatedImageDecoder.byteCost(of: decoded.first)

        if decoded.frames.isEmpty {
            asset.image = NSImage(cgImage: decoded.first, size: size)
            // A still pass doesn't discard frames that are already decoded.
            if asset.animation != nil { bytes = max(bytes, asset.cost) }
        } else {
            let images = decoded.frames.map { NSImage(cgImage: $0, size: size) }
            asset.animation = AnimatedImageFrames(images: images, durations: decoded.durations)
            asset.image = images[0]
            bytes = decoded.frames.reduce(0) { $0 + AnimatedImageDecoder.byteCost(of: $1) }
        }
        memoryUsed += bytes - asset.cost
        asset.cost = bytes
        if asset.animatedViewers == 0 { dormantAnimationBytes += asset.animationExtraCost }
    }

    // MARK: Memory

    private func resetMemoryCaches() {
        generation &+= 1
        spillover.removeAllObjects()
        pendingLoads.removeAll()
        memoryUsed = 0
        dormantAnimationBytes = 0
        for (url, asset) in assets {
            asset.image = nil
            asset.animation = nil
            asset.cost = 0
            asset.stillCost = 0
            asset.sourceFrameCount = max(1, asset.hint?.frameCount ?? 1)
            asset.state = .idle
            asset.failureCount = 0
            asset.hasFailed = false
            asset.failedAt = nil
            if asset.viewers == 0 { assets.removeValue(forKey: url) }
        }
        // What remains is on screen: decode it again.
        for asset in assets.values { requestLoad(asset) }
    }

    /// Evicts least-recently-used decoded images beyond the budget, but never
    /// one a view is showing. (The old count-based limits (400 still /
    /// 100 animated) evicted visible emotes in busy multi-chat layouts; each
    /// eviction re-downloaded and re-decoded one, which evicted the next.)
    private func trimIfNeeded() {
        if assets.count > 3000 {
            for (url, asset) in assets where asset.viewers == 0 && asset.state == .idle && asset.cost == 0 {
                assets.removeValue(forKey: url)
            }
        }
        guard memoryUsed > memoryBudget else { return }

        evictIdleAssets(downTo: memoryBudget * 3 / 4, spill: true)
    }

    /// Evicts least-recently-used decoded images until `memoryUsed` is at most
    /// `target`. Only idle assets: one that is queued or decoding would still
    /// publish its result into an asset the cache no longer knows, and that
    /// result's bytes would count against the budget forever.
    private func evictIdleAssets(downTo target: Int, spill: Bool = false) {
        let victims = assets.values
            .filter { $0.viewers == 0 && $0.state == .idle && $0.cost > 0 }
            .sorted { $0.lastUsed < $1.lastUsed }
        for asset in victims {
            if memoryUsed <= target { break }
            evict(asset, spill: spill)
        }
    }

    /// `spill`: park the first frame in the second-tier `NSCache`. Only for
    /// budget evictions; age expiry and memory-pressure trims must really free.
    private func evict(_ asset: EmoteAsset, spill: Bool = false) {
        // No viewers, so any animation it holds is counted as dormant.
        dormantAnimationBytes -= asset.animationExtraCost
        memoryUsed -= asset.cost
        if spill, let image = asset.image, asset.stillCost > 0 {
            spillover.setObject(
                SpilledStill(
                    image: image, cost: asset.stillCost,
                    sourceFrameCount: asset.sourceFrameCount, animationBlocked: asset.animationBlocked
                ),
                forKey: asset.url as NSURL,
                cost: asset.stillCost
            )
        }
        asset.cost = 0
        asset.stillCost = 0
        assets.removeValue(forKey: asset.url)
    }

    // MARK: Expiry

    private func scheduleExpirySweep() {
        guard sweepTask == nil else { return }
        sweepTask = Task { [weak self] in
            try? await Task.sleep(for: Self.sweepInterval)
            guard let self else { return }
            self.sweepTask = nil
            if self.expireUnusedAssets() { self.scheduleExpirySweep() }
        }
    }

    /// Evicts idle images nobody has shown for their lifetime (`allShortLived`
    /// also takes every picker-only image at once). Returns whether unused
    /// images remain, i.e. whether another sweep is needed.
    @discardableResult
    private func expireUnusedAssets(allShortLived: Bool = false) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        var freed = 0
        var remaining = false
        for asset in Array(assets.values) where asset.viewers == 0 && asset.state == .idle && asset.cost > 0 {
            let lifetime = asset.shortLived ? Self.shortLivedLifetime : Self.idleLifetime
            if (allShortLived && asset.shortLived) || now - asset.lastUsedAt >= lifetime {
                freed += asset.cost
                evict(asset)
            } else {
                remaining = true
            }
        }
        if freed >= 8 * 1024 * 1024 { MemoryPressureMonitor.returnFreedMemoryToSystem() }
        return remaining
    }

    /// The emote picker closed: its thumbnails are no longer needed.
    func releasePickerImages() {
        expireUnusedAssets(allShortLived: true)
    }

    /// Drops the decoded frames (not the first one) of the least recently used
    /// emotes nobody is animating, once those frames exceed their own budget.
    /// Animation frames are by far the heaviest part of the cache, and rows
    /// that merely sit in the lazy stack off screen must not pin them.
    private func trimDormantAnimations() {
        guard dormantAnimationBytes > dormantAnimationBudget else { return }
        dropDormantAnimations(downTo: dormantAnimationBudget * 3 / 4)
    }

    private func dropDormantAnimations(downTo target: Int) {
        let candidates = assets.values
            .filter { $0.animation != nil && $0.animatedViewers == 0 }
            .sorted { $0.lastUsed < $1.lastUsed }
        for asset in candidates {
            if dormantAnimationBytes <= target { break }
            let extra = asset.animationExtraCost
            dormantAnimationBytes -= extra
            memoryUsed -= extra
            asset.cost = asset.stillCost
            // `image` still holds the first frame, so the emote stays on
            // screen as a still; `needsLoad` decodes the frames again if a
            // view animates it later.
            asset.animation = nil
        }
    }

    // MARK: Helpers

    /// Pixels per point to decode at: the sharpest display an app window is
    /// actually on. Falls back to the main display before any window exists.
    private static func sharpestScale() -> CGFloat {
        let windowScales = (NSApp?.windows ?? []).filter { $0.isVisible && !$0.isMiniaturized }.map(\.backingScaleFactor)
        return max(1, windowScales.max() ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    private func currentPixelScale() -> CGFloat {
        if let pixelScale { return pixelScale }
        let scale = Self.sharpestScale()
        pixelScale = scale
        return scale
    }

    private func refreshPixelScale() {
        guard let current = pixelScale else { return }   // nothing decoded yet
        let scale = Self.sharpestScale()
        guard scale != current else { return }
        pixelScale = scale
        resetMemoryCaches()
    }

    private static func pointSize(of image: CGImage, height: CGFloat) -> NSSize {
        let aspect = CGFloat(image.width) / CGFloat(max(1, image.height))
        return EmoteLayout.imageSize(aspect: aspect, height: height)
    }
}

// MARK: - Loader (off the main actor)

/// Fetches an emote's bytes (disk cache first, then the network) and decodes
/// them. Nothing here touches the main thread except awaiting.
nonisolated enum EmoteImageLoader {
    nonisolated enum Failure: Error {
        /// Network trouble, throttling, 5xx: worth trying again soon.
        case transient
        /// 404 and friends: retrying won't help.
        case notFound
        /// The bytes arrived but aren't an image we can read.
        case undecodable
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        // Offline or mid-DNS-change: wait for connectivity instead of failing.
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 45
        // Caching is `EmoteDiskCache`'s job; don't store every file twice.
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    private static let legacyCache = URLCache(memoryCapacity: 0, diskCapacity: 200 * 1024 * 1024, directory: nil)

    /// Loads `url`; an `.avif` that cannot be read here (undecodable, missing,
    /// or an animated emote that decodes to one frame) is replaced by the
    /// same emote's `.webp` file, which every provider also serves.
    static func load(
        _ url: URL, pixelHeight: Int, wantFrames: Bool, expectsAnimation: Bool
    ) async -> Result<DecodedEmoteImage, Failure> {
        let result = await loadFile(url, pixelHeight: pixelHeight, wantFrames: wantFrames)
        guard url.pathExtension.lowercased() == "avif" else { return result }

        switch result {
        case .failure(.undecodable), .failure(.notFound):
            break
        case .success(let decoded) where expectsAnimation && decoded.frameCount <= 1:
            // ImageIO opened the file but not its animation.
            AVIFSupport.markAnimatedFailed()
            EmoteDiskCache.shared.remove(url)
        default:
            return result
        }
        let webp = url.deletingPathExtension().appendingPathExtension("webp")
        return await loadFile(webp, pixelHeight: pixelHeight, wantFrames: wantFrames)
    }

    private static func loadFile(_ url: URL, pixelHeight: Int, wantFrames: Bool) async -> Result<DecodedEmoteImage, Failure> {
        // Disk cache first; failing that, the URLCache older builds filled, so
        // updating doesn't mean downloading every emote again.
        let cached = await Task.detached(priority: .userInitiated) { () -> (data: Data, legacy: Bool)? in
            if let data = EmoteDiskCache.shared.data(for: url) { return (data, false) }
            if let response = legacyCache.cachedResponse(for: URLRequest(url: url)),
               let http = response.response as? HTTPURLResponse, http.statusCode == 200,
               !response.data.isEmpty {
                return (response.data, true)
            }
            return nil
        }.value

        let data: Data
        let downloaded: Bool
        if let cached {
            data = cached.data
            // Legacy bytes are persisted to the new cache once they decode.
            downloaded = cached.legacy
        } else {
            switch await download(url) {
            case .success(let bytes):
                data = bytes
                downloaded = true
            case .failure(let failure):
                return .failure(failure)
            }
        }

        // Too heavy to animate: decode the still frame only.
        let framesWanted = wantFrames && data.count <= EmoteLimits.maxAnimatedFileSize
        // `.medium` (QoS default), not `.userInitiated`: ImageIO hands work to
        // its own default-QoS threads and waits for it, which at a higher QoS
        // is a priority inversion (Xcode's "Hang Risk").
        let decoded = await Task.detached(priority: .medium) { () -> DecodedEmoteImage? in
            guard let decoded = AnimatedImageDecoder.decode(data, pixelHeight: pixelHeight, wantFrames: framesWanted) else {
                return nil
            }
            // Only files that really decode are worth keeping.
            if downloaded { EmoteDiskCache.shared.store(data, for: url) }
            return decoded
        }.value

        if let decoded { return .success(decoded) }
        if downloaded { return .failure(.undecodable) }
        // A damaged cache file: drop it so the next attempt downloads again.
        EmoteDiskCache.shared.remove(url)
        return .failure(.transient)
    }

    /// One attempt per call. A failed download must give its slot back at
    /// once; `EmoteImageCache` schedules the retry with a backoff. (Retrying
    /// in here kept a slot busy for a minute or more per stalled request,
    /// and a few stalled requests blocked every other emote.)
    private static func download(_ url: URL) async -> Result<Data, Failure> {
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { return .failure(.transient) }
            switch http.statusCode {
            case 200..<300:
                return data.isEmpty ? .failure(.undecodable) : .success(data)
            case 408, 429:
                return .failure(.transient)
            case 400..<500:
                return .failure(.notFound)
            default:
                return .failure(.transient)
            }
        } catch {
            return .failure(.transient)
        }
    }
}

// MARK: - Disk cache

/// Persistent store of the raw emote files, keyed by URL. A relaunch reads emotes from here instead of the
/// network. The previous design relied on `URLCache`, whose storage depends
/// on each CDN's cache headers and which still needed an async round trip
/// through the URL loading system per emote.
///
/// Files older than `EmoteLimits.diskTTL` (7 days) are dropped, and the folder is trimmed to a size
/// limit, both at launch.
nonisolated final class EmoteDiskCache: Sendable {
    static let shared = EmoteDiskCache()

    private let directory: URL
    private let sizeLimit = 400 * 1024 * 1024
    private let maxAge = EmoteLimits.diskTTL

    private init() {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        directory = base
            .appendingPathComponent("Swifterino", isDirectory: true)
            .appendingPathComponent("Emotes", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func fileURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    func data(for url: URL) -> Data? {
        try? Data(contentsOf: fileURL(for: url), options: .mappedIfSafe)
    }

    /// Like `data(for:)`, but `nil` once the entry is older than `maxAge`.
    func freshData(for url: URL, maxAge: TimeInterval) -> Data? {
        let file = fileURL(for: url)
        guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
              Date().timeIntervalSince(modified) <= maxAge else { return nil }
        return try? Data(contentsOf: file, options: .mappedIfSafe)
    }

    func store(_ data: Data, for url: URL) {
        guard !data.isEmpty else { return }
        let target = fileURL(for: url)
        do {
            try data.write(to: target, options: .atomic)
        } catch {
            // The folder may have been removed behind our back.
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: target, options: .atomic)
        }
    }

    func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: fileURL(for: url))
    }

    func removeAll() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func usage() -> Int {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return files.reduce(0) { total, file in
            total + ((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    func prune() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-maxAge)
        var entries: [(url: URL, size: Int, date: Date)] = []
        var total = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let size = values?.fileSize ?? 0
            let date = values?.contentModificationDate ?? Date.distantPast
            if date < cutoff {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            entries.append((url: file, size: size, date: date))
            total += size
        }

        guard total > sizeLimit else { return }
        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if total <= sizeLimit * 8 / 10 { break }
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }
}

// MARK: - Memory pressure

extension EmoteImageCache: MemoryTrimmable {
    /// Decoded frames and bitmaps are rebuilt from the disk cache on demand, so
    /// everything nobody is showing can go. Emotes on screen are never touched.
    func trimMemory(_ level: MemoryTrimLevel) {
        spillover.removeAllObjects()
        dropDormantAnimations(downTo: 0)
        switch level {
        case .idle: expireUnusedAssets()
        case .warning: evictIdleAssets(downTo: memoryBudget / 4)
        case .critical: evictIdleAssets(downTo: 0)
        }
    }
}
