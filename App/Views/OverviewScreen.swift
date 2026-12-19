import AppKit

private struct GatewayRate {
    let time: TimeInterval
    let upload: Double
    let download: Double
}

/// Counters come from the gateway. Reset the baseline when the worker restarts
/// or the overview returns after a gap instead of plotting a misleading spike.
private struct RateHistory {
    private var previous: (time: TimeInterval, upload: Int64, download: Int64)?
    private(set) var samples: [GatewayRate] = []

    mutating func update(_ traffic: HP_Traffic, live: Bool, sampleTime: TimeInterval) {
        guard live else {
            previous = nil
            samples.removeAll(keepingCapacity: true)
            return
        }
        let now = sampleTime
        let up = max(Int64(0), traffic.uploadBytes)
        let down = max(Int64(0), traffic.downloadBytes)
        if let previous {
            let interval = now - previous.time
            if interval > 4 || up < previous.upload || down < previous.download {
                samples.removeAll(keepingCapacity: true)
            } else {
                // The menu and local proxy can cause extra renders between
                // the gateway's once-per-second status deliveries.
                guard interval >= 0.8 else { return }
                if up == previous.upload && down == previous.download && interval < 1.5 { return }
                let rate = GatewayRate(time: now, upload: Double(up - previous.upload) / interval,
                                       download: Double(down - previous.download) / interval)
                samples.append(rate)
                samples.removeAll { now - $0.time > 60 }
            }
        }
        previous = (now, up, down)
    }

    #if DEBUG
    static func previewSamples() -> [GatewayRate] {
        let up: [Double] = [
            0.32, 0.41, 0.37, 0.51, 1.64, 1.18, 1.59, 0.62, 0.69, 0.71,
            0.26, 0.34, 0.38, 0.61, 0.4, 0.6, 1.93, 1.38, 1.27, 0.48,
            0.53, 0.49, 0.92, 0.85, 1.57, 1.18, 1.41, 0.51, 0.45, 0.61, 0.784
        ]
        let down: [Double] = [
            2.31, 2.4, 1.96, 2.27, 2.28, 2.74, 5.12, 4.75, 5.32, 3.32,
            3.1, 3.34, 2.71, 3.15, 5.41, 5.14, 6.69, 7.26, 5.84, 4.31,
            4.28, 3.04, 3.33, 3.04, 2.96, 3.56, 5.17, 5.74, 5.21, 4.98, 4.28
        ]
        var points: [GatewayRate] = []
        for index in up.indices {
            let sample = GatewayRate(time: Double(index) * 2, upload: up[index] * 1_000_000,
                                     download: down[index] * 1_000_000)
            points.append(sample)
        }
        return points
    }
    #endif
}

private enum RateScale {
    static let units: [String] = ["B/s", "KB/s", "MB/s", "GB/s", "TB/s", "PB/s", "EB/s"]

    static func format(_ rate: Double) -> (number: String, unit: String) {
        var value = rate
        var index = 0
        while value >= 999.5 && index < units.count - 1 {
            value /= 1000
            index += 1
        }
        let precision: String
        if index == 0 || value >= 99.95 { precision = "%.0f" }
        else if value >= 9.995 { precision = "%.1f" }
        else { precision = "%.2f" }
        return (String(format: precision, value), units[index])
    }

    static func ceiling(for peak: Double) -> Double {
        let magnitude = pow(10.0, floor(log10(max(1.0, peak))))
        let steps: [Double] = [1, 2, 3, 4, 5, 6, 8, 10]
        for step in steps where step * magnitude >= peak { return step * magnitude }
        return 10 * magnitude
    }
}

@MainActor private final class RatePlot: NSView {
    static let uploadTint = NSColor.hpPlum
    static let downloadTint = Page.overview.accent
    var samples: [GatewayRate] = [] { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let area = NSRect(x: 4, y: 22, width: bounds.width - 74, height: bounds.height - 31)
        guard area.width > 0, area.height > 0 else { return }
        var peak = 0.0
        for point in samples { peak = max(peak, point.upload, point.download) }
        let ceiling = RateScale.ceiling(for: max(4.0, peak))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let grid = NSBezierPath()
        for i in 0...4 {
            let y = area.minY + CGFloat(i) * area.height / 4
            grid.move(to: NSPoint(x: area.minX, y: y))
            grid.line(to: NSPoint(x: area.maxX, y: y))
            if !samples.isEmpty {
                let tick = ceiling * Double(i) / 4
                let value = RateScale.format(tick)
                let text = i == 0 ? "0" : value.number + " " + value.unit
                let label = NSAttributedString(string: text, attributes: attributes)
                let position = NSPoint(x: bounds.maxX - label.size().width, y: y - label.size().height / 2)
                label.draw(at: position)
            }
        }
        let ages: [String] = ["60 秒前", "45 秒前", "30 秒前", "15 秒前", "现在"]
        for (i, age) in ages.enumerated() {
            let x = area.minX + CGFloat(i) * area.width / 4
            grid.move(to: NSPoint(x: x, y: area.minY))
            grid.line(to: NSPoint(x: x, y: area.maxY))
            let label = NSAttributedString(string: age, attributes: attributes)
            let offset = min(area.maxX - label.size().width, x - label.size().width / 2)
            label.draw(at: NSPoint(x: max(0, offset), y: 0))
        }
        NSColor.labelColor.withAlphaComponent(0.13).setStroke()
        grid.lineWidth = 0.65
        grid.setLineDash([2, 3], count: 2, phase: 0)
        grid.stroke()
        guard !samples.isEmpty else { return }
        drawSeries(\.download, color: Self.downloadTint, in: area, ceiling: ceiling)
        drawSeries(\.upload, color: Self.uploadTint, in: area, ceiling: ceiling)
    }

    private func drawSeries(_ key: KeyPath<GatewayRate, Double>, color: NSColor, in area: NSRect, ceiling: Double) {
        guard let last = samples.last else { return }
        let path = NSBezierPath()
        var startX = area.minX
        for (index, sample) in samples.enumerated() {
            let age = (last.time - sample.time) / 60
            let x = area.maxX - area.width * CGFloat(age)
            let y = area.minY + area.height * CGFloat(sample[keyPath: key] / ceiling)
            let point = NSPoint(x: x, y: y)
            if index == 0 {
                startX = x
                path.move(to: point)
            } else {
                path.line(to: point)
            }
        }
        let end = path.currentPoint
        let fill = NSBezierPath()
        fill.append(path)
        fill.line(to: NSPoint(x: end.x, y: area.minY))
        fill.line(to: NSPoint(x: startX, y: area.minY))
        fill.close()
        let top = color.withAlphaComponent(0.23)
        let bottom = color.withAlphaComponent(0.015)
        NSGradient(starting: top, ending: bottom)?.draw(in: fill, angle: -90)
        path.lineWidth = 2
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: end.x - 2.5, y: end.y - 2.5, width: 5, height: 5)).fill()
    }
}

@MainActor private final class RateReading {
    let row: NSStackView
    private let number = UI.text("—", 26, .semibold, mono: true)
    private let unit = UI.text("", 12, .medium, .secondaryLabelColor)

    init(_ name: String, symbol: String, color: NSColor) {
        let icon = UI.symbol(symbol, size: 14, tint: color).fixedWidth(15)
        let title = UI.text(name, 13, .semibold, color)
        let caption = UI.row([icon, title], spacing: 3)
        let reading = UI.row([number, unit], spacing: 3)
        reading.alignment = .firstBaseline
        row = UI.row([caption, reading], spacing: 8)
        row.setContentHuggingPriority(.required, for: .horizontal)
        number.setAccessibilityLabel(name + "速率")
    }

    func display(_ rate: Double?) {
        guard let rate else {
            number.stringValue = "—"
            unit.stringValue = ""
            return
        }
        let value = RateScale.format(rate)
        number.stringValue = value.number
        unit.stringValue = value.unit
    }
}

@MainActor private final class ActivityLine {
    let row: NSStackView
    private let icon = UI.symbol("desktopcomputer", size: 17, tint: .secondaryLabelColor)
    private let title = UI.text("", 13, .medium)
    private let detail = UI.text("", 11, .regular, .secondaryLabelColor)
    private let trailing = UI.text("", 12, .medium, .secondaryLabelColor, mono: true)

    init(device: Bool) {
        let labels = UI.column([title, detail], spacing: 2)
        var views: [NSView] = []
        if device { views.append(icon.fixedWidth(24)) }
        views.append(labels)
        views.append(trailing)
        row = UI.row(views, spacing: 9)
        row.fixedHeight(34)
        trailing.alignment = .right
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        trailing.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: 0.34).isActive = true
    }

    func show(_ name: String, detail: String, result: String, symbol: String? = nil) {
        row.isHidden = false
        title.stringValue = name
        title.toolTip = name
        self.detail.stringValue = detail
        trailing.stringValue = result
        trailing.toolTip = result
        if let symbol {
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
    }
}

@MainActor private final class ActivityPanel {
    let card: Surface
    let lines: [ActivityLine]
    private let count = UI.text("", 14, .medium, .secondaryLabelColor, mono: true)
    private let empty = UI.text("", 13, .regular, .secondaryLabelColor)

    init(_ name: String, device: Bool, action: @escaping () -> Void) {
        let open = ActionButton("", symbol: "chevron.right", block: action)
        open.isBordered = false
        open.imagePosition = .imageOnly
        open.contentTintColor = .secondaryLabelColor
        open.fixedWidth(22).fixedHeight(22)
        open.setAccessibilityLabel("查看" + name)
        let heading = UI.row([UI.title(name), count, UI.spacer(), open], spacing: 7)
        lines = (0..<3).map { _ in ActivityLine(device: device) }
        let rows: [NSView] = lines.map { $0.row }
        let list = UI.column(rows, spacing: 9)
        let body = NSView()
        body.fixedHeight(120)
        body.addSubview(list)
        body.addSubview(empty)
        list.translatesAutoresizingMaskIntoConstraints = false
        empty.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            list.topAnchor.constraint(equalTo: body.topAnchor),
            empty.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: body.centerYAnchor)
        ])
        card = UI.card([heading, body], padding: 16)
    }

    func update(total: Int64?, visible: Int, placeholder: String) {
        count.stringValue = total.map { String($0) } ?? ""
        empty.stringValue = placeholder
        empty.isHidden = visible > 0
        for (index, line) in lines.enumerated() { line.row.isHidden = index >= visible }
    }
}

@MainActor final class OverviewScreen: Screen {
    private var loaded = false
    private var history = RateHistory()
    private let upload = RateReading("上传", symbol: "arrow.up", color: RatePlot.uploadTint)
    private let download = RateReading("下载", symbol: "arrow.down", color: RatePlot.downloadTint)
    private let plot = RatePlot()
    private let waiting = UI.text("", 12, .medium, .secondaryLabelColor)
    private let addresses: [NSTextField] = (0..<4).map { _ in UI.text("—", 14, .semibold, mono: true) }
    private let dhcp = UI.text("", 12, .medium)
    private let ipv6 = UI.text("", 12, .medium)
    private let issue = UI.text("", 13, .medium)
    private lazy var devices = ActivityPanel("网关设备", device: true) { [weak self] in self?.navigate(.devices) }
    private lazy var connections = ActivityPanel("活跃连接", device: false) { [weak self] in self?.navigate(.connections) }
    private lazy var warning: NSStackView = {
        let icon = UI.symbol("exclamationmark.triangle.fill", size: 14, tint: .systemOrange)
        let inspect = ActionButton("", symbol: "chevron.right") { [weak self] in self?.navigate(.logs) }
        inspect.isBordered = false
        inspect.imagePosition = .imageOnly
        inspect.setAccessibilityLabel("查看诊断")
        return UI.row([icon, issue, UI.spacer(), inspect], spacing: 8)
    }()

    override func loadView() {
        super.loadView()
        let labels: [String] = ["网口", "本机地址", "VM 网关", "主路由器"]
        var fields: [NSView] = []
        for (index, name) in labels.enumerated() {
            let caption = UI.text(name, 12, .regular, .secondaryLabelColor)
            addresses[index].setAccessibilityLabel(name)
            fields.append(UI.column([caption, addresses[index]], spacing: 4))
        }
        let summary = UI.row(fields, spacing: 10)
        summary.distribution = .fillEqually
        let services = UI.column([dhcp, ipv6], spacing: 3).fixedWidth(114)
        dhcp.alignment = .right
        ipv6.alignment = .right
        let readings = UI.row([download.row, upload.row, UI.spacer(), services], spacing: 24)
        plot.fixedHeight(142)
        plot.addSubview(waiting)
        waiting.translatesAutoresizingMaskIntoConstraints = false
        waiting.centerXAnchor.constraint(equalTo: plot.centerXAnchor).isActive = true
        waiting.centerYAnchor.constraint(equalTo: plot.centerYAnchor).isActive = true
        let chart = UI.card([readings, plot], padding: 17)
        let activity = UI.row([devices.card, connections.card], spacing: 14)
        activity.distribution = .fillEqually
        display([summary, warning, chart, activity])
        loaded = true
        render(force: true)
    }

    override func render(force: Bool) {
        guard loaded else { return }
        let state = model.status
        let config = model.running && state.hasConfig ? state.config : model.settings.wire
        let port = state.ports.first { $0.name == config.port }
        let portName = port?.displayName ?? ""
        addresses[0].stringValue = config.port.visible
        if !portName.isEmpty && portName != config.port {
            addresses[0].stringValue = "\(portName)  \(config.port)"
        }
        addresses[0].toolTip = addresses[0].stringValue
        addresses[1].stringValue = config.host.visible
        addresses[2].stringValue = config.vm.visible
        addresses[3].stringValue = config.router.visible
        let fault = model.connected ? state.fault : ""
        issue.stringValue = fault
        issue.toolTip = fault
        warning.isHidden = fault.isEmpty

        dhcp.stringValue = "DHCP  " + model.dhcpName
        let ipv6Status = !config.ipv6 ? "已关闭" : (state.ipv6Ready && model.running ? "已就绪" : "未就绪")
        ipv6.stringValue = "IPv6  " + ipv6Status
        dhcp.textColor = model.running && state.dhcpReady ? .labelColor : .secondaryLabelColor
        ipv6.textColor = model.running && state.ipv6Ready ? .labelColor : .secondaryLabelColor
        let traffic = state.traffic
        let live = model.running && state.ready && traffic.running
        history.update(traffic, live: live, sampleTime: model.sampleTime)
        var samples = history.samples
        #if DEBUG
        if model.isPreview && live { samples = RateHistory.previewSamples() }
        #endif
        plot.samples = samples
        waiting.isHidden = !samples.isEmpty
        waiting.stringValue = live ? "等待采样" : "暂无流量"
        upload.display(samples.last?.upload)
        download.display(samples.last?.download)
        showActivity(traffic, live: live)
    }

    private func showActivity(_ traffic: HP_Traffic, live: Bool) {
        guard live else {
            devices.update(total: nil, visible: 0, placeholder: "暂无接入设备")
            connections.update(total: nil, visible: 0, placeholder: "暂无活跃连接")
            return
        }
        var owners: [String: DeviceRecord] = [:]
        for device in model.devices {
            if !device.ipv4.isEmpty { owners[device.ipv4] = device }
            for ip in device.ipv6 ?? [] { owners[ip] = device }
        }
        var active: [String: Int64] = [:]
        var addresses: [String: String] = [:]
        for item in traffic.devices {
            let n = item.tcpConnections + item.udpConnections
            guard n > 0 else { continue }
            let key = owners[item.source]?.mac ?? item.source
            active[key, default: 0] += n
            if addresses[key] == nil || !item.source.contains(":") { addresses[key] = item.source }
        }
        let ordered: [String] = active.keys.sorted { a, b in
            let left = active[a] ?? 0
            let right = active[b] ?? 0
            return left == right ? a < b : left > right
        }
        devices.update(total: Int64(ordered.count), visible: ordered.count, placeholder: "暂无接入设备")
        for (i, key) in ordered.prefix(3).enumerated() {
            let ip = addresses[key] ?? ""
            let policy = model.settings.devices[key] ?? Policy()
            let name = owners[ip]?.title(policy) ?? ip
            let result = "\(active[key] ?? 0) 个连接"
            devices.lines[i].show(name, detail: ip, result: result, symbol: policy.icon)
        }
        let recent: [HP_Flow] = traffic.connections.filter { $0.active }
        let count = traffic.tcpConnections + traffic.udpConnections
        connections.update(total: count, visible: recent.count, placeholder: "暂无活跃连接")
        for (i, flow) in recent.prefix(3).enumerated() {
            let name = flow.domain.isEmpty ? flow.destination : flow.domain
            var source = flow.source
            if let device = owners[flow.source] {
                source = device.title(model.settings.devices[device.mac] ?? Policy())
            }
            let detail = source + "  " + flow.network.uppercased()
            connections.lines[i].show(name, detail: detail, result: flow.outbound.visible)
        }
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
