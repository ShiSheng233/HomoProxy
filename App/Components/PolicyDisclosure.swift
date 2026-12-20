import AppKit

/// The header stays in the keyboard loop. Only the viewport changes height;
/// the grid keeps its natural size, including every tile and the pager.
@MainActor final class PolicyDisclosure: NSView {
    private let header: PolicyHeader
    private let viewport = PolicyViewport()
    private lazy var revealHeight = viewport.heightAnchor.constraint(equalToConstant: 0)
    private var naturalHeight: CGFloat = 0
    private var grid: NSStackView?
    private var group: PolicyViewModel.Group?
    private var columns = 0
    private var page = 0
    private var position: Double
    private var lastFrame: Double?
    private(set) var collapsed: Bool
    /// Latency test for this group. The button sits beside the header, not
    /// inside it, so it keeps its own focus and click target.
    var onTest: (() -> Void)? { didSet { test.isHidden = onTest == nil } }
    private lazy var test: ActionButton = {
        let button = ActionButton("", symbol: "bolt", role: .icon) { [weak self] in self?.onTest?() }
        button.toolTip = "测速"
        button.setAccessibilityLabel("测速")
        button.isHidden = true
        return button
    }()
    private let spinner = NSProgressIndicator()

    init(tag: String, collapsed: Bool, change: @escaping (Bool) -> Void) {
        self.collapsed = collapsed
        self.position = collapsed ? 1 : 0
        self.header = PolicyHeader(tag: tag, change: change)
        super.init(frame: .zero)
        let content = NSView()
        content.addSubview(header)
        content.addSubview(viewport)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let accessory = NSView()
        accessory.addSubview(test)
        accessory.addSubview(spinner)
        for view in [test, spinner] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.centerXAnchor.constraint(equalTo: accessory.centerXAnchor).isActive = true
            view.centerYAnchor.constraint(equalTo: accessory.centerYAnchor).isActive = true
        }
        content.addSubview(accessory)
        accessory.translatesAutoresizingMaskIntoConstraints = false
        header.translatesAutoresizingMaskIntoConstraints = false
        viewport.translatesAutoresizingMaskIntoConstraints = false
        viewport.wantsLayer = true
        viewport.clipsToBounds = true
        viewport.layer?.masksToBounds = true
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.heightAnchor.constraint(equalToConstant: 34),
            accessory.leadingAnchor.constraint(equalTo: header.trailingAnchor, constant: 2),
            accessory.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            accessory.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            accessory.heightAnchor.constraint(equalToConstant: 28),
            viewport.topAnchor.constraint(equalTo: header.bottomAnchor),
            viewport.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            viewport.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            viewport.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            revealHeight
        ])
        accessoryWidth = accessory.widthAnchor.constraint(equalToConstant: 0)
        accessoryWidth.isActive = true
        addPinned(Surface(content: content, padding: Inset.grid))
        header.setCollapsed(collapsed)
    }
    private var accessoryWidth: NSLayoutConstraint!

    /// Shows a spinner in place of the bolt while this group is testing.
    func setTesting(_ testing: Bool, available: Bool) {
        accessoryWidth.constant = available ? 28 : 0
        test.isHidden = !available || testing
        test.isEnabled = available
        if testing { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }
    required init?(coder: NSCoder) { nil }

    func update(_ next: PolicyViewModel.Group, columns: Int, page: Int, rows: () -> [NSView]) {
        guard next != group || self.columns != columns || self.page != page else { return }
        self.columns = columns
        self.page = page
        group = next
        header.update(next)
        let items = rows()
        let spacing: CGFloat = 8
        naturalHeight = items.reduce(CGFloat.zero) { $0 + ceil($1.fittingSize.height) + spacing }
        moveFocusToHeaderIfNeeded()
        grid?.removeFromSuperview()
        let stack = UI.column(items, spacing: spacing)
        stack.translatesAutoresizingMaskIntoConstraints = false
        viewport.addSubview(stack)
        // Deliberately leave the bottom unpinned so a partial reveal cannot
        // pull on the grid's required row heights.
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: viewport.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: viewport.trailingAnchor),
            stack.topAnchor.constraint(equalTo: viewport.topAnchor, constant: spacing),
            stack.heightAnchor.constraint(equalToConstant: max(0, naturalHeight - spacing))
        ])
        grid = stack
        applyPosition()
    }

    private func moveFocusToHeaderIfNeeded() {
        if let focus = window?.firstResponder as? NSView, focus.isDescendant(of: viewport) {
            window?.makeFirstResponder(header)
        }
    }

    func target(collapsed next: Bool, at now: Double, animated: Bool) {
        if lastFrame != nil { _ = advance(to: now) }
        if next { moveFocusToHeaderIfNeeded() }
        collapsed = next
        header.setCollapsed(next)
        let destination: Double = next ? 1 : 0
        if animated && position != destination {
            lastFrame = now
            applyPosition()
        } else {
            finish()
        }
    }

    /// Reversals travel back along the same time curve from the current
    /// position, instead of jumping to the opposite endpoint.
    func advance(to now: Double) -> Bool {
        guard let lastFrame else { return false }
        let delta = max(0, now - lastFrame) / 0.28
        position = min(1, max(0, position + (collapsed ? delta : -delta)))
        let finished = collapsed ? position >= 1 : position <= 0
        self.lastFrame = finished ? nil : now
        applyPosition()
        return !finished
    }

    func finish() {
        lastFrame = nil
        position = collapsed ? 1 : 0
        applyPosition()
    }

    #if DEBUG
    func sample(at fraction: Double) {
        lastFrame = nil
        position = min(1, max(0, fraction))
        collapsed = position >= 1
        header.setCollapsed(collapsed)
        applyPosition()
    }
    #endif

    private func applyPosition() {
        let t = CGFloat(position * position * (3 - 2 * position))
        let canInteract = position == 0 && !collapsed
        if viewport.interactive != canInteract {
            viewport.interactive = canInteract
            viewport.setAccessibilityHidden(!canInteract)
        }
        let hidden = position >= 1
        if viewport.isHidden != hidden { viewport.isHidden = hidden }
        revealHeight.constant = naturalHeight * (1 - t)
        header.angle = t
    }
}

@MainActor private final class PolicyViewport: NSView {
    var interactive = true
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { interactive ? super.hitTest(point) : nil }
}

@MainActor private final class PolicyHeader: NSButton {
    private let groupTag: String
    private let change: (Bool) -> Void
    private let indicator = PolicyChevron()
    private let type = UI.text("", 12, .regular, .secondaryLabelColor)
    private let path = UI.text("", 13, .medium, Page.profile.accent)
    private var collapsed = false
    var angle: CGFloat {
        get { indicator.fraction }
        set { indicator.fraction = newValue }
    }

    init(tag: String, change: @escaping (Bool) -> Void) {
        self.groupTag = tag
        self.change = change
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(toggle)
        focusRingType = .exterior
        let name = UI.text(tag, 14, .semibold)
        let text: [NSTextField] = [name, type, path]
        for label in text {
            label.isSelectable = false
            label.setAccessibilityElement(false)
        }
        indicator.setAccessibilityElement(false)
        let line = UI.row([indicator.fixedWidth(15).fixedHeight(16), name, type, UI.spacer(), path], spacing: 8)
        addPinned(line, inset: 0)
        line.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        wantsLayer = true
        layer?.cornerRadius = Radius.tile
        layer?.cornerCurve = .continuous
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityLabel(tag)
    }
    required init?(coder: NSCoder) { nil }

    func update(_ group: PolicyViewModel.Group) {
        // Selectable tiles already say "manual"; only explain automatic groups.
        type.stringValue = group.kind == "selector" ? "" : "自动选择"
        type.isHidden = type.stringValue.isEmpty || type.stringValue == group.tag
        path.stringValue = group.path.isEmpty ? "未选择" : group.path.joined(separator: " → ")
        setAccessibilityLabel(groupTag + "，" + path.stringValue)
        setCollapsed(collapsed)
    }

    func setCollapsed(_ value: Bool) {
        collapsed = value
        setAccessibilityExpanded(!value)
        toolTip = (value ? "展开" : "收起") + groupTag + "，" + path.stringValue
    }

    @objc private func toggle() { change(!collapsed) }
    private var tracking: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { animateLayerColor("backgroundColor", to: resolved(.hpHover)) }
    override func mouseExited(with event: NSEvent) { animateLayerColor("backgroundColor", to: NSColor.clear.cgColor, duration: Motion.Duration.exit) }
    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill() }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            if event.specialKey == .leftArrow { if !collapsed { change(true) }; return }
            if event.specialKey == .rightArrow { if collapsed { change(false) }; return }
            if event.charactersIgnoringModifiers == "\r" || event.charactersIgnoringModifiers == " " {
                if !event.isARepeat { toggle() }
                return
            }
        }
        super.keyDown(with: event)
    }
}

/// Draw the chevron at the same sampled angle in a live window and in
/// cacheDisplay exports. A layer-only transform can disappear in a bitmap.
@MainActor private final class PolicyChevron: NSView {
    var fraction: CGFloat = 0 { didSet { if oldValue != fraction { needsDisplay = true } } }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let angle = -fraction * .pi / 2
        let dx = cos(angle), dy = sin(angle)
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: center.x + x * dx - y * dy, y: center.y + x * dy + y * dx)
        }
        let path = NSBezierPath()
        path.move(to: point(-4.6,-2.3))
        path.line(to: point(0,2.3))
        path.line(to: point(4.6,-2.3))
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.lineWidth = 1.45
        NSColor.secondaryLabelColor.setStroke()
        path.stroke()
    }
}
