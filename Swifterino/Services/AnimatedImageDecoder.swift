import AppKit
import ImageIO

/// Every decoded frame of an emote image, plus how long each frame should
/// stay on screen. A non-animated source just decodes to a single frame.
struct AnimatedImageFrames {
    let images: [NSImage]
    let durations: [TimeInterval]   // seconds, one per frame, same count as `images`
    let totalDuration: TimeInterval
    var isAnimated: Bool { images.count > 1 }

    init(images: [NSImage], durations: [TimeInterval]) {
        self.images = images
        self.durations = durations
        self.totalDuration = durations.reduce(0, +)
    }
}

/// Bitmaps produced off the main thread, already resized to chat height and
/// already decoded (no lazy decode left for the first draw). Wrapped into
/// `NSImage`s on the main actor by `EmoteImageCache`.
nonisolated struct DecodedEmoteImage: @unchecked Sendable {
    /// First frame; what a static (non-animating) emote shows.
    let first: CGImage
    /// Every kept frame, only when the caller asked for them and the source
    /// really is animated. `frames[0]` is the same image as `first`.
    let frames: [CGImage]
    let durations: [TimeInterval]
    /// Frame count of the source file (1 for a still image).
    let frameCount: Int
    /// Size of the source file. Lets the cache stop animating emotes whose
    /// file is too heavy, whatever the provider claimed (or didn't).
    let sourceByteCount: Int
}

/// Decodes emote images (PNG, GIF, static/animated WebP, APNG) via ImageIO.
///
/// Runs on a background thread. It uses plain CoreGraphics only, with no
/// `NSImage.lockFocus`, and asks ImageIO to decode immediately: a
/// `CGImage` is otherwise decoded lazily the first time it is drawn, which
/// is on the main thread in the middle of scrolling.
nonisolated enum AnimatedImageDecoder {
    /// A malformed or unusually large animated emote must not decode
    /// thousands of frames and make a long-running chat progressively lag.
    private static let maximumFrames = 120
    /// The shared animation clock ticks at 30 FPS, so frames beyond that rate
    /// are never shown: thinning them costs nothing visible.
    private static let displayFramesPerSecond = 30.0
    /// Upper bound for one animation's decoded frames, with a floor on the frame
    /// count: wide 7TV paint strips have big frames and must stay smooth.
    private static let maximumAnimationBytes = 4 * 1024 * 1024
    private static let minimumKeptFrames = 40

    static func decode(_ data: Data, pixelHeight: Int, wantFrames: Bool) -> DecodedEmoteImage? {
        // ImageIO hands back autoreleased property dictionaries and buffers;
        // pool threads would otherwise keep them until their next drain.
        autoreleasepool { decodeUnpooled(data, pixelHeight: pixelHeight, wantFrames: wantFrames) }
    }

    private static func decodeUnpooled(_ data: Data, pixelHeight: Int, wantFrames: Bool) -> DecodedEmoteImage? {
        let imageSource = CGImageSourceCreateWithData(data as CFData, nil)
        let frameCount = imageSource.map { CGImageSourceGetCount($0) } ?? 0

        var decodedFirst: CGImage?
        if let imageSource, frameCount > 0 {
            decodedFirst = decodeFrame(imageSource, index: 0, pixelHeight: pixelHeight)
        }
        if decodedFirst == nil {
            // Some valid files ImageIO refuses directly still open through
            // NSImage's own readers.
            if let image = NSImage(data: data), image.isValid, image.size.width > 0, image.size.height > 0 {
                decodedFirst = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            }
        }
        guard let rawFirst = decodedFirst, let first = normalized(rawFirst, pixelHeight: pixelHeight) else { return nil }

        guard wantFrames, let source = imageSource, frameCount > 1 else {
            return DecodedEmoteImage(first: first, frames: [], durations: [], frameCount: max(1, frameCount), sourceByteCount: data.count)
        }

        let delays = (0..<frameCount).map { frameDuration(source: source, index: $0) }
        let totalDuration = delays.reduce(0, +)
        let framesAtDisplayRate = max(2, Int((totalDuration * displayFramesPerSecond).rounded(.up)))
        let framesWithinBudget = max(minimumKeptFrames, maximumAnimationBytes / max(1, byteCost(of: first)))
        let keptFrames = min(frameCount, maximumFrames, framesAtDisplayRate, framesWithinBudget)
        let stride = max(1, Int((Double(frameCount) / Double(keptFrames)).rounded(.up)))
        var frames: [CGImage] = []
        var durations: [TimeInterval] = []
        frames.reserveCapacity(min(frameCount, maximumFrames))
        durations.reserveCapacity(min(frameCount, maximumFrames))

        var index = 0
        while index < frameCount {
            // A kept frame also carries the delays of the frames skipped
            // after it, so thinning a long animation doesn't speed it up.
            var duration: TimeInterval = 0
            for skipped in index..<min(index + stride, frameCount) {
                duration += delays[skipped]
            }

            let frame: CGImage?
            if index == 0 {
                frame = first
            } else if let raw = decodeFrame(source, index: index, pixelHeight: pixelHeight) {
                frame = normalized(raw, pixelHeight: pixelHeight)
            } else {
                frame = nil
            }

            if let frame {
                frames.append(frame)
                durations.append(duration)
            } else if !durations.isEmpty {
                // Keep the timeline intact when a frame can't be decoded.
                durations[durations.count - 1] += duration
            }
            index += stride
        }

        guard frames.count > 1 else {
            return DecodedEmoteImage(first: first, frames: [], durations: [], frameCount: frameCount, sourceByteCount: data.count)
        }
        return DecodedEmoteImage(first: first, frames: frames, durations: durations, frameCount: frameCount, sourceByteCount: data.count)
    }

    /// Approximate memory a decoded bitmap occupies.
    static func byteCost(of image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }

    /// Reads the per-frame delay from whichever animated-format dictionary
    /// ImageIO surfaces (GIF, animated WebP, or APNG), preferring the
    /// "unclamped" delay since some encoders write a clamped 0 there for
    /// very fast frames. Falls back to a sane default so a missing/zero
    /// delay never freezes the animation or causes a divide-by-zero later.
    private static func frameDuration(source: CGImageSource, index: Int) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any] else {
            return 0.1
        }

        if let gif = properties[kCGImagePropertyGIFDictionary as String] as? [String: Any] {
            if let delay = gif[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double, delay > 0 { return delay }
            if let delay = gif[kCGImagePropertyGIFDelayTime as String] as? Double, delay > 0 { return delay }
        }
        if let webp = properties[kCGImagePropertyWebPDictionary as String] as? [String: Any] {
            if let delay = webp[kCGImagePropertyWebPUnclampedDelayTime as String] as? Double, delay > 0 { return delay }
            if let delay = webp[kCGImagePropertyWebPDelayTime as String] as? Double, delay > 0 { return delay }
        }
        if let png = properties[kCGImagePropertyPNGDictionary as String] as? [String: Any] {
            if let delay = png[kCGImagePropertyAPNGUnclampedDelayTime as String] as? Double, delay > 0 { return delay }
            if let delay = png[kCGImagePropertyAPNGDelayTime as String] as? Double, delay > 0 { return delay }
        }
        return 0.1
    }

    /// One frame, decoded by ImageIO's thumbnail path at roughly the target
    /// size. Unlike `CGImageSourceCreateImageAtIndex` with
    /// `kCGImageSourceShouldCacheImmediately`, this path always hands back a
    /// fully composited RGBA bitmap, so frames of one animated WebP can't
    /// come out with a different channel layout from each other. Falls back
    /// to the plain full-size decode if the thumbnail can't be made.
    private static func decodeFrame(_ source: CGImageSource, index: Int, pixelHeight: Int) -> CGImage? {
        var longestSide = pixelHeight
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 {
            // Wide emotes: the limit applies to the longest side, which is
            // capped like the emote's slot (see `EmoteLayout`).
            let scaled = Int((Double(pixelHeight) * Double(max(width, height)) / Double(height)).rounded(.up))
            longestSide = width > height ? min(scaled, maxPixelWidth(forPixelHeight: pixelHeight)) : scaled
        }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, longestSide),
        ] as CFDictionary
        if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, thumbnailOptions) {
            return thumbnail
        }
        return CGImageSourceCreateImageAtIndex(source, index, nil)
    }

    private static func maxPixelWidth(forPixelHeight pixelHeight: Int) -> Int {
        max(1, Int((Double(pixelHeight) * Double(EmoteLayout.maxAspectRatio)).rounded(.up)))
    }

    /// Redraws into an eagerly-decoded sRGB bitmap `pixelHeight` pixels tall
    /// (aspect kept; thinner than that when it would exceed the width cap). Always draws, even when the size already
    /// matches, so every emote ends up in the same known pixel layout and
    /// colour space whatever ImageIO produced. Thread-safe (no AppKit drawing).
    private static func normalized(_ image: CGImage, pixelHeight: Int) -> CGImage? {
        guard image.width > 0, image.height > 0, pixelHeight > 0 else { return nil }
        var width = max(1, Int((Double(image.width) * Double(pixelHeight) / Double(image.height)).rounded()))
        var height = pixelHeight
        let widthLimit = maxPixelWidth(forPixelHeight: pixelHeight)
        if width > widthLimit {
            // Too wide for its slot: scale down to the width limit (aspect
            // kept) rather than up to full height.
            width = widthLimit
            height = max(1, Int((Double(image.height) * Double(widthLimit) / Double(image.width)).rounded()))
        }
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
