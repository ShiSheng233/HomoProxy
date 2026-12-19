import AppKit

@MainActor final class DeviceSelection: NSTableRowView {
    override var isSelected: Bool { didSet { needsDisplay = true } }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawBackground(in dirtyRect: NSRect) {
        guard isSelected else { return }
        Page.devices.accent.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 11, yRadius: 11).fill()
    }
}

@MainActor private func speed(_ bytes: Double?) -> String {
    guard let bytes, bytes.isFinite, bytes >= 0 else { return "—" }
    switch bytes {
    case 1_000_000_000...: return String(format: "%.1f GB/s", bytes / 1_000_000_000)
    case 1_000_000...: return String(format: "%.1f MB/s", bytes / 1_000_000)
    case 100_000...: return String(format: "%.0f KB/s", bytes / 1_000)
    case 1_000...: return String(format: "%.1f KB/s", bytes / 1_000)
    default: return "\(Int(bytes)) B/s"
    }
}

@MainActor final class DeviceCell: NSTableCellView {
    private let icon = UI.symbol("desktopcomputer", size: 22)
    private let name = UI.text("", 13, .semibold)
    private let address = UI.text("", 11, .regular, .secondaryLabelColor,mono:true)
    private let rate = UI.text("", 12, .medium, mono:true)
    private let state = UI.text("", 11, .regular, .secondaryLabelColor)
    override init(frame:NSRect) {
        super.init(frame:frame)
        for label in [name,address,rate,state] { label.isSelectable = false }
        name.lineBreakMode = .byTruncatingTail
        rate.alignment = .right; state.alignment = .right
        let info = UI.column([name,address],spacing:4)
        let detail = UI.column([rate,state],spacing:4).fixedWidth(80)
        info.setContentHuggingPriority(.defaultLow, for:.horizontal)
        let contents = UI.row([icon.fixedWidth(30),info,detail],spacing:8)
        addPinned(contents,inset:10)
    }
    required init?(coder:NSCoder){nil}
    func set(_ item: DevicesViewModel.Row) {
        icon.image = NSImage(systemSymbolName:item.policy.icon,accessibilityDescription:nil)
        icon.contentTintColor = item.policy.managed ? Page.devices.accent : .secondaryLabelColor
        name.stringValue = item.name
        address.stringValue = item.address.visible
        rate.stringValue = item.policy.managed ? speed(item.downloadRate) : "直连"
        state.stringValue = item.policy.managed ? item.summary : ""
        if item.downloadRate == nil && item.policy.managed { rate.stringValue = "" }
        rate.textColor = item.policy.managed ? .labelColor : .secondaryLabelColor
        toolTip = [item.name,item.mac.uppercased(),item.summary].joined(separator:"\n")
        setAccessibilityLabel(toolTip)
    }
}

/// The inspector is constructed once. Refresh labels in place so live updates
/// never replace a focused control or dismiss an open menu.
@MainActor final class DeviceInspector: NSView {
    var onEdit: (() -> Void)?
    var onManaged: ((Bool) -> Void)?
    var onOutlet: ((String) -> Void)?
    private let name = UI.text("",19,.semibold)
    private let address = UI.text("",12,.regular,.secondaryLabelColor,mono:true)
    private let icon = UI.symbol("desktopcomputer",size:34)
    private let takeOver = NSSwitch()
    private let outlet = NSPopUpButton()
    private let feedback = UI.text("",12,.medium,Page.devices.accent)
    private let download = UI.text("—",21,.semibold,mono:true)
    private let upload = UI.text("—",21,.semibold,mono:true)
    private let connections = UI.text("—",21,.semibold,mono:true)
    private let active = UI.text("",12,.regular,.secondaryLabelColor,mono:true)
    private let labels = (0..<9).map { _ in UI.text("",12,.medium,mono:true) }
    private lazy var edit = ActionButton("编辑") { [weak self] in self?.onEdit?() }
    private var selectedID: String?
    private var available = [String]()
    private var noticeTask: Task<Void,Never>?

    override init(frame:NSRect) {
        super.init(frame:frame)
        // Long addresses and vendor names belong in the scrolling document.
        // Keep the label readable even when the inspector narrows.
        for field in labels + [name, address, feedback, active] {
            field.cell?.usesSingleLineMode = false
            field.cell?.isScrollable = false
            field.cell?.wraps = true
            field.lineBreakMode = .byCharWrapping
            field.maximumNumberOfLines = 0
            field.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        takeOver.target = self; takeOver.action = #selector(toggle)
        takeOver.setAccessibilityLabel("接管设备")
        outlet.target = self; outlet.action = #selector(choose)
        outlet.setAccessibilityLabel("代理出口")
        outlet.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        outlet.widthAnchor.constraint(lessThanOrEqualToConstant:158).isActive = true
        let title = UI.row([icon.fixedWidth(44),UI.column([name,address],spacing:3),edit])
        let speeds = UI.row([metric("上传",upload, .hpPlum),metric("下载",download,.hpAmber)],spacing:12)
        speeds.distribution = .fillEqually
        let connection = UI.row([UI.text("活跃连接",12,.medium,.secondaryLabelColor),connections,UI.spacer(),active])
        let fields = ["主机名","MAC 地址","网卡厂商","固定地址","IPv6","地址到期","最近活动","IPv4 接管","IPv6 接管"]
        let info = fields.enumerated().map { i,label -> NSView in
            let field = UI.text(label,12,.regular,.secondaryLabelColor)
            field.setContentCompressionResistancePriority(.required,for:.horizontal)
            labels[i].alignment = .right
            return UI.row([field,UI.spacer(),labels[i]],spacing:6)
        }
        let details = UI.column(info,spacing:9)
        let flex = NSView()
        flex.setContentHuggingPriority(.init(1),for:.vertical)
        flex.heightAnchor.constraint(greaterThanOrEqualToConstant:0).isActive = true
        let control = UI.row([UI.text("接管设备",13,.medium),takeOver,UI.spacer(),outlet])
        feedback.isHidden = true
        addPinned(UI.column([title,UI.separator(),control,feedback,UI.separator(),speeds,connection,
                              UI.separator(),UI.text("设备信息",13,.semibold),details,flex],spacing:12))
    }

    private func metric(_ title:String,_ value:NSTextField,_ tint:NSColor)->NSStackView {
        let image = UI.symbol(title == "上传" ? "arrow.up" : "arrow.down",size:12,tint:tint)
        return UI.column([UI.row([image,UI.text(title,12,.medium,.secondaryLabelColor),UI.spacer()],spacing:5),value],spacing:5)
    }

    required init?(coder:NSCoder){nil}
    @objc private func toggle(){onManaged?(takeOver.state == .on)}
    @objc private func choose(){
        guard available.indices.contains(outlet.indexOfSelectedItem) else {return}
        onOutlet?(available[outlet.indexOfSelectedItem])
    }

    func show(_ row:DevicesViewModel.Row?,model:HomeViewModel){
        if row?.mac != selectedID {
            feedback.isHidden = true
            noticeTask?.cancel()
            selectedID = row?.mac
        }
        guard let row else {
            name.stringValue = "未选择设备"
            address.stringValue = ""
            icon.image = NSImage(systemSymbolName:"rectangle.stack",accessibilityDescription:nil)
            for field in labels + [upload,download,connections,active] {field.stringValue = "—"}
            takeOver.state = .off; takeOver.isEnabled = false; edit.isEnabled = false
            outlet.isEnabled = false; outlet.select(nil)
            return
        }
        name.stringValue = row.name; name.toolTip = row.name
        address.stringValue = row.address.visible
        icon.image = NSImage(systemSymbolName:row.policy.icon,accessibilityDescription:nil)
        let options = [""] + model.tags
        if options != available {
            available = options
            outlet.removeAllItems()
            for tag in options {
                outlet.menu?.addItem(NSMenuItem(title:tag.isEmpty ? "跟随全局" : tag,action:nil,keyEquivalent:""))
            }
        }
        outlet.selectItem(at:options.firstIndex(of:row.policy.outbound) ?? 0)
        outlet.isEnabled = !model.busy && row.policy.managed
        edit.isEnabled = !model.busy
        takeOver.state = row.policy.managed ? .on : .off
        takeOver.isEnabled = !model.busy
        upload.stringValue = speed(row.uploadRate)
        download.stringValue = speed(row.downloadRate)
        if let tcp = row.tcp, let udp = row.udp {
            connections.stringValue = String(tcp + udp)
            active.stringValue = "TCP \(tcp)   UDP \(udp)"
        } else {
            connections.stringValue = "—"
            active.stringValue = !model.connected ? "状态未知" : row.policy.managed ? row.summary : "流量未经过网关"
        }
        let d = row.record
        let v4 = !model.running ? "未确认" : !row.policy.managed ? (d.granted ? "等待重连" : "直连") :
            d.seen4 ? "已生效" : d.granted ? "已分配" : "等待重连"
        let v6 = !model.running ? "未确认" : !row.policy.managed ? "直连" : !model.settings.ipv6 ? "已关闭" :
            d.seen6 ? "已生效" : d.advertised ? "已通知" : "未确认"
        let values = [d.hostname.visible,row.mac.uppercased(),row.vendor,
                      row.policy.fixed.isEmpty ? "未设置" : row.policy.fixed,
                      d.ipv6?.first ?? "—",formatTime(d.expires),formatTime(d.lastSeen),v4,v6]
        for (i,value) in values.enumerated(){
            labels[i].stringValue = value
            labels[i].toolTip = i==4 ? d.ipv6?.joined(separator:"\n") : value
        }
        for i in [7,8]{ labels[i].textColor = values[i]=="已生效" ? .hpActive : .labelColor }
    }
    func notice(_ message:String){
        noticeTask?.cancel()
        feedback.stringValue = message
        feedback.isHidden = false
        feedback.toolTip = message
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for:.seconds(6))
            if !Task.isCancelled { self?.feedback.isHidden = true }
        }
    }
}
