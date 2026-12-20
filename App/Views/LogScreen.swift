import AppKit
import UserNotifications

/// Health at a glance, the current fault if any, then the event history.
@MainActor final class LogScreen: Screen, NSSearchFieldDelegate {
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
        buildIfNeeded()

        let names: [String] = ["VM 网关","DHCP","IPv6","DNS","代理连接","本机代理"]
        let notes: [String] = ["","","","近一分钟","近一分钟",""]
        let signs: [String] = ["cube.transparent","number","globe","magnifyingglass","arrow.left.arrow.right","laptopcomputer"]
        var tiles: [NSView] = names.indices.map { tile(signs[$0], names[$0], note: notes[$0], value: values[$0], health: healths[$0]) }
        for old in grid.arrangedSubviews { old.removeFromSuperview() }
        while !tiles.isEmpty {
            let row = UI.row(Array(tiles.prefix(3)), spacing: 12)
            row.distribution = .fillEqually
            grid.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true
            tiles.removeFirst(min(3, tiles.count))
        }
        faultText.stringValue = fault
        faultCard.isHidden = fault.isEmpty
        logs.update(events: events)
        showLog()
    }

    // MARK: Log

    private var logs = LogViewModel()
    private var built = false
    private let grid = UI.column([], spacing: 12)
    private let faultText = NSTextField(wrappingLabelWithString: "")
    private lazy var faultCard: Surface = {
        let icon = IconTile("exclamationmark.triangle.fill", size: 26, tint: .systemOrange)
        faultText.font = .systemFont(ofSize: 13, weight: .medium)
        return UI.card([UI.row([icon, faultText], spacing: 10)], padding: 12)
    }()
    private let level = NSSegmentedControl(labels: ["全部", "警告", "错误"], trackingMode: .selectOne, target: nil, action: nil)
    private let query = NSSearchField()
    private let rows = UI.column([], spacing: 4)
    private var shownEntries: [LogViewModel.Entry]?

    override var searchField: NSSearchField? { query }

    /// Built once, so filters and search keep focus while events arrive.
    private func buildIfNeeded() {
        guard !built else { return }
        built = true
        level.controlSize = .small
        level.selectedSegment = 0
        level.target = self
        level.action = #selector(changeLevel)
        level.setAccessibilityLabel("记录级别")
        query.placeholderString = "搜索记录"
        query.controlSize = .small
        query.delegate = self
        query.fixedWidth(180)
        query.setAccessibilityLabel("搜索记录")
        let heading = UI.text("故障记录", 13, .semibold, .secondaryLabelColor)
        heading.isSelectable = false
        let header = UI.row([heading, UI.spacer(), query, level], spacing: 8)
        display([faultCard, grid, header, UI.card([rows], padding: 14)])
    }

    @objc private func changeLevel() {
        logs.levelFilter = LogViewModel.Level(rawValue: level.selectedSegment) ?? .all
        showLog()
        rows.revealContent(y: 3)
    }

    func controlTextDidChange(_ obj: Notification) {
        logs.query = query.stringValue.trimmed
        showLog()
    }

    private func showLog() {
        for item in LogViewModel.Level.allCases {
            let count = logs.levelCounts[item] ?? 0
            let name = ["全部", "警告", "错误"][item.rawValue]
            level.setLabel(count > 0 && item != .all ? "\(name) \(count)" : name, forSegment: item.rawValue)
        }
        guard logs.entries != shownEntries else { return }
        shownEntries = logs.entries
        for old in rows.arrangedSubviews { old.removeFromSuperview() }
        var views = [NSView]()
        for e in logs.entries.prefix(80) {
            let warning = e.level != "info"
            let icon = UI.symbol(warning ? "exclamationmark.triangle.fill" : "info.circle", size: 13,
                                 tint: warning ? .systemOrange : .tertiaryLabelColor).fixedWidth(18)
            let category = Pill(e.category, tint: warning ? .systemOrange : .secondaryLabelColor, size: 10.5)
            let text = NSTextField(wrappingLabelWithString: e.message); text.isSelectable = true
            text.font = .systemFont(ofSize: 13)
            var items: [NSView] = [icon, category, text, UI.spacer()]
            // Repeats fold into one line with a count and the span of time.
            if e.repeats > 1 {
                let count = Pill("×\(e.repeats)", tint: warning ? .systemOrange : .secondaryLabelColor, size: 10.5, strength: 0.08)
                count.toolTip = "重复 \(e.repeats) 次"
                items.append(count)
            }
            let stamp = e.repeats > 1 && e.lastTime != e.time ? formatTime(e.time) + " – " + formatTime(e.lastTime) : formatTime(e.lastTime)
            let time = UI.text(stamp, 11, .regular, .tertiaryLabelColor, mono: true)
            time.setContentCompressionResistancePriority(.required, for: .horizontal)
            items.append(time)
            if !views.isEmpty { views.append(UI.hairline()) }
            let line = UI.row(items, spacing: 10)
            line.heightAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
            views.append(line)
        }
        if views.isEmpty {
            let filtered = !logs.query.isEmpty || logs.levelFilter != .all
            let empty = EmptyState(symbol: filtered ? "magnifyingglass" : "checkmark.seal", title: filtered ? "没有匹配的记录" : "暂无记录")
            empty.fixedHeight(150)
            views.append(empty)
        }
        for view in views {
            rows.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
    }

    private func tile(_ symbol: String, _ name: String, note: String, value: String, health: Health) -> NSView {
        let tint: NSColor = health == .warning ? .systemOrange : Page.logs.accent
        let icon = IconTile(symbol, size: 30, tint: health == .idle ? .secondaryLabelColor : tint, prominent: health != .idle)
        let title = UI.text(name, 12, .medium, .secondaryLabelColor)
        let reading = UI.text(value, 14, .semibold, health == .warning ? .systemOrange : health == .idle ? .secondaryLabelColor : .labelColor)
        reading.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let labels = UI.column([title, reading], spacing: 2)
        let card = UI.card([UI.row([icon, labels], spacing: 10)], padding: 12)
        card.setAccessibilityElement(true)
        card.setAccessibilityLabel("\(name)，\(note.isEmpty ? "" : note)\(value)")
        card.toolTip = note.isEmpty ? nil : note + value
        return card
    }
}

#if DEBUG
#Preview("诊断", traits: .fixedLayout(width: 810, height: 670)) {
    LogScreen(.preview(.conflict)) { _ in }
}
#endif
