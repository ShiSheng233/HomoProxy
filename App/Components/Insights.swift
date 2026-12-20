import AppKit

/// Where the traffic goes right now, in the manner of Surge's dashboard:
/// the top five by bytes for one dimension at a time, each with a bar
/// relative to the whole. Switching the dimension slides the rows; live
/// updates replace numbers in place without motion.
@MainActor final class TrafficRanking: NSView {
    enum Dimension: Int, CaseIterable {
        case outbound, device, host
        var title: String { ["出口", "设备", "目标"][rawValue] }
        var tint: NSColor { [Page.profile.accent, Page.devices.accent, Page.connections.accent][rawValue] }
    }
    private let picker = NSSegmentedControl(labels: Dimension.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let rows = UI.column([], spacing: 10)
    private let empty = UI.text("暂无流量", 12, .regular, .secondaryLabelColor)
    private let total = UI.text("", 12, .medium, .secondaryLabelColor, mono: true)
    private var insights = InsightsViewModel.empty
    private var shown: [InsightsViewModel.Share]?
    private(set) var card: Surface!
    var onOpen: ((Dimension, InsightsViewModel.Share) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        picker.controlSize = .small
        picker.selectedSegment = 0
        picker.target = self
        picker.action = #selector(changeDimension)
        picker.setAccessibilityLabel("排行维度")
        total.isSelectable = false
        empty.isSelectable = false
        let heading = UI.heading("chart.bar.xaxis", "流量排行", tint: Page.overview.accent, trailing: [total, picker])
        card = UI.card([heading, rows, empty], padding: Inset.card)
        addPinned(card)
    }
    required init?(coder: NSCoder) { nil }

    var dimension: Dimension { Dimension(rawValue: picker.selectedSegment) ?? .outbound }

    func update(_ next: InsightsViewModel) {
        insights = next
        let connections = next.totalConnections
        total.stringValue = next.isEmpty ? "" : "\(connections) 个连接  " + formatBytes(next.totalDownload + next.totalUpload)
        display(animated: false)
    }

    @objc private func changeDimension() {
        display(animated: true)
    }

    private func display(animated: Bool) {
        let list: [InsightsViewModel.Share]
        switch dimension {
        case .outbound: list = insights.outbounds
        case .device: list = insights.devices
        case .host: list = insights.hosts
        }
        guard list != shown || animated else { return }
        shown = list
        for old in rows.arrangedSubviews { old.removeFromSuperview() }
        let tint = dimension.tint
        for share in list {
            let line = RankingRow(share, tint: share.name == "其他" ? .tertiaryLabelColor : tint)
            if let onOpen, share.name != "其他" {
                let dimension = dimension
                line.onPress = { onOpen(dimension, share) }
            }
            rows.addArrangedSubview(line)
            line.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        empty.isHidden = !list.isEmpty
        rows.isHidden = list.isEmpty
        if animated {
            layoutSubtreeIfNeeded()
            rows.revealContent(x: 6)
        }
    }
}

/// One ranked entry: name and figures on one line, its share underneath.
@MainActor private final class RankingRow: Pressable {
    init(_ share: InsightsViewModel.Share, tint: NSColor) {
        super.init(frame: .zero)
        cornerRadius = 8
        pressScale = 0.99
        let name = UI.text(share.name, 13, .medium)
        name.isSelectable = false
        name.toolTip = share.name
        let count = UI.text(share.connections > 0 ? "\(share.connections) 个连接" : "", 11, .regular, .secondaryLabelColor)
        count.isSelectable = false
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        let bytes = UI.text(formatBytes(share.bytes), 12, .semibold, mono: true)
        bytes.isSelectable = false
        bytes.alignment = .right
        bytes.setContentCompressionResistancePriority(.required, for: .horizontal)
        let bar = MeterBar(height: 5)
        bar.fraction = CGFloat(share.fraction)
        bar.tint = tint
        let line = UI.row([name, UI.spacer(), count, bytes.fixedWidth(78)], spacing: 10)
        let stack = UI.column([line, bar], spacing: 5)
        addPinned(stack, inset: 4)
        setAccessibilityLabel("\(share.name)，\(formatBytes(share.bytes))，\(share.connections) 个连接")
        toolTip = "下载 \(formatBytes(share.download))\n上传 \(formatBytes(share.upload))"
    }
    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        guard onPress != nil else { return }
        super.mouseDown(with: event)
    }
}

/// A filter chip: a capsule with a label and a count. The selected chip
/// takes the page tint; switching chips crossfades the fill.
@MainActor final class FilterChip: Pressable {
    let value: String?
    private let label = UI.text("", 12, .medium)
    private let count = UI.text("", 11, .semibold, .secondaryLabelColor, mono: true)
    private let tint: NSColor
    private(set) var selected = false

    init(_ title: String, value: String?, count number: Int, tint: NSColor, action: @escaping (String?) -> Void) {
        self.value = value
        self.tint = tint
        super.init(frame: .zero)
        label.isSelectable = false
        count.isSelectable = false
        label.stringValue = title
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.init(400), for: .horizontal)
        count.stringValue = "\(number)"
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = UI.row([label, count], spacing: 5)
        addPinned(row, inset: 0)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        widthAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
        cornerRadius = 12
        pressScale = 0.96
        onPress = { action(value) }
        toolTip = title
        setAccessibilityLabel("\(title)，\(number) 个连接")
        apply(animated: false)
    }
    required init?(coder: NSCoder) { nil }

    func setCount(_ number: Int) {
        let text = "\(number)"
        if count.stringValue != text { count.stringValue = text }
        setAccessibilityLabel("\(label.stringValue)，\(number) 个连接")
    }

    func setSelected(_ value: Bool, animated: Bool) {
        guard selected != value else { return }
        selected = value
        apply(animated: animated)
    }

    private func apply(animated: Bool) {
        label.textColor = selected ? tint : .labelColor
        count.textColor = selected ? tint : .secondaryLabelColor
        hoverColor = selected ? tint.wash(0.2, dark: 0.3) : NSColor.labelColor.wash(0.08, dark: 0.11)
        pressedColor = selected ? tint.wash(0.26, dark: 0.36) : NSColor.labelColor.wash(0.12, dark: 0.15)
        let rest = selected ? tint.wash(0.15, dark: 0.24) : NSColor.labelColor.wash(0.05, dark: 0.07)
        if animated { animateLayerColor("backgroundColor", to: resolved(rest), duration: Motion.Duration.small) }
        restColor = rest
        setAccessibilityValue(selected ? "已选中" : nil)
    }
}
