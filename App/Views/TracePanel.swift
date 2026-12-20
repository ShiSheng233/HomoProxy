import AppKit

/// The recorded decision for one connection, read top to bottom as a route:
/// where it came from, which rule matched, each group's choice, and the exit.
@MainActor final class TracePanel: NSViewController {
    private let decision: TraceViewModel
    private var route: NSStackView?
    init(_ flow: HP_Flow) {
        self.decision = TraceViewModel(flow)
        super.init(nibName:nil,bundle:nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let value = decision
        let flow = value.flow
        let root = NSView()
        view = root
        title = "连接路径"
        let tint = Page.connections.accent
        let target = flow.domain.isEmpty ? flow.destination : flow.domain
        let tile = IconTile("point.topleft.down.to.point.bottomright.curvepath", size: 30, tint: tint)
        let heading = UI.text(target, 17, .semibold)
        heading.toolTip = target
        heading.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let subtitle = UI.text([flow.network.uppercased(), formatTime(flow.startedAt)].filter { $0 != "—" && !$0.isEmpty }.joined(separator: "  "),
                               11, .regular, .secondaryLabelColor)
        let top = UI.row([tile, UI.column([heading, subtitle], spacing: 2), UI.spacer()], spacing: 10)

        var stops: [RouteStop.Model] = [
            .init(symbol: "desktopcomputer", title: "来源", value: flow.source.visible, detail: nil, emphasis: false),
            .init(symbol: "line.3.horizontal.decrease", title: "命中规则", value: value.rule,
                  detail: [value.condition, value.scope.map { "适用于 " + $0 }, value.location].compactMap { $0 }.joined(separator: "\n"),
                  emphasis: false)
        ]
        for step in value.steps {
            stops.append(.init(symbol: "square.stack.3d.up", title: step.name, value: step.selected,
                               detail: step.reason.isEmpty ? nil : step.reason, emphasis: false))
        }
        stops.append(.init(symbol: "arrow.up.forward.circle.fill", title: "最终出口", value: value.final, detail: nil, emphasis: true))
        let route = UI.column(stops.enumerated().map { index, stop in
            RouteStop(stop, first: index == 0, last: index == stops.count - 1, tint: tint)
        }, spacing: 0)
        self.route = route
        var body: NSView = route
        if stops.count > 6 {
            let scroll = NSScrollView()
            scroll.drawsBackground = false; scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true; scroll.hasVerticalScroller = true
            let doc = Screen.Flipped()
            doc.translatesAutoresizingMaskIntoConstraints = false
            doc.addPinned(route)
            scroll.documentView = doc
            doc.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor).isActive = true
            doc.topAnchor.constraint(equalTo:scroll.contentView.topAnchor).isActive = true
            doc.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor).isActive = true
            body = scroll.fixedHeight(330)
        }
        var facts: [(String, NSView)] = []
        if !flow.domain.isEmpty && !flow.destination.isEmpty { facts.append(("地址", UI.text(flow.destination, 12, .medium, mono: true))) }
        facts.append(("流量", UI.text("↓ \(formatBytes(flow.downloadBytes))   ↑ \(formatBytes(flow.uploadBytes))", 12, .medium, mono: true)))
        facts.append(("状态", UI.text(flow.active ? "活动" : "已结束", 12, .medium)))
        let card = UI.card([body, UI.hairline(), UI.grouped(facts, rowHeight: 26)], padding: Inset.card)

        let copy = ActionButton("拷贝",symbol:"doc.on.doc") {
            UI.copy(value.summary, label: "连接路径")
        }
        let close = ActionButton("完成", role: .primary) { [weak self] in self?.dismiss(nil) }
        let cancel = ActionButton("") { [weak self] in self?.dismiss(nil) }
        cancel.keyEquivalent = "\u{1b}"
        cancel.isHidden = true
        let actions = UI.row([copy, UI.spacer(), cancel, close])
        root.addPinned(UI.column([top, card, actions], spacing: 16), inset: 20)
        root.widthAnchor.constraint(equalToConstant: 460).isActive = true
        preferredContentSize = root.fittingSize
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let route { view.revealSequence(route.arrangedSubviews, y: 6, step: 0.045) }
    }
}

/// One stop on the route: a node on a vertical line, a caption and a value.
@MainActor private final class RouteStop: NSView {
    struct Model {
        let symbol: String
        let title: String
        let value: String
        let detail: String?
        let emphasis: Bool
    }
    private let first: Bool
    private let last: Bool
    private let tint: NSColor

    init(_ model: Model, first: Bool, last: Bool, tint: NSColor) {
        self.first = first; self.last = last; self.tint = tint
        super.init(frame: .zero)
        let node = IconTile(model.symbol, size: 26, tint: tint, prominent: model.emphasis)
        let caption = UI.text(model.title, 11, .medium, .secondaryLabelColor)
        let value = UI.text(model.value, model.emphasis ? 15 : 13, .semibold, model.emphasis ? tint : .labelColor)
        value.toolTip = model.value
        var texts: [NSView] = [caption, value]
        if let detail = model.detail, !detail.isEmpty {
            let note = NSTextField(wrappingLabelWithString: detail)
            note.font = .systemFont(ofSize: 11)
            note.textColor = .tertiaryLabelColor
            note.isSelectable = true
            texts.append(note)
        }
        let labels = UI.column(texts, spacing: 2)
        let row = UI.row([node, labels], spacing: 12)
        row.alignment = .top
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: last ? -2 : -14)
        ])
        setAccessibilityElement(true)
        setAccessibilityLabel("\(model.title)，\(model.value)")
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard !last else { return }
        let x: CGFloat = 13
        let path = NSBezierPath()
        path.move(to: NSPoint(x: x, y: 34))
        path.line(to: NSPoint(x: x, y: bounds.maxY + 2))
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        tint.withAlphaComponent(0.35).setStroke()
        path.setLineDash([2, 3], count: 2, phase: 0)
        path.stroke()
    }
}

#if DEBUG
#Preview("连接路径", traits: .sizeThatFitsLayout) {
    TracePanel(HomeViewModel.preview().status.traffic.connections[0])
}
#endif
