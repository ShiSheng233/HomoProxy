import AppKit

/// A fixed tint at rest. The clock exists only for a single tab change.
@MainActor final class AmbientCanvas: NSView {
    private var page: Page
    private var routes = TabTransition.Routes()
    private var transition: TabTransition?
    private var presented: TabTransition.Frame?
    private var clock: Task<Void,Never>?
    var onTintChange: ((PageTint?) -> Void)?
    private var dark: Bool { effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua }

    init(page: Page = .overview) {
        self.page = page
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }

    func change(to next: Page, animated: Bool) {
        guard next != page else { return }
        guard animated, allowsInteractionMotion, !Motion.reduced else {
            page = next
            finish()
            return
        }
        begin(next)
        let start = CACurrentMediaTime()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let t = (CACurrentMediaTime() - start) / TabTransition.duration
                guard t < 1, self.window?.isVisible == true else { self.finish(); return }
                self.advance(t)
                do { try await Task.sleep(for:.milliseconds(16)) } catch { return }
            }
        }
    }

    private func begin(_ next: Page) {
        clock?.cancel()
        clock = nil
        let start = presented ?? .init(tint: PageTint(page, dark:dark))
        page = next
        transition = TabTransition(arc:routes.next(for:next),start:start,destination:PageTint(next,dark:dark))
        advance(0)
    }

    private func advance(_ t: Double) {
        presented = transition?.frame(at:t)
        onTintChange?(presented?.tint)
        setNeedsDisplay(NSRect(x:0,y:0,width:bounds.width * 0.56,height:bounds.height))
    }

    private func finish() {
        clock?.cancel()
        clock = nil
        transition = nil
        presented = nil
        onTintChange?(nil)
        needsDisplay = true
    }

    #if DEBUG
    var isAtRest: Bool { clock == nil && transition == nil && presented == nil }
    func beginSample(to next: Page) {
        precondition(NSApp.activationPolicy() == .prohibited)
        begin(next)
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
        if changed { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        finish()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: dark ? 0.103 : 0.944, alpha: 1).setFill()
        dirtyRect.fill()
        guard !bounds.isEmpty, dirtyRect.minX < bounds.minX + bounds.width * 0.56,
              let context = NSGraphicsContext.current?.cgContext else { return }

        let tint = presented?.tint ?? PageTint(page, dark: dark)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: dirtyRect)
        context.translateBy(x: bounds.minX, y: isFlipped ? bounds.minY : bounds.maxY)
        context.scaleBy(x: bounds.width, y: isFlipped ? bounds.height : -bounds.height)
        func wash(_ color: NSColor, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, opacity: CGFloat = 1) {
            let stops = [color.withAlphaComponent(opacity).cgColor, color.withAlphaComponent(0.63*opacity).cgColor,
                         color.withAlphaComponent(0).cgColor]
            guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                            colors: stops as CFArray, locations: [0, 0.47, 1]) else { return }
            context.saveGState()
            context.translateBy(x: x, y: y)
            context.scaleBy(x: min(width,0.56-x), y: height)
            context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
            context.restoreGState()
        }
        let point = presented?.center ?? .zero
        let weight = presented?.strength ?? 0
        let dx = point.x * weight
        let dy = (point.y - 0.5) * weight
        wash(tint.top, -0.055 + dx*0.8, 0.015 + dy, 0.48, 0.71)
        wash(tint.middle, -0.12 + dx*0.64, 0.42 + dy, 0.36, 0.64)
        wash(tint.bottom, -0.03 + dx*0.5, 0.96 + dy*0.8, 0.35, 0.49)
        wash(tint.corner, -0.17 + dx*0.76, 0.95 + dy*0.86, 0.31, 0.60)
        if weight > 0 {
            let shade = tint.top.blended(withFraction:dark ? 0.055 : 0.04, of:dark ? .white : .black) ?? tint.top
            wash(shade, point.x, point.y, 0.30, 0.47, opacity:weight*0.83)
        }
    }
}
