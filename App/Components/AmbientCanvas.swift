import AppKit
import QuartzCore

/// A fixed tint at rest. The display link exists only for a single tab change.
@MainActor final class AmbientCanvas: NSView {
    private var page: Page
    private var routes = TabTransition.Routes()
    private var transition: TabTransition?
    private var presented: TabTransition.Frame?
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    /// Called on every frame so a companion pane can draw the same field.
    var onFieldChange: (() -> Void)?
    private var dark: Bool { effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua }

    init(page: Page = .overview) {
        self.page = page
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }

    /// `from` and `to` are the centers of the old and new sidebar rows in
    /// window coordinates. Without them the drop starts beside the divider.
    func change(to next: Page, animated: Bool, from: NSPoint? = nil, to: NSPoint? = nil) {
        guard next != page else { return }
        guard animated, allowsInteractionMotion, !Motion.reduced else {
            page = next
            finish()
            return
        }
        begin(next, from: from, to: to)
        startTime = CACurrentMediaTime()
        let link = displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func step(_ link: CADisplayLink) {
        let t = (link.targetTimestamp - startTime) / TabTransition.duration
        guard t < 1, window?.isVisible == true else { finish(); return }
        advance(t)
    }

    /// Converts a window point into the shared field space.
    private func field(_ point: NSPoint?, fallback: CGFloat) -> CGPoint {
        guard let point, bounds.width > 0, bounds.height > 0 else { return CGPoint(x: -0.06, y: fallback) }
        let local = convert(point, from: nil)
        let y = isFlipped ? local.y / bounds.height : 1 - local.y / bounds.height
        return CGPoint(x: local.x / bounds.width, y: min(1, max(0, y)))
    }

    private func begin(_ next: Page, from: NSPoint?, to: NSPoint?) {
        link?.invalidate()
        link = nil
        let start = presented ?? .init(tint: PageTint(page, dark: dark))
        // A switch during a switch continues from where the drop is now.
        let origin = start.drop.map { $0.strength > 0.05 ? $0.center : nil } ?? nil
        let a = origin ?? field(from, fallback: .random(in: 0.1...0.5))
        let b = field(to, fallback: .random(in: 0.1...0.5))
        page = next
        transition = TabTransition(arc: routes.next(for: next, from: a, to: b), start: start,
                                   destination: PageTint(next, dark: dark))
        advance(0)
    }

    private func advance(_ t: Double) {
        presented = transition?.frame(at: t)
        setNeedsDisplay(NSRect(x: 0, y: 0, width: bounds.width * Self.reach, height: bounds.height))
        onFieldChange?()
    }

    private func finish() {
        link?.invalidate()
        link = nil
        transition = nil
        presented = nil
        needsDisplay = true
        onFieldChange?()
    }

    #if DEBUG
    var isAtRest: Bool { link == nil && transition == nil && presented == nil }
    func beginSample(to next: Page, from: NSPoint? = nil, to: NSPoint? = nil) {
        precondition(NSApp.activationPolicy() == .prohibited)
        begin(next, from: from, to: to)
    }
    func sample(at fraction: Double) {
        precondition(NSApp.activationPolicy() == .prohibited)
        if fraction >= 1 { finish() } else { advance(fraction) }
    }
    #endif

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { finish() }
        super.viewWillMove(toWindow:newWindow)
    }

    override func viewDidHide() {
        super.viewDidHide()
        finish()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { needsDisplay = true; onFieldChange?() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        finish()
    }

    /// How far into the page the field reaches, in page widths.
    private static let reach: CGFloat = 0.82

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: dark ? 0.103 : 0.944, alpha: 1).setFill()
        dirtyRect.fill()
        guard !bounds.isEmpty, dirtyRect.minX < bounds.minX + bounds.width * Self.reach,
              let context = NSGraphicsContext.current?.cgContext else { return }
        paintField(in: context, view: self, dirty: dirtyRect, opacity: 1)
    }

    /// Draws the field into any view of the same window. `view` supplies the
    /// coordinate system; the page canvas defines the field's origin and size.
    func paintField(in context: CGContext, view: NSView, dirty: NSRect, opacity: CGFloat) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let frame = view === self ? bounds : view.convert(bounds, from: self)
        let tint = presented?.tint ?? PageTint(page, dark: dark)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: dirty)
        // Map field space: x in page widths from the page's leading edge,
        // y in heights from the top.
        context.translateBy(x: frame.minX, y: view.isFlipped ? frame.minY : frame.maxY)
        context.scaleBy(x: frame.width, y: view.isFlipped ? frame.height : -frame.height)
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        func wash(_ color: NSColor, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, alpha: CGFloat = 1) {
            let a = alpha * opacity
            guard a > 0.001 else { return }
            let stops = [color.withAlphaComponent(a).cgColor, color.withAlphaComponent(0.63 * a).cgColor,
                         color.withAlphaComponent(0).cgColor]
            guard let gradient = CGGradient(colorsSpace: space, colors: stops as CFArray, locations: [0, 0.47, 1]) else { return }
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
        for drop in [presented?.trailing, presented?.drop].compactMap({ $0 }) where drop.strength > 0.001 {
            // Drops are slightly deeper than the band they join.
            let shade = drop.color.blended(withFraction: dark ? 0.06 : 0.05, of: dark ? .white : .black) ?? drop.color
            wash(shade, drop.center.x, drop.center.y, 0.2 * drop.radius, 0.3 * drop.radius, alpha: drop.strength)
        }
    }
}
