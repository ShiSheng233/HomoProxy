import AppKit
import QuartzCore

// MARK: - Network path

/// Devices → VM gateway → main router → internet, drawn as one line. It is
/// still at rest. When the household service comes up because someone
/// started it, a single light travels the line once.
@MainActor private final class NetworkPath: NSView {
    struct Node {
        var symbol: String
        var title: String
        var detail: String
        var tint: NSColor
        var active: Bool
    }
    private var tiles: [IconTile] = []
    private var titles: [NSTextField] = []
    private var details: [NSTextField] = []
    private var links: [Bool] = []
    private var row: NSStackView?

    init(count: Int) {
        super.init(frame: .zero)
        var columns: [NSView] = []
        for _ in 0..<count {
            let tile = IconTile("circle", size: 36, tint: Page.overview.accent)
            let title = UI.text("", 12, .semibold)
            let detail = UI.text("", 11, .regular, .secondaryLabelColor, mono: true)
            for label in [title, detail] {
                label.alignment = .center
                label.isSelectable = false
                label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            }
            let column = NSStackView(views: [tile, title, detail])
            column.orientation = .vertical
            column.alignment = .centerX
            column.spacing = 4
            column.setCustomSpacing(8, after: tile)
            tiles.append(tile); titles.append(title); details.append(detail)
            columns.append(column)
        }
        let row = NSStackView(views: columns)
        row.orientation = .horizontal
        row.distribution = .equalCentering
        row.alignment = .top
        self.row = row
        addPinned(row)
        links = Array(repeating: false, count: max(0, count - 1))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { nil }

    func update(_ nodes: [Node], links next: [Bool]) {
        for (i, node) in nodes.enumerated() where i < tiles.count {
            tiles[i].set(node.symbol, tint: node.active ? node.tint : .secondaryLabelColor, prominent: node.active)
            titles[i].stringValue = node.title
            details[i].stringValue = node.detail
            details[i].toolTip = node.detail
        }
        if next != links { links = next; needsDisplay = true }
        setAccessibilityLabel(nodes.map { "\($0.title) \($0.detail)" }.joined(separator: "，"))
    }

    private func centers() -> [NSPoint] {
        tiles.map { tile in
            let frame = convert(tile.bounds, from: tile)
            return NSPoint(x: frame.midX, y: frame.midY)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let points = centers()
        guard points.count > 1 else { return }
        for i in 0..<(points.count - 1) {
            let start = NSPoint(x: points[i].x + 28, y: points[i].y)
            let end = NSPoint(x: points[i + 1].x - 28, y: points[i].y)
            guard end.x > start.x else { continue }
            let path = NSBezierPath()
            path.move(to: start); path.line(to: end)
            path.lineWidth = 2
            path.lineCapStyle = .round
            if links.indices.contains(i) && links[i] {
                NSGradient(starting: Page.overview.accent.withAlphaComponent(0.85), ending: Page.overview.accent.withAlphaComponent(0.45))?
                    .draw(in: NSBezierPath(roundedRect: NSRect(x: start.x, y: start.y - 1, width: end.x - start.x, height: 2), xRadius: 1, yRadius: 1), angle: 0)
                let head = NSBezierPath()
                head.move(to: NSPoint(x: end.x - 5, y: end.y + 4))
                head.line(to: end)
                head.line(to: NSPoint(x: end.x - 5, y: end.y - 4))
                head.lineWidth = 2; head.lineCapStyle = .round; head.lineJoinStyle = .round
                Page.overview.accent.withAlphaComponent(0.5).setStroke()
                head.stroke()
            } else {
                path.setLineDash([3, 5], count: 2, phase: 0)
                NSColor.tertiaryLabelColor.setStroke()
                path.stroke()
            }
        }
    }

    /// One pass of light from the first node to the last.
    func beam() {
        guard allowsInteractionMotion, !Motion.reduced, let layer = self.layer ?? { wantsLayer = true; return self.layer }() else { return }
        let points = centers()
        guard let first = points.first, let last = points.last else { return }
        let dot = CALayer()
        dot.bounds = CGRect(x: 0, y: 0, width: 10, height: 10)
        dot.cornerRadius = 5
        dot.backgroundColor = resolved(Page.overview.accent)
        dot.shadowColor = resolved(Page.overview.accent)
        dot.shadowOpacity = 0.9
        dot.shadowRadius = 6
        dot.shadowOffset = .zero
        dot.position = last
        layer.addSublayer(dot)
        let travel = Motion.basic("position.x", from: first.x + 30, to: last.x - 30, duration: 1.1, curve: Motion.Curve.inOut)
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, 1, 1, 0]
        fade.keyTimes = [0, 0.15, 0.8, 1]
        fade.duration = 1.1
        let group = CAAnimationGroup()
        group.animations = [travel, fade]
        group.duration = 1.1
        dot.position = CGPoint(x: last.x - 30, y: first.y)
        dot.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { dot.removeFromSuperlayer() }
        dot.add(group, forKey: "beam")
        CATransaction.commit()
    }
}

// MARK: - Rate plot

@MainActor private final class RatePlot: NSView {
    static let uploadTint = NSColor.hpPlum
    static let downloadTint = Page.overview.accent
    var samples: [GatewayRate] = [] { didSet { needsDisplay = true } }
    private var hoverX: CGFloat?
    private var tracking: NSTrackingArea?
    /// A dragged span, in plot x coordinates. Cleared by a plain click.
    private var span: (start: CGFloat, end: CGFloat)?
    private var dragging = false

    private var area: NSRect { NSRect(x: 4, y: 22, width: bounds.width - 74, height: bounds.height - 31) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        hoverX = area.contains(NSPoint(x: x, y: area.midY)) && !samples.isEmpty ? x : nil
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        hoverX = nil
        needsDisplay = true
    }
    private func clamped(_ event: NSEvent) -> CGFloat {
        min(area.maxX, max(area.minX, convert(event.locationInWindow, from: nil).x))
    }
    override func mouseDown(with event: NSEvent) {
        guard !samples.isEmpty else { return }
        let x = clamped(event)
        span = (x, x)
        dragging = true
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard dragging, let start = span?.start else { return }
        span = (start, clamped(event))
        hoverX = nil
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        dragging = false
        // A click without a drag clears the span.
        if let span, abs(span.end - span.start) < 4 { self.span = nil }
        needsDisplay = true
    }

    private func point(_ sample: GatewayRate, _ key: KeyPath<GatewayRate, Double>, last: GatewayRate, ceiling: Double) -> NSPoint {
        let age = (last.time - sample.time) / 60
        return NSPoint(x: area.maxX - area.width * CGFloat(age), y: area.minY + area.height * CGFloat(sample[keyPath: key] / ceiling))
    }

    override func draw(_ dirtyRect: NSRect) {
        let area = self.area
        guard area.width > 0, area.height > 0 else { return }
        var peak = 0.0
        for point in samples { peak = max(peak, point.upload, point.download) }
        let ceiling = RateScale.ceiling(for: max(4.0, peak))
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        let grid = NSBezierPath()
        for i in 0...4 {
            let y = area.minY + CGFloat(i) * area.height / 4
            grid.move(to: NSPoint(x: area.minX, y: y))
            grid.line(to: NSPoint(x: area.maxX, y: y))
            if !samples.isEmpty {
                let value = RateScale.format(ceiling * Double(i) / 4)
                let label = NSAttributedString(string: i == 0 ? "0" : value.number + " " + value.unit, attributes: attributes)
                label.draw(at: NSPoint(x: bounds.maxX - label.size().width, y: y - label.size().height / 2))
            }
        }
        let ages: [String] = ["60 秒前", "45 秒前", "30 秒前", "15 秒前", "现在"]
        for (i, age) in ages.enumerated() {
            let x = area.minX + CGFloat(i) * area.width / 4
            let label = NSAttributedString(string: age, attributes: attributes)
            let offset = min(area.maxX - label.size().width, x - label.size().width / 2)
            label.draw(at: NSPoint(x: max(0, offset), y: 0))
        }
        NSColor.labelColor.withAlphaComponent(0.08).setStroke()
        grid.lineWidth = 0.6
        grid.stroke()
        guard let last = samples.last else { return }
        drawSeries(\.download, color: Self.downloadTint, last: last, ceiling: ceiling)
        drawSeries(\.upload, color: Self.uploadTint, last: last, ceiling: ceiling)
        if let span, abs(span.end - span.start) >= 4 { drawSpan(span) }
        else if let hoverX { drawReadout(at: hoverX, last: last, ceiling: ceiling) }
    }

    /// Monotone cubic interpolation keeps the curve smooth without dipping
    /// below zero or overshooting a peak.
    private func smooth(_ points: [NSPoint]) -> NSBezierPath {
        let path = NSBezierPath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else { points.dropFirst().forEach { path.line(to: $0) }; return path }
        let n = points.count
        var slopes = [CGFloat](repeating: 0, count: n)
        var deltas = [CGFloat](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let dx = points[i + 1].x - points[i].x
            deltas[i] = dx == 0 ? 0 : (points[i + 1].y - points[i].y) / dx
        }
        slopes[0] = deltas[0]; slopes[n - 1] = deltas[n - 2]
        for i in 1..<(n - 1) { slopes[i] = deltas[i - 1] * deltas[i] <= 0 ? 0 : (deltas[i - 1] + deltas[i]) / 2 }
        for i in 0..<(n - 1) where deltas[i] != 0 {
            let a = slopes[i] / deltas[i], b = slopes[i + 1] / deltas[i]
            let s = a * a + b * b
            if s > 9 { let t = 3 / sqrt(s); slopes[i] = t * a * deltas[i]; slopes[i + 1] = t * b * deltas[i] }
        }
        for i in 0..<(n - 1) {
            let dx = (points[i + 1].x - points[i].x) / 3
            path.curve(to: points[i + 1], controlPoint1: NSPoint(x: points[i].x + dx, y: points[i].y + slopes[i] * dx),
                       controlPoint2: NSPoint(x: points[i + 1].x - dx, y: points[i + 1].y - slopes[i + 1] * dx))
        }
        return path
    }

    private func drawSeries(_ key: KeyPath<GatewayRate, Double>, color: NSColor, last: GatewayRate, ceiling: Double) {
        let points = samples.map { point($0, key, last: last, ceiling: ceiling) }
        guard let start = points.first, let end = points.last else { return }
        let path = smooth(points)
        let fill = path.copy() as! NSBezierPath
        fill.line(to: NSPoint(x: end.x, y: area.minY))
        fill.line(to: NSPoint(x: start.x, y: area.minY))
        fill.close()
        NSGradient(starting: color.withAlphaComponent(0.24), ending: color.withAlphaComponent(0.0))?.draw(in: fill, angle: -90)
        path.lineWidth = 2
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
        color.withAlphaComponent(0.22).setFill()
        NSBezierPath(ovalIn: NSRect(x: end.x - 5, y: end.y - 5, width: 10, height: 10)).fill()
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: end.x - 2.5, y: end.y - 2.5, width: 5, height: 5)).fill()
    }

    /// Peak and average over the dragged span, in the same bubble as the
    /// hover readout.
    private func drawSpan(_ span: (start: CGFloat, end: CGFloat)) {
        let low = min(span.start, span.end), high = max(span.start, span.end)
        let band = NSRect(x: low, y: area.minY, width: high - low, height: area.height)
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: band, xRadius: 4, yRadius: 4).fill()
        let from = Double((low - area.minX) / area.width), to = Double((high - area.minX) / area.width)
        guard let stats = RateHistory(samples: samples).stats(in: from...to) else { return }
        func rate(_ value: Double) -> String { let f = RateScale.format(value); return f.number + " " + f.unit }
        let strong: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let weak: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]
        let text = NSMutableAttributedString()
        text.append(NSAttributedString(string: "峰值\n", attributes: weak))
        text.append(NSAttributedString(string: "↓ \(rate(stats.peakDownload))   ↑ \(rate(stats.peakUpload))\n", attributes: strong))
        text.append(NSAttributedString(string: "平均\n", attributes: weak))
        text.append(NSAttributedString(string: "↓ \(rate(stats.averageDownload))   ↑ \(rate(stats.averageUpload))", attributes: strong))
        let size = text.boundingRect(with: NSSize(width: 260, height: 120), options: .usesLineFragmentOrigin).size
        var box = NSRect(x: high + 10, y: area.maxY - size.height - 14, width: size.width + 16, height: size.height + 12)
        if box.maxX > area.maxX { box.origin.x = max(area.minX, low - 10 - box.width) }
        let bubble = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
        bubble.fill()
        NSColor.labelColor.withAlphaComponent(0.1).setStroke()
        bubble.lineWidth = 0.5
        bubble.stroke()
        text.draw(with: box.insetBy(dx: 8, dy: 6), options: .usesLineFragmentOrigin)
    }

    private func drawReadout(at x: CGFloat, last: GatewayRate, ceiling: Double) {
        let nearest = samples.min { abs(point($0, \.download, last: last, ceiling: ceiling).x - x) < abs(point($1, \.download, last: last, ceiling: ceiling).x - x) }
        guard let sample = nearest else { return }
        let down = point(sample, \.download, last: last, ceiling: ceiling)
        let up = point(sample, \.upload, last: last, ceiling: ceiling)
        let line = NSBezierPath()
        line.move(to: NSPoint(x: down.x, y: area.minY)); line.line(to: NSPoint(x: down.x, y: area.maxY))
        line.lineWidth = 1
        NSColor.labelColor.withAlphaComponent(0.18).setStroke()
        line.stroke()
        for (p, color) in [(down, Self.downloadTint), (up, Self.uploadTint)] {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)).fill()
            color.setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7))
            ring.lineWidth = 2
            ring.stroke()
        }
        let age = Int((last.time - sample.time).rounded())
        let d = RateScale.format(sample.download), u = RateScale.format(sample.upload)
        let text = NSMutableAttributedString()
        let strong: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor]
        let weak: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]
        text.append(NSAttributedString(string: age == 0 ? "现在\n" : "\(age) 秒前\n", attributes: weak))
        text.append(NSAttributedString(string: "↓ \(d.number) \(d.unit)\n", attributes: strong))
        text.append(NSAttributedString(string: "↑ \(u.number) \(u.unit)", attributes: strong))
        let size = text.boundingRect(with: NSSize(width: 200, height: 100), options: .usesLineFragmentOrigin).size
        var box = NSRect(x: down.x + 10, y: area.maxY - size.height - 14, width: size.width + 16, height: size.height + 12)
        if box.maxX > area.maxX { box.origin.x = down.x - 10 - box.width }
        let bubble = NSBezierPath(roundedRect: box, xRadius: 8, yRadius: 8)
        NSColor.windowBackgroundColor.withAlphaComponent(0.92).setFill()
        bubble.fill()
        NSColor.labelColor.withAlphaComponent(0.1).setStroke()
        bubble.lineWidth = 0.5
        bubble.stroke()
        text.draw(with: box.insetBy(dx: 8, dy: 6), options: .usesLineFragmentOrigin)
    }
}

// MARK: - Readings and activity

@MainActor private final class RateReading {
    let row: NSStackView
    private let number = UI.text("—", 28, .semibold, mono: true)
    private let unit = UI.text("", 12, .medium, .secondaryLabelColor)

    init(_ name: String, symbol: String, color: NSColor) {
        let icon = UI.symbol(symbol, size: 11, tint: color).fixedWidth(13)
        let title = UI.text(name, 12, .semibold, color)
        title.isSelectable = false
        title.setContentCompressionResistancePriority(.required, for: .horizontal)
        let caption = UI.row([icon, title], spacing: 3)
        let reading = UI.row([number, unit], spacing: 3)
        reading.alignment = .firstBaseline
        number.setContentCompressionResistancePriority(.required, for: .horizontal)
        unit.setContentCompressionResistancePriority(.required, for: .horizontal)
        row = UI.column([caption, reading], spacing: 1, fill: false)
        row.setHuggingPriority(.required, for: .horizontal)
        number.setAccessibilityLabel(name + "速率")
    }

    func display(_ rate: Double?) {
        guard let rate else { number.stringValue = "—"; unit.stringValue = ""; return }
        let value = RateScale.format(rate)
        number.stringValue = value.number
        unit.stringValue = value.unit
    }
}

@MainActor private final class ActivityLine {
    let row: NSStackView
    private let tile = IconTile("desktopcomputer", size: 28, tint: Page.devices.accent, prominent: false)
    private let title = UI.text("", 13, .medium)
    private let detail = UI.text("", 11, .regular, .secondaryLabelColor)
    private let trailing: Pill
    private let tint: NSColor

    init(device: Bool) {
        tint = device ? Page.devices.accent : Page.connections.accent
        trailing = Pill("", tint: tint, size: 11)
        title.isSelectable = false
        detail.isSelectable = false
        let labels = UI.column([title, detail], spacing: 2)
        labels.setHuggingPriority(.defaultLow, for: .horizontal)
        var views: [NSView] = []
        if device { views.append(tile) }
        views.append(labels)
        views.append(trailing)
        row = UI.row(views, spacing: 10)
        row.fixedHeight(34)
        trailing.widthAnchor.constraint(lessThanOrEqualTo: row.widthAnchor, multiplier: 0.38).isActive = true
    }

    func show(_ line: OverviewViewModel.ActivityLine) {
        row.isHidden = false
        title.stringValue = line.title
        title.toolTip = line.title
        detail.stringValue = line.detail
        trailing.set(line.trailing, tint: tint)
        if let symbol = line.symbol { tile.set(symbol, tint: Page.devices.accent, prominent: false) }
    }
}

@MainActor private final class ActivityPanel {
    let card: Surface
    let lines: [ActivityLine]
    private let count = UI.text("", 13, .semibold, .secondaryLabelColor, mono: true)
    private let empty: EmptyState

    init(_ name: String, symbol: String, tint: NSColor, device: Bool, action: @escaping () -> Void) {
        let chevron = UI.symbol("chevron.right", size: 11, tint: .tertiaryLabelColor)
        let heading = UI.heading(symbol, name, tint: tint, trailing: [count, chevron])
        lines = (0..<3).map { _ in ActivityLine(device: device) }
        let list = UI.column(lines.map { $0.row }, spacing: 8)
        empty = EmptyState(symbol: device ? "laptopcomputer.and.iphone" : "point.3.connected.trianglepath.dotted",
                           title: device ? "暂无接入设备" : "暂无活跃连接")
        empty.isHidden = true
        let body = NSView()
        body.fixedHeight(118)
        body.addSubview(list)
        body.addSubview(empty)
        list.translatesAutoresizingMaskIntoConstraints = false
        empty.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            list.topAnchor.constraint(equalTo: body.topAnchor),
            empty.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            empty.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            empty.topAnchor.constraint(equalTo: body.topAnchor),
            empty.bottomAnchor.constraint(equalTo: body.bottomAnchor)
        ])
        card = UI.card([heading, body], padding: Inset.card)
        card.onPress = action
        card.setAccessibilityLabel("查看" + name)
    }

    func update(total: Int64?, lines items: [OverviewViewModel.ActivityLine], placeholder: String) {
        count.stringValue = total.map { String($0) } ?? ""
        empty.show(items.isEmpty)
        for (index, line) in lines.enumerated() {
            if items.indices.contains(index) { line.show(items[index]) } else { line.row.isHidden = true }
        }
    }
}

// MARK: - Screen

@MainActor final class OverviewScreen: Screen {
    private var loaded = false
    private var history = RateHistory()
    private let upload = RateReading("上传", symbol: "arrow.up", color: RatePlot.uploadTint)
    private let download = RateReading("下载", symbol: "arrow.down", color: RatePlot.downloadTint)
    private let plot = RatePlot()
    private let waiting = UI.text("", 12, .medium, .secondaryLabelColor)
    private let path = NetworkPath(count: 4)
    private let dhcp = Pill("", tint: .secondaryLabelColor)
    private let ipv6 = Pill("", tint: .secondaryLabelColor)
    private let issue = UI.text("", 13, .medium)
    private var wasRunning: Bool?
    private let ranking = TrafficRanking()
    private lazy var devices = ActivityPanel("网关设备", symbol: Page.devices.icon, tint: Page.devices.accent, device: true) { [weak self] in self?.navigate(.devices) }
    private lazy var connections = ActivityPanel("活跃连接", symbol: Page.connections.icon, tint: Page.connections.accent, device: false) { [weak self] in self?.navigate(.connections) }
    private lazy var warning: Surface = {
        let icon = IconTile("exclamationmark.triangle.fill", size: 26, tint: .systemOrange)
        let inspect = ActionButton("查看诊断") { [weak self] in self?.navigate(.logs) }
        issue.lineBreakMode = .byTruncatingTail
        let card = UI.card([UI.row([icon, issue, UI.spacer(), inspect], spacing: 10)], padding: 12)
        return card
    }()

    override func loadView() {
        super.loadView()
        let hero = UI.card([path], padding: 16)
        let status = UI.row([dhcp, ipv6], spacing: 6)
        let readings = UI.row([download.row, upload.row, UI.spacer(), status], spacing: 28)
        readings.alignment = .top
        plot.fixedHeight(140)
        plot.addSubview(waiting)
        waiting.translatesAutoresizingMaskIntoConstraints = false
        waiting.centerXAnchor.constraint(equalTo: plot.centerXAnchor).isActive = true
        waiting.centerYAnchor.constraint(equalTo: plot.centerYAnchor).isActive = true
        let chart = UI.card([readings, plot], padding: 18)
        let activity = UI.row([devices.card, connections.card], spacing: 16)
        activity.distribution = .fillEqually
        ranking.onOpen = { [weak self] dimension, share in
            guard let self else { return }
            switch dimension {
            case .outbound: ConnectionsScreen.pending = .outbound(share.name)
            case .host: ConnectionsScreen.pending = .query(share.name)
            case .device: self.navigate(.devices); return
            }
            self.navigate(.connections)
        }
        display([warning, hero, chart, ranking, activity])
        loaded = true
        render(force: true)
    }

    override func render(force: Bool) {
        guard loaded else { return }
        let state = model.status
        let config = model.displayedSettings
        let running = model.running && state.ready
        let port = state.ports.first { $0.name == config.port }
        let portName = port?.displayName ?? ""
        let deviceCount = model.devices.filter { (model.settings.devices[$0.mac] ?? Policy()).managed }.count
        path.update([
            .init(symbol: Page.devices.icon, title: "已接管设备", detail: running ? "\(deviceCount) 台" : "—", tint: Page.devices.accent, active: running),
            .init(symbol: "cube.transparent", title: "VM 网关", detail: config.vm.visible, tint: Page.overview.accent, active: running),
            .init(symbol: "wifi.router", title: "主路由器", detail: config.router.visible, tint: Page.gateway.accent, active: model.connected),
            .init(symbol: "globe", title: "互联网", detail: portName.isEmpty ? config.port.visible : portName, tint: Page.rules.accent,
                  active: running && state.traffic.running)
        ], links: [running, running, running && state.traffic.running])
        if let wasRunning, !wasRunning, running { path.beam() }
        wasRunning = running

        let fault = model.connected ? state.fault : ""
        if issue.stringValue != fault { issue.stringValue = fault; issue.toolTip = fault }
        if warning.isHidden != fault.isEmpty {
            warning.isHidden = fault.isEmpty
            if !fault.isEmpty { warning.revealContent(y: 8) }
        }
        dhcp.set("DHCP " + model.dhcpName, tint: running && state.dhcpReady ? .hpActive : .secondaryLabelColor)
        let ipv6Status = !config.ipv6 ? "已关闭" : (state.ipv6Ready && model.running ? "已就绪" : "未就绪")
        ipv6.set("IPv6 " + ipv6Status, tint: model.running && state.ipv6Ready ? .hpActive : .secondaryLabelColor)

        let traffic = state.traffic
        let live = running && traffic.running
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
        let activity = OverviewViewModel.activity(devices: model.devices, policies: model.settings.devices, traffic: traffic, live: live)
        devices.update(total: activity.deviceTotal, lines: activity.devices, placeholder: "暂无接入设备")
        connections.update(total: activity.connectionTotal, lines: activity.connections, placeholder: "暂无活跃连接")
        ranking.update(live ? model.insights : .empty)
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
