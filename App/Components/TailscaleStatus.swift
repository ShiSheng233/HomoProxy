import AppKit

/// A status update can change peer paths without disturbing an expanded
/// network check, the disclosure button, or the reader's current page.
@MainActor final class TailscaleStatus: NSView {
    private let stack = UI.column([], spacing: 12)
    private var panels: [TailnetPanel] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        addPinned(stack)
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    func update(_ networks: [HP_TailscaleNetwork]) {
        if panels.map(\.endpointTag) != networks.map(\.tag) {
            var prior = panels
            for child in stack.arrangedSubviews { child.removeFromSuperview() }
            panels = networks.map { network in
                let panel: TailnetPanel
                if let index = prior.firstIndex(where: { $0.endpointTag == network.tag }) {
                    panel = prior.remove(at: index)
                } else {
                    panel = TailnetPanel(tag: network.tag)
                }
                stack.addArrangedSubview(panel)
                panel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                return panel
            }
            isHidden = panels.isEmpty
        }
        for (panel, network) in zip(panels, networks) { panel.update(network) }
    }

    #if DEBUG
    func expandFirstForPreview() {
        panels.first?.setExpanded(true, animated: false)
        layoutSubtreeIfNeeded()
    }
    #endif
}

/// One Tailscale endpoint. Collapsed, it is a single line: who this Mac is
/// on the tailnet and whether it is connected. Expanded, the figures come
/// first, then the network check and DERP regions beside the peers, then
/// the remaining facts, each in its own titled group.
@MainActor private final class TailnetPanel: NSView {
    let endpointTag: String
    private var data: HP_TailscaleNetwork?
    private var shown: TailnetViewModel?
    private let heading = UI.text("", 14, .semibold)
    private let subtitle = UI.text("", 12, .regular, .secondaryLabelColor)
    private let status = Pill()
    private lazy var toggle = ActionButton("", symbol: "chevron.down", role: .icon) { [weak self] in
        guard let self else { return }
        self.setExpanded(!self.expanded, animated: true)
    }
    private let details = UI.column([], spacing: 14)
    private let metrics = UI.row([], spacing: 8)
    private let check = GroupSection("网络检查")
    private let regions = GroupSection("DERP 地区")
    private let peers = GroupSection("对端")
    private let facts = GroupSection("网络信息")
    private var expanded = false
    private var peerPage = 0
    private var regionPage = 0
    private let peerPageSize = 6
    private let regionPageSize = 5

    init(tag: String) {
        self.endpointTag = tag
        super.init(frame: .zero)
        heading.isSelectable = false
        let labels = UI.column([heading, subtitle], spacing: 3)
        labels.setHuggingPriority(.defaultLow, for: .horizontal)
        toggle.setAccessibilityLabel("展开 Tailscale " + tag)
        toggle.toolTip = "详情"
        let top = UI.row([IconTile("network", size: 30, tint: Page.profile.accent), labels, status, toggle], spacing: 10)
        metrics.distribution = .fillEqually
        let left = UI.column([check, regions], spacing: 14)
        let columns = UI.row([left, peers], spacing: 14)
        columns.alignment = .top
        columns.distribution = .fillEqually
        for view in [metrics, columns, facts] as [NSView] {
            details.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true
        }
        details.isHidden = true
        let stack = UI.column([top, details], spacing: 14)
        addPinned(UI.card([stack], padding: 14))
    }
    required init?(coder: NSCoder) { nil }

    private static func color(_ tone: TailnetViewModel.Tone) -> NSColor {
        switch tone {
        case .good: .hpActive
        case .warning: .systemOrange
        case .accent: Page.profile.accent
        case .muted: .secondaryLabelColor
        case .normal: .labelColor
        }
    }

    func update(_ network: HP_TailscaleNetwork) {
        guard network != data else { return }
        data = network
        let model = TailnetViewModel(network)
        heading.stringValue = model.title
        heading.toolTip = endpointTag.isEmpty ? "Tailscale" : "Tailscale  " + endpointTag
        status.set(model.state, tint: Self.color(model.stateTone))
        subtitle.isHidden = model.subtitle.isEmpty
        if subtitle.stringValue != model.subtitle { subtitle.stringValue = model.subtitle; subtitle.toolTip = model.subtitle }
        if expanded { refresh(model) }
        shown = model
    }

    func setExpanded(_ value: Bool, animated: Bool) {
        guard expanded != value, let data else { return }
        expanded = value
        if animated { toggle.crossfadeNextChange() }
        toggle.image = NSImage(systemSymbolName: value ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        toggle.toolTip = value ? "收起" : "详情"
        toggle.setAccessibilityLabel((value ? "收起" : "展开") + " Tailscale " + endpointTag)
        if value { shown = nil; refresh(TailnetViewModel(data)) }
        details.isHidden = !value
        if animated {
            layoutSubtreeIfNeeded()
            if value { details.revealSequence(details.arrangedSubviews.filter { !$0.isHidden }, y: 6, step: 0.04) }
            else { toggle.pop(from: 0.9) }
        }
    }

    // Live updates rebuild only the groups whose data changed, without motion.
    private func refresh(_ model: TailnetViewModel) {
        let old = shown
        if old?.metrics != model.metrics || old?.facts != model.facts { displayMetrics(model) }
        if old?.checks != model.checks || old?.nat != model.nat || old?.checkedAt != model.checkedAt { displayCheck(model) }
        if old?.regions != model.regions { displayRegions(model) }
        if old?.peers != model.peers || old?.totalPeers != model.totalPeers { displayPeers(model) }
        if old?.facts != model.facts { displayFacts(model) }
        shown = model
    }

    private func displayMetrics(_ model: TailnetViewModel) {
        for old in metrics.arrangedSubviews { old.removeFromSuperview() }
        // The peer count already heads its group; the network name earns
        // the slot instead of a group of its own.
        var figures = model.metrics.filter { $0.title != "对端" }
        if let network = model.facts.first(where: { $0.label == "网络" }) {
            figures.insert(.init(title: "网络", value: network.value, detail: nil, tone: .normal), at: 0)
        }
        for metric in figures {
            let tile = MetricTile()
            tile.set(metric.title, metric.value, detail: metric.detail, tint: Self.color(metric.tone))
            metrics.addArrangedSubview(tile)
        }
        metrics.isHidden = figures.isEmpty
    }

    private func displayCheck(_ model: TailnetViewModel) {
        guard !model.checks.isEmpty else {
            check.isHidden = true
            return
        }
        check.isHidden = false
        let stamp = UI.text(model.checkedAt ?? "", 11, .regular, .tertiaryLabelColor)
        stamp.isSelectable = false
        check.setTrailing([stamp])
        var items: [NSView] = []
        for item in model.checks {
            let mark = UI.symbol(item.ok ? "checkmark.circle.fill" : "xmark.circle", size: 12,
                                 tint: item.ok ? .hpActive : .tertiaryLabelColor)
            let name = UI.text(item.name, 12, .medium, item.ok ? .labelColor : .secondaryLabelColor)
            name.isSelectable = false
            let pair = UI.row([mark, name], spacing: 4)
            pair.setAccessibilityElement(true)
            pair.setAccessibilityLabel(item.name + (item.ok ? " 可用" : " 未测通"))
            items.append(pair)
        }
        var rows: [NSView] = [UI.row(items + [UI.spacer()], spacing: 14)]
        if let nat = model.nat {
            let label = UI.text("NAT", 12, .regular, .secondaryLabelColor)
            let value = UI.text(nat.replacingOccurrences(of: "NAT ", with: ""), 12, .medium)
            label.isSelectable = false
            rows.append(UI.row([label, UI.spacer(), value]))
        }
        check.setRows(rows)
    }

    private func pager(page: Int, pages: Int, label: String, move: @escaping (Int) -> Void) -> [NSView] {
        guard pages > 1 else { return [] }
        func arrow(_ step: Int) -> NSButton {
            let button = ActionButton("", symbol: step < 0 ? "chevron.left" : "chevron.right", role: .icon) { move(step) }
            button.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
            button.isEnabled = (0..<pages).contains(page + step)
            button.setAccessibilityLabel((step < 0 ? "上一页" : "下一页") + label)
            return button
        }
        let count = UI.text("\(page + 1) / \(pages)", 11, .regular, .secondaryLabelColor, mono: true)
        count.isSelectable = false
        return [arrow(-1), count, arrow(1)]
    }

    private func displayRegions(_ model: TailnetViewModel) {
        let all = model.regions
        guard !all.isEmpty else {
            regions.isHidden = true
            return
        }
        regions.isHidden = false
        let pages = (all.count + regionPageSize - 1) / regionPageSize
        regionPage = min(regionPage, pages - 1)
        regions.setTitle("DERP 地区  \(all.count)")
        regions.setTrailing(pager(page: regionPage, pages: pages, label: "DERP 地区") { [weak self] step in
            guard let self, let data = self.data else { return }
            self.regionPage += step
            self.displayRegions(TailnetViewModel(data))
            self.regions.revealContent(x: step > 0 ? 5 : -5)
        })
        let rows = all.dropFirst(regionPage * regionPageSize).prefix(regionPageSize).map { region -> NSView in
            let tint: NSColor = region.preferred ? Page.profile.accent : .labelColor
            let code = UI.text(region.code.isEmpty ? "—" : region.code, 12, .semibold, tint, mono: true)
            let name = UI.text(region.name, 12, .regular, .secondaryLabelColor)
            name.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            var items: [NSView] = [code.fixedWidth(38), name]
            if region.preferred { items.append(Pill("首选", tint: Page.profile.accent, size: 10)) }
            let bar = MeterBar(width: 56)
            bar.fraction = CGFloat(region.fraction)
            bar.tint = region.preferred ? Page.profile.accent : NSColor.labelColor.wash(0.32, dark: 0.4)
            let latency = UI.text(region.latency, 12, .medium, tint, mono: true)
            latency.alignment = .right
            items += [UI.spacer(), bar, latency.fixedWidth(62)]
            let row = UI.row(items, spacing: 8)
            row.toolTip = "IPv4  \(region.v4)\nIPv6  \(region.v6)"
            row.setAccessibilityElement(true)
            row.setAccessibilityLabel("\(region.code) \(region.name)，延迟 \(region.latency)\(region.preferred ? "，首选" : "")")
            return row
        }
        regions.setRows(Array(rows))
    }

    private func displayPeers(_ model: TailnetViewModel) {
        let title = model.totalPeers > 0 ? "对端  \(model.onlinePeers) / \(model.totalPeers) 在线" : "对端"
        peers.setTitle(title)
        guard !model.peers.isEmpty else {
            peers.setTrailing([])
            let empty = UI.text("暂无对端信息", 12, .regular, .secondaryLabelColor)
            peers.setRows([empty])
            return
        }
        let pages = (model.peers.count + peerPageSize - 1) / peerPageSize
        peerPage = min(peerPage, pages - 1)
        peers.setTrailing(pager(page: peerPage, pages: pages, label: "对端") { [weak self] step in
            guard let self, let data = self.data else { return }
            self.peerPage += step
            self.displayPeers(TailnetViewModel(data))
            self.peers.revealContent(x: step > 0 ? 5 : -5)
        })
        let rows = model.peers.dropFirst(peerPage * peerPageSize).prefix(peerPageSize).map { peer -> NSView in
            let dot = UI.symbol("circle.fill", size: 7, tint: peer.online ? .hpActive : .quaternaryLabelColor)
            let name = UI.text(peer.name, 13, .medium, peer.online ? .labelColor : .secondaryLabelColor)
            name.toolTip = peer.name
            let info = [peer.detail, peer.lastSeen ?? ""].filter { !$0.isEmpty }.joined(separator: "    ")
            let detail = UI.text(info, 11, .regular, .secondaryLabelColor)
            detail.toolTip = info
            detail.isHidden = info.isEmpty
            let summary = UI.column([name, detail], spacing: 2)
            summary.setHuggingPriority(.init(1), for: .horizontal)
            var items: [NSView] = [dot.fixedWidth(10), summary]
            if peer.exitNode { items.append(Pill("出口节点", tint: .secondaryLabelColor, size: 10)) }
            if let path = peer.path {
                let badge = Pill(path, tint: Self.color(peer.pathTone), size: 10.5)
                badge.toolTip = path
                items.append(badge)
            } else {
                items.append(Pill(peer.state, tint: .tertiaryLabelColor, size: 10.5, strength: 0.08))
            }
            let row = UI.row(items, spacing: 8)
            row.setAccessibilityElement(true)
            row.setAccessibilityLabel([peer.name, peer.state, peer.path ?? ""].filter { !$0.isEmpty }.joined(separator: "，"))
            return row
        }
        peers.setRows(Array(rows))
    }

    private func displayFacts(_ model: TailnetViewModel) {
        // The address already leads the figures above.
        let shown = model.facts.filter { $0.label != "网络" && ($0.label != "本机地址" || model.metrics.first?.title != "本机地址") }
        guard !shown.isEmpty else { facts.isHidden = true; return }
        facts.isHidden = false
        let rows = shown.map { fact -> NSView in
            let label = UI.text(fact.label, 12, .regular, .secondaryLabelColor)
            label.isSelectable = false
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            let value = UI.text(fact.value, 12, .medium, mono: fact.value.first?.isNumber == true)
            value.alignment = .right
            value.maximumNumberOfLines = 0
            value.toolTip = fact.value
            return UI.row([label, UI.spacer(), value], spacing: 12)
        }
        facts.setRows(rows)
    }
}
