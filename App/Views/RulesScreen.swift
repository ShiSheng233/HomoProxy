import AppKit

/// Rules match top to bottom. Order is edited by dragging, rows are removed
/// with Delete and come back with Undo, and every change is one undo step.
@MainActor final class RulesScreen: Screen, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static let rowType = NSPasteboard.PasteboardType("dev.shisheng.homoproxy.rule-row")
    private let table = GlideTable()
    private let search = NSSearchField()
    private let count = UI.text("", 12, .regular, .secondaryLabelColor)
    private let notice = UI.text("分流由配置文件决定，以下规则已暂停", 12, .medium, .secondaryLabelColor)
    private let empty = EmptyState(symbol: "arrow.triangle.branch", title: "跟随 sing-box 配置",
                                   message: "新建规则可为指定设备单独分流")
    private var shown = RulesViewModel(rules: [], devices: [], policies: [:])
    private var rows: [RulesViewModel.Row] = []
    private var loaded = false
    private var fileRouting = false
    private var canEdit: Bool { !model.fileRouting && !model.busy }
    private lazy var create = ActionButton("新建规则",symbol:"plus") { [weak self] in self?.edit(nil) }
    private lazy var start = ActionButton("新建规则", symbol: "plus") { [weak self] in self?.edit(nil) }
    override var searchField: NSSearchField? { search }

    override func loadView() {
        super.loadView()
        titleActions = [create]
        search.placeholderString = "搜索规则或出口"
        search.setAccessibilityLabel("搜索规则或出口")
        search.delegate = self
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        search.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        let width = search.widthAnchor.constraint(equalToConstant: 240)
        width.priority = .defaultHigh; width.isActive = true
        let column = NSTableColumn(identifier: .init("rule"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 54
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.selectionColor = Page.rules.accent.wash(0.13, dark: 0.22)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(editSelected)
        table.allowsMultipleSelection = true
        table.registerForDraggedTypes([Self.rowType])
        table.draggingDestinationFeedbackStyle = .gap
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setAccessibilityLabel("分流规则")
        table.onDelete = { [weak self] in self?.removeSelected() }
        table.contextMenu = { [weak self] row in self?.menu(for: row) }
        let scroller = NSScrollView()
        scroller.drawsBackground = false
        scroller.hasVerticalScroller = true
        scroller.autohidesScrollers = true
        scroller.scrollerStyle = .overlay
        scroller.automaticallyAdjustsContentInsets = false
        scroller.documentView = table
        table.autoresizingMask = [.width]
        scroller.addSubview(empty)
        empty.isHidden = true
        empty.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            empty.leadingAnchor.constraint(equalTo: scroller.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: scroller.trailingAnchor),
            empty.topAnchor.constraint(equalTo: scroller.topAnchor),
            empty.bottomAnchor.constraint(equalTo: scroller.bottomAnchor)
        ])
        empty.addAction(start)
        notice.isSelectable = false
        notice.toolTip = "应用内的规则已保留。切回应用管理分流后可继续编辑。"
        displayList(header: UI.row([search, UI.spacer(), notice, count]), body: Surface(content: scroller, padding: Inset.list))
        loaded = true
        render(force: true)
    }

    /// Live hits per rule (one-based, as in the trace), shown in place.
    private var hits: [Int: Int] = [:]

    override func render(force: Bool) {
        guard loaded else { return }
        let nextHits = model.running && !model.fileRouting ? model.insights.ruleHits : [:]
        if nextHits != hits {
            hits = nextHits
            table.enumerateAvailableRowViews { [weak self] view, row in
                guard let self, self.rows.indices.contains(row), let cell = view.view(atColumn: 0) as? RuleCell else { return }
                cell.setHits(self.hits[self.rows[row].index + 1] ?? 0)
            }
        }
        create.isEnabled = canEdit
        start.isEnabled = canEdit
        let modeChanged = fileRouting != model.fileRouting
        fileRouting = model.fileRouting
        notice.isHidden = !fileRouting
        create.toolTip = fileRouting ? notice.toolTip : nil
        let next = RulesViewModel(rules: model.settings.rules, devices: model.devices, policies: model.settings.devices)
        guard force || modeChanged || next.rows != shown.rows else { return }
        shown = next
        filter()
    }

    func controlTextDidChange(_ obj: Notification) { filter() }

    private var searching: Bool { !search.stringValue.trimmed.isEmpty }

    private func filter() {
        let q = search.stringValue.trimmed
        let selected = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].index : nil })
        rows = q.isEmpty ? shown.rows : shown.rows.filter {
            [$0.value, $0.outbound, $0.scope, $0.kindTitle].contains { $0.localizedCaseInsensitiveContains(q) }
        }
        count.stringValue = shown.rows.isEmpty ? "" : (q.isEmpty ? "\(rows.count) 条" : "\(rows.count) / \(shown.rows.count) 条")
        table.reloadData()
        let restore = IndexSet(rows.indices.filter { selected.contains(rows[$0].index) })
        table.selectRowIndexes(restore, byExtendingSelection: false)
        table.placeSelection(animated: false)
        if shown.rows.isEmpty && fileRouting {
            empty.set(symbol: "doc.text", title: "分流由配置文件决定", message: "切回应用管理分流后可新建规则")
        } else if shown.rows.isEmpty {
            empty.set(symbol: "arrow.triangle.branch", title: "跟随 sing-box 配置", message: "新建规则可为指定设备单独分流")
        } else {
            empty.set(symbol: "magnifyingglass", title: "没有匹配的规则")
        }
        start.isHidden = fileRouting || !shown.rows.isEmpty
        empty.show(rows.isEmpty)
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PlainRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: .init("rule"), owner: nil) as? RuleCell) ?? RuleCell()
        cell.identifier = .init("rule")
        cell.set(rows[row])
        cell.setHits(hits[rows[row].index + 1] ?? 0)
        let rule = rows[row]
        cell.onHits = { [weak self] in self?.showConnections(rule) }
        return cell
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard canEdit, !searching, rows.indices.contains(row) else { return nil }
        let item = NSPasteboardItem()
        item.setString(String(rows[row].index), forType: Self.rowType)
        return item
    }
    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard canEdit, !searching, info.draggingSource as? NSTableView === table else { return [] }
        if dropOperation == .on { tableView.setDropRow(row, dropOperation: .above) }
        return .move
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard canEdit, !searching, info.draggingSource as? NSTableView === table else { return false }
        var moved = IndexSet()
        info.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            if let text = (item.item as? NSPasteboardItem)?.string(forType: Self.rowType), let index = Int(text) { moved.insert(index) }
        }
        let before = model.settings.rules
        guard !moved.isEmpty, moved.allSatisfy(before.indices.contains), (0...before.count).contains(row) else { return false }
        let after = RulesViewModel.moving(before, from: moved, to: row)
        guard after != before else { return false }
        // Slide rows into place first; renumber once they have settled.
        let order = RulesViewModel.moving(before.indices.map { RoutingRule(value: String($0)) }, from: moved, to: row)
            .compactMap { Int($0.value) }
        var current = rows.map(\.index)
        shown = RulesViewModel(rules: after, devices: model.devices, policies: model.settings.devices)
        rows = shown.rows
        tableView.beginUpdates()
        for (target, id) in order.enumerated() {
            guard let position = current.firstIndex(of: id), position != target else { continue }
            tableView.moveRow(at: position, to: target)
            current.remove(at: position)
            current.insert(id, at: target)
        }
        tableView.endUpdates()
        let first = order.firstIndex(of: moved.first ?? 0) ?? 0
        apply(after, name: "移动规则", select: IndexSet(integersIn: first..<min(after.count, first + moved.count)), reload: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in self?.filter() }
        return true
    }

    // MARK: Actions

    private func showConnections(_ rule: RulesViewModel.Row) {
        ConnectionsScreen.pending = .rule(.init(number: rule.index + 1, title: "规则 #\(rule.index + 1)"))
        navigate(.connections)
    }

    private func menu(for row: Int) -> NSMenu? {
        guard rows.indices.contains(row) else { return nil }
        let rule = rows[row]
        let menu = NSMenu()
        menu.autoenablesItems = false
        let edit = MenuAction.item("编辑…", symbol: "pencil") { [weak self] in self?.edit(rule.index) }
        let up = MenuAction.item("上移", symbol: "arrow.up") { [weak self] in self?.move(rule.index, by: -1) }
        let down = MenuAction.item("下移", symbol: "arrow.down") { [weak self] in self?.move(rule.index, by: 1) }
        let copy = MenuAction.item("拷贝目标", symbol: "doc.on.doc") { UI.copy(rule.value, label: "目标") }
        let matches = MenuAction.item("查看匹配连接", symbol: "point.3.connected.trianglepath.dotted") { [weak self] in
            self?.showConnections(rule)
        }
        matches.isEnabled = (hits[rule.index + 1] ?? 0) > 0
        let remove = MenuAction.item(table.selectedRowIndexes.count > 1 ? "删除所选规则" : "删除", symbol: "trash") { [weak self] in
            self?.removeSelected()
        }
        up.isEnabled = canEdit && !searching && rule.index > 0
        down.isEnabled = canEdit && !searching && rule.index + 1 < shown.rows.count
        edit.isEnabled = canEdit
        remove.isEnabled = canEdit
        for item in [edit, up, down, NSMenuItem.separator(), matches, copy, NSMenuItem.separator(), remove] { menu.addItem(item) }
        return menu
    }

    @objc private func editSelected() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard rows.indices.contains(row) else { return }
        edit(rows[row].index)
    }

    private func move(_ index: Int, by delta: Int) {
        guard canEdit else { return }
        var rules = model.settings.rules
        guard rules.indices.contains(index), rules.indices.contains(index + delta) else { return }
        rules.swapAt(index, index + delta)
        apply(rules, name: "移动规则", select: IndexSet(integer: index + delta))
    }

    private func removeSelected() {
        guard canEdit else { NSSound.beep(); return }
        let picked = IndexSet(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].index : nil })
        guard !picked.isEmpty else { NSSound.beep(); return }
        let before = model.settings.rules
        let visible = IndexSet(rows.indices.filter { picked.contains(rows[$0].index) })
        table.removeRows(at: visible, withAnimation: [.effectFade, .slideUp])
        rows = rows.indices.filter { !visible.contains($0) }.map { rows[$0] }
        let after = RulesViewModel.removing(before, at: picked)
        apply(after, name: "删除规则", select: IndexSet(), reload: false)
        count.stringValue = rows.isEmpty ? "" : "\(rows.count) 条"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.filter() }
        let text = picked.count == 1 ? "已删除规则" : "已删除 \(picked.count) 条规则"
        ToastCenter.shared.show(text, kind: .done, action: ("撤销", { [weak self] in self?.apply(before, name: "删除规则", select: picked) }))
    }

    /// Save a new rule order and register the reverse as one undo step.
    private func apply(_ rules: [RoutingRule], name: String, select: IndexSet, reload: Bool = true) {
        // Also cover Edit → Undo and a delayed toast action after a mode change.
        guard canEdit else { return }
        let before = model.settings.rules
        guard rules != before else { return }
        if let undo = view.window?.undoManager {
            undo.registerUndo(withTarget: self) { screen in
                MainActor.assumeIsolated { screen.apply(before, name: name, select: IndexSet()) }
            }
            undo.setActionName(name)
        }
        var next = model.workspace
        next.settings.rules = rules
        save(next)
        shown = RulesViewModel(rules: rules, devices: model.devices, policies: model.settings.devices)
        if reload { filter() }
        if !select.isEmpty {
            let visible = IndexSet(rows.indices.filter { select.contains(rows[$0].index) })
            table.selectRowIndexes(visible, byExtendingSelection: false)
        }
    }

    private func targetName(_ mac: String) -> String {
        if mac.isEmpty { return "全局" }
        if mac == "local" { return "本机" }
        return model.devices.first(where:{ $0.mac == mac })?.title(model.settings.devices[mac] ?? Policy()) ?? mac
    }

    private func edit(_ index: Int?) {
        guard canEdit, view.window?.attachedSheet == nil,
              index.map(model.settings.rules.indices.contains) ?? true else { return }
        let original = index.map { model.settings.rules[$0] } ?? RoutingRule()
        let type = NSPopUpButton(), scope = NSPopUpButton(), node = NSPopUpButton()
        var scopes = ["","local"] + model.devices.map(\.mac)
        if !scopes.contains(original.mac) { scopes.append(original.mac) }
        for item in scopes {
            let choice = NSMenuItem(title:targetName(item),action:nil,keyEquivalent:"")
            choice.toolTip = item
            let policy = model.settings.devices[item] ?? Policy()
            let symbol = item.isEmpty ? "globe.asia.australia" : item == "local" ? "laptopcomputer" : policy.icon
            choice.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            scope.menu?.addItem(choice)
        }
        scope.selectItem(at:scopes.firstIndex(of:original.mac) ?? 0)
        let kinds: [String] = ["domain","domain_suffix","ip_cidr"]
        type.addItems(withTitles:["完整域名","域名后缀","IP 网段"])
        type.selectItem(at:kinds.firstIndex(of:original.kind) ?? 1)
        let field = UI.field(original.value,placeholder:"example.com", width: 220)
        field.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        let tags = model.tags
        guard !tags.isEmpty else { UI.message("请先导入代理配置。", warning: true); return }
        node.addItems(withTitles:tags); node.selectItem(at:tags.firstIndex(of:original.outbound) ?? 0)
        let fields: [(String, NSView)] = [("适用设备",scope),("匹配方式",type),("目标",field),("出口",node)]
        let sheet = FormSheet(index == nil ? "新建规则" : "编辑规则", symbol: "arrow.triangle.branch", tint: Page.rules.accent,
                              fields: fields, width: 400) {
            if field.stringValue.trimmed.isEmpty { throw FormSheet.Invalid(message: "请输入域名或 IP 网段。", field: field) }
        } completion: { [weak self] in
            guard let self, self.canEdit else { return }
            var rules = self.model.settings.rules
            let value = RoutingRule(mac:scopes[scope.indexOfSelectedItem],kind:kinds[type.indexOfSelectedItem],
                                    value:field.stringValue.trimmed,outbound:tags[node.indexOfSelectedItem])
            let position: Int
            if let index, rules.indices.contains(index) { rules[index] = value; position = index }
            else { rules.append(value); position = rules.count - 1 }
            self.apply(rules, name: index == nil ? "新建规则" : "编辑规则", select: IndexSet(integer: position))
            if index == nil, let row = self.rows.firstIndex(where: { $0.index == position }) {
                self.table.scrollRowToVisible(row)
                (self.table.view(atColumn: 0, row: row, makeIfNecessary: false))?.revealContent(y: 6)
            }
        }
        presentAsSheet(sheet)
    }
}

@MainActor private final class RuleCell: NSTableCellView {
    private let ordinal = UI.text("", 11, .semibold, .tertiaryLabelColor, mono: true)
    private let tile = IconTile("globe", size: 30, tint: Page.rules.accent, prominent: false)
    private let value = UI.text("", 13, .semibold)
    private let kind = UI.text("", 11, .regular, .secondaryLabelColor)
    private let scopeIcon = UI.symbol("globe", size: 10, tint: .secondaryLabelColor)
    private let scope = UI.text("", 11, .regular, .secondaryLabelColor)
    private let arrow = UI.symbol("arrow.right", size: 10, tint: .tertiaryLabelColor)
    private let outbound = Pill("", tint: Page.rules.accent, size: 11.5)
    private let hits = UI.text("", 11, .medium, .secondaryLabelColor, mono: true)
    private var summary = ""
    var onHits: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [ordinal, value, kind, scope, hits] { label.isSelectable = false }
        hits.alignment = .right
        hits.setContentCompressionResistancePriority(.required, for: .horizontal)
        hits.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(openHits)))
        ordinal.alignment = .right
        let detail = UI.row([kind, scopeIcon.fixedWidth(12), scope], spacing: 5)
        detail.setCustomSpacing(10, after: kind)
        let info = UI.column([value, detail], spacing: 3, fill: false)
        info.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = UI.row([ordinal.fixedWidth(20), tile, info, UI.spacer(), hits, arrow, outbound], spacing: 10)
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { nil }

    func set(_ rule: RulesViewModel.Row) {
        ordinal.stringValue = "\(rule.index + 1)"
        tile.set(rule.kindSymbol, tint: Page.rules.accent, prominent: false)
        value.stringValue = rule.value
        value.toolTip = rule.value
        kind.stringValue = rule.kindTitle
        scope.stringValue = rule.scope
        scopeIcon.image = NSImage(systemSymbolName: rule.scopeSymbol, accessibilityDescription: nil)
        outbound.set(rule.outbound, tint: Page.rules.accent)
        summary = "第 \(rule.index + 1) 条，\(rule.kindTitle) \(rule.value)，\(rule.scope)，出口 \(rule.outbound)"
        setAccessibilityLabel(summary)
    }

    @objc private func openHits() { onHits?() }

    /// Active connections this rule decided. Hidden at zero.
    func setHits(_ count: Int) {
        let text = count > 0 ? "命中 \(count)" : ""
        guard hits.stringValue != text else { return }
        hits.stringValue = text
        hits.isHidden = text.isEmpty
        hits.toolTip = count > 0 ? "当前有 \(count) 个连接由这条规则决定，点按查看" : nil
        setAccessibilityLabel(summary + (count > 0 ? "，当前命中 \(count) 个连接" : ""))
    }
}

#if DEBUG
#Preview("分流规则", traits: .fixedLayout(width: 810, height: 670)) {
    RulesScreen(.preview(.ready)) { _ in }
}
#endif
