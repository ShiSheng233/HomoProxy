import AppKit

/// The connections page's optional side panel. With no selection it sums up
/// what the list shows; with several rows it sums up those rows; with one
/// row it shows where that connection went. Rebuilt only when its content
/// changes, without motion on live updates.
@MainActor final class ConnectionInspector: NSView {
    private let stack = UI.column([], spacing: 14)
    private var shown: Content?
    var onTrace: ((HP_Flow) -> Void)?

    enum Content: Equatable {
        case summary(title: String, ConnectionSummary)
        case single(ConnectionsViewModel.Row)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let document = Screen.Flipped()
        document.addPinned(stack, inset: 2)
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor)
        ])
        addPinned(scroll)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("连接检查器")
    }
    required init?(coder: NSCoder) { nil }

    func show(_ content: Content) {
        guard content != shown else { return }
        shown = content
        for old in stack.arrangedSubviews { old.removeFromSuperview() }
        let views: [NSView]
        switch content {
        case .summary(let title, let summary): views = self.summary(title, summary)
        case .single(let row): views = single(row)
        }
        for view in views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    private static func pair(_ name: String, _ value: String, mono: Bool = true, tint: NSColor = .labelColor) -> NSView {
        let label = UI.text(name, 12, .regular, .secondaryLabelColor)
        label.isSelectable = false
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let text = UI.text(value, 12, .medium, tint, mono: mono)
        text.alignment = .right
        text.toolTip = value
        return UI.row([label, UI.spacer(), text], spacing: 10)
    }

    private func summary(_ title: String, _ summary: ConnectionSummary) -> [NSView] {
        let heading = UI.text(title, 15, .semibold)
        heading.isSelectable = false
        let facts = GroupSection("概况")
        facts.setRows([
            Self.pair("连接", "\(summary.count)"),
            Self.pair("活动", "\(summary.active)"),
            Self.pair("下载", formatBytes(summary.download)),
            Self.pair("上传", formatBytes(summary.upload))
        ])
        var views: [NSView] = [heading, facts]
        for (name, shares, tint) in [("出口", summary.outbounds, Page.profile.accent), ("目标", summary.hosts, Page.connections.accent)]
        where !shares.isEmpty {
            let section = GroupSection(name)
            section.setRows(shares.map { share in
                let label = UI.text(share.name, 12, .medium)
                label.toolTip = share.name
                let bytes = UI.text(formatBytes(share.bytes), 11, .medium, .secondaryLabelColor, mono: true)
                bytes.setContentCompressionResistancePriority(.required, for: .horizontal)
                let bar = MeterBar(height: 4)
                bar.fraction = CGFloat(share.fraction)
                bar.tint = share.name == "其他" ? .tertiaryLabelColor : tint
                return UI.column([UI.row([label, UI.spacer(), bytes], spacing: 8), bar], spacing: 5)
            })
            views.append(section)
        }
        return views
    }

    private func single(_ row: ConnectionsViewModel.Row) -> [NSView] {
        let trace = TraceViewModel(row.flow)
        let heading = UI.text(row.target, 15, .semibold)
        heading.toolTip = row.target
        let facts = GroupSection("连接")
        facts.setRows([
            Self.pair("来源", row.source),
            Self.pair("类型", row.network, mono: false),
            Self.pair("下载", row.download),
            Self.pair("上传", row.upload),
            Self.pair("状态", row.active ? "活动" : "已结束", mono: false, tint: row.active ? .hpActive : .secondaryLabelColor)
        ])
        // The decision reads top to bottom: rule, groups, final outbound.
        var stops: [NSView] = [Self.pair("规则", trace.rule, mono: false)]
        if let condition = trace.condition { stops.append(Self.pair("条件", condition, mono: false)) }
        for step in trace.steps {
            stops.append(Self.pair(step.name, step.selected, mono: false))
        }
        stops.append(Self.pair("出口", trace.final, mono: false, tint: Page.profile.accent))
        let more = ActionButton("完整路径", symbol: "point.topleft.down.to.point.bottomright.curvepath", role: .icon) { [weak self] in
            self?.onTrace?(row.flow)
        }
        more.toolTip = "查看完整连接路径"
        let path = GroupSection("路径", trailing: [more])
        path.setRows(stops)
        return [heading, facts, path]
    }
}

/// A removable filter: label and a close mark, in the page tint.
@MainActor final class FilterToken: Pressable {
    init(_ title: String, tint: NSColor, remove: @escaping () -> Void) {
        super.init(frame: .zero)
        let label = UI.text(title, 12, .medium, tint)
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        let mark = UI.symbol("xmark", size: 8, tint: tint)
        let row = UI.row([label, mark], spacing: 5)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 9)
        addPinned(row)
        heightAnchor.constraint(equalToConstant: 24).isActive = true
        widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true
        cornerRadius = 12
        pressScale = 0.96
        restColor = tint.wash(0.15, dark: 0.24)
        hoverColor = tint.wash(0.22, dark: 0.32)
        pressedColor = tint.wash(0.28, dark: 0.38)
        onPress = remove
        toolTip = "移除筛选"
        setAccessibilityLabel("移除筛选 " + title)
    }
    required init?(coder: NSCoder) { nil }
}
