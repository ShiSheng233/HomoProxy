import AppKit

/// Clean continuous line, with no invented history when the service is idle.
@MainActor private final class HistoryView: NSView {
    private var values: [(Double, Double)] = []
    private var point: (Date, Int64, Int64)?
    func update(_ traffic: HP_Traffic, live: Bool) {
        guard live else { point = nil; values = []; needsDisplay = true; return }
        let now = Date()
        if let last = point {
            let delta = now.timeIntervalSince(last.0)
            guard delta > 0.65 else { return }
            values.append((Double(max(0,traffic.downloadBytes - last.1))/delta, Double(max(0,traffic.uploadBytes - last.2))/delta))
            values = Array(values.suffix(60))
        }
        point = (now, traffic.downloadBytes, traffic.uploadBytes)
        needsDisplay = true
    }
    #if DEBUG
    func populatePreview() {
        values = (0..<60).map { n in
            let x = Double(n)
            let download = 18 + 26 * abs(sin(x / 5)) + (n % 9 == 0 ? 23 : 0)
            let upload = 6 + 5 * abs(cos(x / 4))
            return (download * 1024, upload * 1024)
        }
        needsDisplay = true
    }
    #endif
    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 1, dy: 4)
        NSColor.separatorColor.withAlphaComponent(0.55).setStroke()
        for y in 0...3 {
            let path = NSBezierPath()
            let level = rect.minY + CGFloat(y) * rect.height / 3
            path.move(to: NSPoint(x: rect.minX, y: level))
            path.line(to: NSPoint(x: rect.maxX, y: level))
            path.lineWidth = 0.5
            path.stroke()
        }
        guard values.count > 1 else { return }
        let maximum = max(1024, values.map { max($0.0, $0.1) }.max() ?? 0)
        for (series,color) in [(values.map(\.0),NSColor.systemTeal),(values.map(\.1),NSColor.systemIndigo)] {
            let path = NSBezierPath()
            for (n, number) in series.enumerated() {
                let point = NSPoint(x: rect.maxX - CGFloat(series.count - n - 1) * rect.width / 59,
                                    y: rect.minY + CGFloat(number/maximum) * rect.height)
                if n == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            color.setStroke()
            path.lineJoinStyle = .round; path.lineWidth = 1.9; path.stroke()
            let last = path.currentPoint
            path.line(to: NSPoint(x: last.x,y:rect.minY))
            path.line(to: NSPoint(x: rect.maxX - CGFloat(series.count - 1)*rect.width/59,y:rect.minY))
            path.close()
            NSGradient(starting: color.withAlphaComponent(0.14), ending: color.withAlphaComponent(0))?.draw(in: path, angle: -90)
        }
    }
}

@MainActor final class OverviewScreen: Screen {
    private let status = UI.text("", 18, .semibold)
    private let badge = UI.symbol("network", size: 22)
    private let graph = HistoryView()
    private let empty = UI.text("暂无流量", 12, .medium, .secondaryLabelColor)
    private let numbers = (0..<3).map { _ in UI.text("—", 22, .semibold, mono: true) }
    private let addresses = (0..<3).map { _ in UI.text("—", 14, .medium, mono: true) }
    private let serviceStates = (0..<4).map { _ in UI.text("",13,.medium,.secondaryLabelColor) }
    private lazy var local = ActionButton("") { NSApp.manager?.toggleTunnel() }
    private lazy var setup = ActionButton("设置网关", symbol: "slider.horizontal.3") { [weak self] in self?.navigate(.gateway) }
    private let issue = UI.text("", 13, .medium, .systemOrange)
    override func loadView() {
        super.loadView()
        let identity = UI.row([badge, status, UI.spacer(), setup])
        let labels: [String] = ["Mac mini","VM 网关","主路由器"]
        let nodes = UI.row(labels.enumerated().map { i, label in
            let icon = UI.symbol(["macmini","point.3.connected.trianglepath.dotted","wifi.router"][i], size: 20)
            return UI.column([UI.row([icon,UI.text(label,12,.medium,.secondaryLabelColor)]),addresses[i]],spacing:7,fill:false)
        })
        nodes.distribution = .fillEqually
        let titles: [String] = ["下载","上传","连接"]
        let stats = UI.row(titles.enumerated().map { i, name in
            let tint = [NSColor.systemTeal,.systemIndigo,.secondaryLabelColor][i]
            let icon = UI.symbol(["arrow.down","arrow.up","arrow.left.arrow.right"][i],size:12,tint:tint)
            return UI.column([UI.row([icon,UI.text(name,12,.medium,.secondaryLabelColor)],spacing:5),numbers[i]],spacing:6,fill:false)
        })
        stats.distribution = .fillEqually
        graph.fixedHeight(88).addSubview(empty)
        empty.translatesAutoresizingMaskIntoConstraints = false
        empty.centerXAnchor.constraint(equalTo:graph.centerXAnchor).isActive = true
        empty.centerYAnchor.constraint(equalTo:graph.centerYAnchor).isActive = true
        let summary = UI.card([identity, nodes, issue])
        let activity = UI.card([UI.row([UI.title("网关流量"), UI.spacer(),ActionButton("查看连接") { [weak self] in self?.navigate(.connections) }]), stats, graph])
        let keys: [String] = ["家庭设备","DHCP","IPv6","Mac 本机代理"]
        let links = keys.enumerated().map { i, key -> NSView in
            let symbol = ["laptopcomputer.and.iphone","rectangle.connected.to.line.below","globe","lock.shield"][i]
            var items: [NSView] = [UI.symbol(symbol).fixedWidth(22),UI.text(key),UI.spacer(),serviceStates[i]]
            if i == 3 { items.append(local) }
            return UI.row(items)
        }
        display([summary,activity,UI.card(links)])
    }
    override func render(force: Bool) {
        let s = model.status, t = s.traffic, cfg = s.running && s.hasConfig ? s.config : model.settings.wire
        status.stringValue = model.menu.summary
        badge.contentTintColor = model.connected && s.ready ? .systemGreen : .secondaryLabelColor
        issue.stringValue = s.fault
        issue.isHidden = s.fault.isEmpty
        issue.toolTip = s.fault
        for (index,ip) in [cfg.host,cfg.vm,cfg.router].enumerated() { addresses[index].stringValue = ip.visible }
        let live = model.running && s.ready && t.running
        for (i,value) in [formatBytes(t.downloadBytes),formatBytes(t.uploadBytes),String(t.tcpConnections + t.udpConnections)].enumerated() {
            numbers[i].stringValue = live ? value : "—"
        }
        graph.update(t, live: live)
        #if DEBUG
        if live && model.isPreview { graph.populatePreview() }
        #endif
        empty.isHidden = live && (t.downloadBytes > 0 || t.uploadBytes > 0)
        let statuses: [String] = ["已选择 \(model.devices.filter { model.settings.devices[$0.mac]?.managed == true }.count) / \(model.devices.count)",
                        model.dhcpName,!cfg.ipv6 ? "已关闭" : s.ipv6Ready && model.running ? "已就绪" : "未就绪",model.tunnel.title]
        for (i,value) in statuses.enumerated() { serviceStates[i].stringValue = value }
        local.title = model.tunnel.connected ? "停止" : "启动"
        local.isEnabled = !model.busy && !model.isPreview
    }
}

#if DEBUG
#Preview("概览", traits: .fixedLayout(width: 810, height: 670)) {
    OverviewScreen(.preview(.ready)) { _ in }
}
#Preview("地址冲突", traits: .fixedLayout(width: 810, height: 670)) {
    OverviewScreen(.preview(.conflict)) { _ in }
}
#Preview("网关已停止", traits: .fixedLayout(width: 810, height: 670)) {
    OverviewScreen(.preview(.inactive)) { _ in }
}
#endif
