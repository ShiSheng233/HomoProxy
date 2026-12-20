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
    override var searchField: NSSearchField? { search }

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
        titleActions = [details]
        displayList(header:UI.row([scope,search,UI.spacer(),count]), body:Surface(content:box,padding:Inset.list))
        filter()
        if model.isPreview && !rows.isEmpty {
            table.selectRowIndexes(IndexSet(integer:0), byExtendingSelection:false)
            table.placeSelection(animated: false)
        }
    }
    override func render(force: Bool) { filter() }
    func controlTextDidChange(_ obj: Notification) { filter() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        details.isEnabled = rows.indices.contains(table.selectedRow)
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
        let selection = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
        list.scope = scope.selectedSegment == 1 ? .local : .gateway
        list.query = search.stringValue.trimmed
        list.update(gateway: model.status.traffic, local: model.localTraffic, running: model.running)
        count.stringValue = list.countText
        table.reloadData()
        if let selection, let index = rows.firstIndex(where: { $0.id == selection }) {
            table.selectRowIndexes(IndexSet(integer:index), byExtendingSelection:false)
        } else { table.deselectAll(nil) }
        table.placeSelection(animated: false)
        details.isEnabled = rows.indices.contains(table.selectedRow)
        let stopped = scope.selectedSegment == 0 && !model.running
        if !search.stringValue.trimmed.isEmpty {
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
