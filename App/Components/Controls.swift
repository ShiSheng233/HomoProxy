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
    static func symbol(_ name: String, size: CGFloat = 16, tint: NSColor = .controlAccentColor) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        view.symbolConfiguration = .init(pointSize: size, weight: .medium)
        view.contentTintColor = tint
        return view
    }
    static func row(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.detachesHiddenViews = true
        return stack
    }
    static func column(_ views: [NSView], spacing: CGFloat = 12, fill: Bool = true) -> NSStackView {
        let stack = NSStackView()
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
        let box = Surface()
        box.addPinned(column(views), inset: padding)
        return box
    }
    static func link(_ name: String, _ title: String, _ value: String, active: Bool? = nil) -> NSStackView {
        var items: [NSView] = [symbol(name).fixedWidth(22), text(title), spacer()]
        if let active { items.append(symbol("circle.fill", size: 8, tint: active ? .systemGreen : .tertiaryLabelColor)) }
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
            imagePosition = .imageLeading
        }
        if primary { bezelColor = .controlAccentColor }
        target = self; action = #selector(activate)
        setContentHuggingPriority(.required, for: .horizontal)
    }
    @objc private func activate() { block() }
    required init?(coder: NSCoder) { nil }
}

@MainActor class Surface: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.7
        updateLayer()
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.8).cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.54).cgColor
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
    return Date(timeIntervalSince1970: TimeInterval(unix)).formatted(date: .abbreviated, time: .shortened)
}
