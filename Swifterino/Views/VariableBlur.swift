import SwiftUI
import AppKit
import QuartzCore

// macOS port of https://github.com/nikstar/VariableBlur (MIT, © Nikita
// Starshinov), itself based on https://github.com/jtrivedi/VariableBlurView.
// The original drives a `UIVisualEffectView`'s backdrop layer, which does not
// exist on macOS; here the view's own backing layer *is* a `CABackdropLayer`
// carrying the same private `variableBlur` filter. The blur radius at each
// pixel follows the alpha of a gradient mask that stretches with the view, so
// resizing the view (also animated) resizes the blur ramp with it.

enum VariableBlurDirection {
    case blurredTopClearBottom
    case blurredBottomClearTop
}

struct VariableBlurView: NSViewRepresentable {
    var maxBlurRadius: CGFloat = 20
    var direction: VariableBlurDirection = .blurredTopClearBottom
    /// Ramp shape, see `VariableBlurNSView.gradientImage`.
    var curve: CGFloat = 1

    func makeNSView(context: Context) -> VariableBlurNSView {
        VariableBlurNSView(maxBlurRadius: maxBlurRadius, direction: direction, curve: curve)
    }

    func updateNSView(_ view: VariableBlurNSView, context: Context) {
        view.update(maxBlurRadius: maxBlurRadius, direction: direction, curve: curve)
    }
}

final class VariableBlurNSView: NSView {
    private var maxBlurRadius: CGFloat
    private var direction: VariableBlurDirection
    private var curve: CGFloat

    init(maxBlurRadius: CGFloat, direction: VariableBlurDirection, curve: CGFloat) {
        self.maxBlurRadius = maxBlurRadius
        self.direction = direction
        self.curve = curve
        super.init(frame: .zero)
        wantsLayer = true
        applyFilter()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        let name = String("reyaLpordkcaBAC".reversed())
        guard let cls = NSClassFromString(name) as? CALayer.Type else {
            print("[VariableBlur] Error: Can't find backdrop layer class")
            return CALayer()
        }
        return cls.init()
    }

    /// Purely visual: clicks and scrolls go to the chat underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Fixes visible pixelization at the unblurred edge (upstream issue #1).
        guard let window, let layer, layer.responds(to: NSSelectorFromString("setScale:")) else { return }
        layer.setValue(window.backingScaleFactor, forKey: "scale")
    }

    func update(maxBlurRadius: CGFloat, direction: VariableBlurDirection, curve: CGFloat) {
        guard maxBlurRadius != self.maxBlurRadius
            || direction != self.direction
            || curve != self.curve else { return }
        self.maxBlurRadius = maxBlurRadius
        self.direction = direction
        self.curve = curve
        applyFilter()
    }

    private func applyFilter() {
        guard let layer else { return }
        let clsName = String("retliFAC".reversed())
        guard let cls = NSClassFromString(clsName) as? NSObject.Type else {
            print("[VariableBlur] Error: Can't find filter class")
            return
        }
        let selName = String(":epyThtiWretlif".reversed())
        guard let variableBlur = cls.perform(NSSelectorFromString(selName), with: "variableBlur")?
            .takeUnretainedValue() as? NSObject else {
            print("[VariableBlur] Error: Can't create variableBlur filter")
            return
        }
        // Alpha 1 in the mask = max radius, alpha 0 = unblurred.
        variableBlur.setValue(maxBlurRadius, forKey: "inputRadius")
        variableBlur.setValue(Self.gradientImage(curve: curve, direction: direction), forKey: "inputMaskImage")
        variableBlur.setValue(true, forKey: "inputNormalizeEdges")
        layer.filters = [variableBlur]
    }

    /// Mask whose alpha (= blur radius share) rises from 0 at the clear edge to
    /// 1 at the blurred edge along `pow(depth, curve)`: curve 1 is the upstream
    /// linear ramp, larger values keep the blur gentle for longer.
    private static func gradientImage(curve: CGFloat, direction: VariableBlurDirection) -> CGImage? {
        let width = 8, height = 256
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0..<height {
            // Row 0 is the top of the image.
            let fromTop = CGFloat(row) / CGFloat(height - 1)
            let depth = direction == .blurredTopClearBottom ? 1 - fromTop : fromTop
            let alpha = UInt8((pow(depth, max(curve, 0.01)) * 255).rounded())
            for column in 0..<width {
                // Premultiplied black: only alpha matters.
                pixels[(row * width + column) * 4 + 3] = alpha
            }
        }
        return pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage()
        }
    }
}

/// The chat pane's two edge blurs. Heights are driven by the caller and animate
/// with whatever transaction changes them, so the ramps grow and shrink with the
/// header / search bar above and the composer below instead of jumping.
struct ChatEdgeBlur: View {
    var topHeight: CGFloat
    var bottomHeight: CGFloat
    /// The search bar is open: the top blur gets stronger and reaches down to
    /// (and a little under) the bar, so content behind it is slightly blurred.
    var isSearching: Bool

    /// Ramp shapes (`curve` > 1 builds the blur up gradually). The mask is
    /// stretched over the view, so a short blur needs a lower curve to still
    /// be visible along its whole height.
    private static let idleTop = (radius: CGFloat(3), curve: CGFloat(2.6))
    private static let searchTop = (radius: CGFloat(4), curve: CGFloat(1))
    private static let bottom = (radius: CGFloat(3), curve: CGFloat(1.9))
    /// How far the bottom ramp reaches above the composer's top edge, so a
    /// taller composer visibly lengthens the blur.
    private static let bottomReach: CGFloat = 16
    /// How far the search-mode ramp continues below the search bar.
    static let searchReach: CGFloat = 12

    var body: some View {
        VStack(spacing: 0) {
            // Two stacked blurs. The idle one is always on, so opening or
            // closing the search never dips the blur; the search one only
            // adds strength on top, faded by opacity (masks can't animate).
            ZStack {
                VariableBlurView(maxBlurRadius: Self.idleTop.radius, direction: .blurredTopClearBottom, curve: Self.idleTop.curve)
                VariableBlurView(maxBlurRadius: Self.searchTop.radius, direction: .blurredTopClearBottom, curve: Self.searchTop.curve)
                    .opacity(isSearching ? 1 : 0)
            }
            .frame(height: max(0, topHeight))
            .animation(.smooth(duration: 0.22), value: isSearching)
            Spacer(minLength: 0)
            VariableBlurView(maxBlurRadius: Self.bottom.radius, direction: .blurredBottomClearTop, curve: Self.bottom.curve)
                .frame(height: max(0, bottomHeight + Self.bottomReach))
        }
        .allowsHitTesting(false)
    }
}
