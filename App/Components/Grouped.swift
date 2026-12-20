import AppKit

/// A titled group in the System Settings style: a small title above a
/// lightly filled box, with rows separated by inset hairlines. Groups nest
/// inside a glass card without competing with the card's own heading.
@MainActor final class GroupSection: NSView {
    private let title = UI.text("", 12, .semibold, .secondaryLabelColor)
    private let header: NSStackView
    private let trailing: NSStackView
    private let box = GroupBox()
    private let rows = UI.column([], spacing: 0)

    init(_ name: String, trailing items: [NSView] = []) {
        trailing = UI.row(items, spacing: 6)
        header = UI.row([title, UI.spacer(), trailing], spacing: 8)
        super.init(frame: .zero)
        title.isSelectable = false
        title.stringValue = name
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        box.addPinned(rows, inset: 0)
        let stack = UI.column([header.fixedHeight(22), box], spacing: 6)
        header.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 2)
        addPinned(stack)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(name)
    }
    required init?(coder: NSCoder) { nil }

    func setTitle(_ name: String) {
        if title.stringValue != name { title.stringValue = name; setAccessibilityLabel(name) }
    }

    func setTrailing(_ items: [NSView]) {
        for old in trailing.arrangedSubviews { old.removeFromSuperview() }
        for item in items { trailing.addArrangedSubview(item) }
    }

    /// Replaces the rows. Each row gets the same horizontal padding, and
    /// hairlines start at that padding so they line up with the text.
    func setRows(_ views: [NSView], padding: CGFloat = 12) {
        for old in rows.arrangedSubviews { old.removeFromSuperview() }
        for (index, view) in views.enumerated() {
            if index > 0 {
                let line = UI.hairline()
                let holder = NSView()
                holder.addSubview(line)
                line.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    line.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: padding),
                    line.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
                    line.topAnchor.constraint(equalTo: holder.topAnchor),
                    line.bottomAnchor.constraint(equalTo: holder.bottomAnchor)
                ])
                rows.addArrangedSubview(holder)
                holder.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
            }
            let cell = NSView()
            cell.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: padding),
                view.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -padding),
                view.topAnchor.constraint(equalTo: cell.topAnchor, constant: 7),
                view.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -7)
            ])
            rows.addArrangedSubview(cell)
            cell.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        box.isHidden = views.isEmpty
    }
}

/// The filled box of a group. Concentric with a card padded by 14.
@MainActor final class GroupBox: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Radius.card - 14
        layer?.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = resolved(NSColor.labelColor.wash(0.035, dark: 0.06))
    }
}

/// A short horizontal meter for a value relative to the largest in its
/// list. It is drawn once per update and never animates on live data.
@MainActor final class MeterBar: NSView {
    var fraction: CGFloat = 0 { didSet { if fraction != oldValue { needsDisplay = true } } }
    var tint: NSColor = .secondaryLabelColor { didSet { needsDisplay = true } }

    init(width: CGFloat? = nil, height: CGFloat = 4) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        if let width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        heightAnchor.constraint(equalToConstant: height).isActive = true
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        NSColor.labelColor.wash(0.08, dark: 0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        let value = min(1, max(0, fraction))
        guard value > 0 else { return }
        let width = max(bounds.height, bounds.width * value)
        tint.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height), xRadius: radius, yRadius: radius).fill()
    }
}

/// A compact figure: a small caption, a prominent value and an optional
/// detail line. Used in rows of equal tiles.
@MainActor final class MetricTile: NSView {
    private let caption = UI.text("", 11, .medium, .secondaryLabelColor)
    private let value = UI.text("", 15, .semibold, mono: true)
    private let detail = UI.text("", 11, .regular, .secondaryLabelColor, mono: true)

    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [caption, value, detail] { label.isSelectable = false }
        value.isSelectable = true
        let box = GroupBox()
        box.addPinned(UI.column([caption, value, detail], spacing: 2), inset: 10)
        addPinned(box)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { nil }

    func set(_ title: String, _ text: String, detail more: String?, tint: NSColor) {
        caption.stringValue = title
        value.stringValue = text
        value.toolTip = text
        value.textColor = tint
        detail.stringValue = more ?? " "
        setAccessibilityLabel([title, text, more].compactMap { $0 }.joined(separator: "，"))
    }
}
