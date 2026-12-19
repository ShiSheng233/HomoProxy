import AppKit

@MainActor final class FlowColumnHeader: NSTableHeaderCell {
    override func draw(withFrame frame: NSRect, in controlView: NSView) {
        let title = NSAttributedString(string: stringValue, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        title.draw(at: NSPoint(x:frame.minX+7,y:frame.midY-title.size().height/2))
    }
}

@MainActor final class FlowCell: NSTableCellView {
    let value = UI.text("", 12, .regular, .labelColor, mono:true)
    override init(frame:NSRect) {
        super.init(frame:frame)
        value.isSelectable = false
        value.translatesAutoresizingMaskIntoConstraints = false
        addSubview(value)
        textField = value
        NSLayoutConstraint.activate([
            value.leadingAnchor.constraint(equalTo:leadingAnchor,constant:7),
            value.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-4),
            value.centerYAnchor.constraint(equalTo:centerYAnchor)
        ])
    }
    required init?(coder:NSCoder){nil}
}

@MainActor final class FlowRow: NSTableRowView {
    override var isSelected: Bool { didSet { needsDisplay = true } }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawBackground(in dirtyRect:NSRect) {
        if isSelected {
            Page.connections.accent.withAlphaComponent(0.13).setFill()
            NSBezierPath(roundedRect:bounds.insetBy(dx:0,dy:1),xRadius:8,yRadius:8).fill()
        } else {
            NSColor.separatorColor.withAlphaComponent(0.12).setFill()
            NSRect(x:bounds.minX+6,y:bounds.maxY-0.5,width:max(0,bounds.width-12),height:0.5).fill()
        }
    }
}
