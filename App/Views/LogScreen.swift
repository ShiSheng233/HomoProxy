import AppKit
import UserNotifications

@MainActor final class LogScreen: Screen {
    private var last: [HP_Event] = []
    private var previousState = ""
    override func render(force: Bool) {
        let events = model.status.events
        let current = model.status
        let t = current.traffic
        let ipv6: String
        if !model.connected { ipv6 = "未确认" }
        else if !model.displayedSettings.ipv6 { ipv6 = "已关闭" }
        else if !model.running { ipv6 = model.homeRequested ? "等待恢复" : "未运行" }
        else if !current.ipv6Ready { ipv6 = "未就绪" }
        else { ipv6 = current.routerSeen ? "已发现路由器" : "等待路由器" }
        let values: [String] = [
            model.serviceName, model.dhcpName, ipv6,
            !model.running || !t.running ? "未确认" : "失败 \(t.dnsFailures) 次",
            !model.running || !t.running ? "未确认" : "失败 \(t.proxyFailures) 次",
            model.tunnel.title
        ]
        let key = values.joined() + current.fault
        guard force || events != last || key != previousState else { return }
        previousState = key
        last = events
        let notify = ActionButton("开启通知",symbol:"bell") {
            Task {
                do {
                    if try await !UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]) {
                        UI.message("请在系统设置中允许 HomoProxy 通知。")
                    }
                } catch { UI.message("无法开启通知。") }
            }
        }
        notify.isEnabled = !model.isPreview
        let guide = ActionButton("恢复原路由") {
            let alert = NSAlert()
            alert.messageText = "恢复原路由"
            alert.informativeText = "1. 停止家庭服务。Mac 已离线时可跳过。\n2. 在主路由器上恢复 DHCP，注意避开仍在使用的地址。\n3. 在设备上重新连接网络，检查网关和 DNS。\n4. Mac 恢复后，确认只有主路由器在分配地址。"
            alert.addButton(withTitle:"好")
            alert.addButton(withTitle:"拷贝指南")
            if alert.runModal() == .alertSecondButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(alert.informativeText,forType:.string)
            }
        }
        if titleActions.isEmpty { titleActions = [guide,notify] }
        let link = UI.title("故障记录")
        var rows = [NSView]()
        for e in events.prefix(80) {
            let icon = UI.symbol(e.level == "info" ? "info.circle" : "exclamationmark.triangle",tint:e.level == "info" ? .secondaryLabelColor : .systemOrange)
            let text = NSTextField(wrappingLabelWithString:e.message); text.isSelectable = true
            let time = UI.text(formatTime(e.time),12,.regular,.secondaryLabelColor)
            time.setContentCompressionResistancePriority(.required,for:.horizontal)
            if !rows.isEmpty { rows.append(UI.separator()) }
            rows.append(UI.row([icon,UI.text(e.category,12,.medium).fixedWidth(70),text,UI.spacer(),time]))
        }
        if rows.isEmpty { rows.append(UI.text("暂无记录",13,.regular,.secondaryLabelColor)) }
        let names: [String] = ["VM 网关","DHCP","IPv6","DNS（近一分钟）","代理连接（近一分钟）","本机代理"]
        let signs: [String] = ["network","number","globe","magnifyingglass","arrow.left.arrow.right","macmini"]
        var checks: [NSView] = names.indices.map { i in UI.link(signs[i], names[i], values[i]) }
        if !current.fault.isEmpty && model.connected { checks.append(UI.text(current.fault,13,.medium,.systemOrange)) }
        display([UI.card(checks),link,UI.card(rows)])
    }
}

@MainActor final class ConnectionsScreen: Screen, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let search = NSSearchField()
    private let scope = NSSegmentedControl(labels:["网关","本机"], trackingMode:.selectOne,target:nil,action:nil)
    private let table = NSTableView()
    private static let columns: [(String, CGFloat)] = [
        ("来源",110),("目标",144),("命中规则",96),("出口",75),
        ("类型",48),("下载",70),("上传",70),("状态",52)
    ]
    private var flows = [HP_Flow]()
    private lazy var details = ActionButton("连接路径",symbol:"point.topleft.down.to.point.bottomright.curvepath") { [weak self] in self?.inspect() }
    private let count = UI.text("",12,.regular,.secondaryLabelColor)
    override func loadView() {
        super.loadView()
        search.placeholderString = "搜索地址、域名或节点"
        search.delegate = self
        search.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        search.widthAnchor.constraint(lessThanOrEqualToConstant:260).isActive = true
        let width = search.widthAnchor.constraint(equalToConstant:260)
        width.priority = .defaultHigh; width.isActive = true
        scope.target = self; scope.action = #selector(changeScope); scope.selectedSegment = 0
        let box = NSScrollView()
        box.scrollerStyle = .overlay
        box.automaticallyAdjustsContentInsets = false
        box.autohidesScrollers = true
        box.drawsBackground = false
        box.hasVerticalScroller = true; box.hasHorizontalScroller = true
        for (title, width) in Self.columns {
            let c = NSTableColumn(identifier:.init(title))
            c.headerCell = FlowColumnHeader(textCell:title)
            c.title = title; c.width = width; c.minWidth = max(50,width - 24)
            table.addTableColumn(c)
        }
        table.style = .plain
        table.intercellSpacing = NSSize(width:0, height:2)
        table.headerView?.frame.size.height = 32
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = false; table.backgroundColor = .clear
        table.rowHeight = 34
        table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(inspect)
        box.wantsLayer = true
        box.layer?.cornerRadius = 8; box.layer?.cornerCurve = .continuous; box.layer?.masksToBounds = true
        box.documentView = table
        titleActions = [details]
        displayList(header:UI.row([scope,search,UI.spacer(),count]), body:Surface(content:box,padding:16))
        filter()
        if model.isPreview && !flows.isEmpty {
            table.selectRowIndexes(IndexSet(integer:0), byExtendingSelection:false)
        }
    }
    override func render(force: Bool) { filter() }
    func controlTextDidChange(_ obj: Notification) { filter() }
    func tableViewSelectionDidChange(_ notification: Notification) {
        details.isEnabled = flows.indices.contains(table.selectedRow)
    }
    @objc private func inspect() {
        let row = table.selectedRow
        guard flows.indices.contains(row) else { return }
        presentAsSheet(TracePanel(flows[row]))
    }
    @objc private func changeScope() {
        table.deselectAll(nil)
        filter()
        table.enclosingScrollView?.contentView.revealContent(x:scope.selectedSegment == 1 ? 7 : -7)
    }
    private func filter() {
        let selection = flows.indices.contains(table.selectedRow) ? flows[table.selectedRow] : nil
        let source = scope.selectedSegment == 1 ? model.localTraffic : model.status.traffic
        let q = search.stringValue.trimmed
        flows = (scope.selectedSegment == 0 && !model.running ? [] : source.connections).filter { f in
            q.isEmpty || TraceViewModel(f).searchKeys.contains { $0.localizedCaseInsensitiveContains(q) }
        }
        count.stringValue = "\(flows.count) 条"
        table.reloadData()
        if let selection, let index = flows.firstIndex(where: {
            $0.id == selection.id && $0.startedAt == selection.startedAt && $0.source == selection.source &&
            $0.destination == selection.destination && $0.trace == selection.trace
        }) {
            table.selectRowIndexes(IndexSet(integer:index), byExtendingSelection:false)
        } else { table.deselectAll(nil) }
        details.isEnabled = flows.indices.contains(table.selectedRow)
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { FlowRow() }
    func numberOfRows(in tableView: NSTableView) -> Int { flows.count }
    func tableView(_ tableView: NSTableView, viewFor tc: NSTableColumn?, row: Int) -> NSView? {
        guard flows.indices.contains(row), let tc else { return nil }
        let f = flows[row]
        let trace = TraceViewModel(f)
        let values: [String] = [f.source,f.domain.isEmpty ? f.destination : f.domain,trace.rule,trace.final,f.network.uppercased(),
                      formatBytes(f.downloadBytes),formatBytes(f.uploadBytes),f.active ? "活动" : "结束"]
        // The user can reorder columns. Their visual index is not a data key.
        guard let index = Self.columns.firstIndex(where: { $0.0 == tc.identifier.rawValue }),
              values.indices.contains(index) else { return nil }
        let cell = (tableView.makeView(withIdentifier:tc.identifier,owner:nil) as? FlowCell) ?? FlowCell()
        cell.identifier = tc.identifier
        cell.value.stringValue = values[index]
        cell.value.textColor = index == 7 ? (f.active ? .labelColor : .secondaryLabelColor) : .labelColor
        cell.toolTip = trace.summary
        return cell
    }
}

#if DEBUG
#Preview("连接", traits: .fixedLayout(width: 810, height: 670)) {
    ConnectionsScreen(.preview(.ready)) { _ in }
}
#Preview("诊断", traits: .fixedLayout(width: 810, height: 670)) {
    LogScreen(.preview(.conflict)) { _ in }
}
#endif
