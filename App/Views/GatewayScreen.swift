import AppKit
import ServiceManagement
import SystemConfiguration
import UserNotifications

@MainActor final class GatewayScreen: Screen {
    private let port = NSPopUpButton()
    private let address = UI.field(), mask = UI.field(), router = UI.field(), vm = UI.field()
    private let dns = UI.field(), first = UI.field(), last = UI.field(), hours = UI.field()
    private let exclude = UI.field(placeholder: "用逗号分隔")
    private let ipv6 = NSButton(checkboxWithTitle: "为接管设备提供 IPv6 网关", target: nil, action: nil)
    private let state = UI.text("", 13,.medium,.secondaryLabelColor)
    private let dhcp = UI.text("", 13,.medium,.secondaryLabelColor)
    private let hardware = UI.text("", 13,.medium,.secondaryLabelColor)
    private let fault = UI.text("", 13,.medium,.systemOrange)
    private lazy var install = ActionButton("授权后台服务") { [weak self] in self?.authorize() }
    private lazy var toggle = ActionButton("") { NSApp.manager?.toggleDHCP() }
    private lazy var saveButton = ActionButton("保存设置", primary:true) { [weak self] in self?.apply() }
    private var displayedNames = [String]()
    private var loaded = false

    override func loadView() {
        super.loadView()
        port.target = self; port.action = #selector(populate)
        let header = UI.card([UI.row([UI.title("家庭服务"), UI.spacer(), state, install]),
                              UI.row([UI.text("DHCP"),UI.spacer(),dhcp,toggle]),
                              UI.row([UI.text("VM 网卡"),UI.spacer(),hardware]),fault])
        let physical = UI.form([("有线网口",port),("Mac 本机 IP",UI.row([address,UI.text("/"),mask.fixedWidth(58)])),
                                ("主路由器",router),("VM 固定 IP",vm),("直连 DNS",dns)])
        let dynamic = UI.form([("地址范围",UI.row([first,UI.text("至"),last])),("排除地址",exclude),
                               ("有效期",UI.row([hours.fixedWidth(66),UI.text("小时"),UI.spacer()])),("IPv6",ipv6)])
        let reset = ActionButton("还原") { [weak self] in self?.loadFields() }
        let restore = ActionButton("恢复指南") { [weak self] in self?.navigate(.logs) }
        display([header, UI.card([UI.title("网络"),physical]),UI.card([UI.title("地址分配"),dynamic]),
                 UI.row([restore, UI.spacer(), reset, saveButton])])
        loadFields()
    }

    func loadFields() {
        let c = model.settings
        for (f,v) in [(address,c.host),(mask,String(c.prefix)),(router,c.router),(vm,c.vm),(dns,c.dns),(first,c.first),(last,c.last),
                      (exclude,c.excluded.joined(separator:", ")),(hours,String(c.leaseHours))] { f.stringValue = v }
        ipv6.state = c.ipv6 ? .on : .off
        updatePorts(preserve: c.port)
        if c.port.isEmpty { populate() }
        loaded = true
    }
    private var selectedName: String {
        displayedNames.indices.contains(port.indexOfSelectedItem) ? displayedNames[port.indexOfSelectedItem] : ""
    }
    private func updatePorts(preserve: String) {
        let available = model.status.ports.filter { $0.kind == "ethernet" }
        displayedNames = available.map(\.name)
        port.removeAllItems()
        for device in available {
            let title = device.displayName.isEmpty || device.displayName == device.name ? device.name : "\(device.displayName) (\(device.name))"
            port.addItem(withTitle: title)
        }
        if !preserve.isEmpty && !displayedNames.contains(preserve) {
            port.addItem(withTitle: "\(preserve)（不可用）"); displayedNames.append(preserve)
        }
        if let pos = displayedNames.firstIndex(of:preserve) { port.selectItem(at:pos) }
        if port.numberOfItems == 0 { port.addItem(withTitle: model.connected ? "未找到有线网口" : "请先授权后台服务") }
    }
    @objc private func populate() {
        guard !model.isPreview, let selected = model.status.ports.first(where:{ $0.name == selectedName }),
              let cidr = selected.ipv4.first else { return }
        let parts = cidr.split(separator:"/")
        guard parts.count == 2 else { return }
        address.stringValue = String(parts[0]); mask.stringValue = String(parts[1])
        let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String:Any]
        let current = global?["PrimaryInterface"] as? String
        let gw = current == selected.name ? global?["Router"] as? String ?? "" : ""
        router.stringValue = gw; dns.stringValue = gw
        vm.stringValue = ""; first.stringValue = ""; last.stringValue = ""; exclude.stringValue = ""
        vm.placeholderString = "填写预留的空闲地址"
    }
    private func apply() {
        var new = model.workspace
        var c = new.settings
        c.port = selectedName; c.host = address.stringValue.trimmed; c.prefix = Int(mask.stringValue.trimmed) ?? -1
        c.vm = vm.stringValue.trimmed; c.router = router.stringValue.trimmed; c.dns = dns.stringValue.trimmed
        c.first = first.stringValue.trimmed; c.last = last.stringValue.trimmed
        c.leaseHours = Int(hours.stringValue.trimmed) ?? 0
        c.ipv6 = ipv6.state == .on
        c.excluded = exclude.stringValue.components(separatedBy: CharacterSet(charactersIn:",， ")).map(\.trimmed).filter { !$0.isEmpty }
        do {
            new.settings = try c.validated()
            if model.running && c.networkKey != model.settings.networkKey { throw Validation.message("更改网口或网关地址前，请先停止家庭服务。") }
            save(new,success: "网关设置已保存")
        } catch { UI.message(error.localizedDescription,warning:true) }
    }
    private func authorize() {
        guard !model.isPreview else { return }
        if ServiceClient.service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        if ServiceClient.service.status == .enabled {
            if !model.connected { model.observe(); return }
            guard !model.running else { UI.message("请先停止家庭服务。"); return }
            guard UI.answer("移除后台服务？", message:"设备设置与历史记录将保留。", accept:"移除",destructive:true) else { return }
            model.run { try await ServiceClient.service.unregister() }
            return
        }
        do {
            try ServiceClient.service.register()
            if ServiceClient.service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            model.observe()
        } catch { UI.message("后台服务未获授权。请确认应用已安装在“应用程序”中且签名有效。",warning:true) }
    }
    override func render(force: Bool) {
        if loaded && model.status.ports.filter({$0.kind == "ethernet"}).map(\.name) != displayedNames {
            let old = selectedName
            updatePorts(preserve: old)
            if old.isEmpty && address.stringValue.isEmpty { populate() }
        }
        state.stringValue = model.serviceName
        dhcp.stringValue = model.dhcpName
        hardware.stringValue = model.status.vmMac.uppercased().visible
        fault.stringValue = model.status.fault
        fault.isHidden = fault.stringValue.isEmpty
        toggle.title = model.menu.dhcpTitle
        toggle.isEnabled = model.menu.dhcpAllowed && !model.busy
        if model.isPreview { install.isEnabled = false; install.title = "已授权"; toggle.isEnabled = false; return }
        switch ServiceClient.service.status {
        case .requiresApproval: install.title = "前往系统设置"
        case .enabled: install.title = model.connected ? "移除后台服务" : "重新连接"
        default: install.title = "授权后台服务"
        }
        install.isEnabled = !model.busy && !model.running
        saveButton.isEnabled = !model.busy
        port.isEnabled = !model.running
    }
}

#if DEBUG
#Preview("家庭网关", traits: .fixedLayout(width: 810, height: 670)) {
    GatewayScreen(.preview(.ready)) { _ in }
}
#endif
