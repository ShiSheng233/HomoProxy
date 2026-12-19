import AppKit

@MainActor final class TracePanel: NSViewController {
    private let decision: TraceViewModel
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
        let title = UI.text("连接路径",19,.semibold)
        let copy = ActionButton("拷贝",symbol:"doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value.summary, forType:.string)
        }
        let close = ActionButton("完成",primary:true) { [weak self] in self?.dismiss(nil) }
        close.keyEquivalent = "\r"
        let top = UI.row([title,UI.spacer(),copy,close])
        var facts: [(String,NSView)] = [
            ("来源", UI.text(flow.source.visible,mono:true)),
            ("目标", UI.text(flow.domain.isEmpty ? flow.destination : flow.domain,13,.medium)),
        ]
        if !flow.domain.isEmpty && !flow.destination.isEmpty {
            facts.append(("地址",UI.text(flow.destination,mono:true)))
        }
        facts.append(("建立时间",UI.text(formatTime(flow.startedAt))))
        facts.append(("命中规则",UI.text(value.rule,13,.semibold)))
        if let location = value.location { facts.append(("配置位置",UI.text(location,mono:true))) }
        if let scope = value.scope { facts.append(("适用范围",UI.text(scope))) }
        if let condition = value.condition { facts.append(("匹配条件",UI.text(condition))) }
        for (_,field) in facts { field.toolTip = (field as? NSTextField)?.stringValue }
        let steps = value.steps.map { step -> NSView in
            let item = UI.row([UI.symbol("arrow.turn.down.right",size:12),UI.text(step.name,13,.medium),
                               UI.symbol("arrow.right",size:11,tint:.secondaryLabelColor),
                               UI.text(step.selected,13,.semibold),UI.spacer(),UI.text(step.reason,12,.regular,.secondaryLabelColor)])
            item.toolTip = "\(step.name) → \(step.selected)"
            return item
        }
        var body: [NSView] = [UI.form(facts)]
        if !steps.isEmpty {
            let scroll = NSScrollView()
            scroll.drawsBackground = false; scroll.hasVerticalScroller = true
            let doc = Screen.Flipped()
            doc.translatesAutoresizingMaskIntoConstraints = false
            doc.addPinned(UI.column(steps,spacing:12),inset:8)
            scroll.documentView = doc
            doc.widthAnchor.constraint(equalTo:scroll.contentView.widthAnchor).isActive = true
            doc.topAnchor.constraint(equalTo:scroll.contentView.topAnchor).isActive = true
            doc.leadingAnchor.constraint(equalTo:scroll.contentView.leadingAnchor).isActive = true
            body.append(UI.separator())
            body.append(scroll.fixedHeight(min(162,CGFloat(steps.count)*31+16)))
        }
        body.append(UI.separator())
        let endpoint = UI.text(value.final,14,.semibold,.controlAccentColor)
        endpoint.toolTip = value.final
        body.append(UI.row([UI.symbol("checkmark.circle"),UI.text("最终出口"),UI.spacer(),endpoint]))
        root.addPinned(UI.column([top,UI.card(body)],spacing:18),inset:22)
        root.fixedWidth(530)
        preferredContentSize = root.fittingSize
    }
}

#if DEBUG
#Preview("连接路径", traits: .sizeThatFitsLayout) {
    TracePanel(HomeViewModel.preview().status.traffic.connections[0])
}
#endif
