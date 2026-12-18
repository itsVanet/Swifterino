import SwiftUI
import AppKit

/// A left-to-right, top-to-bottom wrapping layout — used so a chat message
/// can mix plain text with inline emote views (some of them animated, via
/// `AnimatedEmoteView`) and still wrap naturally at the available width,
/// the way a paragraph of text would.
///
/// This replaces the previous approach of concatenating everything into one
/// `Text` (using `Text(Image(nsImage:))` for emotes), which rendered emotes
/// as a static baked-in glyph with no way to animate them.
/// Marks a flow item as an overlay: it is drawn on top of the item before it
/// (centered on it) and takes no space of its own — a zero-width emote.
private nonisolated struct FlowOverlayKey: LayoutValueKey {
    static let defaultValue = false
}

extension View {
    /// See `FlowOverlayKey`. Only meaningful on a direct child of `FlowLayout`.
    func flowOverlay(_ isOverlay: Bool) -> some View {
        layoutValue(key: FlowOverlayKey.self, value: isOverlay)
    }
}

/// Numbers a flow item that takes part in text selection (see
/// `ChatSelection.swift`); `FlowLayout` reports where it put it. -1 = not selectable.
private nonisolated struct FlowSelectionTagKey: LayoutValueKey {
    static let defaultValue: Int = -1
}

extension View {
    /// Tags a direct child of `FlowLayout` for text selection. A negative tag
    /// leaves the item out.
    func flowSelectable(_ tag: Int) -> some View {
        layoutValue(key: FlowSelectionTagKey.self, value: tag)
    }
}

/// A run of consecutive plain words drawn by ONE view instead of one `Text`
/// per word. `FlowLayout` still wraps it word by word, inline with the items
/// around it, exactly as if every word were its own item: it measures the words
/// from `widths`, decides where each goes, and writes the result into `box`;
/// the run's view (`ChatWordRunCanvas`) just paints the pieces.
nonisolated struct FlowRun {
    let words: [String]
    /// Natural width of each word at `fontSize`.
    let widths: [CGFloat]
    /// Selection tag of the first word (the others follow), or -1 for none.
    let tagBase: Int
    let lineHeight: CGFloat
    let fontSize: CGFloat
    let box: FlowRunBox
}

/// One painted piece of a run: a word, or a slice of a word wider than the line.
nonisolated struct FlowRunPiece {
    let wordIndex: Int
    let text: String
    /// Relative to the layout's top-left corner.
    let origin: CGPoint
}

/// Written by `FlowLayout`, read when the run's canvas draws. Nothing observes it.
final class FlowRunBox {
    var pieces: [FlowRunPiece] = []
}

private nonisolated struct FlowRunKey: LayoutValueKey {
    static var defaultValue: FlowRun? { nil }
}

extension View {
    /// Marks a direct child of `FlowLayout` as a word run (see `FlowRun`).
    func flowRun(_ run: FlowRun) -> some View {
        layoutValue(key: FlowRunKey.self, value: run)
    }
}

/// Text measurements for word runs, cached: a word is measured once per size.
enum ChatTextMetrics {
    private static let widths: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 40_000
        return cache
    }()

    static func width(of text: String, size: CGFloat) -> CGFloat {
        let key = "\(Int(size * 10))|\(text)" as NSString
        if let cached = widths.object(forKey: key) { return CGFloat(cached.doubleValue) }
        let width = ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size)]).width)
        widths.setObject(NSNumber(value: Double(width)), forKey: key)
        return width
    }

    static func lineHeight(size: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: size)
        return ceil(font.ascender - font.descender + font.leading)
    }
}

/// Where `FlowLayout` last placed each tagged item, relative to the layout's
/// own top-left corner. A plain class nothing observes: the layout writes it,
/// the chat selection reads it.
final class FlowFrameRecorder {
    var frames: [Int: CGRect] = [:]
}

struct FlowLayout: Layout {
    var horizontalSpacing: CGFloat = 4
    var verticalSpacing: CGFloat = 2
    /// When set, receives the frame of every item tagged with `flowSelectable`.
    var recorder: FlowFrameRecorder? = nil

    /// Each subview's natural (`.unspecified`) size, measured once per layout
    /// context. `sizeThatFits` and `placeSubviews` used to ask every word and
    /// emote for it again — two to three times each per pass, for every row
    /// that scrolls into view. SwiftUI rebuilds the cache whenever the
    /// subviews or the environment (font, size) change, so it never goes stale.
    struct Cache {
        var natural: [CGSize] = []
        /// The word run of each subview, `nil` for an ordinary item.
        var runs: [FlowRun?] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        var cache = Cache()
        updateCache(&cache, subviews: subviews)
        return cache
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.runs = subviews.map { $0[FlowRunKey.self] }
        // A run is measured from its word widths, never as a view.
        cache.natural = zip(subviews, cache.runs).map { subview, run in
            run == nil ? subview.sizeThatFits(.unspecified) : .zero
        }
    }

    /// Lays out the words of a run starting at (`x`, `y`) like individual
    /// items: same wrapping rule, spacing and top alignment as ordinary items.
    /// `x` is where the next item would start (so it already includes the
    /// trailing spacing), 0 at the start of a line. `place` receives every
    /// painted piece and the frame of each word.
    private static func advance(
        _ run: FlowRun,
        maxWidth: CGFloat,
        horizontalSpacing: CGFloat,
        verticalSpacing: CGFloat,
        x: inout CGFloat,
        y: inout CGFloat,
        lineHeight: inout CGFloat,
        maxExtent: inout CGFloat,
        place: ((_ wordIndex: Int, _ piece: FlowRunPiece, _ wordFrame: CGRect, _ isLastPiece: Bool) -> Void)?
    ) {
        let height = run.lineHeight
        for (index, word) in run.words.enumerated() {
            let width = run.widths[index]
            if maxWidth.isFinite, width > maxWidth {
                // One word wider than the whole line (a raw URL): it breaks
                // by character across lines, like a wrapping `Text` would.
                if x > 0 {
                    x = 0
                    y += lineHeight + verticalSpacing
                    lineHeight = 0
                }
                var chunks: [String] = []
                var current = ""
                for character in word {
                    let candidate = current + String(character)
                    if !current.isEmpty, ChatTextMetrics.width(of: candidate, size: run.fontSize) > maxWidth {
                        chunks.append(current)
                        current = String(character)
                    } else {
                        current = candidate
                    }
                }
                if !current.isEmpty { chunks.append(current) }
                let frame = CGRect(x: 0, y: y, width: maxWidth, height: height * CGFloat(max(1, chunks.count)))
                for (chunkIndex, chunk) in chunks.enumerated() {
                    let piece = FlowRunPiece(
                        wordIndex: index, text: chunk,
                        origin: CGPoint(x: 0, y: y + CGFloat(chunkIndex) * height)
                    )
                    place?(index, piece, frame, chunkIndex == chunks.count - 1)
                }
                y += height * CGFloat(max(0, chunks.count - 1))
                lineHeight = height
                x = maxWidth + horizontalSpacing   // the next item starts a new line
                maxExtent = max(maxExtent, maxWidth)
                continue
            }
            if x > 0, maxWidth.isFinite, x + width > maxWidth {
                x = 0
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            if let place {
                let piece = FlowRunPiece(wordIndex: index, text: word, origin: CGPoint(x: x, y: y))
                place(index, piece, CGRect(x: x, y: y, width: width, height: height), true)
            }
            x += width + horizontalSpacing
            lineHeight = max(lineHeight, height)
            maxExtent = max(maxExtent, x - horizontalSpacing)
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var lineWidth: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        var totalHeight: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            if let run = cache.runs[index] {
                var x = lineWidth > 0 ? lineWidth + horizontalSpacing : 0
                var extent = totalWidth
                Self.advance(
                    run, maxWidth: maxWidth,
                    horizontalSpacing: horizontalSpacing, verticalSpacing: verticalSpacing,
                    x: &x, y: &totalHeight, lineHeight: &lineHeight, maxExtent: &extent, place: nil
                )
                totalWidth = max(totalWidth, extent)
                lineWidth = x > 0 ? min(x - horizontalSpacing, maxWidth.isFinite ? maxWidth : .infinity) : 0
                continue
            }
            let size = Self.measuredSize(of: subview, natural: cache.natural[index], lineWidth: maxWidth)
            // An overlay sits on the item before it: no width, no wrapping.
            if lineWidth > 0, subview[FlowOverlayKey.self] {
                lineHeight = max(lineHeight, size.height)
                continue
            }
            if lineWidth > 0, lineWidth + horizontalSpacing + size.width > maxWidth {
                totalWidth = max(totalWidth, lineWidth)
                totalHeight += lineHeight + verticalSpacing
                lineWidth = 0
                lineHeight = 0
            }
            lineWidth += (lineWidth > 0 ? horizontalSpacing : 0) + size.width
            lineHeight = max(lineHeight, size.height)
        }
        totalWidth = max(totalWidth, lineWidth)
        totalHeight += lineHeight
        return CGSize(width: min(totalWidth, maxWidth), height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        var x: CGFloat = bounds.minX
        var y: CGFloat = bounds.minY
        var lineHeight: CGFloat = 0
        /// The last ordinary item placed; overlays are centered on it.
        var base: CGRect?
        recorder?.frames.removeAll(keepingCapacity: true)

        for (index, subview) in subviews.enumerated() {
            if let run = cache.runs[index] {
                var pieces: [FlowRunPiece] = []
                pieces.reserveCapacity(run.words.count)
                var relativeX = x - bounds.minX
                var relativeY = y - bounds.minY
                var extent: CGFloat = 0
                let recordFrames = recorder != nil && run.tagBase >= 0
                var wordFrames: [Int: CGRect] = [:]
                Self.advance(
                    run, maxWidth: bounds.width,
                    horizontalSpacing: horizontalSpacing, verticalSpacing: verticalSpacing,
                    x: &relativeX, y: &relativeY, lineHeight: &lineHeight, maxExtent: &extent,
                    place: { wordIndex, piece, frame, _ in
                        pieces.append(piece)
                        wordFrames[wordIndex] = frame
                    }
                )
                x = relativeX + bounds.minX
                y = relativeY + bounds.minY
                run.box.pieces = pieces
                if recordFrames {
                    for (wordIndex, frame) in wordFrames {
                        recorder?.frames[run.tagBase + wordIndex] = frame
                    }
                }
                if let lastIndex = run.words.indices.last, let frame = wordFrames[lastIndex] {
                    base = frame.offsetBy(dx: bounds.minX, dy: bounds.minY)
                }
                // The run's view spans the whole flow; its pieces carry the positions.
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
                continue
            }
            let natural = cache.natural[index]
            let size = Self.measuredSize(of: subview, natural: natural, lineWidth: bounds.width)
            let tag = recorder == nil ? -1 : subview[FlowSelectionTagKey.self]
            if let base, subview[FlowOverlayKey.self] {
                let origin = CGPoint(x: base.midX - size.width / 2, y: base.midY - size.height / 2)
                subview.place(
                    at: origin,
                    anchor: .topLeading,
                    proposal: ProposedViewSize(size)
                )
                if tag >= 0 {
                    recorder?.frames[tag] = CGRect(
                        x: origin.x - bounds.minX, y: origin.y - bounds.minY,
                        width: size.width, height: size.height
                    )
                }
                lineHeight = max(lineHeight, size.height)
                continue
            }
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + verticalSpacing
                lineHeight = 0
            }
            let placementProposal = Self.constrainedProposal(natural: natural, lineWidth: bounds.width)
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: placementProposal)
            base = CGRect(x: x, y: y, width: size.width, height: size.height)
            if tag >= 0 {
                recorder?.frames[tag] = CGRect(
                    x: x - bounds.minX, y: y - bounds.minY,
                    width: size.width, height: size.height
                )
            }
            x += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }

    /// A subview's natural, unconstrained size — except when that size is
    /// wider than the whole line has to give (a single long word or a raw
    /// URL with nothing to break on). In that one case it's re-measured
    /// constrained to the line's width so it wraps onto multiple lines on
    /// its own instead of forcing the whole row wider than the window, which
    /// is what used to happen with very long messages.
    private static func measuredSize(of subview: LayoutSubview, natural: CGSize, lineWidth: CGFloat) -> CGSize {
        guard lineWidth.isFinite, natural.width > lineWidth else { return natural }
        return subview.sizeThatFits(ProposedViewSize(width: lineWidth, height: nil))
    }

    private static func constrainedProposal(natural: CGSize, lineWidth: CGFloat) -> ProposedViewSize {
        guard lineWidth.isFinite, natural.width > lineWidth else { return .unspecified }
        return ProposedViewSize(width: lineWidth, height: nil)
    }
}
