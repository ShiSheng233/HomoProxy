import AppKit

@MainActor final class ConnectionsScreen: Screen, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let search = NSSearchField()
    private let scope = NSSegmentedControl(labels:["网关","本机"], trackingMode:.selectOne,target:nil,action:nil)
    private let table = GlideTable()
    private let empty = EmptyState(symbol: "point.3.connected.trianglepath.dotted", title: "暂无连接")
    private static let columns: [(String, CGFloat)] = [
        ("来源",112),("目标",150),("命中规则",100),("出口",78),
        ("类型",52),("下载",74),("上传",70),("状态",62)
    ]
    private var list = ConnectionsViewModel()
    private var rows: [ConnectionsViewModel.Row] { list.rows }
    private lazy var details = ActionButton("连接路径",symbol:"point.topleft.down.to.point.bottomright.curvepath") { [weak self] in self?.inspect() }
    private let count = UI.text("",12,.regular,.secondaryLabelColor)
    private let chips = UI.row([], spacing: 6)
    private var chipViews: [FilterChip] = []
    private lazy var pause = ActionButton("暂停", symbol: "pause.fill") { [weak self] in self?.togglePause() }
    override var searchField: NSSearchField? { search }

    /// A filter handed over by another page, applied on the next render.
    enum Pending {
        case outbound(String), query(String)
        case device(ConnectionsViewModel.DeviceFilter), rule(ConnectionsViewModel.RuleFilter)
    }
    private let tokens = UI.row([], spacing: 6)
    private let inspector = ConnectionInspector()
    private var inspectorSurface: Surface!
    private static var showsInspector = false
    private lazy var inspectorButton = ActionButton("", symbol: "sidebar.right") { [weak self] in self?.toggleInspector() }
    static var pending: Pending?

    override func loadView() {
        super.loadView()
        search.placeholderString = "搜索地址、域名或节点"
        search.setAccessibilityLabel("搜索地址、域名或节点")
        search.delegate = self
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        search.widthAnchor.constraint(lessThanOrEqualToConstant:260).isActive = true
        let width = search.widthAnchor.constraint(equalToConstant:260)
        width.priority = .defaultHigh; width.isActive = true
        scope.target = self; scope.action = #selector(changeScope); scope.selectedSegment = 0
        let box = NSScrollView()
        box.scrollerStyle = .overlay
        box.automaticallyAdjustsContentInsets = false
        box.autohidesScrollers = true
        box.drawsBackground = false
        box.hasVerticalScroller = true; box.hasHorizontalScroller = true
        for (title, width) in Self.columns {
            let c = NSTableColumn(identifier:.init(title))
            let header = FlowColumnHeader(textCell:title)
            let key = ConnectionsViewModel.key(forColumn: title)?.rawValue ?? title
            header.key = key
            c.headerCell = header
            c.title = title; c.width = width; c.minWidth = max(50,width - 24)
            c.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: !(title == "下载" || title == "上传"))
            table.addTableColumn(c)
        }
        table.headerView = FlowHeaderView(frame: NSRect(x: 0, y: 0, width: 600, height: 30))
        table.style = .plain
        table.intercellSpacing = NSSize(width:0, height:2)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = false
        table.rowHeight = 34
        table.pillRadius = 9
        table.selectionColor = Page.connections.accent.wash(0.13, dark: 0.22)
        table.allowsColumnReordering = true
        table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(inspect)
        table.onSpace = { [weak self] in self?.inspect() }
        table.contextMenu = { [weak self] row in self?.menu(for: row) }
        table.setAccessibilityLabel("连接")
        box.documentView = table
        box.addSubview(empty)
        empty.isHidden = true
        empty.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            empty.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            empty.topAnchor.constraint(equalTo: box.topAnchor, constant: 30),
            empty.bottomAnchor.constraint(equalTo: box.bottomAnchor)
        ])
        details.toolTip = "查看连接路径（空格）"
        pause.toolTip = "暂停刷新，保留当前连接以便查看"
        chips.setClippingResistancePriority(.defaultLow, for: .horizontal)
        let chipLine = UI.row([tokens, chips, UI.spacer()], spacing: 6).fixedHeight(24)
        tokens.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        let header = UI.column([UI.row([scope,search,UI.spacer(),count]), chipLine], spacing: 10)
        table.allowsMultipleSelection = true
        inspectorButton.toolTip = "检查器"
        inspectorButton.setAccessibilityLabel("显示或隐藏检查器")
        titleActions = [pause, details, inspectorButton]
        inspector.onTrace = { [weak self] flow in
            guard let self, self.view.window?.attachedSheet == nil else { return }
            self.presentAsSheet(TracePanel(flow))
        }
        inspectorSurface = Surface(content: inspector, padding: 14)
        inspectorSurface.fixedWidth(268)
        inspectorSurface.isHidden = !Self.showsInspector
        let body = UI.row([Surface(content:box,padding:Inset.list), inspectorSurface], spacing: 16)
        body.alignment = .top
        for view in body.arrangedSubviews {
            view.topAnchor.constraint(equalTo: body.topAnchor).isActive = true
            view.bottomAnchor.constraint(equalTo: body.bottomAnchor).isActive = true
        }
        displayList(header:header, body:body)
        filter()
        if model.isPreview && !rows.isEmpty {
            table.selectRowIndexes(IndexSet(integer:0), byExtendingSelection:false)
            table.placeSelection(animated: false)
        }
    }
    override func render(force: Bool) {
        if let pending = Self.pending, isViewLoaded {
            Self.pending = nil
            switch pending {
            case .outbound(let name):
                scope.selectedSegment = 0
                search.stringValue = ""
                list.outboundFilter = name
            case .query(let text):
                scope.selectedSegment = 0
                list.outboundFilter = nil
                search.stringValue = text
            case .device(let filter):
                scope.selectedSegment = 0
                search.stringValue = ""
                list.outboundFilter = nil
                list.ruleFilter = nil
                list.deviceFilter = filter
            case .rule(let filter):
                scope.selectedSegment = 0
                search.stringValue = ""
                list.outboundFilter = nil
                list.deviceFilter = nil
                list.ruleFilter = filter
            }
            table.deselectAll(nil)
        }
        filter()
    }

    private func togglePause() {
        list.paused.toggle()
        pause.crossfadeNextChange()
        pause.title = list.paused ? "继续" : "暂停"
        pause.image = NSImage(systemSymbolName: list.paused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        pause.toolTip = list.paused ? "恢复实时刷新" : "暂停刷新，保留当前连接以便查看"
        filter()
    }

    private func toggleInspector() {
        Self.showsInspector.toggle()
        inspectorSurface.isHidden = !Self.showsInspector
        if Self.showsInspector {
            updateInspector()
            view.layoutSubtreeIfNeeded()
            inspectorSurface.revealContent(x: 10)
        }
    }

    #if DEBUG
    func showInspectorForPreview(selecting rows: IndexSet) {
        if !Self.showsInspector { toggleInspector() }
        table.selectRowIndexes(rows, byExtendingSelection: false)
        updateInspector()
    }
    func hideInspectorForPreview() { if Self.showsInspector { toggleInspector() } }
    #endif

    private func updateInspector() {
        guard Self.showsInspector else { return }
        let selection = table.selectedRowIndexes.filteredIndexSet { rows.indices.contains($0) }
        if selection.count == 1, let index = selection.first {
            inspector.show(.single(rows[index]))
        } else if selection.count > 1 {
            inspector.show(.summary(title: "已选 \(selection.count) 条", list.summary(selection: selection)))
        } else {
            inspector.show(.summary(title: list.activeFilters.isEmpty ? "全部连接" : "筛选结果", list.summary()))
        }
    }

    /// Device and rule filters arrive from other pages and show as tokens
    /// that remove themselves when clicked.
    private func updateTokens() {
        for old in tokens.arrangedSubviews { old.removeFromSuperview() }
        for filter in list.activeFilters {
            let tint: NSColor
            switch filter {
            case .device: tint = Page.devices.accent
            case .rule: tint = Page.rules.accent
            case .outbound, .query: continue
            }
            tokens.addArrangedSubview(FilterToken(filter.title, tint: tint) { [weak self] in
                guard let self else { return }
                self.list.clear(filter)
                self.table.deselectAll(nil)
                self.filter()
            })
        }
        tokens.isHidden = tokens.arrangedSubviews.isEmpty
    }

    private func choose(_ outbound: String?) {
        guard list.outboundFilter != outbound else { return }
        table.deselectAll(nil)
        list.outboundFilter = outbound
        filter()
        table.enclosingScrollView?.contentView.revealContent(y: 3)
    }

    /// Chips keep their identity while names stay the same, so hover and
    /// selection survive live count changes.
    private func updateChips() {
        let all = list.outboundChips
        let total = all.reduce(0) { $0 + $1.count }
        let names: [String?] = [nil] + all.map(\.name)
        if chipViews.map(\.value) != names {
            for old in chipViews { old.removeFromSuperview() }
            chipViews = [FilterChip("全部", value: nil, count: total, tint: Page.connections.accent) { [weak self] in self?.choose($0) }]
            chipViews += all.map { chip in
                FilterChip(chip.name, value: chip.name, count: chip.count, tint: Page.connections.accent) { [weak self] in self?.choose($0) }
            }
            for (index, view) in chipViews.enumerated() {
                chips.addArrangedSubview(view)
                // Chips that do not fit drop off from the end.
                chips.setVisibilityPriority(.init(rawValue: Float(max(1, 999 - index))), for: view)
            }
            if let first = chipViews.first { chips.setVisibilityPriority(.mustHold, for: first) }
        }
        for (view, number) in zip(chipViews, [total] + all.map(\.count)) { view.setCount(number) }
        for view in chipViews { view.setSelected(view.value == list.outboundFilter, animated: true) }
    }
    func controlTextDidChange(_ obj: Notification) { filter() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        details.isEnabled = rows.indices.contains(table.selectedRow)
        updateInspector()
    }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        if let first = tableView.sortDescriptors.first, let key = ConnectionsViewModel.SortKey(rawValue: first.key ?? "") {
            list.sort = (key, first.ascending)
        } else {
            list.sort = nil
        }
        tableView.headerView?.needsDisplay = true
        filter()
        table.enclosingScrollView?.contentView.revealContent(y: 3)
    }
    @objc private func inspect() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard rows.indices.contains(row), view.window?.attachedSheet == nil else { return }
        presentAsSheet(TracePanel(rows[row].flow))
    }
    @objc private func changeScope() {
        table.deselectAll(nil)
        filter()
        table.enclosingScrollView?.contentView.revealContent(x:scope.selectedSegment == 1 ? 7 : -7)
    }
    private func filter() {
        let selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
        list.scope = scope.selectedSegment == 1 ? .local : .gateway
        list.query = search.stringValue.trimmed
        list.update(gateway: model.status.traffic, local: model.localTraffic, running: model.running)
        count.stringValue = list.paused ? "已暂停  " + list.countText : list.countText
        updateChips()
        updateTokens()
        table.reloadData()
        let restored = IndexSet(rows.indices.filter { selection.contains(rows[$0].id) })
        if restored.isEmpty { table.deselectAll(nil) }
        else { table.selectRowIndexes(restored, byExtendingSelection:false) }
        table.placeSelection(animated: false)
        details.isEnabled = rows.indices.contains(table.selectedRow)
        let stopped = scope.selectedSegment == 0 && !model.running
        updateInspector()
        if !search.stringValue.trimmed.isEmpty || !list.activeFilters.isEmpty {
            empty.set(symbol: "magnifyingglass", title: "没有匹配的连接")
        } else if stopped {
            empty.set(symbol: "pause.circle", title: "家庭服务未运行")
        } else {
            empty.set(symbol: "point.3.connected.trianglepath.dotted", title: "暂无连接",
                      message: scope.selectedSegment == 1 ? "本机代理开启后显示" : "")
        }
        empty.show(rows.isEmpty)
    }

    private func menu(for index: Int) -> NSMenu? {
        guard rows.indices.contains(index) else { return nil }
        let row = rows[index]
        let menu = NSMenu()
        menu.addItem(MenuAction.item("查看连接路径", symbol: "point.topleft.down.to.point.bottomright.curvepath") { [weak self] in
            guard let self, self.view.window?.attachedSheet == nil else { return }
            self.presentAsSheet(TracePanel(row.flow))
        })
        menu.addItem(.separator())
        menu.addItem(MenuAction.item("拷贝目标", symbol: "doc.on.doc") { UI.copy(row.target, label: "目标") })
        menu.addItem(MenuAction.item("拷贝来源", symbol: "doc.on.doc") { UI.copy(row.source, label: "来源") })
        menu.addItem(MenuAction.item("拷贝连接路径", symbol: "doc.on.clipboard") { UI.copy(row.summary, label: "连接路径") })
        return menu
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RuledRow() }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tc: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let tc else { return nil }
        let f = rows[row]
        let values: [String] = [f.source,f.target,f.rule,f.outbound,f.network,f.download,f.upload,f.active ? "活动" : "结束"]
        // The user can reorder columns. Their visual index is not a data key.
        guard let index = Self.columns.firstIndex(where: { $0.0 == tc.identifier.rawValue }),
              values.indices.contains(index) else { return nil }
        let cell = (tableView.makeView(withIdentifier:tc.identifier,owner:nil) as? FlowCell) ?? FlowCell()
        cell.identifier = tc.identifier
        cell.value.stringValue = values[index]
        cell.value.font = index == 1 ? .systemFont(ofSize: 12.5, weight: .medium) : .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        switch index {
        case 3: cell.value.textColor = f.outbound == "直连" ? .secondaryLabelColor : Page.connections.accent
        case 7: cell.value.textColor = f.active ? .labelColor : .tertiaryLabelColor
        case 4, 5, 6: cell.value.textColor = f.active ? .secondaryLabelColor : .tertiaryLabelColor
        default: cell.value.textColor = f.active ? .labelColor : .secondaryLabelColor
        }
        cell.showDot(index == 7 ? (f.active ? .hpActive : .quaternaryLabelColor) : nil)
        cell.toolTip = f.summary
        return cell
    }
}

#if DEBUG
#Preview("连接", traits: .fixedLayout(width: 810, height: 670)) {
    ConnectionsScreen(.preview(.ready)) { _ in }
}
#endif
