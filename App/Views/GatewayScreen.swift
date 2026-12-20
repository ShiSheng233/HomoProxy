import AppKit
import ServiceManagement

/// Two service tiles on top, then the settings as read-only grouped rows.
/// Editing happens in a sheet behind "解锁编辑".
@MainActor final class GatewayScreen: Screen {
    private let serviceTile = IconTile("network", size: 40, tint: Page.gateway.accent)
    private let dhcpTile = IconTile("number", size: 40, tint: Page.gateway.accent)
    private let state = UI.text("", 15, .semibold)
    private let dhcp = UI.text("", 15, .semibold)
    private let serviceDot = StatusDot(diameter: 7)
    private let dhcpDot = StatusDot(diameter: 7)
    private let hardware = UI.text("", 11, .regular, .secondaryLabelColor, mono: true)
    private let fault = NSTextField(wrappingLabelWithString: "")
    private let port = UI.text("", 13, .medium)
    private let address = UI.text("", 13, .medium, mono: true)
    private let router = UI.text("", 13, .medium, mono: true)
    private let vm = UI.text("", 13, .medium, mono: true)
    private let ipv6 = UI.text("", 13, .medium)
    private let first = UI.text("", 13, .medium, mono: true)
    private let last = UI.text("", 13, .medium, mono: true)
    private let exclude = UI.text("", 13, .medium, mono: true)
    private let hours = UI.text("", 13, .medium, mono: true)
    private let dns = UI.text("", 13, .medium, mono: true)
    private lazy var install = ActionButton("授权后台服务") { [weak self] in self?.authorize() }
    private lazy var toggle = ActionButton("") { [weak self] in
        guard let self, !self.model.isPreview else { return }
        NSApp.manager?.toggleDHCP()
    }
    private lazy var unlock = ActionButton("解锁编辑", symbol: "lock") { [weak self] in self?.edit() }
    private lazy var notice: Surface = {
        let icon = IconTile("exclamationmark.triangle.fill", size: 26, tint: .systemOrange)
        fault.font = .systemFont(ofSize: 13, weight: .medium)
        fault.textColor = .labelColor
        let row = UI.row([icon, fault], spacing: 10)
        row.alignment = .centerY
        return UI.card([row], padding: 12)
    }()
    private let panels = NSStackView()
    private var singleColumn: [NSLayoutConstraint] = []
    private var loaded = false
    private weak var editor: GatewayEditor?
    private var authorizationIssue = ""
    private var serviceOn: Bool?
    private var dhcpOn: Bool?

    override func loadView() {
        super.loadView()
        let restore = ActionButton("", symbol: "lifepreserver") { [weak self] in self?.navigate(.logs) }
        restore.imagePosition = .imageOnly
        restore.toolTip = "恢复指南"
        restore.setAccessibilityLabel("恢复指南")
        unlock.toolTip = "编辑家庭网关"
        self.titleActions = [restore, unlock]

        let services = UI.row([serviceCard("家庭服务", tile: serviceTile, status: state, dot: serviceDot, button: install),
                               serviceCard("DHCP", tile: dhcpTile, status: dhcp, dot: dhcpDot, button: toggle)], spacing: 16)
        services.distribution = .fillEqually
        let network = UI.card([
            UI.heading("network", "网络", tint: Page.gateway.accent, trailing: [hardware]),
            UI.grouped([("有线网口", port), ("本机 IP", address), ("主路由器", router), ("VM 固定 IP", vm), ("IPv6", ipv6)])
        ])
        let allocation = UI.card([
            UI.heading("rectangle.connected.to.line.below", "地址分配", tint: Page.gateway.accent),
            UI.grouped([("起始地址", first), ("结束地址", last), ("排除地址", exclude), ("租期", hours), ("直连 DNS", dns)])
        ])
        for value in [port, address, router, vm, ipv6, first, last, exclude, hours, dns] {
            value.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        }
        panels.spacing = 16
        panels.addArrangedSubview(network)
        panels.addArrangedSubview(allocation)
        singleColumn = [network.widthAnchor.constraint(equalTo: panels.widthAnchor),
                        allocation.widthAnchor.constraint(equalTo: panels.widthAnchor)]
        arrange(compact: true)
        display([notice, services, panels])
        loaded = true
        render(force: true)
    }

    private func serviceCard(_ name: String, tile: IconTile, status: NSTextField, dot: StatusDot, button: NSButton) -> Surface {
        let caption = UI.text(name, 12, .medium, .secondaryLabelColor)
        caption.isSelectable = false
        status.isSelectable = false
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
        let reading = UI.row([dot, status], spacing: 6)
        let labels = UI.column([caption, reading], spacing: 3, fill: false)
        button.setContentHuggingPriority(.required, for: .horizontal)
        let row = UI.row([tile, labels, UI.spacer(), button], spacing: 12)
        return UI.card([row], padding: 14)
    }

    private func edit() {
        guard !model.busy, view.window?.attachedSheet == nil else { return }
        let sheet = GatewayEditor(model: model)
        sheet.onSave = { [weak self] in
            self?.render(force: true)
            UI.done("已保存网关设置")
        }
        editor = sheet
        presentAsSheet(sheet)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard loaded else { return }
        let compact = scroll.contentView.bounds.width < 710
        if compact != (panels.orientation == .vertical) { arrange(compact: compact) }
    }

    private func arrange(compact: Bool) {
        NSLayoutConstraint.deactivate(singleColumn)
        panels.orientation = compact ? .vertical : .horizontal
        panels.alignment = compact ? .leading : .top
        panels.distribution = compact ? .fill : .fillEqually
        if compact { NSLayoutConstraint.activate(singleColumn) }
    }

    private func authorize() {
        guard !model.isPreview, !model.busy, !model.homeRequested else { return }
        authorizationIssue = ""
        if ServiceClient.service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return
        }
        if ServiceClient.service.status == .enabled {
            if !model.connected { model.observe(); return }
            UI.confirm("移除后台服务？", message: "设备设置与历史记录将保留。", accept: "移除", destructive: true, in: view.window) { [weak self] in
                guard let self, self.model.connected, !self.model.homeRequested else { return }
                self.model.run { try await ServiceClient.service.unregister() }
            }
            return
        }
        do {
            try ServiceClient.service.register()
            if ServiceClient.service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            model.observe()
        } catch {
            authorizationIssue = "请确认应用位于“应用程序”中且签名有效。"
            render(force: true)
        }
    }

    private func showSettings() {
        let c = model.displayedSettings
        let selected = model.status.ports.first { $0.kind == "ethernet" && $0.name == c.port }
        let portName = selected.map(GatewayEditor.portTitle) ?? (c.port.isEmpty ? "未设置" : c.port)
        let values: [(NSTextField, String)] = [
            (port, portName), (address, c.host.isEmpty ? "—" : "\(c.host)/\(c.prefix)"),
            (router, c.router.visible), (vm, c.vm.visible), (ipv6, c.ipv6 ? "为所选设备启用" : "已关闭"),
            (first, c.first.visible), (last, c.last.visible),
            (exclude, c.excluded.isEmpty ? "无" : c.excluded.joined(separator: ", ")),
            (hours, "\(c.leaseHours) 小时"), (dns, c.dns.visible)
        ]
        for (field, value) in values where field.stringValue != value {
            field.stringValue = value
            field.toolTip = value
        }
    }

    override func render(force: Bool) {
        guard loaded else { return }
        showSettings()
        editor?.refreshAvailability()
        unlock.isEnabled = !model.busy
        let running = model.running && model.status.ready
        let faulty = model.connected && !model.status.fault.isEmpty
        let serviceChanged = serviceOn != nil && serviceOn != running
        serviceOn = running
        if state.stringValue != model.serviceName {
            if serviceChanged { state.crossfadeNextChange() }
            state.stringValue = model.serviceName
        }
        serviceDot.set(faulty ? .systemOrange : running ? .hpActive : .tertiaryLabelColor, animated: serviceChanged, ripple: serviceChanged && running)
        serviceTile.set("network", tint: Page.gateway.accent, prominent: running, animated: serviceChanged)
        let allocating = model.running && model.status.dhcpReady
        let dhcpChanged = dhcpOn != nil && dhcpOn != allocating
        dhcpOn = allocating
        if dhcp.stringValue != model.dhcpName {
            if dhcpChanged { dhcp.crossfadeNextChange() }
            dhcp.stringValue = model.dhcpName
        }
        dhcpDot.set(allocating ? .hpActive : .tertiaryLabelColor, animated: dhcpChanged, ripple: dhcpChanged && allocating)
        dhcpTile.set("number", tint: Page.gateway.accent, prominent: allocating, animated: dhcpChanged)
        hardware.stringValue = model.connected && !model.status.vmMac.isEmpty ? "VM 网卡  " + model.status.vmMac.uppercased() : ""
        if model.connected { authorizationIssue = "" }
        let issue = model.connected ? model.status.fault : authorizationIssue
        let pending = model.homeRequested && model.status.hasConfig
            ? "当前显示后台设置。本机修改待应用，请解锁编辑并保存。"
            : "已保存到本机，尚未应用。"
        fault.stringValue = [issue, model.needsApply ? pending : ""].filter { !$0.isEmpty }.joined(separator:"\n")
        let hide = fault.stringValue.isEmpty
        if notice.isHidden != hide {
            notice.isHidden = hide
            if !hide { notice.revealContent(y: 8) }
        }
        toggle.title = model.menu.dhcpTitle
        toggle.isEnabled = model.menu.dhcpAllowed && !model.busy && !model.isPreview
        if model.isPreview { install.isEnabled = false; install.title = "已授权"; return }
        switch ServiceClient.service.status {
        case .requiresApproval: install.title = "前往系统设置"
        case .enabled: install.title = !model.connected ? "重新连接" : model.homeRequested ? "已授权" : "移除后台服务"
        default: install.title = "授权后台服务"
        }
        install.isEnabled = !model.busy && !model.homeRequested
    }
}

#if DEBUG
#Preview("家庭网关", traits: .fixedLayout(width: 810, height: 670)) {
    GatewayScreen(.preview(.ready)) { _ in }
}
#endif
