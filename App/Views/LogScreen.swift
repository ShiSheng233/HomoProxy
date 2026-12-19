import AppKit
import UserNotifications

@MainActor final class LogScreen: Screen {
    private var last: [HP_Event] = []
    private var previousState = ""
    override func render(force: Bool) {
        let events = model.status.events
        let current = model.status
        let t = current.traffic
        let values: [String] = [
            model.serviceName, model.dhcpName,
            !model.running ? "未确认" : !current.ipv6Ready ? "未就绪" : current.routerSeen ? "已发现路由器" : "等待路由器",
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
        let link = UI.row([UI.title("故障记录"),UI.spacer(),guide,notify])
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
    private var flows = [HP_Flow]()
    private lazy var details = ActionButton("连接路径",symbol:"point.topleft.down.to.point.bottomright.curvepath") { [weak self] in self?.inspect() }
    private let count = UI.text("",12,.regular,.secondaryLabelColor)
    override func loadView() {
        super.loadView()
        search.placeholderString = "搜索地址、域名或节点"
        search.delegate = self
        scope.target = self; scope.action = #selector(filter); scope.selectedSegment = 0
        let box = NSScrollView()
        box.hasVerticalScroller = true; box.hasHorizontalScroller = true
        let columns: [(String, CGFloat)] = [("来源",114.0),("目标",164),("命中规则",94),("出口",94),("类型",50),("下载",86),("上传",86),("状态",55)]
        for (title, width) in columns {
            let c = NSTableColumn(identifier:.init(title))
            c.title = title; c.width = width; c.minWidth = 52
            table.addTableColumn(c)
        }
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 25
        table.delegate = self; table.dataSource = self
        table.target = self; table.doubleAction = #selector(inspect)
        box.documentView = table
        display([UI.row([scope,search,count,details]),box.fixedHeight(432)])
        filter()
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
    @objc private func filter() {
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
    func numberOfRows(in tableView: NSTableView) -> Int { flows.count }
    func tableView(_ tableView: NSTableView, viewFor tc: NSTableColumn?, row: Int) -> NSView? {
        guard flows.indices.contains(row), let tc else { return nil }
        let f = flows[row]
        let trace = TraceViewModel(f)
        let values: [String] = [f.source,f.domain.isEmpty ? f.destination : f.domain,trace.rule,trace.final,f.network.uppercased(),
                      formatBytes(f.downloadBytes),formatBytes(f.uploadBytes),f.active ? "活动" : "结束"]
        let v = UI.text(values[tableView.column(withIdentifier:tc.identifier)],12)
        v.toolTip = trace.summary
        return v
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
