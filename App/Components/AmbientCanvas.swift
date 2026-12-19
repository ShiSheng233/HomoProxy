import AppKit

/// A fixed background for each page. A change of page, appearance or window
/// size is the only reason to repaint. The right side stays neutral.
@MainActor final class AmbientCanvas: NSView {
    var page: Page {
        didSet {
            if oldValue != page { needsDisplay = true }
        }
    }

    init(page: Page = .overview) {
        self.page = page
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSColor(white: dark ? 0.103 : 0.944, alpha: 1).setFill()
        dirtyRect.fill()
        guard !bounds.isEmpty, dirtyRect.minX < bounds.minX + bounds.width * 0.43,
              let context = NSGraphicsContext.current?.cgContext else { return }

        let tint = PageTint(page, dark: dark)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: dirtyRect)
        context.translateBy(x: bounds.minX, y: isFlipped ? bounds.minY : bounds.maxY)
        context.scaleBy(x: bounds.width, y: isFlipped ? bounds.height : -bounds.height)
        func wash(_ color: NSColor, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            let stops = [color.cgColor, color.withAlphaComponent(0.63).cgColor, color.withAlphaComponent(0).cgColor]
            guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                            colors: stops as CFArray, locations: [0, 0.47, 1]) else { return }
            context.saveGState()
            context.translateBy(x: x, y: y)
            context.scaleBy(x: width, y: height)
            context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
            context.restoreGState()
        }
        wash(tint.top, -0.055, 0.015, 0.48, 0.71)
        wash(tint.middle, -0.12, 0.42, 0.36, 0.64)
        wash(tint.bottom, -0.03, 0.96, 0.35, 0.49)
        wash(tint.corner, -0.17, 0.95, 0.31, 0.60)
    }
}
