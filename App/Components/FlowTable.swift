import AppKit

/// A quiet column title with the native sort direction drawn as a chevron.
@MainActor final class FlowColumnHeader: NSTableHeaderCell {
    var key = ""
    override func draw(withFrame frame: NSRect, in controlView: NSView) {
        let sorted = (controlView as? NSTableHeaderView)?.tableView?.sortDescriptors.first
        let active = sorted?.key == key
        let title = NSAttributedString(string: stringValue, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: active ? .semibold : .medium),
            .foregroundColor: active ? NSColor.labelColor : NSColor.secondaryLabelColor
        ])
        let size = title.size()
        title.draw(at: NSPoint(x: frame.minX + 9, y: frame.midY - size.height / 2))
        guard active, let ascending = sorted?.ascending,
              let image = NSImage(systemSymbolName: ascending ? "chevron.up" : "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 8, weight: .bold).applying(.init(paletteColors: [.secondaryLabelColor]))) else { return }
        let rect = NSRect(x: frame.minX + 13 + size.width, y: frame.midY - image.size.height / 2, width: image.size.width, height: image.size.height)
        image.draw(in: rect)
    }
    override func drawSortIndicator(withFrame cellFrame: NSRect, in controlView: NSView, ascending: Bool, priority: Int) { }
}

@MainActor final class FlowHeaderView: NSTableHeaderView {
    override func draw(_ dirtyRect: NSRect) {
        guard let table = tableView else { return }
        for index in 0..<table.numberOfColumns {
            let rect = headerRect(ofColumn: index)
            guard rect.intersects(dirtyRect) else { continue }
            table.tableColumns[index].headerCell.draw(withFrame: rect, in: self)
        }
        NSColor.hpHairline.setFill()
        NSRect(x: 8, y: bounds.maxY - 0.5, width: max(0, bounds.width - 16), height: 0.5).fill()
    }
}

@MainActor final class FlowCell: NSTableCellView {
    let value = UI.text("", 12, .regular, .labelColor, mono:true)
    private let dot = StatusDot(diameter: 6)
    private lazy var dotSpacing = value.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 21)
    private lazy var plainSpacing = value.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9)

    override init(frame:NSRect) {
        super.init(frame:frame)
        value.isSelectable = false
        value.translatesAutoresizingMaskIntoConstraints = false
        addSubview(value)
        addSubview(dot)
        textField = value
        dot.isHidden = true
        NSLayoutConstraint.activate([
            plainSpacing,
            value.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-4),
            value.centerYAnchor.constraint(equalTo:centerYAnchor),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder:NSCoder){nil}

    func showDot(_ color: NSColor?) {
        dot.isHidden = color == nil
        if let color { dot.set(color, animated: false) }
        plainSpacing.isActive = color == nil
        dotSpacing.isActive = color != nil
    }
}
