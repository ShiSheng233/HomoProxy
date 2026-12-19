import AppKit

@MainActor final class DevicesScreen: Screen, NSSearchFieldDelegate {
    private let search = NSSearchField()
    private let filter = NSSegmentedControl(labels:["全部","已接管","直连"],trackingMode:.selectOne,target:nil,action:nil)
    private var index = VendorIndex("")
    private var key = ""
    private var initialized = false
    private var body = NSStackView()
    private var data: [DeviceRecord] { model.devices }

    override func loadView() {
        super.loadView()
        search.placeholderString = "搜索设备、IP 或 MAC"
        search.delegate = self
        filter.selectedSegment = 0; filter.target = self; filter.action = #selector(update)
        body = UI.column([],spacing:8)
        let add = ActionButton("添加",symbol:"plus") { [weak self] in self?.edit(nil) }
        initialized = true
        display([UI.row([search,filter,add]),body])
        update()
        if let url = Bundle.main.url(forResource:"vendors",withExtension:"tsv") {
            Task {
                self.index = await Task.detached(priority:.utility) {
                    VendorIndex((try? String(contentsOf:url,encoding:.utf8)) ?? "")
                }.value
                self.update()
            }
        }
    }
    func controlTextDidChange(_ notification: Notification) { update() }
    override func render(force: Bool) {
        guard initialized else { return }
        let current = data.map { d in
            [d.mac,d.hostname,d.ipv4,d.routeSummary(model.settings.devices[d.mac] ?? Policy()),String(d.seen6),String(d.advertised)].joined()
        }.joined() + String(model.status.revision) + String(model.running)
        guard force || key != current else { return }
        key = current
        update()
    }
    @objc private func update() {
        for old in body.arrangedSubviews { old.removeFromSuperview() }
        let query = search.stringValue.trimmed.lowercased()
        let settings = model.settings
        var rows = [NSView]()
        for device in data {
            let policy = settings.devices[device.mac] ?? Policy()
            if filter.selectedSegment == 1 && !policy.managed || filter.selectedSegment == 2 && policy.managed { continue }
            let name = device.title(policy), vendor = index.vendor(device.mac)
            let terms = [name,device.hostname,device.mac,device.ipv4,vendor] + (device.ipv6 ?? [])
            if !query.isEmpty && !terms.contains(where:{ $0.lowercased().contains(query) }) { continue }
            let title = UI.text(name,14,.semibold)
            title.toolTip = vendor
            let address = UI.text(device.ipv4.isEmpty ? policy.fixed.visible : device.ipv4,12,.regular,.secondaryLabelColor,mono:true)
            address.toolTip = device.mac.uppercased()
            let destination = UI.text(model.running ? device.routeSummary(policy) : "未确认",12,.medium,policy.managed ? .controlAccentColor : .secondaryLabelColor)
            let sign = UI.symbol(policy.icon,size:21,tint:policy.managed ? .controlAccentColor : .secondaryLabelColor).fixedWidth(30)
            let action = ActionButton("编辑") { [weak self] in self?.edit(self?.model.devices.first { $0.mac == device.mac } ?? DeviceRecord(mac: device.mac)) }
            let toggle = ActionButton(policy.managed ? "取消接管" : "接管") { [weak self] in
                var edited = policy; edited.managed.toggle()
                self?.change(device.mac,edited)
            }
            rows.append(UI.card([UI.row([sign,UI.column([title,address],spacing:4,fill:false),UI.spacer(),destination,action,toggle])], padding:14))
        }
        if rows.isEmpty { rows.append(UI.card([UI.text(query.isEmpty ? "暂无设备" : "未找到匹配设备",13,.regular,.secondaryLabelColor)])) }
        for view in rows {
            body.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo:body.widthAnchor).isActive = true
        }
    }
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
                if needsRefresh { UI.message(model.reconnectNotice) }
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
        if let d = device {
            let addresses = (d.ipv6 ?? []).joined(separator:"\n")
            let addr = NSTextField(wrappingLabelWithString:addresses.visible)
            addr.isSelectable = true
            fields += [("网卡厂商",UI.text(index.vendor(d.mac))),("IPv4",UI.text(d.ipv4.visible)),("IPv6",addr),
                       ("地址到期", UI.text(formatTime(d.expires))),("最近活动",UI.text(formatTime(d.lastSeen)))]
            if original.managed {
                fields += [("IPv4 接管",UI.text(d.seen4 ? "已观察到连接" : d.granted ? "已分配" : "等待重连")),
                           ("IPv6 接管",UI.text(d.seen6 ? "已观察到连接" : d.advertised ? "已通知设备" : "未确认"))]
                let ips = Set([d.ipv4] + (d.ipv6 ?? []))
                let stats = model.status.traffic.devices.filter { ips.contains($0.source) }
                let total = stats.reduce(Int64(0)) { $0 + $1.downloadBytes + $1.uploadBytes }
                fields.append(("本次流量",UI.text(stats.isEmpty ? "暂无记录" : formatBytes(total))))
            }
        }
        fields += [("固定 IPv4",fixed),("接管",managed),("默认出口",node)]
        var key = ""
        var value = Policy()
        let ok = UI.edit(device == nil ? "添加设备" : "设备设置",content:UI.form(fields),width:472) {
            guard let normalized = HardwareAddress.canonical(mac.stringValue) else { throw Validation.message("MAC 地址格式不正确。") }
            if device == nil && data.contains(where: { $0.mac == normalized }) { throw Validation.message("设备已存在。") }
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
