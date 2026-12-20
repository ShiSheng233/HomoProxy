import AppKit
import QuartzCore

// MARK: - Appearance helpers

@MainActor extension NSView {
    var isDarkAppearance: Bool { effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
    /// Resolve a dynamic color for this view's appearance before handing it to Core Animation.
    func resolved(_ color: NSColor) -> CGColor {
        var value = color.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { value = color.cgColor }
        return value
    }
}

// MARK: - Pressable

/// A plain region that behaves like a button: hover tint, a held press that
/// springs back, keyboard focus and activation, and the button role for
/// assistive technologies. Layout never changes on hover.
@MainActor class Pressable: NSView {
    var onPress: (() -> Void)?
    var cornerRadius: CGFloat = Radius.row { didSet { layer?.cornerRadius = cornerRadius } }
    var restColor: NSColor = .clear { didSet { refresh(animated: false) } }
    var hoverColor: NSColor = .hpHover
    var pressedColor: NSColor = .hpPressed
    var pressScale: CGFloat = 0.98
    var focusable = true
    var isEnabled = true {
        didSet {
            guard oldValue != isEnabled else { return }
            alphaValue = isEnabled ? 1 : 0.45
            if !isEnabled { hovering = false; pressing = false }
            refresh(animated: false)
        }
    }
    private(set) var hovering = false
    private(set) var pressing = false
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        focusRingType = .exterior
    }
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { refresh(animated: false) }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        hovering = true
        refresh(animated: true)
        hoverChanged()
    }
    override func mouseExited(with event: NSEvent) {
        hovering = false
        if pressing { pressing = false; press(false) }
        refresh(animated: true)
        hoverChanged()
    }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressing = true
        press(true, scale: pressScale)
        refresh(animated: false)
    }
    override func mouseDragged(with event: NSEvent) {
        guard isEnabled else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside != pressing {
            pressing = inside
            press(inside, scale: pressScale)
            refresh(animated: true)
        }
    }
    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let fire = pressing && bounds.contains(convert(event.locationInWindow, from: nil))
        pressing = false
        press(false)
        refresh(animated: true)
        if fire { activate() }
    }
    override func rightMouseDown(with event: NSEvent) {
        if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
        else { super.rightMouseDown(with: event) }
    }

    override var acceptsFirstResponder: Bool { focusable && isEnabled && onPress != nil }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && NSApp.isFullKeyboardAccessEnabled }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: cornerRadius, yRadius: cornerRadius).fill()
    }
    override func keyDown(with event: NSEvent) {
        let key = event.charactersIgnoringModifiers
        if isEnabled, event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
           key == " " || key == "\r", !event.isARepeat {
            flash()
            activate()
            return
        }
        super.keyDown(with: event)
    }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        activate()
        return true
    }

    func activate() { onPress?() }
    func hoverChanged() { }

    /// Show a press for keyboard and programmatic activation.
    func flash() {
        press(true, scale: pressScale)
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.Duration.press) { [weak self] in self?.press(false) }
    }

    func refresh(animated: Bool) {
        let color = pressing ? pressedColor : hovering ? hoverColor : restColor
        if animated { animateLayerColor("backgroundColor", to: resolved(color)) }
        else {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer?.backgroundColor = resolved(color)
            CATransaction.commit()
        }
    }
}

// MARK: - Status dot

/// A state indicator that never moves at rest. A change caused by an
/// action cross-fades the color, and turning on sends a single ring out.
@MainActor final class StatusDot: NSView {
    private let core = CALayer()
    private var color: NSColor = .tertiaryLabelColor
    private let diameter: CGFloat

    init(diameter: CGFloat = 8) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        layer?.masksToBounds = false
        core.cornerRadius = diameter / 2
        layer?.addSublayer(core)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: diameter).isActive = true
        heightAnchor.constraint(equalToConstant: diameter).isActive = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        core.frame = bounds
        CATransaction.commit()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        core.backgroundColor = resolved(color)
    }

    func set(_ next: NSColor, animated: Bool, ripple: Bool = false) {
        let changed = next != color
        color = next
        let target = resolved(next)
        guard changed, animated, allowsInteractionMotion else {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            core.backgroundColor = target
            CATransaction.commit()
            return
        }
        let from = core.presentation()?.backgroundColor ?? core.backgroundColor
        core.add(Motion.basic("backgroundColor", from: from, to: target, duration: 0.28, curve: Motion.Curve.out), forKey: "color")
        CATransaction.begin(); CATransaction.setDisableActions(true)
        core.backgroundColor = target
        CATransaction.commit()
        guard ripple, !Motion.reduced, let host = layer else { return }
        let ring = CALayer()
        ring.frame = bounds
        ring.cornerRadius = diameter / 2
        ring.borderWidth = 1.2
        ring.borderColor = target
        ring.opacity = 0
        host.addSublayer(ring)
        let grow = Motion.basic("transform.scale", from: 1, to: 3.2, duration: 0.7, curve: Motion.Curve.outStrong)
        let fade = Motion.basic("opacity", from: 0.85, to: 0, duration: 0.7, curve: Motion.Curve.out)
        let group = CAAnimationGroup()
        group.animations = [grow, fade]
        group.duration = 0.7
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.add(group, forKey: "ripple")
        CATransaction.commit()
    }
}

// MARK: - Pill

/// A capsule label for outbounds, kinds and states.
@MainActor final class Pill: NSView {
    let label = UI.text("", 11, .semibold)
    private var tint: NSColor = .secondaryLabelColor
    private var strength: CGFloat = 0.12

    init(_ text: String = "", tint: NSColor = .secondaryLabelColor, size: CGFloat = 11, strength: CGFloat = 0.12) {
        super.init(frame: .zero)
        self.strength = strength
        wantsLayer = true
        layer?.cornerCurve = .continuous
        label.font = .systemFont(ofSize: size, weight: .semibold)
        label.isSelectable = false
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        set(text, tint: tint)
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = resolved(tint.wash(strength, dark: strength * 1.5))
    }

    func set(_ text: String, tint next: NSColor) {
        if label.stringValue != text { label.stringValue = text; label.toolTip = text }
        tint = next
        label.textColor = next
        isHidden = text.isEmpty
        needsDisplay = true
    }
}

// MARK: - Icon tile

/// A symbol on a continuous-corner tile, like the icons in System Settings.
/// Prominent tiles use a vertical gradient of the tint and a white glyph.
@MainActor final class IconTile: NSView {
    let glyph = NSImageView()
    private var symbol = ""
    private var tint: NSColor
    private var prominent: Bool
    private let size: CGFloat

    init(_ symbol: String, size: CGFloat = 28, tint: NSColor, prominent: Bool = true) {
        self.tint = tint
        self.prominent = prominent
        self.size = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        glyph.imageScaling = .scaleProportionallyDown
        glyph.symbolConfiguration = .init(pointSize: size * 0.5, weight: .semibold)
        addSubview(glyph)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size),
            glyph.centerXAnchor.constraint(equalTo: centerXAnchor), glyph.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        setAccessibilityElement(false)
        set(symbol, tint: tint, prominent: prominent)
    }
    required init?(coder: NSCoder) { nil }

    func set(_ symbol: String, tint next: NSColor, prominent next2: Bool, animated: Bool = false) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let changed = self.symbol != symbol
        self.symbol = symbol
        tint = next
        prominent = next2
        glyph.contentTintColor = prominent ? .white : next
        if let image, changed, animated, allowsInteractionMotion {
            glyph.setSymbolImage(image, contentTransition: .replace.downUp)
        } else if changed || glyph.image == nil {
            glyph.image = image
        }
        needsDisplay = true
    }

    func bounce() {
        guard allowsInteractionMotion, !Motion.reduced else { return }
        glyph.addSymbolEffect(.bounce.down, options: .nonRepeating)
    }

    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds
        let path = NSBezierPath(roundedRect: rect, xRadius: size * 0.27, yRadius: size * 0.27)
        if prominent {
            let base = tint.usingColorSpace(.sRGB) ?? tint
            let top = base.blended(withFraction: 0.18, of: .white) ?? base
            let bottom = base.blended(withFraction: isDarkAppearance ? 0.18 : 0.08, of: .black) ?? base
            NSGradient(starting: top, ending: bottom)?.draw(in: path, angle: -90)
            NSColor.white.withAlphaComponent(isDarkAppearance ? 0.12 : 0.22).setStroke()
            let rim = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: size * 0.27 - 0.5, yRadius: size * 0.27 - 0.5)
            rim.lineWidth = 1
            rim.stroke()
        } else {
            tint.wash(0.12, dark: 0.2).setFill()
            path.fill()
        }
    }
}

// MARK: - Empty state

/// The AppKit counterpart of a content-unavailable view.
@MainActor final class EmptyState: NSView {
    private let icon = NSImageView()
    private let title = UI.text("", 15, .semibold, .secondaryLabelColor)
    private let message = UI.text("", 12, .regular, .tertiaryLabelColor)
    private var action: ActionButton?

    init(symbol: String, title: String, message: String = "") {
        super.init(frame: .zero)
        icon.symbolConfiguration = .init(pointSize: 30, weight: .light)
        icon.contentTintColor = .tertiaryLabelColor
        for label in [self.title, self.message] {
            label.alignment = .center
            label.isSelectable = false
        }
        let stack = NSStackView(views: [icon, self.title, self.message])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.setCustomSpacing(12, after: icon)
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 16),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 12)
        ])
        set(symbol: symbol, title: title, message: message)
    }
    required init?(coder: NSCoder) { nil }

    func set(symbol: String, title: String, message: String = "") {
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        self.title.stringValue = title
        self.message.stringValue = message
        self.message.isHidden = message.isEmpty
        setAccessibilityLabel(message.isEmpty ? title : title + "，" + message)
    }

    func addAction(_ button: ActionButton) {
        action?.removeFromSuperview()
        action = button
        (subviews.first as? NSStackView)?.addArrangedSubview(button)
        (subviews.first as? NSStackView)?.setCustomSpacing(14, after: message.isHidden ? title : message)
    }

    /// Appear only when the state actually changes to empty.
    func show(_ visible: Bool) {
        guard isHidden == visible else { return }
        isHidden = !visible
        if visible { revealContent(y: -6) }
    }
}

// MARK: - Gliding selection

/// A table whose selection is a single pill that glides between rows and
/// whose hovered row gets a faint wash. Neither changes row layout.
@MainActor class GlideTable: NSTableView {
    let glide = GlideMark()
    private let hover = GlideMark()
    private(set) var hoveredRow = -1
    private var tracking: NSTrackingArea?
    private var placedRow = -1
    var pillInset = NSEdgeInsets(top: 1, left: 0, bottom: 1, right: 0)
    var pillRadius: CGFloat = Radius.row { didSet { glide.radius = pillRadius; hover.radius = pillRadius } }
    var selectionColor: NSColor = NSColor.controlAccentColor.wash(0.14) {
        didSet { glide.color = selectionColor }
    }
    var showsHover = true
    var onSpace: (() -> Void)?
    var onDelete: (() -> Void)?
    var contextMenu: ((Int) -> NSMenu?)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        selectionHighlightStyle = .none
        backgroundColor = .clear
        glide.color = selectionColor
        hover.color = .hpHover
        hover.alphaValue = 0
        for mark in [hover, glide] {
            mark.radius = pillRadius
            addSubview(mark, positioned: .below, relativeTo: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(selectionMoved), name: NSTableView.selectionDidChangeNotification, object: self)
    }
    required init?(coder: NSCoder) { nil }

    private func pillRect(_ row: Int) -> NSRect {
        guard row >= 0, row < numberOfRows else { return .zero }
        let r = rect(ofRow: row)
        return NSRect(x: r.minX + pillInset.left, y: r.minY + pillInset.top,
                      width: max(0, r.width - pillInset.left - pillInset.right),
                      height: max(0, r.height - pillInset.top - pillInset.bottom))
    }

    @objc private func selectionMoved() { placeSelection(animated: true) }

    func placeSelection(animated: Bool) {
        let row = selectedRow
        let target = pillRect(row)
        let wasHidden = glide.isHidden
        glide.isHidden = row < 0
        guard row >= 0 else { placedRow = -1; return }
        let moving = animated && !wasHidden && placedRow >= 0 && placedRow != row && glide.frame != target
        placedRow = row
        glide.move(to: target, animated: moving)
        if animated && wasHidden { glide.pop(from: 0.96) }
        if hoveredRow == row { setHover(-1) }
    }

    override func layout() {
        super.layout()
        glide.move(to: pillRect(selectedRow), animated: false)
        glide.isHidden = selectedRow < 0
        if hoveredRow >= 0 { hover.move(to: pillRect(hoveredRow), animated: false) }
    }
    override func reloadData() {
        super.reloadData()
        setHover(-1)
        needsLayout = true
    }
    override func noteNumberOfRowsChanged() {
        super.noteNumberOfRowsChanged()
        needsLayout = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard showsHover else { return }
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        setHover(row == selectedRow ? -1 : row)
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHover(-1)
    }
    private func setHover(_ row: Int) {
        guard row != hoveredRow else { return }
        let previous = hoveredRow
        hoveredRow = row
        if row >= 0 {
            hover.move(to: pillRect(row), animated: previous >= 0 && allowsInteractionMotion, quick: true)
            hover.fade(to: 1)
        } else {
            hover.fade(to: 0)
        }
    }

    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if plain, event.charactersIgnoringModifiers == " ", let onSpace { onSpace(); return }
        if plain, let key = event.specialKey, key == .delete || key == .deleteForward, let onDelete { onDelete(); return }
        super.keyDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let contextMenu else { return super.menu(for: event) }
        if !selectedRowIndexes.contains(row) { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return contextMenu(row)
    }
}

/// The moving pill. It keeps no animation at rest.
@MainActor final class GlideMark: NSView {
    var color: NSColor = .hpHover { didSet { needsDisplay = true } }
    var radius: CGFloat = Radius.row { didSet { layer?.cornerRadius = radius } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = radius
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = resolved(color) }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func move(to target: NSRect, animated: Bool, quick: Bool = false) {
        guard frame != target else { return }
        guard animated, allowsInteractionMotion, !Motion.reduced, let layer else {
            frame = target
            return
        }
        let fromPosition = layer.presentation()?.position ?? layer.position
        let fromBounds = layer.presentation()?.bounds ?? layer.bounds
        frame = target
        let duration = quick ? 0.2 : 0.42
        let position = Motion.spring("position", from: NSValue(point: fromPosition), to: NSValue(point: layer.position),
                                     duration: duration, bounce: quick ? 0 : 0.14)
        let bounds = Motion.spring("bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: layer.bounds),
                                   duration: duration, bounce: quick ? 0 : 0.14)
        layer.add(position, forKey: "glide.position")
        layer.add(bounds, forKey: "glide.bounds")
    }

    func fade(to alpha: CGFloat) {
        guard alphaValue != alpha else { return }
        if allowsInteractionMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = alpha > 0 ? Motion.Duration.hover : Motion.Duration.exit
                context.timingFunction = alpha > 0 ? Motion.Curve.out : Motion.Curve.in
                animator().alphaValue = alpha
            }
        } else {
            alphaValue = alpha
        }
    }
}

/// Row views for glide tables draw nothing; the table draws the pill.
@MainActor final class PlainRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) { }
    override func drawBackground(in dirtyRect: NSRect) { }
}

/// A table row that draws a faint hairline between rows.
@MainActor final class RuledRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) { }
    override func drawBackground(in dirtyRect: NSRect) {
        guard !isSelected, !isNextRowSelected else { return }
        NSColor.hpHairline.setFill()
        NSRect(x: bounds.minX + 8, y: bounds.maxY - 0.5, width: max(0, bounds.width - 16), height: 0.5).fill()
    }
}

// MARK: - Menus and pasteboard

/// Closure-backed menu items for context menus built on demand.
@MainActor final class MenuAction: NSObject {
    private let run: () -> Void
    private init(_ run: @escaping () -> Void) { self.run = run }
    @objc private func fire(_ sender: Any?) { run() }

    static func item(_ title: String, symbol: String?, key: String = "", _ run: @escaping () -> Void) -> NSMenuItem {
        let handler = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(fire(_:)), keyEquivalent: key)
        item.target = handler
        item.representedObject = handler
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }
}

@MainActor extension UI {
    static func copy(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ToastCenter.shared.show("已拷贝\(label)", kind: .done)
    }
}
