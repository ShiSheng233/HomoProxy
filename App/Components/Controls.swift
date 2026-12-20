import AppKit

@MainActor final class HairlineView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.hpHairline.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 0.5).fill()
    }
}

@MainActor enum UI {
    static func text(_ value: String, _ size: CGFloat = 13, _ weight: NSFont.Weight = .regular,
                     _ color: NSColor = .labelColor, mono: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: value)
        label.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.isSelectable = true
        return label
    }
    static func title(_ value: String) -> NSTextField { text(value, 15, .semibold) }
    static func field(_ value: String = "", placeholder: String = "", width: CGFloat? = nil) -> NSTextField {
        let f = NSTextField(string: value)
        f.placeholderString = placeholder
        f.lineBreakMode = .byTruncatingTail
        f.cell?.isScrollable = true
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let width { f.fixedWidth(width) }
        return f
    }
    static func symbol(_ name: String, size: CGFloat = 16, tint: NSColor = .secondaryLabelColor) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        view.symbolConfiguration = .init(pointSize: size, weight: .medium)
        view.contentTintColor = tint
        return view
    }
    static func row(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.distribution = .fill
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        return stack
    }
    static func column(_ views: [NSView], spacing: CGFloat = 12, fill: Bool = true) -> NSStackView {
        let stack = NSStackView()
        stack.distribution = .fill
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = spacing
        for view in views {
            stack.addArrangedSubview(view)
            if fill { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        }
        return stack
    }
    static func spacer() -> NSView {
        let s = NSView()
        s.setContentHuggingPriority(.init(1), for: .horizontal)
        s.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return s
    }
    static func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }
    static func form(_ fields: [(String, NSView)]) -> NSGridView {
        let titles = fields.map { text($0.0, 13, .regular, .secondaryLabelColor) }
        let grid = NSGridView(views: zip(titles,fields).map { [$0, $1.1] })
        grid.rowSpacing = 12; grid.columnSpacing = 18
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 0).width = 110
        grid.column(at: 1).xPlacement = .fill
        grid.yPlacement = .center
        for (index, field) in fields.enumerated() {
            field.1.setAccessibilityLabel(titles[index].stringValue)
            // A fixed-width field cannot fill the same column as a wider one.
            let fixedWidth = field.1.constraints.contains {
                $0.isActive && $0.firstAttribute == .width && $0.secondItem == nil && $0.relation == .equal
            }
            if fixedWidth || field.1 is NSSwitch || (field.1 as? NSButton).map({ $0.bezelStyle != .push && $0.bezelStyle != .glass }) == true {
                grid.cell(atColumnIndex: 1, rowIndex: index).xPlacement = .leading
            }
        }
        return grid
    }
    static func card(_ views: [NSView], padding: CGFloat = Inset.card) -> Surface {
        Surface(content: column(views), padding: padding)
    }
    /// A card heading: a small tinted tile, a title and optional trailing views.
    static func heading(_ symbol: String, _ title: String, tint: NSColor, trailing: [NSView] = []) -> NSStackView {
        let tile = IconTile(symbol, size: 24, tint: tint)
        let name = UI.text(title, 14, .semibold)
        name.isSelectable = false
        return row([tile, name, spacer()] + trailing, spacing: 9).fixedHeight(26)
    }
    /// System Settings style rows: label leading, value trailing, hairlines
    /// inset between rows.
    static func grouped(_ rows: [(String, NSView)], rowHeight: CGFloat = 30) -> NSStackView {
        var views: [NSView] = []
        for (index, (name, value)) in rows.enumerated() {
            if index > 0 { views.append(hairline()) }
            let label = text(name, 13, .regular, .secondaryLabelColor)
            label.isSelectable = false
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            value.setAccessibilityLabel(name)
            if let field = value as? NSTextField { field.alignment = .right }
            let line = row([label, spacer(), value], spacing: 12)
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: rowHeight).isActive = true
            views.append(line)
        }
        return column(views, spacing: 0)
    }
    static func hairline() -> NSView {
        let line = HairlineView()
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }
    static func link(_ name: String, _ title: String, _ value: String, active: Bool? = nil) -> NSStackView {
        var items: [NSView] = [symbol(name).fixedWidth(22), text(title), spacer()]
        if let active { items.append(symbol("circle.fill", size: 8, tint: active ? .hpActive : .tertiaryLabelColor)) }
        items.append(text(value, 13, .medium, .secondaryLabelColor, mono: true))
        return row(items)
    }
    /// Confirm before something that cannot be undone. Attach to the window
    /// as a sheet when one is visible; otherwise fall back to an app alert.
    static func answer(_ title: String, message: String, accept: String, destructive: Bool = false) -> Bool {
        alert(title, message: message, accept: accept, destructive: destructive).runModal() == .alertFirstButtonReturn
    }
    static func confirm(_ title: String, message: String, accept: String, destructive: Bool = false,
                        in window: NSWindow?, then run: @escaping () -> Void) {
        let panel = alert(title, message: message, accept: accept, destructive: destructive)
        guard let window, window.isVisible, window.attachedSheet == nil else {
            if panel.runModal() == .alertFirstButtonReturn { run() }
            return
        }
        panel.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { run() }
        }
    }
    private static func alert(_ title: String, message: String, accept: String, destructive: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = message
        if destructive { alert.alertStyle = .warning }
        let primary = alert.addButton(withTitle: accept)
        primary.hasDestructiveAction = destructive
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        if destructive { primary.keyEquivalent = "" ; cancel.keyEquivalent = "\r" }
        return alert
    }
    /// Results of the person's own action are toasts. Problems they must act
    /// on stay alerts.
    static func message(_ message: String, warning: Bool = false) {
        if !warning, ToastCenter.shared.show(message, kind: .info) { return }
        let alert = NSAlert()
        alert.alertStyle = warning ? .warning : .informational
        alert.messageText = message
        alert.addButton(withTitle: "好")
        if let window = ToastCenter.shared.host?.window, window.isVisible, window.attachedSheet == nil, NSApp.isActive {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
    static func done(_ message: String) {
        if !ToastCenter.shared.show(message, kind: .done) { self.message(message) }
    }
    static func edit(_ title: String, content: NSView, width: CGFloat = 430, action: String = "保存",
                     validate: () throws -> Void) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        content.translatesAutoresizingMaskIntoConstraints = false
        let wrap = NSView()
        wrap.addPinned(content, inset: 4)
        wrap.widthAnchor.constraint(equalToConstant: width).isActive = true
        wrap.layoutSubtreeIfNeeded()
        wrap.frame = NSRect(origin: .zero, size: wrap.fittingSize)
        alert.accessoryView = wrap
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        while alert.runModal() == .alertFirstButtonReturn {
            do { try validate(); return true }
            catch { message(error.localizedDescription, warning: true) }
        }
        return false
    }
}

@MainActor final class ActionButton: NSButton {
    enum Role { case standard, primary, toolbar, icon }
    private let block: () -> Void
    init(_ title: String, symbol: String? = nil, primary: Bool = false, role: Role? = nil, block: @escaping () -> Void) {
        self.block = block
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        controlSize = .regular
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title.isEmpty ? nil : title)
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            imageHugsTitle = true
            alignment = .center
        }
        switch role ?? (primary ? .primary : .standard) {
        case .primary:
            tintProminence = .primary
            keyEquivalent = "\r"
        case .icon:
            isBordered = false
            imagePosition = .imageOnly
            contentTintColor = .secondaryLabelColor
            symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        case .toolbar:
            bezelStyle = .toolbar
        case .standard:
            break
        }
        target = self; action = #selector(activate)
        setContentHuggingPriority(.required, for: .horizontal)
    }
    @objc private func activate() { block() }
    required init?(coder: NSCoder) { nil }
}

/// Let AppKit own refraction and accessibility. The content surface retains
/// legibility when the system uses reduced transparency or an offscreen pass.
/// A surface with an action also responds to hover and press as one piece.
@MainActor final class Surface: NSView {
    private let material = NSGlassEffectView()
    private let panel = NSView()
    private var tracking: NSTrackingArea?
    private var hovering = false
    private var pressing = false
    var onPress: (() -> Void)? {
        didSet {
            setAccessibilityRole(onPress == nil ? .group : .button)
            updateTrackingAreas()
        }
    }
    init(content: NSView, padding: CGFloat, radius: CGFloat = Radius.card) {
        super.init(frame:.zero)
        wantsLayer = true
        material.style = .clear
        material.cornerRadius = radius
        material.contentView = panel
        panel.wantsLayer = true
        panel.layer?.cornerRadius = radius
        panel.layer?.cornerCurve = .continuous
        panel.layer?.borderWidth = 0.65
        addPinned(material)
        panel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            panel.topAnchor.constraint(equalTo: material.topAnchor),
            panel.bottomAnchor.constraint(equalTo: material.bottomAnchor)
        ])
        panel.addPinned(content,inset:padding)
        updateLayer()
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    private func fill(_ lifted: Bool) -> NSColor {
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        return isDarkAppearance ? NSColor(srgbRed:0.18,green:0.19,blue:0.23,alpha:opaque ? 1 : (lifted ? 0.7 : 0.56))
                                : NSColor.white.withAlphaComponent(opaque ? 1 : (lifted ? 0.8 : 0.58))
    }
    override func updateLayer() {
        let dark = isDarkAppearance
        panel.layer?.backgroundColor = resolved(fill(hovering && !pressing))
        panel.layer?.borderColor = NSColor.white.withAlphaComponent(dark ? 0.15 : 0.87).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = CGSize(width:0,height:-3)
        layer?.shadowOpacity = Float(dark ? 0.13 : 0.055) * (hovering ? 1.6 : 1)
        layer?.shadowRadius = hovering ? 10 : 7
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking); self.tracking = nil }
        guard onPress != nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    private func setHover(_ value: Bool) {
        guard hovering != value else { return }
        hovering = value
        panel.animateLayerColor("backgroundColor", to: resolved(fill(value)))
        needsDisplay = true
    }
    override func mouseEntered(with event: NSEvent) { if onPress != nil { setHover(true) } }
    override func mouseExited(with event: NSEvent) {
        setHover(false)
        if pressing { pressing = false; press(false) }
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard onPress != nil, let hit = super.hitTest(point) else { return super.hitTest(point) }
        return hit is NSControl ? hit : self
    }
    override func mouseDown(with event: NSEvent) {
        guard onPress != nil else { return super.mouseDown(with: event) }
        pressing = true
        press(true, scale: 0.99)
    }
    override func mouseUp(with event: NSEvent) {
        guard onPress != nil else { return super.mouseUp(with: event) }
        let fire = pressing && bounds.contains(convert(event.locationInWindow, from: nil))
        pressing = false
        press(false)
        if fire { onPress?() }
    }
    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
}

extension NSView {
    @discardableResult func fixedWidth(_ width: CGFloat) -> Self {
        widthAnchor.constraint(equalToConstant: width).isActive = true
        return self
    }
    @discardableResult func fixedHeight(_ height: CGFloat) -> Self {
        heightAnchor.constraint(equalToConstant: height).isActive = true
        return self
    }
    func addPinned(_ child: NSView, inset: CGFloat = 0) {
        addSubview(child)
        child.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            child.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            child.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            child.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset)
        ])
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var visible: String { isEmpty ? "—" : self }
}
func formatBytes(_ number: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: number, countStyle: .file)
}
func formatTime(_ unix: Int64) -> String {
    guard unix > 0 else { return "—" }
    return Date(timeIntervalSince1970: TimeInterval(unix)).formatted(.dateTime.month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
}
