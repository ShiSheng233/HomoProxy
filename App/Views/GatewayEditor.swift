import AppKit
import SystemConfiguration

/// Edits a local draft. The sheet never starts the gateway or enables DHCP.
@MainActor final class GatewayEditor: NSViewController, NSTextFieldDelegate {
    private let model: HomeViewModel
    var onSave: (() -> Void)?

    private let port = NSPopUpButton()
    private let address = UI.field(), mask = UI.field(), router = UI.field(), vm = UI.field()
    private let dns = UI.field(), first = UI.field(), last = UI.field(), hours = UI.field()
    private let exclude = UI.field(placeholder: "可选，用逗号分隔")
    private let ipv6 = NSButton(checkboxWithTitle: "为所选设备启用", target: nil, action: nil)
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private lazy var saveButton = ActionButton("保存", role: .primary) { [weak self] in self?.apply() }
    private weak var flagged: NSView?
    private lazy var cancelButton = ActionButton("取消") { [weak self] in self?.cancel() }
    private var knownPorts: [HP_Port] = []
    private var saving = false

    init(model: HomeViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        view = root
        title = "编辑家庭网关"
        port.target = self
        port.action = #selector(populate)
        port.setAccessibilityLabel("有线网口")
        port.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        port.fixedWidth(228)
        ipv6.target = self
        ipv6.action = #selector(edited)
        ipv6.setAccessibilityLabel("为接管设备启用 IPv6 网关")
        let inputs: [(NSTextField, String, CGFloat)] = [
            (address, "Mac 本机 IPv4 地址", 160), (router, "主路由器", 160), (vm, "VM 固定 IP", 160),
            (first, "DHCP 起始地址", 160), (last, "DHCP 结束地址", 160), (dns, "直连 DNS", 160),
            (mask, "子网前缀长度", 50), (hours, "租期，小时", 62), (exclude, "排除地址", 228)
        ]
        for (field, name, width) in inputs {
            field.delegate = self
            field.setAccessibilityLabel(name)
            field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            field.fixedWidth(width)
        }
        mask.alignment = .center
        hours.alignment = .center
        vm.placeholderString = "预留的空闲地址"
        mask.toolTip = "子网前缀长度为 8 至 29"
        hours.toolTip = "租期为 1 至 168 小时"
        dns.toolTip = "未接管的设备使用这个 DNS 服务器"
        saveButton.keyEquivalent = "\r"
        cancelButton.keyEquivalent = "\u{1b}"
        for button in [saveButton, cancelButton] {
            button.setContentHuggingPriority(.defaultLow, for: .horizontal)
            button.fixedWidth(82)
        }
        feedback.font = .systemFont(ofSize: 12, weight: .medium)
        feedback.textColor = .systemRed
        feedback.preferredMaxLayoutWidth = 500
        feedback.maximumNumberOfLines = 2
        feedback.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let network = UI.card([
            UI.heading("network", "网络", tint: Page.gateway.accent),
            line("有线网口", [port]), line("本机 IP", [address, UI.text("/", 13, .regular, .secondaryLabelColor), mask]),
            line("主路由器", [router]), line("VM 固定 IP", [vm]), line("IPv6", [ipv6])
        ], padding: 16)
        let allocation = UI.card([
            UI.heading("rectangle.connected.to.line.below", "地址分配", tint: Page.gateway.accent),
            line("起始地址", [first]), line("结束地址", [last]), line("排除地址", [exclude]),
            line("租期", [hours, UI.text("小时")]), line("直连 DNS", [dns])
        ], padding: 16)
        let panels = UI.row([network, allocation], spacing: 14)
        panels.distribution = .fillEqually
        panels.alignment = .top
        let heading = UI.row([IconTile("lock.open", size: 30, tint: Page.gateway.accent), UI.text("编辑家庭网关", 17, .semibold), UI.spacer()], spacing: 10)
        let actions = UI.row([feedback, UI.spacer(), cancelButton, saveButton])
        actions.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        root.addPinned(UI.column([heading, panels, actions], spacing: 16), inset: 20)
        root.fixedWidth(770)
        let order: [NSView] = [port, address, mask, router, vm, ipv6, first, last, exclude, hours, dns, cancelButton, saveButton]
        for (from, to) in zip(order, order.dropFirst()) { from.nextKeyView = to }
        loadDraft()
        preferredContentSize = root.fittingSize
    }

    private func line(_ name: String, _ controls: [NSView]) -> NSStackView {
        let label = UI.text(name, 13, .regular, .secondaryLabelColor).fixedWidth(74)
        label.isSelectable = false
        let row = UI.row([label] + controls + [UI.spacer()], spacing: 6)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 26).isActive = true
        return row
    }

    private func loadDraft() {
        let c = model.settings
        let fields: [(NSTextField, String)] = [
            (address, c.host), (mask, String(c.prefix)), (router, c.router), (vm, c.vm),
            (dns, c.dns), (first, c.first), (last, c.last),
            (exclude, c.excluded.joined(separator: ", ")), (hours, String(c.leaseHours))
        ]
        for (field, value) in fields { field.stringValue = value }
        ipv6.state = c.ipv6 ? .on : .off
        updatePorts(preserving: c.port)
        if c.port.isEmpty { populate() }
        edited()
        refreshAvailability()
    }

    nonisolated static func portTitle(_ device: HP_Port) -> String {
        device.displayName.isEmpty || device.displayName == device.name
            ? device.name : "\(device.displayName) (\(device.name))"
    }

    private var selectedName: String { port.selectedItem?.representedObject as? String ?? "" }

    private func updatePorts(preserving name: String) {
        knownPorts = model.status.ports.filter { $0.kind == "ethernet" }
        port.removeAllItems()
        for device in knownPorts {
            port.addItem(withTitle: Self.portTitle(device))
            port.lastItem?.representedObject = device.name
        }
        if !name.isEmpty && !knownPorts.contains(where: { $0.name == name }) {
            port.addItem(withTitle: "\(name)（不可用）")
            port.lastItem?.representedObject = name
        }
        if let saved = port.itemArray.firstIndex(where: { $0.representedObject as? String == name }) {
            port.selectItem(at: saved)
        }
        if port.numberOfItems == 0 {
            port.addItem(withTitle: model.connected ? "未找到有线网口" : "请先授权后台服务")
        }
    }

    func refreshAvailability() {
        guard isViewLoaded, !saving else { return }
        if model.status.ports.filter({ $0.kind == "ethernet" }) != knownPorts {
            let old = selectedName
            updatePorts(preserving: old)
            if old.isEmpty && address.stringValue.isEmpty { populate() }
        }
        port.isEnabled = !model.homeRequested && !knownPorts.isEmpty
        port.toolTip = model.homeRequested ? "请先停止家庭服务，再切换网口" : nil
        saveButton.isEnabled = !model.busy
    }

    @objc private func populate() {
        guard let selected = knownPorts.first(where: { $0.name == selectedName }) else { return }
        edited()
        let parts: [Substring] = selected.ipv4.first?.split(separator: "/") ?? []
        address.stringValue = parts.count == 2 ? String(parts[0]) : ""
        mask.stringValue = parts.count == 2 ? String(parts[1]) : ""
        var gw = ""
        if !model.isPreview {
            let network = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
            if network?["PrimaryInterface"] as? String == selected.name { gw = network?["Router"] as? String ?? "" }
        }
        router.stringValue = gw
        dns.stringValue = gw
        vm.stringValue = ""
        first.stringValue = ""
        last.stringValue = ""
        exclude.stringValue = ""
    }

    func controlTextDidChange(_ notification: Notification) { edited() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): apply(); return true
        case #selector(NSResponder.cancelOperation(_:)): cancel(); return true
        default: return false
        }
    }

    @objc private func edited() {
        if !feedback.stringValue.isEmpty { feedback.crossfadeNextChange(duration: Motion.Duration.exit) }
        feedback.stringValue = ""
        feedback.toolTip = nil
        flag(nil)
    }

    private func flag(_ field: NSView?) {
        if let old = flagged { old.layer?.borderWidth = 0 }
        flagged = field
        guard let field else { return }
        field.wantsLayer = true
        field.layer?.cornerRadius = 6
        field.layer?.cornerCurve = .continuous
        field.layer?.borderWidth = 1.5
        field.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.8).cgColor
    }

    private func report(_ message: String, field: NSView? = nil) {
        feedback.crossfadeNextChange()
        feedback.stringValue = message
        feedback.toolTip = message
        flag(field)
        (field ?? feedback).shake()
        NSAccessibility.post(element: feedback, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func cancel() {
        guard !saving else { return }
        if presentingViewController != nil { dismiss(nil) }
        else { loadDraft() }
    }

    private func setSaving(_ active: Bool) {
        saving = active
        let controls: [NSControl] = [address, mask, router, vm, dns, first, last, exclude, hours, ipv6, cancelButton, saveButton]
        for control in controls { control.isEnabled = !active }
        port.isEnabled = !active && !model.homeRequested && !knownPorts.isEmpty
        saveButton.title = active ? "保存中…" : "保存"
    }

    private func apply() {
        guard !saving, !model.busy else { return }
        var next = model.workspace
        var c = next.settings
        c.port = selectedName
        c.host = address.stringValue.trimmed
        c.prefix = Int(mask.stringValue.trimmed) ?? -1
        c.vm = vm.stringValue.trimmed
        c.router = router.stringValue.trimmed
        c.dns = dns.stringValue.trimmed
        c.first = first.stringValue.trimmed
        c.last = last.stringValue.trimmed
        c.leaseHours = Int(hours.stringValue.trimmed) ?? 0
        c.ipv6 = ipv6.state == .on
        c.excluded = exclude.stringValue.components(separatedBy: CharacterSet(charactersIn: ",， ")).map(\.trimmed).filter { !$0.isEmpty }
        do {
            next.settings = try c.validated()
            let applied = model.displayedSettings
            if model.homeRequested && (c.port != applied.port || c.host != applied.host ||
                c.prefix != Int(applied.prefix) || c.vm != applied.vm || c.router != applied.router) {
                throw Validation.message("请先停止家庭服务，再更改网口或网关地址。")
            }
        } catch {
            let fields: [NSTextField] = [address, router, vm, first, last, dns]
            var culprit: NSTextField?
            if !c.port.isEmpty {
                if !(8...29).contains(c.prefix) { culprit = mask }
                else if let invalid = fields.first(where: { (try? IPv4($0.stringValue.trimmed)) == nil }) { culprit = invalid }
                else if !(1...168).contains(c.leaseHours) { culprit = hours }
            }
            report(error.localizedDescription, field: culprit ?? (c.port.isEmpty ? port : nil))
            culprit?.selectText(nil)
            return
        }
        let old = model.displayedSettings
        if !model.isPreview && model.running && model.status.dhcpReady &&
            (old.first != c.first || old.last != c.last || old.excluded != c.excluded) {
            UI.confirm("更改地址范围？", message: "设备下次续租时可能需要重新连接。", accept: "更改范围", in: view.window) { [weak self] in
                self?.commit(next)
            }
            return
        }
        commit(next)
    }

    private func commit(_ next: Workspace) {
        guard !model.busy else { report("正在更新设置，请稍后重试。"); return }
        edited()
        setSaving(true)
        model.run { [self] in
            defer { setSaving(false) }
            do {
                try await model.save(next)
                onSave?()
                if presentingViewController != nil { dismiss(nil) }
                else { loadDraft() }
            } catch { report(error.localizedDescription) }
        }
    }
}

#if DEBUG
#Preview("编辑家庭网关", traits: .sizeThatFitsLayout) {
    GatewayEditor(model: .preview(.ready))
}
#endif
