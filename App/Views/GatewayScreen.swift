import AppKit
import ServiceManagement

@MainActor final class GatewayScreen: Screen {
    private let state = UI.text("", 13, .medium)
    private let indicator = UI.symbol("circle.fill", size: 9)
    private let dhcpIndicator = UI.symbol("circle.fill", size: 9)
    private let dhcp = UI.text("", 13, .medium)
    private let hardware = UI.text("", 12, .regular, .secondaryLabelColor, mono: true)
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
    private lazy var unlock = ActionButton("解锁编辑", symbol: "lock.open") { [weak self] in self?.edit() }
    private let panels = NSStackView()
    private var singleColumn: [NSLayoutConstraint] = []
    private var loaded = false
    private weak var editor: GatewayEditor?
    private var authorizationIssue = ""

    override func loadView() {
        super.loadView()
        let restore = ActionButton("", symbol: "lifepreserver") { [weak self] in self?.navigate(.logs) }
        restore.imagePosition = .imageOnly
        restore.toolTip = "恢复指南"
        restore.setAccessibilityLabel("恢复指南")
        unlock.toolTip = "编辑家庭网关"
        self.titleActions = [restore, unlock]

        fault.textColor = .systemOrange
        let service = serviceRow("家庭服务", status: state, dot: indicator, button: install)
        let allocationState = serviceRow("DHCP", status: dhcp, dot: dhcpIndicator, button: toggle)
        let header = UI.card([service, UI.separator(), allocationState, fault])
        let networkTitle = UI.row([UI.symbol("network"), UI.title("网络"), UI.spacer(), hardware]).fixedHeight(28)
        let allocationTitle = UI.row([UI.symbol("rectangle.connected.to.line.below"), UI.title("地址分配"), UI.spacer()]).fixedHeight(28)
        let network = UI.card([
            networkTitle, UI.separator(), line("有线网口", port), line("本机 IP", address),
            line("主路由器", router), line("VM 固定 IP", vm), line("IPv6", ipv6)
        ])
        let allocation = UI.card([
            allocationTitle, UI.separator(), line("起始地址", first), line("结束地址", last),
            line("排除地址", exclude), line("租期", hours), line("直连 DNS", dns)
        ])
        panels.spacing = 16
        panels.addArrangedSubview(network)
        panels.addArrangedSubview(allocation)
        singleColumn = [network.widthAnchor.constraint(equalTo: panels.widthAnchor),
                        allocation.widthAnchor.constraint(equalTo: panels.widthAnchor)]
        arrange(compact: true)
        display([header, panels])
        loaded = true
        render(force: true)
    }

    private func edit() {
        guard !model.busy, view.window?.attachedSheet == nil else { return }
        let sheet = GatewayEditor(model: model)
        sheet.onSave = { [weak self] in self?.render(force: true) }
        editor = sheet
        presentAsSheet(sheet)
    }

    private func serviceRow(_ name: String, status: NSTextField, dot: NSImageView, button: NSButton) -> NSStackView {
        let label = UI.text(name, 14, .semibold).fixedWidth(108)
        label.isSelectable = false
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.fixedWidth(126)
        let reading = UI.row([dot.fixedWidth(12), status.fixedWidth(100)], spacing: 6)
        return UI.row([label, reading, UI.spacer(), button], spacing: 12)
    }

    private func line(_ name: String, _ value: NSTextField) -> NSStackView {
        let label = UI.text(name, 13, .regular, .secondaryLabelColor).fixedWidth(76)
        label.isSelectable = false
        value.alignment = .right
        value.setAccessibilityLabel(name)
        let row = UI.row([label, UI.spacer(), value], spacing: 8)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 24).isActive = true
        return row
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
            guard UI.answer("移除后台服务？", message: "设备设置与历史记录将保留。", accept: "移除", destructive: true),
                  model.connected, !model.homeRequested else { return }
            model.run { try await ServiceClient.service.unregister() }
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
        state.stringValue = model.serviceName
        indicator.contentTintColor = model.connected && !model.status.fault.isEmpty ? .systemOrange :
            model.running && model.status.ready ? .hpActive : .tertiaryLabelColor
        dhcp.stringValue = model.dhcpName
        dhcpIndicator.contentTintColor = model.running && model.status.dhcpReady ? .hpActive : .tertiaryLabelColor
        hardware.stringValue = model.connected && !model.status.vmMac.isEmpty ? "VM 网卡  " + model.status.vmMac.uppercased() : ""
        if model.connected { authorizationIssue = "" }
        let issue = model.connected ? model.status.fault : authorizationIssue
        let pending = model.homeRequested && model.status.hasConfig
            ? "当前显示后台设置。本机修改待应用，请解锁编辑并保存。"
            : "已保存到本机，尚未应用。"
        fault.stringValue = [issue, model.needsApply ? pending : ""].filter { !$0.isEmpty }.joined(separator:"\n")
        fault.isHidden = fault.stringValue.isEmpty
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
