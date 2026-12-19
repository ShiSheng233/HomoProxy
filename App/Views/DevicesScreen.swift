import AppKit

@MainActor final class DevicesScreen: Screen, NSSearchFieldDelegate, NSTableViewDelegate, NSTableViewDataSource {
    private let list = DevicesViewModel()
    private let search = NSSearchField()
    private let filter = NSSegmentedControl(labels:["全部","已接管","直连"],trackingMode:.selectOne,target:nil,action:nil)
    private let sort = NSPopUpButton()
    private let table = NSTableView()
    private let empty = UI.text("",13,.medium,.secondaryLabelColor)
    private let panel = DeviceInspector()
    private let inspectorScroll = NSScrollView()
    private var inspectedMAC: String?
    private var initialized = false
    private var selecting = false
    private var order = [String]()

    override func loadView() {
        super.loadView()
        search.placeholderString = "搜索设备或地址"
        search.setAccessibilityLabel("搜索设备或地址")
        search.delegate = self
        search.setContentCompressionResistancePriority(.defaultLow, for:.horizontal)
        search.widthAnchor.constraint(lessThanOrEqualToConstant:230).isActive = true
        search.widthAnchor.constraint(greaterThanOrEqualToConstant:118).isActive = true
        let preferred = search.widthAnchor.constraint(equalToConstant:230)
        preferred.priority = .defaultLow; preferred.isActive = true
        filter.selectedSegment = 0; filter.target = self; filter.action = #selector(changeList)
        sort.addItems(withTitles:["按 IP 排序","按名称排序","按最近活动排序"])
        sort.setAccessibilityLabel("设备排序")
        sort.target = self; sort.action = #selector(changeList)
        let create = ActionButton("添加",symbol:"plus") { [weak self] in self?.edit(nil) }
        titleActions = [create]
        let top = UI.row([filter,search,UI.spacer(),sort],spacing:8)
        let column = NSTableColumn(identifier:.init("device"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil; table.style = .plain
        table.rowHeight = 56; table.intercellSpacing = NSSize(width:0,height:2)
        table.selectionHighlightStyle = .none
        table.backgroundColor = .clear
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(editSelected)
        table.setAccessibilityLabel("家庭设备")
        let scroller = NSScrollView()
        scroller.scrollerStyle = .overlay
        scroller.autohidesScrollers = true
        scroller.automaticallyAdjustsContentInsets = false
        scroller.contentInsets = NSEdgeInsets(top:0,left:0,bottom:0,right:0)
        scroller.hasVerticalScroller = true; scroller.drawsBackground = false
        table.autoresizingMask = [.width]
        scroller.documentView = table
        scroller.addSubview(empty)
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.centerXAnchor.constraint(equalTo:scroller.centerXAnchor).isActive = true
        empty.centerYAnchor.constraint(equalTo:scroller.centerYAnchor).isActive = true
        let master = Surface(content: scroller, padding: 12)
        let detail = Surface(content: inspectorScroll, padding: 20)
        inspectorScroll.scrollerStyle = .overlay
        inspectorScroll.autohidesScrollers = true
        inspectorScroll.hasVerticalScroller = true
        inspectorScroll.drawsBackground = false
        inspectorScroll.automaticallyAdjustsContentInsets = false
        inspectorScroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        inspectorScroll.setAccessibilityLabel("设备详情")
        let document = Screen.Flipped()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addPinned(panel)
        inspectorScroll.documentView = document
        let clip = inspectorScroll.contentView
        // The inspector's trailing spacer absorbs extra height. On a short
        // window, native content heights take precedence over filling the clip.
        let fill = document.heightAnchor.constraint(equalTo: clip.heightAnchor)
        fill.priority = .init(1)
        let split = NSView()
        split.addSubview(master)
        split.addSubview(detail)
        master.translatesAutoresizingMaskIntoConstraints = false
        detail.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            document.heightAnchor.constraint(greaterThanOrEqualTo: clip.heightAnchor), fill,
            master.leadingAnchor.constraint(equalTo: split.leadingAnchor),
            master.widthAnchor.constraint(equalTo: split.widthAnchor, multiplier: 0.424),
            master.topAnchor.constraint(equalTo: split.topAnchor),
            master.bottomAnchor.constraint(equalTo: split.bottomAnchor),
            detail.leadingAnchor.constraint(equalTo: master.trailingAnchor, constant: 16),
            detail.trailingAnchor.constraint(equalTo: split.trailingAnchor),
            detail.topAnchor.constraint(equalTo: split.topAnchor),
            detail.bottomAnchor.constraint(equalTo: split.bottomAnchor)
        ])
        panel.onEdit = { [weak self] in self?.editSelected() }
        panel.onManaged = { [weak self] enabled in
            guard let self, let row = self.list.selected else { return }
            var policy = row.policy; policy.managed = enabled
            self.change(row.mac,policy)
        }
        panel.onOutlet = { [weak self] tag in
            guard let self, let row = self.list.selected else { return }
            var policy = row.policy; policy.outbound = tag
            self.change(row.mac,policy)
        }
        displayList(header: top, body: split)
        initialized = true
        #if DEBUG
        if model.isPreview {
            list.update(from: model.priorSample(), at: model.sampleTime - 1)
        }
        #endif
        render(force:true)
        if let url = Bundle.main.url(forResource:"vendors",withExtension:"tsv") {
            Task { [weak self] in
                let vendors = await Task.detached(priority:.utility) {
                    VendorIndex((try? String(contentsOf:url,encoding:.utf8)) ?? "")
                }.value
                self?.list.vendors = vendors; self?.render(force:true)
            }
        }
    }
    func controlTextDidChange(_ notification: Notification) { update() }
    override func render(force: Bool) {
        guard initialized else { return }
        list.update(from:model,at:model.sampleTime)
        redraw(force: force)
    }
    @objc private func changeList() {
        let prior = list.selectedMAC
        update()
        table.enclosingScrollView?.contentView.revealContent(y:4)
        if prior != list.selectedMAC { panel.revealContent(x:5) }
    }
    private func update() {
        list.query = search.stringValue.trimmed
        list.filter = filter.selectedSegment == 1 ? .managed : filter.selectedSegment == 2 ? .direct : .all
        list.sort = sort.indexOfSelectedItem == 1 ? .name : sort.indexOfSelectedItem == 2 ? .lastSeen : .ip
        redraw(force: true)
    }
    private func redraw(force: Bool) {
        selecting = true
        defer { selecting = false }
        let ids = list.rows.map(\.mac)
        empty.isHidden = !ids.isEmpty
        empty.stringValue = list.totalCount == 0 ? "暂无设备" : "没有匹配的设备"
        if force || order != ids {
            order = ids
            table.reloadData()
            if let id = list.selectedMAC, let index = ids.firstIndex(of:id) {
                table.selectRowIndexes(IndexSet(integer:index),byExtendingSelection:false)
                table.scrollRowToVisible(index)
            } else { table.deselectAll(nil) }
        } else {
            table.enumerateAvailableRowViews { [weak self] view,i in
                guard let self, self.list.rows.indices.contains(i) else { return }
                (view.view(atColumn:0) as? DeviceCell)?.set(self.list.rows[i])
            }
        }
        showSelection()
    }
    private func showSelection() {
        let selected = list.selected
        panel.show(selected, model: model)
        guard inspectedMAC != selected?.mac else { return }
        inspectedMAC = selected?.mac
        inspectorScroll.contentView.scroll(to: .zero)
        inspectorScroll.reflectScrolledClipView(inspectorScroll.contentView)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { list.rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row:Int) -> NSView? {
        guard list.rows.indices.contains(row) else { return nil }
        let key = NSUserInterfaceItemIdentifier("device")
        let cell = (tableView.makeView(withIdentifier:key,owner:nil) as? DeviceCell) ?? DeviceCell()
        cell.identifier = key; cell.set(list.rows[row])
        return cell
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { DeviceSelection() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, list.rows.indices.contains(table.selectedRow) else { return }
        let item = list.rows[table.selectedRow]
        guard item.mac != list.selectedMAC else { return }
        list.select(item.mac)
        showSelection()
        panel.revealContent(x:6)
    }
    @objc private func editSelected() { if let row = list.selected { edit(row.record) } }
    private func change(_ mac: String, _ policy: Policy) {
        var next = model.workspace
        let old = next.settings.devices[mac] ?? Policy()
        next.settings.devices[mac] = policy
        do {
            if !next.settings.port.isEmpty { _ = try next.settings.validated() }
            let needsRefresh = old.managed != policy.managed || old.fixed != policy.fixed
            let model = model
            let value = next
            model.run {
                _ = try await model.save(value)
                if needsRefresh { self.panel.notice(model.reconnectNotice) }
            }
        } catch { UI.message(error.localizedDescription,warning:true) }
    }
    private func edit(_ device: DeviceRecord?) {
        let original = device.flatMap { model.settings.devices[$0.mac] } ?? Policy()
        let mac = UI.field(device?.mac.uppercased() ?? "",placeholder:"00:11:22:33:44:55")
        mac.isEditable = device == nil
        let alias = UI.field(original.alias,placeholder:device?.hostname ?? "")
        let fixed = UI.field(original.fixed,placeholder:"自动分配")
        let managed = NSButton(checkboxWithTitle:"使用 VM 网关",target:nil,action:nil)
        managed.state = original.managed ? .on : .off
        let icons: [String] = ["desktopcomputer","laptopcomputer","iphone","ipad","appletv","tv","gamecontroller","printer","hifispeaker","lightbulb","server.rack"]
        let names: [String] = ["电脑","笔记本","手机","平板","Apple TV","电视","游戏机","打印机","音箱","家居","服务器"]
        let picker = NSPopUpButton()
        for (name,symbol) in zip(names,icons) {
            picker.addItem(withTitle:name)
            picker.lastItem?.image = NSImage(systemSymbolName:symbol,accessibilityDescription:nil)
        }
        picker.selectItem(at:icons.firstIndex(of:original.icon) ?? 0)
        let tags = [""] + model.tags
        let node = NSPopUpButton()
        node.addItems(withTitles:["跟随全局"] + model.tags)
        node.selectItem(at:tags.firstIndex(of:original.outbound) ?? 0)
        var fields: [(String,NSView)] = [("名称",alias),("图标",picker),("MAC 地址",mac)]
        fields += [("固定 IPv4",fixed),("接管",managed),("默认出口",node)]
        var key = ""
        var value = Policy()
        let ok = UI.edit(device == nil ? "添加设备" : "设备设置",content:UI.form(fields),width:384) {
            guard let normalized = HardwareAddress.canonical(mac.stringValue) else { throw Validation.message("MAC 地址格式不正确。") }
            if device == nil && model.devices.contains(where: { $0.mac == normalized }) { throw Validation.message("设备已存在。") }
            if !fixed.stringValue.trimmed.isEmpty { _ = try IPv4(fixed.stringValue.trimmed) }
            key = normalized
            value = Policy(alias:alias.stringValue.trimmed,icon:icons[picker.indexOfSelectedItem],fixed:fixed.stringValue.trimmed,
                           managed:managed.state == .on,outbound:tags[node.indexOfSelectedItem])
        }
        if ok { change(key,value) }
    }
}

#if DEBUG
#Preview("设备", traits: .fixedLayout(width: 810, height: 670)) {
    DevicesScreen(.preview(.ready)) { _ in }
}
#endif
