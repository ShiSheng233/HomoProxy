import AppKit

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
        for (index, field) in fields.enumerated() { field.1.setAccessibilityLabel(titles[index].stringValue) }
        return grid
    }
    static func card(_ views: [NSView], padding: CGFloat = 18) -> Surface {
        Surface(content: column(views), padding: padding)
    }
    static func link(_ name: String, _ title: String, _ value: String, active: Bool? = nil) -> NSStackView {
        var items: [NSView] = [symbol(name).fixedWidth(22), text(title), spacer()]
        if let active { items.append(symbol("circle.fill", size: 8, tint: active ? .hpActive : .tertiaryLabelColor)) }
        items.append(text(value, 13, .medium, .secondaryLabelColor, mono: true))
        return row(items)
    }
    static func answer(_ title: String, message: String, accept: String, destructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = message
        let primary = alert.addButton(withTitle: accept)
        primary.hasDestructiveAction = destructive
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        if destructive { primary.keyEquivalent = "" }
        return alert.runModal() == .alertFirstButtonReturn
    }
    static func message(_ message: String, warning: Bool = false) {
        let alert = NSAlert()
        alert.alertStyle = warning ? .warning : .informational
        alert.messageText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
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
    private let block: () -> Void
    init(_ title: String, symbol: String? = nil, primary: Bool = false, block: @escaping () -> Void) {
        self.block = block
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .rounded
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            alignment = .center
        }
        if primary { bezelColor = .hpAccent }
        target = self; action = #selector(activate)
        setContentHuggingPriority(.required, for: .horizontal)
    }
    @objc private func activate() { block() }
    required init?(coder: NSCoder) { nil }
}

/// Let AppKit own refraction and accessibility. The content surface retains
/// legibility when the system uses reduced transparency or an offscreen pass.
@MainActor final class Surface: NSView {
    private let material = NSGlassEffectView()
    private let panel = NSView()
    init(content: NSView, padding: CGFloat) {
        super.init(frame:.zero)
        wantsLayer = true
        material.style = .clear
        material.cornerRadius = 20
        material.contentView = panel
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 20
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
    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua,.aqua]) == .darkAqua
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let color = dark ? NSColor(srgbRed:0.18,green:0.19,blue:0.23,alpha:opaque ? 1 : 0.56)
                         : NSColor.white.withAlphaComponent(opaque ? 1 : 0.58)
        panel.layer?.backgroundColor = color.cgColor
        panel.layer?.borderColor = NSColor.white.withAlphaComponent(dark ? 0.15 : 0.87).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = CGSize(width:0,height:-3)
        layer?.shadowOpacity = dark ? 0.13 : 0.055
        layer?.shadowRadius = 7
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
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
