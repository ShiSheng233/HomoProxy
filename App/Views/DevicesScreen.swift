import AppKit

@MainActor final class DevicesScreen: Screen, NSSearchFieldDelegate, NSTableViewDelegate, NSTableViewDataSource {
    private let list = DevicesViewModel()
    private let search = NSSearchField()
    private let filter = NSSegmentedControl(labels:["全部","已接管","直连"],trackingMode:.selectOne,target:nil,action:nil)
    private let sort = NSPopUpButton()
    private let table = GlideTable()
    private let empty = EmptyState(symbol: "laptopcomputer.and.iphone", title: "暂无设备")
    private let panel = DeviceInspector()
    private let inspectorScroll = NSScrollView()
    private var inspectedMAC: String?
    private var initialized = false
    private var selecting = false
    private var order = [String]()
    override var searchField: NSSearchField? { search }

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
        filter.segmentDistribution = .fit
        sort.addItems(withTitles:["按 IP 排序","按名称排序","按最近活动排序"])
        sort.setAccessibilityLabel("设备排序")
        sort.target = self; sort.action = #selector(changeList)
        let create = ActionButton("添加",symbol:"plus") { [weak self] in self?.edit(nil) }
        create.toolTip = "添加设备"
        titleActions = [create]
        let top = UI.row([filter,search,UI.spacer(),sort],spacing:8)
        let column = NSTableColumn(identifier:.init("device"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil; table.style = .plain
        table.rowHeight = 58; table.intercellSpacing = NSSize(width:0,height:2)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.selectionColor = Page.devices.accent.wash(0.13, dark: 0.22)
        table.pillRadius = Radius.row
        table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(editSelected)
        table.setAccessibilityLabel("家庭设备")
        table.contextMenu = { [weak self] row in self?.menu(for: row) }
        table.onSpace = { [weak self] in self?.toggleSelected() }
        let scroller = NSScrollView()
        scroller.scrollerStyle = .overlay
        scroller.autohidesScrollers = true
        scroller.automaticallyAdjustsContentInsets = false
        scroller.contentInsets = NSEdgeInsets(top:0,left:0,bottom:0,right:0)
        scroller.hasVerticalScroller = true; scroller.drawsBackground = false
        table.autoresizingMask = [.width]
        scroller.documentView = table
        scroller.addSubview(empty)
        empty.isHidden = true
        empty.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            empty.leadingAnchor.constraint(equalTo:scroller.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo:scroller.trailingAnchor),
            empty.topAnchor.constraint(equalTo:scroller.topAnchor),
            empty.bottomAnchor.constraint(equalTo:scroller.bottomAnchor)
        ])
        let master = Surface(content: scroller, padding: Inset.list)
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
            master.widthAnchor.constraint(equalTo: split.widthAnchor, multiplier: 0.43),
            master.topAnchor.constraint(equalTo: split.topAnchor),
            master.bottomAnchor.constraint(equalTo: split.bottomAnchor),
            detail.leadingAnchor.constraint(equalTo: master.trailingAnchor, constant: 16),
            detail.trailingAnchor.constraint(equalTo: split.trailingAnchor),
            detail.topAnchor.constraint(equalTo: split.topAnchor),
            detail.bottomAnchor.constraint(equalTo: split.bottomAnchor)
        ])
        panel.onEdit = { [weak self] in self?.editSelected() }
        panel.onConnections = { [weak self] filter in
            ConnectionsScreen.pending = .device(filter)
            self?.navigate(.connections)
        }
        panel.onManaged = { [weak self] enabled in
            guard let self, let row = self.list.selected else { return }
            var policy = row.policy; policy.managed = enabled
            self.change(row.mac,policy)
        }
        panel.onOutlet = { [weak self] tag in
            guard let self, !self.model.fileRouting, !self.model.busy, let row = self.list.selected else { return }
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
        empty.set(symbol: list.totalCount == 0 ? "laptopcomputer.and.iphone" : "magnifyingglass",
                  title: list.totalCount == 0 ? "暂无设备" : "没有匹配的设备",
                  message: list.totalCount == 0 ? "设备领取地址后显示在这里" : "")
        empty.show(ids.isEmpty)
        if force || order != ids {
            order = ids
            table.reloadData()
            if let id = list.selectedMAC, let index = ids.firstIndex(of:id) {
                table.selectRowIndexes(IndexSet(integer:index),byExtendingSelection:false)
                table.scrollRowToVisible(index)
            } else { table.deselectAll(nil) }
            table.placeSelection(animated: false)
        } else {
            table.enumerateAvailableRowViews { [weak self] view,i in
                guard let self, self.list.rows.indices.contains(i) else { return }
                (view.view(atColumn:0) as? DeviceCell)?.set(self.list.rows[i], fileRouting: self.model.fileRouting, animated: true)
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
        cell.identifier = key; cell.set(list.rows[row], fileRouting: model.fileRouting)
        return cell
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PlainRow() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !selecting, list.rows.indices.contains(table.selectedRow) else { return }
        let item = list.rows[table.selectedRow]
        guard item.mac != list.selectedMAC else { return }
        list.select(item.mac)
        showSelection()
        panel.revealContent(x:6)
    }

    private func menu(for index: Int) -> NSMenu? {
        guard list.rows.indices.contains(index) else { return nil }
        let row = list.rows[index]
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String, enabled: Bool = true, _ run: @escaping () -> Void) {
            let item = MenuAction.item(title, symbol: symbol, run)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add(row.policy.managed ? "改为直连" : "接管设备", row.policy.managed ? "arrow.uturn.backward" : "arrow.triangle.branch",
            enabled: !model.busy) { [weak self] in self?.toggle(row) }
        if row.policy.managed && model.fileRouting {
            add("出口由配置文件决定", "doc.text", enabled: false) {}
        } else if row.policy.managed && !model.tags.isEmpty {
            let outlets = NSMenu()
            for tag in [""] + model.tags {
                let item = MenuAction.item(tag.isEmpty ? "跟随全局" : tag, symbol: nil) { [weak self] in
                    guard let self, !self.model.fileRouting, !self.model.busy else { return }
                    var policy = row.policy; policy.outbound = tag
                    self.change(row.mac, policy)
                }
                item.state = row.policy.outbound == tag ? .on : .off
                outlets.addItem(item)
            }
            let parent = NSMenuItem(title: "出口", action: nil, keyEquivalent: "")
            parent.image = NSImage(systemSymbolName: "arrow.up.forward.circle", accessibilityDescription: nil)
            parent.submenu = outlets
            parent.isEnabled = !model.busy
            menu.addItem(parent)
        }
        add("编辑…", "pencil", enabled: !model.busy) { [weak self] in self?.edit(row.record) }
        menu.addItem(.separator())
        add("拷贝 IP 地址", "doc.on.doc", enabled: !row.address.isEmpty) { UI.copy(row.address, label: "IP 地址") }
        add("拷贝 MAC 地址", "doc.on.doc") { UI.copy(row.mac.uppercased(), label: "MAC 地址") }
        return menu
    }

    private func toggleSelected() {
        guard let row = list.selected, !model.busy else { NSSound.beep(); return }
        toggle(row)
    }
    private func toggle(_ row: DevicesViewModel.Row) {
        var policy = row.policy; policy.managed.toggle()
        change(row.mac, policy)
    }

    @objc private func editSelected() { if let row = list.selected { edit(row.record) } }
    private func change(_ mac: String, _ policy: Policy) {
        var next = model.workspace
        let old = next.settings.devices[mac] ?? Policy()
        next.settings.devices[mac] = policy
        // A sheet or menu may predate a file-routing update. Its previous
        // selection must survive all unrelated edits until app routing resumes.
        if model.fileRouting { next.settings.devices[mac]?.outbound = old.outbound }
        do {
            if !next.settings.port.isEmpty { _ = try next.settings.validated() }
            let needsRefresh = old.managed != policy.managed || old.fixed != policy.fixed
            let model = model
            let value = next
            model.run {
                _ = try await model.save(value)
                if needsRefresh { UI.message(model.reconnectNotice) }
            }
        } catch { UI.message(error.localizedDescription,warning:true) }
    }
    private func edit(_ device: DeviceRecord?) {
        guard view.window?.attachedSheet == nil else { return }
        presentAsSheet(settingsSheet(for: device))
    }

    /// The gallery renders the same controls, values and layout as the editor.
    func settingsSheet(for device: DeviceRecord?) -> FormSheet {
        let original = device.flatMap { model.settings.devices[$0.mac] } ?? Policy()
        let mac = UI.field(device?.mac.uppercased() ?? "",placeholder:"00:11:22:33:44:55", width: 170)
        mac.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        mac.isEditable = device == nil
        mac.isBezeled = device == nil
        mac.drawsBackground = device == nil
        let alias = UI.field(original.alias,placeholder:device?.hostname ?? "", width: 200)
        let fixed = UI.field(original.fixed,placeholder:"自动分配", width: 140)
        fixed.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        let managed = NSSwitch()
        managed.state = original.managed ? .on : .off
        let icons: [String] = ["desktopcomputer","laptopcomputer","iphone","ipad","appletv","tv","gamecontroller","printer","hifispeaker","lightbulb","server.rack"]
        let names: [String] = ["电脑","笔记本","手机","平板","Apple TV","电视","游戏机","打印机","音箱","家居","服务器"]
        let picker = NSPopUpButton()
        for (name,symbol) in zip(names,icons) {
            picker.addItem(withTitle:name)
            picker.lastItem?.image = NSImage(systemSymbolName:symbol,accessibilityDescription:nil)
        }
        picker.selectItem(at:icons.firstIndex(of:original.icon) ?? 0)
        let fileRouting = model.fileRouting
        let tags = fileRouting ? [""] : [""] + model.tags
        let node = NSPopUpButton()
        for tag in tags {
            let title = fileRouting ? "由配置文件决定" : tag.isEmpty ? "跟随全局" : tag
            node.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        node.isEnabled = !fileRouting
        node.toolTip = fileRouting ? "已保留原出口设置。" : nil
        node.selectItem(at:tags.firstIndex(of:original.outbound) ?? 0)
        let fields: [(String,NSView)] = [("名称",alias),("图标",picker),("MAC 地址",mac),
                                         ("固定 IPv4",fixed),("接管",managed),("默认出口",node)]
        var key = ""
        var value = Policy()
        let devices = model.devices
        return FormSheet(device == nil ? "添加设备" : "设备设置", symbol: device == nil ? "plus" : original.icon,
                              tint: Page.devices.accent, fields: fields, width: 420) {
            guard let normalized = HardwareAddress.canonical(mac.stringValue) else {
                throw FormSheet.Invalid(message: "MAC 地址格式不正确。", field: mac)
            }
            if device == nil && devices.contains(where: { $0.mac == normalized }) {
                throw FormSheet.Invalid(message: "设备已存在。", field: mac)
            }
            if !fixed.stringValue.trimmed.isEmpty {
                do { _ = try IPv4(fixed.stringValue.trimmed) }
                catch { throw FormSheet.Invalid(message: error.localizedDescription, field: fixed) }
            }
            key = normalized
            let outbound = !fileRouting && tags.indices.contains(node.indexOfSelectedItem)
                ? tags[node.indexOfSelectedItem] : original.outbound
            value = Policy(alias:alias.stringValue.trimmed,icon:icons[picker.indexOfSelectedItem],fixed:fixed.stringValue.trimmed,
                           managed:managed.state == .on,outbound:outbound)
        } completion: { [weak self] in
            self?.change(key, value)
        }
    }
}

#if DEBUG
#Preview("设备", traits: .fixedLayout(width: 810, height: 670)) {
    DevicesScreen(.preview(.ready)) { _ in }
}
#endif
