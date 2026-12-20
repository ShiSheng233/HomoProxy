import AppKit
import UserNotifications

/// Health at a glance, the current fault if any, then the event history.
@MainActor final class LogScreen: Screen {
    private enum Health { case good, warning, idle }
    private var last: [HP_Event] = []
    private var previousState = ""
    private lazy var notify = ActionButton("开启通知",symbol:"bell") {
        Task {
            do {
                if try await !UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]) {
                    UI.message("请在系统设置中允许 HomoProxy 通知。", warning: true)
                } else {
                    UI.done("已开启通知")
                }
            } catch { UI.message("无法开启通知。", warning: true) }
        }
    }
    private lazy var guide = ActionButton("恢复原路由", symbol: "lifepreserver") { [weak self] in self?.showGuide() }

    private func showGuide() {
        let alert = NSAlert()
        alert.messageText = "恢复原路由"
        alert.informativeText = "1. 停止家庭服务。Mac 已离线时可跳过。\n2. 在主路由器上恢复 DHCP，注意避开仍在使用的地址。\n3. 在设备上重新连接网络，检查网关和 DNS。\n4. Mac 恢复后，确认只有主路由器在分配地址。"
        alert.icon = NSImage(systemSymbolName: "lifepreserver", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 40, weight: .regular).applying(.init(paletteColors: [Page.logs.accent])))
        alert.addButton(withTitle:"好")
        alert.addButton(withTitle:"拷贝指南")
        let text = alert.informativeText
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertSecondButtonReturn { UI.copy(text, label: "恢复指南") }
        }
        if let window = view.window, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    override func render(force: Bool) {
        let events = model.status.events
        let current = model.status
        let t = current.traffic
        let ipv6: String
        var ipv6Health = Health.idle
        if !model.connected { ipv6 = "未确认" }
        else if !model.displayedSettings.ipv6 { ipv6 = "已关闭" }
        else if !model.running { ipv6 = model.homeRequested ? "等待恢复" : "未运行" }
        else if !current.ipv6Ready { ipv6 = "未就绪"; ipv6Health = .warning }
        else { ipv6 = current.routerSeen ? "已发现路由器" : "等待路由器"; ipv6Health = current.routerSeen ? .good : .idle }
        let measured = model.running && t.running
        let values: [String] = [
            model.serviceName, model.dhcpName, ipv6,
            !measured ? "未确认" : "失败 \(t.dnsFailures) 次",
            !measured ? "未确认" : "失败 \(t.proxyFailures) 次",
            model.tunnel.title
        ]
        let fault = model.connected ? current.fault : ""
        let healths: [Health] = [
            !fault.isEmpty ? .warning : model.running && current.ready ? .good : .idle,
            model.running && current.dhcpReady ? .good : (model.running && !current.dhcpEnabled ? .warning : .idle),
            ipv6Health,
            !measured ? .idle : t.dnsFailures > 0 ? .warning : .good,
            !measured ? .idle : t.proxyFailures > 0 ? .warning : .good,
            model.tunnel.connected ? .good : .idle
        ]
        let key = values.joined() + current.fault + "\(healths)"
        guard force || events != last || key != previousState else { return }
        previousState = key
        last = events
        notify.isEnabled = !model.isPreview
        if titleActions.isEmpty { titleActions = [guide,notify] }

        let names: [String] = ["VM 网关","DHCP","IPv6","DNS","代理连接","本机代理"]
        let notes: [String] = ["","","","近一分钟","近一分钟",""]
        let signs: [String] = ["cube.transparent","number","globe","magnifyingglass","arrow.left.arrow.right","laptopcomputer"]
        var tiles: [NSView] = names.indices.map { tile(signs[$0], names[$0], note: notes[$0], value: values[$0], health: healths[$0]) }
        var grid: [NSView] = []
        while !tiles.isEmpty {
            let row = UI.row(Array(tiles.prefix(3)), spacing: 12)
            row.distribution = .fillEqually
            grid.append(row)
            tiles.removeFirst(min(3, tiles.count))
        }
        var sections: [NSView] = []
        if !fault.isEmpty {
            let icon = IconTile("exclamationmark.triangle.fill", size: 26, tint: .systemOrange)
            let text = NSTextField(wrappingLabelWithString: fault)
            text.font = .systemFont(ofSize: 13, weight: .medium)
            sections.append(UI.card([UI.row([icon, text], spacing: 10)], padding: 12))
        }
        sections.append(UI.column(grid, spacing: 12))
        let heading = UI.text("故障记录", 13, .semibold, .secondaryLabelColor)
        heading.isSelectable = false
        sections.append(heading)
        var rows = [NSView]()
        for e in events.prefix(80) {
            let warning = e.level != "info"
            let icon = UI.symbol(warning ? "exclamationmark.triangle.fill" : "info.circle", size: 13,
                                 tint: warning ? .systemOrange : .tertiaryLabelColor).fixedWidth(18)
            let category = Pill(e.category, tint: warning ? .systemOrange : .secondaryLabelColor, size: 10.5)
            let text = NSTextField(wrappingLabelWithString:e.message); text.isSelectable = true
            text.font = .systemFont(ofSize: 13)
            let time = UI.text(formatTime(e.time),11,.regular,.tertiaryLabelColor, mono: true)
            time.setContentCompressionResistancePriority(.required,for:.horizontal)
            if !rows.isEmpty { rows.append(UI.hairline()) }
            let line = UI.row([icon, category, text, UI.spacer(), time], spacing: 10)
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
            rows.append(line)
        }
        if rows.isEmpty {
            let empty = EmptyState(symbol: "checkmark.seal", title: "暂无记录")
            empty.fixedHeight(150)
            rows.append(empty)
        }
        sections.append(UI.card([UI.column(rows, spacing: 4)], padding: 14))
        display(sections)
    }

    private func tile(_ symbol: String, _ name: String, note: String, value: String, health: Health) -> NSView {
        let tint: NSColor = health == .warning ? .systemOrange : Page.logs.accent
        let icon = IconTile(symbol, size: 30, tint: health == .idle ? .secondaryLabelColor : tint, prominent: health != .idle)
        let title = UI.text(name, 12, .medium, .secondaryLabelColor)
        let caption = note.isEmpty ? title : UI.row([title, UI.text(note, 10.5, .regular, .tertiaryLabelColor)], spacing: 5)
        let reading = UI.text(value, 14, .semibold, health == .warning ? .systemOrange : health == .idle ? .secondaryLabelColor : .labelColor)
        reading.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let labels = UI.column([caption, reading], spacing: 2)
        let card = UI.card([UI.row([icon, labels], spacing: 10)], padding: 12)
        card.setAccessibilityElement(true)
        card.setAccessibilityLabel("\(name)，\(value)")
        return card
    }
}

#if DEBUG
#Preview("诊断", traits: .fixedLayout(width: 810, height: 670)) {
    LogScreen(.preview(.conflict)) { _ in }
}
#endif
