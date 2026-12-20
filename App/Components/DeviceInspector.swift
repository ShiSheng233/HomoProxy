import AppKit

@MainActor func formatSpeed(_ bytes: Double?) -> String {
    guard let bytes, bytes.isFinite, bytes >= 0 else { return "—" }
    switch bytes {
    case 1_000_000_000...: return String(format: "%.1f GB/s", bytes / 1_000_000_000)
    case 1_000_000...: return String(format: "%.1f MB/s", bytes / 1_000_000)
    case 100_000...: return String(format: "%.0f KB/s", bytes / 1_000)
    case 1_000...: return String(format: "%.1f KB/s", bytes / 1_000)
    default: return "\(Int(bytes)) B/s"
    }
}

private extension DevicesViewModel.Row {
    func routeLabel(fileRouting: Bool) -> String {
        guard fileRouting, policy.managed, record.seen4 || record.seen6,
              summary == record.routeSummary(policy) else { return summary }
        return "配置文件分流"
    }
}

/// A device row: tinted icon tile, name over address, rate over outbound.
@MainActor final class DeviceCell: NSTableCellView {
    private let tile = IconTile("desktopcomputer", size: 34, tint: Page.devices.accent)
    private let name = UI.text("", 13, .semibold)
    private let address = UI.text("", 11, .regular, .secondaryLabelColor, mono: true)
    private let rate = UI.text("", 12, .medium, mono: true)
    private let outlet = Pill("", tint: .secondaryLabelColor, size: 10.5)
    private var managed: Bool?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [name, address, rate] { label.isSelectable = false }
        rate.alignment = .right
        let info = UI.column([name, address], spacing: 3)
        info.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let trailing = NSStackView(views: [rate, outlet])
        trailing.orientation = .vertical
        trailing.alignment = .trailing
        trailing.spacing = 4
        trailing.setHuggingPriority(.defaultHigh, for: .horizontal)
        info.setHuggingPriority(.defaultLow, for: .horizontal)
        address.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.lineBreakMode = .byTruncatingTail
        rate.setContentCompressionResistancePriority(.required, for: .horizontal)
        rate.setContentHuggingPriority(.required, for: .horizontal)
        outlet.label.setContentCompressionResistancePriority(.init(800), for: .horizontal)
        let contents = UI.row([tile, info, trailing], spacing: 11)
        addSubview(contents)
        contents.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            contents.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            contents.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            contents.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { nil }

    func set(_ item: DevicesViewModel.Row, fileRouting: Bool, animated: Bool = false) {
        let isManaged = item.policy.managed
        let flipped = managed != nil && managed != isManaged
        managed = isManaged
        tile.set(item.policy.icon, tint: isManaged ? Page.devices.accent : .secondaryLabelColor, prominent: isManaged,
                 animated: animated)
        if flipped && animated { tile.pop(from: 0.8) }
        name.stringValue = item.name
        address.stringValue = item.address.visible
        let route = item.routeLabel(fileRouting: fileRouting)
        if isManaged {
            rate.stringValue = item.downloadRate == nil ? "" : formatSpeed(item.downloadRate)
            rate.isHidden = rate.stringValue.isEmpty
            outlet.set(route, tint: Page.devices.accent)
        } else {
            rate.isHidden = true
            outlet.set("直连", tint: .secondaryLabelColor)
        }
        toolTip = [item.name, item.mac.uppercased(), isManaged ? route : "直连"].joined(separator: "\n")
        setAccessibilityLabel(toolTip)
    }
}

/// The inspector is constructed once. Refresh labels in place so live updates
/// never replace a focused control or dismiss an open menu.
@MainActor final class DeviceInspector: NSView {
    var onEdit: (() -> Void)?
    var onManaged: ((Bool) -> Void)?
    var onOutlet: ((String) -> Void)?
    var onConnections: ((ConnectionsViewModel.DeviceFilter) -> Void)?
    private var filter: ConnectionsViewModel.DeviceFilter?
    private var activityShown: DeviceActivity?
    private lazy var openConnections: ActionButton = {
        let button = ActionButton("", symbol: "arrow.right.circle", role: .icon) { [weak self] in
            guard let self, let filter = self.filter else { return }
            self.onConnections?(filter)
        }
        button.toolTip = "在连接中查看"
        button.setAccessibilityLabel("在连接中查看这台设备")
        return button
    }()
    private lazy var activity = GroupSection("当前活动", trailing: [openConnections])
    private let name = UI.text("", 19, .semibold)
    private let address = UI.text("", 12, .regular, .secondaryLabelColor, mono: true)
    private let tile = IconTile("desktopcomputer", size: 48, tint: Page.devices.accent)
    private let takeOver = NSSwitch()
    private let takeOverLabel = UI.text("接管设备", 13, .medium)
    private let takeOverHint = UI.text("", 11, .regular, .secondaryLabelColor)
    private let outlet = NSPopUpButton()
    private let download = UI.text("—", 20, .semibold, mono: true)
    private let upload = UI.text("—", 20, .semibold, mono: true)
    private let connections = UI.text("—", 20, .semibold, mono: true)
    private let active = UI.text("", 11, .regular, .secondaryLabelColor, mono: true)
    private let labels = (0..<9).map { _ in UI.text("", 12, .medium, mono: true) }
    private lazy var edit = ActionButton("编辑") { [weak self] in self?.onEdit?() }
    private var selectedID: String?
    private var available = [String]()
    private var fileRouting = false
    private var managedState: Bool?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for field in labels + [name, address] {
            field.cell?.usesSingleLineMode = false
            field.cell?.isScrollable = false
            field.cell?.wraps = true
            field.lineBreakMode = .byCharWrapping
            field.maximumNumberOfLines = 0
            field.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        for label in [takeOverLabel, takeOverHint] {
            label.isSelectable = false
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        takeOver.target = self; takeOver.action = #selector(toggle)
        takeOver.setAccessibilityLabel("接管设备")
        outlet.target = self; outlet.action = #selector(choose)
        outlet.setAccessibilityLabel("代理出口")
        outlet.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        outlet.widthAnchor.constraint(lessThanOrEqualToConstant: 150).isActive = true

        let identity = UI.column([name, address], spacing: 3)
        let title = UI.row([tile, identity, edit], spacing: 12)

        let switchRow = UI.row([UI.column([takeOverLabel, takeOverHint], spacing: 2), UI.spacer(), takeOver], spacing: 10)
        let outletRow = UI.row([UI.text("出口", 13, .regular, .secondaryLabelColor), UI.spacer(), outlet], spacing: 10)
        let control = Surface(content: UI.column([switchRow, UI.hairline(), outletRow], spacing: 10), padding: 12, radius: 14)

        let stats = UI.row([metric("下载", download, "arrow.down", Page.overview.accent),
                            metric("上传", upload, "arrow.up", .hpPlum),
                            metric("连接", connections, "point.3.connected.trianglepath.dotted", .secondaryLabelColor)], spacing: 10)
        stats.distribution = .fillEqually

        let fields = ["主机名", "MAC 地址", "网卡厂商", "固定地址", "IPv6", "地址到期", "最近活动", "IPv4 接管", "IPv6 接管"]
        let info = UI.grouped(fields.enumerated().map { ($0.element, labels[$0.offset]) }, rowHeight: 28)
        let section = UI.text("设备信息", 12, .semibold, .secondaryLabelColor)
        section.isSelectable = false
        let flex = NSView()
        flex.setContentHuggingPriority(.init(1), for: .vertical)
        flex.heightAnchor.constraint(greaterThanOrEqualToConstant: 0).isActive = true
        let stack = UI.column([title, control, stats, active, activity, section, info, flex], spacing: 14)
        stack.setCustomSpacing(6, after: stats)
        stack.setCustomSpacing(6, after: section)
        stack.setCustomSpacing(18, after: active)
        addPinned(stack)
    }
    required init?(coder: NSCoder) { nil }

    private func metric(_ title: String, _ value: NSTextField, _ symbol: String, _ tint: NSColor) -> NSView {
        let caption = UI.row([UI.symbol(symbol, size: 10, tint: tint).fixedWidth(12),
                              UI.text(title, 11, .medium, .secondaryLabelColor)], spacing: 4)
        value.setAccessibilityLabel(title)
        let column = UI.column([caption, value], spacing: 4)
        return Surface(content: column, padding: 10, radius: 12)
    }

    /// Top destinations of this device right now, with a way into the
    /// connections page filtered to it.
    private func showActivity(_ row: DevicesViewModel.Row, model: HomeViewModel) {
        let next = ConnectionsViewModel.deviceFilter(for: row.record, policy: row.policy)
        filter = next
        let flows = model.running ? model.status.traffic.connections : []
        let summary = ConnectionsViewModel.activity(flows: flows, addresses: next.addresses)
        let visible = row.policy.managed && model.running
        activity.isHidden = !visible
        openConnections.isEnabled = summary.connections > 0
        guard visible, summary != activityShown else { return }
        activityShown = summary
        guard !summary.topHosts.isEmpty else {
            let none = UI.text("暂无连接", 12, .regular, .secondaryLabelColor)
            none.isSelectable = false
            activity.setRows([none])
            return
        }
        activity.setRows(summary.topHosts.map { share in
            let name = UI.text(share.name, 12, .medium)
            name.toolTip = share.name
            let bytes = UI.text(formatBytes(share.bytes), 11, .medium, .secondaryLabelColor, mono: true)
            bytes.setContentCompressionResistancePriority(.required, for: .horizontal)
            let bar = MeterBar(height: 4)
            bar.fraction = CGFloat(share.fraction)
            bar.tint = Page.devices.accent
            return UI.column([UI.row([name, UI.spacer(), bytes], spacing: 8), bar], spacing: 5)
        })
    }

    @objc private func toggle() {
        tile.pop(from: 0.85)
        onManaged?(takeOver.state == .on)
    }
    @objc private func choose() {
        guard outlet.isEnabled, !fileRouting, available.indices.contains(outlet.indexOfSelectedItem) else { return }
        onOutlet?(available[outlet.indexOfSelectedItem])
    }

    func show(_ row: DevicesViewModel.Row?, model: HomeViewModel) {
        let switched = row?.mac != selectedID
        if switched { selectedID = row?.mac; managedState = nil }
        guard let row else {
            name.stringValue = "未选择设备"
            address.stringValue = ""
            tile.set("rectangle.stack", tint: .secondaryLabelColor, prominent: false)
            for field in labels + [upload, download, connections] { field.stringValue = "—" }
            active.stringValue = ""
            takeOver.state = .off; takeOver.isEnabled = false; edit.isEnabled = false
            takeOverHint.stringValue = ""
            outlet.isEnabled = false; outlet.select(nil)
            filter = nil
            activityShown = nil
            activity.isHidden = true
            return
        }
        showActivity(row, model: model)
        name.stringValue = row.name; name.toolTip = row.name
        address.stringValue = row.address.visible
        let managed = row.policy.managed
        let changed = managedState != nil && managedState != managed
        managedState = managed
        tile.set(row.policy.icon, tint: managed ? Page.devices.accent : .secondaryLabelColor, prominent: managed,
                 animated: changed)
        let options = model.fileRouting ? [""] : [""] + model.tags
        if options != available || fileRouting != model.fileRouting {
            fileRouting = model.fileRouting
            available = options
            outlet.removeAllItems()
            outlet.toolTip = fileRouting ? "出口由配置文件决定，已保留原设置。" : nil
            for tag in options {
                let title = fileRouting ? "由配置文件决定" : tag.isEmpty ? "跟随全局" : tag
                outlet.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
            }
        }
        outlet.selectItem(at: options.firstIndex(of: row.policy.outbound) ?? 0)
        outlet.isEnabled = !fileRouting && !model.busy && managed
        edit.isEnabled = !model.busy
        takeOver.state = managed ? .on : .off
        takeOver.isEnabled = !model.busy
        let hint = managed ? "经 VM 网关代理" : "使用主路由器"
        if takeOverHint.stringValue != hint {
            if changed { takeOverHint.crossfadeNextChange() }
            takeOverHint.stringValue = hint
        }
        upload.stringValue = formatSpeed(row.uploadRate)
        download.stringValue = formatSpeed(row.downloadRate)
        if let tcp = row.tcp, let udp = row.udp {
            connections.stringValue = String(tcp + udp)
            active.stringValue = "TCP \(tcp)    UDP \(udp)"
        } else {
            connections.stringValue = "—"
            active.stringValue = !model.connected ? "状态未知" : managed ? row.routeLabel(fileRouting: fileRouting) : "流量未经过网关"
        }
        let d = row.record
        let v4 = !model.running ? "未确认" : !managed ? (d.granted ? "等待重连" : "直连") :
            d.seen4 ? "已生效" : d.granted ? "已分配" : "等待重连"
        let v6 = !model.running ? "未确认" : !managed ? "直连" : !model.settings.ipv6 ? "已关闭" :
            d.seen6 ? "已生效" : d.advertised ? "已通知" : "未确认"
        let values = [d.hostname.visible, row.mac.uppercased(), row.vendor,
                      row.policy.fixed.isEmpty ? "未设置" : row.policy.fixed,
                      d.ipv6?.first ?? "—", formatTime(d.expires), formatTime(d.lastSeen), v4, v6]
        for (i, value) in values.enumerated() {
            labels[i].stringValue = value
            labels[i].toolTip = i == 4 ? d.ipv6?.joined(separator: "\n") : value
        }
        for i in [7, 8] { labels[i].textColor = values[i] == "已生效" ? .hpActive : .labelColor }
    }
}
