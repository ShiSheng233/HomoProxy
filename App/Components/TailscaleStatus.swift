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

@MainActor private final class TailnetPanel: NSView {
    let endpointTag: String
    private var data: HP_TailscaleNetwork?
    private let subtitle = UI.text("", 12, .regular, .secondaryLabelColor)
    private let status = Pill()
    private lazy var toggle = ActionButton("详情", symbol: "chevron.down") { [weak self] in
        guard let self else { return }
        self.setExpanded(!self.expanded, animated: true)
    }
    private let details = UI.column([], spacing: 10)
    private let facts = UI.column([], spacing: 6)
    private let check = UI.column([], spacing: 7)
    private let peers = UI.column([], spacing: 7)
    private var expanded = false
    private var peerPage = 0
    private var regionPage = 0
    private let peerPageSize = 5
    private let regionPageSize = 4

    init(tag: String) {
        self.endpointTag = tag
        super.init(frame: .zero)
        let title = tag.isEmpty ? "Tailscale" : "Tailscale  " + tag
        let heading = UI.text(title, 14, .semibold)
        heading.isSelectable = false
        heading.toolTip = title
        toggle.setAccessibilityLabel("展开" + title)
        let labels = UI.column([heading, subtitle], spacing: 4)
        labels.setHuggingPriority(.defaultLow, for: .horizontal)
        let top = UI.row([IconTile("network", size: 30, tint: Page.profile.accent), labels, status, toggle], spacing: 10)
        replace(details, with: [UI.hairline(), facts, check, peers])
        details.isHidden = true
        addPinned(UI.card([top, details], padding: 14))
    }
    required init?(coder: NSCoder) { nil }

    func update(_ network: HP_TailscaleNetwork) {
        guard network != data else { return }
        let previous = data
        data = network
        let running = network.state == "Running"
        status.set(PolicyViewModel.tailscaleState(network.state),
                   tint: running ? .hpActive : network.state == "NeedsLogin" ? .systemOrange : .secondaryLabelColor)
        let preferred = PolicyViewModel.preferredDERP(network).map { "首选 DERP  " + $0 } ?? ""
        let identity = [network.hostname, network.addresses.first ?? "", preferred].filter { !$0.isEmpty }
        subtitle.isHidden = identity.isEmpty
        let text = identity.joined(separator: "    ")
        if subtitle.stringValue != text { subtitle.stringValue = text; subtitle.toolTip = text }
        if expanded { refresh(network, previous: previous) }
    }

    func setExpanded(_ value: Bool, animated: Bool) {
        guard expanded != value, let data else { return }
        expanded = value
        if animated { toggle.crossfadeNextChange() }
        toggle.title = value ? "收起" : "详情"
        toggle.setAccessibilityLabel((value ? "收起" : "展开") + " Tailscale " + endpointTag)
        toggle.image = NSImage(systemSymbolName: value ? "chevron.up" : "chevron.down", accessibilityDescription: nil)
        if value { refresh(data, previous: nil) }
        details.isHidden = !value
        if animated {
            layoutSubtreeIfNeeded()
            if value { details.revealContent(y: 6) }
            else { toggle.pop(from: 0.96) }
        }
    }

    private func replace(_ section: NSStackView, with children: [NSView]) {
        for old in section.arrangedSubviews { old.removeFromSuperview() }
        for child in children {
            section.addArrangedSubview(child)
            child.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        }
        section.isHidden = children.isEmpty
    }

    // No transition for live updates. Compare each section independently.
    private func refresh(_ network: HP_TailscaleNetwork, previous: HP_TailscaleNetwork?) {
        if previous?.network != network.network || previous?.hostname != network.hostname ||
            previous?.addresses != network.addresses || previous?.exitNode != network.exitNode ||
            previous?.advertiseExitNode != network.advertiseExitNode || previous?.advertisedRoutes != network.advertisedRoutes {
            var fields: [(String, NSView)] = []
            func field(_ name: String, _ text: String) {
                guard !text.isEmpty else { return }
                let value = UI.text(text, 12, .medium)
                value.toolTip = text
                fields.append((name, value))
            }
            field("网络", network.network)
            for (index, address) in network.addresses.enumerated() {
                field(index == 0 ? "本机地址" : "", address)
            }
            field("使用的出口节点", network.exitNode)
            if network.advertiseExitNode { field("本机提供出口", "已发布") }
            field("已发布网段", network.advertisedRoutes.joined(separator: "、"))
            replace(facts, with: fields.isEmpty ? [] : [UI.grouped(fields, rowHeight: 22)])
        }
        if previous?.report != network.report || previous?.hasReport != network.hasReport ||
            previous?.homeDerp != network.homeDerp || previous?.state != network.state {
            displayReport(network)
        }
        if previous?.peers != network.peers || previous?.totalPeers != network.totalPeers || previous?.state != network.state {
            displayPeers(network)
        }
    }

    private func pager(_ title: String, page: Int, pages: Int, move: @escaping (Int) -> Void) -> NSView {
        var header: [NSView] = [UI.text(title, 13, .semibold), UI.spacer()]
        if pages > 1 {
            func arrow(_ step: Int) -> NSButton {
                let icon = step < 0 ? "chevron.left" : "chevron.right"
                let button = ActionButton("", symbol: icon, role: .icon) { move(step) }
                button.isEnabled = (0..<pages).contains(page + step)
                button.setAccessibilityLabel((step < 0 ? "上一页" : "下一页") + title)
                return button
            }
            header += [arrow(-1), UI.text("\(page + 1) / \(pages)", 12, .regular, .secondaryLabelColor), arrow(1)]
        }
        return UI.row(header)
    }

    private func displayReport(_ network: HP_TailscaleNetwork) {
        guard network.state == "Running", network.hasReport, network.report.checkedAt > 0 else {
            replace(check, with: [])
            return
        }
        let report = network.report
        func result(_ name: String, _ success: Bool) -> Pill {
            Pill(name + (success ? " 可用" : " 未测通"), tint: success ? .hpActive : .secondaryLabelColor)
        }
        let stamp = UI.text("最近检查  " + formatTime(report.checkedAt), 12, .medium, .secondaryLabelColor)
        stamp.toolTip = stamp.stringValue
        var rows: [NSView] = [UI.hairline(), UI.row([stamp, UI.spacer(), result("UDP", report.udp),
                                                   result("IPv4", report.ipv4), result("IPv6", report.ipv6)], spacing: 6)]
        if report.hasMappingVaries {
            rows.append(UI.text(report.mappingVaries ? "NAT 映射随目标变化" : "NAT 映射一致",
                                11, .regular, .secondaryLabelColor))
        }
        let count = report.regions.count
        if count > 0 {
            let pages = (count + regionPageSize - 1) / regionPageSize
            regionPage = min(regionPage, pages - 1)
            rows.append(pager("DERP 地区  \(count)", page: regionPage, pages: pages) { [weak self] step in
                guard let self, let data = self.data else { return }
                self.regionPage += step
                self.displayReport(data)
                self.check.revealContent(x: step > 0 ? 5 : -5)
            })
            rows.append(regionRow(nil, preferred: false))
            for region in report.regions.dropFirst(regionPage * regionPageSize).prefix(regionPageSize) {
                let preferred = !network.homeDerp.isEmpty && network.homeDerp.uppercased() == region.code.uppercased()
                rows.append(regionRow(region, preferred: preferred))
            }
        }
        replace(check, with: rows)
    }

    private func regionRow(_ region: HP_DerpRegion?, preferred: Bool) -> NSView {
        let name: String
        let numbers: [String]
        if let region {
            let code = region.code.uppercased()
            let label = [code, region.name].filter { !$0.isEmpty }.joined(separator: "  ")
            name = label.isEmpty ? "#\(region.id)" : label
            numbers = [region.latencyUs, region.v4Us, region.v6Us].map { PolicyViewModel.latency($0) ?? "—" }
        } else {
            name = "地区"
            numbers = ["延迟", "IPv4", "IPv6"]
        }
        let color: NSColor = preferred ? Page.profile.accent : region == nil ? .secondaryLabelColor : .labelColor
        let size: CGFloat = region == nil ? 11 : 12
        let label = UI.text(preferred ? name + "（首选）" : name, size, preferred ? .semibold : .regular, color)
        label.toolTip = label.stringValue
        var items: [NSView] = [label, UI.spacer()]
        for number in numbers {
            let value = UI.text(number, size, .medium, color, mono: region != nil)
            value.alignment = .right
            items.append(value.fixedWidth(80))
        }
        return UI.row(items, spacing: 6)
    }

    private func displayPeers(_ network: HP_TailscaleNetwork) {
        guard !network.peers.isEmpty else {
            replace(peers, with: [UI.text("暂无对端信息", 12, .regular, .secondaryLabelColor)])
            return
        }
        let total = max(Int(network.totalPeers), network.peers.count)
        let pages = (network.peers.count + peerPageSize - 1) / peerPageSize
        peerPage = min(peerPage, pages - 1)
        let title = total == network.peers.count ? "对端  \(total)" : "可见对端  \(network.peers.count) / \(total)"
        var rows: [NSView] = [UI.hairline(), pager(title, page: peerPage, pages: pages) { [weak self] step in
            guard let self, let data = self.data else { return }
            self.peerPage += step
            self.displayPeers(data)
            self.peers.revealContent(x: step > 0 ? 5 : -5)
        }]
        for peer in network.peers.dropFirst(peerPage * peerPageSize).prefix(peerPageSize) {
            rows.append(UI.hairline())
            rows.append(peerRow(peer, running: network.state == "Running"))
        }
        replace(peers, with: rows)
    }

    private func peerRow(_ peer: HP_TailscalePeer, running: Bool) -> NSView {
        let name = peer.name.isEmpty ? (peer.addresses.first ?? "名称未知") : peer.name
        let identity = UI.text(name + (peer.exitNode ? "（出口节点）" : ""), 13, .medium)
        identity.toolTip = identity.stringValue
        let addresses = peer.name.isEmpty ? Array(peer.addresses.dropFirst()) : peer.addresses
        let seen = running && !peer.online && peer.lastSeen > 0 ? "上次在线 " + formatTime(peer.lastSeen) : ""
        let text = ([peer.os] + addresses + [seen]).filter { !$0.isEmpty }.joined(separator: "    ")
        let info = UI.text(text, 11, .regular, .secondaryLabelColor)
        info.toolTip = text
        info.isHidden = text.isEmpty
        let summary = UI.column([identity, info], spacing: 3)
        summary.setHuggingPriority(.defaultLow, for: .horizontal)
        let state = UI.text(!running ? "状态未知" : peer.online ? "在线" : "离线", 12, .medium,
                            running && peer.online ? .hpActive : .secondaryLabelColor)
        state.isSelectable = false
        state.setContentCompressionResistancePriority(.required, for: .horizontal)
        state.alignment = .right
        var columns: [NSView] = [summary, state.fixedWidth(54)]
        // Reserve the same trailing column for a direct connection, a
        // region badge, and a sleeping device with no observed path.
        let pathSlot = UI.row([UI.spacer()], spacing: 0)
        if let path = PolicyViewModel.peerPath(peer, connected: running) {
            let badge = Pill(path, tint: peer.active && !peer.path.isEmpty ? Page.profile.accent : .secondaryLabelColor)
            badge.toolTip = path
            pathSlot.addArrangedSubview(badge)
        }
        columns.append(pathSlot.fixedWidth(132))
        return UI.row(columns, spacing: 12)
    }
}
