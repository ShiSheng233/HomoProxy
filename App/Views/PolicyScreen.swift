import AppKit
import QuartzCore

/// Browsing and switching are primary. The original sing-box document is
/// edited separately, so opening this screen never reveals account details.
@MainActor final class PolicyScreen: Screen, NSSearchFieldDelegate {
    private let search = NSSearchField()
    private let body = UI.column([],spacing:16)
    private let tailscale = TailscaleStatus()
    private var folded = Set<String>()
    private var searchFolded = Set<String>()
    private var pages = [String:Int]()
    private var searchPages = [String:Int]()
    private var sections = [String:PolicyDisclosure]()
    private var order = [String]()
    private var standalone: NSView?
    private var standaloneNodes = [PolicyViewModel.Node]()
    private var standaloneColumns = 0
    private var standalonePage = 0
    private var moving = Set<String>()
    private var animation: Task<Void,Never>?
    private var observation: DisclosureObservation?
    private var projection: PolicyViewModel?
    private var original = ""
    private var active: PolicyViewModel.Source = .saved
    private var picks = [String:String]()
    private var shownSelection = [String:String]()
    private var columns = 3
    private var loaded = false
    private weak var profileEditor: ProfileScreen?
    private lazy var editor = ActionButton("编辑配置", symbol:"slider.horizontal.3") { [weak self] in self?.edit() }
    private lazy var login = ActionButton("登录 Tailscale", symbol: "arrow.up.right.square") { [weak self] in self?.authorize() }
    private lazy var collapse = ActionButton("",symbol:"rectangle.compress.vertical") { [weak self] in self?.foldAll() }
    private lazy var restore = ActionButton("",symbol:"arrow.counterclockwise") { [weak self] in self?.showDefaults() }
    private lazy var speed = ActionButton("测速", symbol: "bolt") { [weak self] in self?.test([]) }
    private lazy var dns = ActionButton("DNS", symbol: "server.rack") { [weak self] in self?.editDNS() }
    private var latencyKey = ""
    private var restorable: [String] = []
    /// Tiles on screen, so live connection counts update without a rebuild.
    private var liveTiles: [(tag: String, tile: PolicyTile)] = []
    private var load: [String: Int] = [:]
    private var searching: Bool { !search.stringValue.trimmed.isEmpty }
    private var collapsed: Set<String> {
        get { searching ? searchFolded : folded }
        set { if searching { searchFolded = newValue } else { folded = newValue } }
    }

    override var searchField: NSSearchField? { search }

    override func loadView() {
        super.loadView()
        search.placeholderString = "搜索策略组或节点"
        search.delegate = self
        search.setAccessibilityLabel("搜索策略组或节点")
        search.fixedWidth(226)
        titleActions = [dns, editor]
        speed.toolTip = "测试全部节点延迟"
        collapse.imagePosition = .imageOnly
        collapse.toolTip = "展开或折叠全部策略组"
        collapse.setAccessibilityLabel("展开或折叠全部策略组")
        restore.toolTip = "恢复策略组默认值"
        restore.setAccessibilityLabel("恢复策略组默认值")
        login.isHidden = true
        display([UI.row([search,UI.spacer(),login,speed,restore,collapse]),tailscale,body])
        loaded = true
        render(force:true)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = scroll.contentView.bounds.width
        guard loaded, width > 0 else { return }
        let target = width >= 948 ? 4 : width >= 679 ? 3 : 2
        if columns != target {
            columns = target
            rebuild()
        }
    }

    override func render(force: Bool) {
        guard loaded else { return }
        // A presented sheet is not MainWindow's current page. It needs busy
        // and configuration changes even when the policy cards did not change.
        profileEditor?.render(force: force)
        tailscale.update(model.tailscaleNetworks)
        login.isHidden = PolicyViewModel.loginHost(model.tailscaleLoginURL, preview: model.isPreview) == nil
        login.isEnabled = !model.busy && !login.isHidden
        let source = model.policySource
        restore.isEnabled = !model.busy
        updateLatency()
        let nextLoad = model.running ? model.insights.nodeLoad : [:]
        if nextLoad != load {
            load = nextLoad
            for entry in liveTiles { entry.tile.setLoad(load[entry.tag] ?? 0) }
        }
        guard force || original != model.workspace.profile || active != source || picks != model.settings.selections else { return }
        original = model.workspace.profile
        active = source; picks = model.settings.selections
        projection = PolicyViewModel(profile:original,source:source,selections:picks)
        folded.formIntersection((projection?.groups ?? []).map(\.tag))
        rebuild()
    }

    override func viewWillDisappear() {
        finishMotion()
        super.viewWillDisappear()
    }

    func controlTextDidChange(_ obj:Notification) {
        finishMotion()
        searchFolded.removeAll()
        searchPages.removeAll()
        rebuild()
    }

    private func foldAll() {
        setFolded(order, to: !Set(order).isSubset(of: collapsed))
    }

    private func updateCollapseButton() {
        let expand = !order.isEmpty && Set(order).isSubset(of: collapsed)
        let title = expand ? "展开全部策略组" : "收起全部策略组"
        collapse.image = NSImage(systemSymbolName: expand ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                                 accessibilityDescription: title)
        collapse.toolTip = title
        collapse.setAccessibilityLabel(title)
        collapse.isEnabled = !order.isEmpty
    }

    private var canAnimate: Bool {
        !model.isPreview && isViewLoaded && view.allowsInteractionMotion
    }

    private func setFolded(_ keys: [String], to closed: Bool) {
        var newState = collapsed
        let now = CACurrentMediaTime()
        let animate = canAnimate
        for key in keys {
            guard let section = sections[key] else { continue }
            if closed { newState.insert(key) } else { newState.remove(key) }
            section.target(collapsed: closed, at: now, animated: animate)
            if animate { moving.insert(key) }
        }
        collapsed = newState
        updateCollapseButton()
        guard animate, let window = view.window else { finishMotion(); return }
        guard animation == nil, !moving.isEmpty else { return }
        observation = DisclosureObservation(window: window) { [weak self] in self?.finishMotion() }
        animation = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.canAnimate else { self.finishMotion(); return }
                let time = CACurrentMediaTime()
                self.moving = self.moving.filter { self.sections[$0]?.advance(to: time) == true }
                self.view.layoutSubtreeIfNeeded()
                if self.moving.isEmpty { self.finishMotion(); return }
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            }
        }
    }

    private func finishMotion() {
        animation?.cancel()
        animation = nil
        observation = nil
        for key in moving { sections[key]?.finish() }
        moving.removeAll()
    }

    #if DEBUG
    /// Deterministic timeline for the offline gallery. No task or observer.
    var firstGroupHeight: CGFloat? { order.first.flatMap { sections[$0]?.bounds.height } }
    func sampleDisclosure(at fraction: Double) {
        guard model.isPreview, fraction.isFinite else { return }
        view.layoutSubtreeIfNeeded()
        guard let key = order.first, let first = sections[key] else { return }
        first.sample(at: fraction)
        if fraction >= 1 { collapsed.insert(key) } else { collapsed.remove(key) }
        updateCollapseButton()
        view.layoutSubtreeIfNeeded()
    }
    #endif

    private func authorize() {
        guard !model.busy, let window = view.window, window.attachedSheet == nil,
              let pending = model.tailscaleLoginURL,
              let host = PolicyViewModel.loginHost(pending, preview: model.isPreview) else { return }
        UI.confirm("登录 Tailscale？", message: "将在浏览器中打开 \(host)。请确认你信任此网站。",
                   accept: "打开浏览器", in: window) { [weak self] in
            guard let self, !self.model.isPreview else { return }
            guard PolicyViewModel.loginStillPending(pending, current: self.model.tailscaleLoginURL,
                                                    preview: self.model.isPreview) else {
                UI.message("登录请求已更新或失效。")
                return
            }
            if !NSWorkspace.shared.open(pending) { UI.message("无法打开登录页面。", warning: true) }
        }
    }

    /// Latency colors follow common proxy clients: quick, usable, slow, and
    /// failed stay distinct from the page tint used for selection.
    static func latencyColor(_ grade: LatencyViewModel.Grade) -> NSColor {
        switch grade {
        case .fast: .systemTeal
        case .medium: .hpAmber
        case .slow: .systemOrange
        case .failed: .systemRed
        case .untested, .testing: .tertiaryLabelColor
        }
    }

    private var canTest: Bool { model.isPreview || model.running || (model.connected && model.status.localAttached) }

    private func test(_ tags: [String]) {
        guard !model.testingTags.contains(where: { tags.isEmpty || tags.contains($0) }) else { return }
        let model = model
        Task { @MainActor in
            do { try await model.testLatency(tags) }
            catch { UI.message(error.localizedDescription, warning: true) }
        }
    }

    /// Latency and test state update tiles and headers in place.
    private func updateLatency() {
        let testing = model.testingTags
        let key = "\(model.latency.count)|\(testing.sorted())|\(model.latency.map { "\($0.key)\($0.value.delay ?? -1)" }.sorted())|\(canTest)"
        guard key != latencyKey else { return }
        latencyKey = key
        speed.isEnabled = canTest && testing.isEmpty
        for entry in liveTiles { applyLatency(entry.tile, tag: entry.tag) }
        for group in projection?.groups ?? [] {
            sections[group.tag]?.setTesting(group.nodes.contains { testing.contains($0.tag) }, available: canTest)
        }
    }

    private func applyLatency(_ tile: PolicyTile, tag: String) {
        let result = model.latency[tag]
        let testing = model.testingTags.contains(tag)
        let grade = LatencyViewModel.grade(result, testing: testing)
        tile.setLatency(grade == .untested ? "" : LatencyViewModel.text(result, testing: testing), color: Self.latencyColor(grade))
    }

    private func editDNS() {
        guard view.window?.attachedSheet == nil else { return }
        let sheet = DNSSheet(model, navigate)
        sheet.usesWindowCanvas = true
        sheet.preferredContentSize = NSSize(width: 760, height: 470)
        presentAsSheet(sheet)
    }

    private func edit() {
        guard view.window?.attachedSheet == nil else { return }
        let form = ProfileScreen(model,navigate)
        form.usesWindowCanvas = true
        form.preferredContentSize = NSSize(width:720,height:600)
        profileEditor = form
        presentAsSheet(form)
    }

    private func defaultsMenu(for tags: [String]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for tag in tags {
            let item = menu.addItem(withTitle: "恢复「\(tag)」默认值", action: #selector(resetGroup(_:)), keyEquivalent: "")
            item.representedObject = tag
            item.target = self
        }
        return menu
    }

    private func showDefaults() {
        guard !restorable.isEmpty, !model.busy else { return }
        defaultsMenu(for: restorable).popUp(positioning: nil, at: NSPoint(x: 0, y: restore.bounds.minY), in: restore)
    }

    @objc private func resetGroup(_ sender: NSMenuItem) {
        guard let tag = sender.representedObject as? String, !model.busy else { return }
        let model = model
        model.run { try await model.resetSelection(group: tag) }
    }

    private func rebuild() {
        guard let visible = projection?.filtered(search.stringValue) else { return }
        liveTiles.removeAll()
        restorable = visible.groups.filter(\.canReset).map(\.tag)
        restore.isHidden = restorable.isEmpty
        order = visible.groups.map(\.tag)
        let current = Set(order)
        moving.formIntersection(current)
        sections = sections.filter { current.contains($0.key) }
        let state = collapsed
        var desired: [NSView] = []
        for group in visible.groups {
            let tag = group.tag
            let closed = state.contains(tag)
            let section = sections[tag] ?? PolicyDisclosure(tag: tag, collapsed: closed) { [weak self] next in
                self?.setFolded([tag], to: next)
            }
            if section.onTest == nil {
                section.onTest = { [weak self] in
                    guard let self, let group = self.projection?.groups.first(where: { $0.tag == tag }) else { return }
                    self.test(group.nodes.map(\.tag))
                }
            }
            section.setTesting(group.nodes.contains { model.testingTags.contains($0.tag) }, available: canTest)
            sections[tag] = section
            if section.collapsed != closed {
                section.target(collapsed: closed, at: 0, animated: false)
            }
            section.update(group, columns: columns, page: page(for: tag)) {
                grid(group.nodes, group: group)
            }
            desired.append(section)
        }
        if !visible.standalone.isEmpty {
            if standalone == nil || standaloneNodes != visible.standalone || standaloneColumns != columns || standalonePage != page(for: "") {
                standalone = Surface(content: UI.column([UI.heading("circle.grid.2x2", "独立节点", tint: Page.profile.accent)] + grid(visible.standalone,group:nil), spacing: 10), padding: Inset.grid)
                standaloneNodes = visible.standalone
                standaloneColumns = columns
                standalonePage = page(for: "")
            }
            if let standalone { desired.append(standalone) }
        }
        if desired.isEmpty {
            let empty = EmptyState(symbol: "magnifyingglass", title: searching ? "没有匹配的节点" : "暂无策略组",
                                   message: searching ? "" : "编辑配置以导入 sing-box 配置")
            empty.fixedHeight(220)
            desired.append(UI.card([empty]))
        }
        let keep = Set(desired.map { ObjectIdentifier($0) })
        for old in body.arrangedSubviews where !keep.contains(ObjectIdentifier(old)) { old.removeFromSuperview() }
        for (index, child) in desired.enumerated() {
            if body.arrangedSubviews.indices.contains(index), body.arrangedSubviews[index] === child { continue }
            let new = child.superview !== body
            body.insertArrangedSubview(child, at: index)
            if new { child.widthAnchor.constraint(equalTo:body.widthAnchor).isActive = true }
        }
        updateCollapseButton()
        for group in visible.groups { shownSelection[group.tag] = group.nodes.first(where: \.selected)?.tag }
    }

    private func page(for key: String) -> Int {
        (searching ? searchPages[key] : pages[key]) ?? 0
    }

    private func go(to index: Int, for key: String) {
        let direction: CGFloat = index > page(for:key) ? 6 : -6
        if searching { searchPages[key] = index } else { pages[key] = index }
        rebuild()
        let group = key.isEmpty ? standalone : sections[key]
        group?.revealContent(x:direction)
    }

    private func grid(_ all:[PolicyViewModel.Node],group:PolicyViewModel.Group?) -> [NSView] {
        let key = group?.tag ?? ""
        let limit = columns * 4
        let count = max(1,(all.count + limit - 1)/limit)
        let index = min(count - 1, page(for: key))
        let nodes = Array(all.dropFirst(index*limit).prefix(limit))
        var rows = [NSView]()
        for offset in stride(from:0,to:nodes.count,by:columns) {
            var tiles = [NSView]()
            for node in nodes.dropFirst(offset).prefix(columns) {
                let selectable = group?.canSelect == true && !node.selected
                let before = group.flatMap { shownSelection[$0.tag] }
                let change: PolicyTile.Change = before == nil || group == nil ? .none :
                    node.selected && before != node.tag ? .arrived : !node.selected && before == node.tag ? .left : .none
                let button = PolicyTile(node,selectable:selectable,change:change) { [weak self] in
                    guard let self, let group, selectable, !self.model.busy else {return}
                    self.model.run {
                        try await self.model.selectNode(group:group.tag,node:node.tag)
                    }
                }
                if let group, group.canReset, node.selected {
                    button.menu = defaultsMenu(for: [group.tag])
                    button.toolTip = node.tag + "\n右键恢复配置默认值"
                } else if group?.kind == "selector", group?.canSelect == false {
                    button.toolTip = "策略组暂不可用"
                }
                button.setLoad(load[node.tag] ?? 0)
                applyLatency(button, tag: node.tag)
                liveTiles.append((node.tag, button))
                tiles.append(button)
            }
            while tiles.count < columns { tiles.append(NSView()) }
            let row = UI.row(tiles,spacing:8)
            row.distribution = .fillEqually
            rows.append(row.fixedHeight(60))
        }
        if count > 1 {
            let previous = ActionButton("",symbol:"chevron.left",role:.icon) { [weak self] in self?.go(to: index-1, for: key) }
            let next = ActionButton("",symbol:"chevron.right",role:.icon) { [weak self] in self?.go(to: index+1, for: key) }
            previous.isEnabled = index>0; next.isEnabled = index+1<count
            previous.setAccessibilityLabel("上一页");next.setAccessibilityLabel("下一页")
            rows.append(UI.row([UI.spacer(),previous,UI.text("\(index+1) / \(count)",12,.regular,.secondaryLabelColor),next]).fixedHeight(26))
        }
        return rows
    }
}

/// A single, short-lived set of observations serves the whole page even
/// when every group is moving. No observer remains after the last frame.
private final class DisclosureObservation {
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []

    @MainActor init(window: NSWindow, stop: @escaping @MainActor @Sendable () -> Void) {
        func listen(_ center: NotificationCenter, _ names: [Notification.Name], object: AnyObject? = nil) {
            for name in names {
                let token = center.addObserver(forName: name, object: object, queue: .main) { _ in
                    MainActor.assumeIsolated { stop() }
                }
                tokens.append((center, token))
            }
        }
        listen(.default, [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification,
                          NSWindow.didChangeOcclusionStateNotification, NSWindow.didResignKeyNotification], object: window)
        listen(.default, [NSApplication.didResignActiveNotification, NSApplication.didHideNotification,
                          .NSProcessInfoPowerStateDidChange])
        listen(NSWorkspace.shared.notificationCenter, [NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                       NSWorkspace.screensDidSleepNotification])
    }

    deinit {
        for (center, token) in tokens { center.removeObserver(token) }
    }
}

/// A node in a group, in the spirit of Yacd's node grid. Hover tints it,
/// a press sinks it, and a newly chosen node takes its accent with a pop.
@MainActor private final class PolicyTile: Pressable {
    private let chosen: Bool
    private let selectable: Bool
    private let change: Change
    private let check = UI.symbol("checkmark.circle.fill", size: 15, tint: Page.profile.accent)
    private let load = UI.text("", 11, .medium, .secondaryLabelColor, mono: true)
    private let latency = UI.text("", 12, .semibold, mono: true)
    private var name = ""
    private var loadCount = 0
    private var latencyText = ""
    enum Change { case none, arrived, left }

    init(_ node: PolicyViewModel.Node, selectable: Bool, change: Change, onSelect: @escaping () -> Void) {
        self.chosen = node.selected; self.selectable = selectable; self.change = change
        super.init(frame: .zero)
        let names: [String:String] = ["direct":"直连","block":"拦截","urltest":"自动选择","selector":"手动选择",
                                     "shadowsocks":"Shadowsocks","vmess":"VMess","trojan":"Trojan","hysteria2":"Hysteria 2",
                                     "wireguard":"WireGuard","tailscale":"Tailscale"]
        let detail = node.path.isEmpty ? (names[node.kind] == node.tag ? node.kind.uppercased() : names[node.kind] ?? node.kind.uppercased()) : node.path.joined(separator:" → ")
        onPress = selectable ? onSelect : nil
        cornerRadius = Radius.tile
        pressScale = 0.97
        let name = UI.text(node.tag,13.5,.semibold,chosen ? Page.profile.accent : .labelColor)
        let kind = UI.text(detail,11,.regular,.secondaryLabelColor)
        kind.isHidden = detail == node.tag
        name.isSelectable = false; kind.isSelectable = false
        self.name = node.tag
        load.isSelectable = false
        load.alignment = .right
        load.setContentCompressionResistancePriority(.required, for: .horizontal)
        load.isHidden = true
        latency.isSelectable = false
        latency.alignment = .right
        latency.setContentCompressionResistancePriority(.required, for: .horizontal)
        latency.isHidden = true
        let figures = NSStackView(views: [latency, load])
        figures.orientation = .vertical
        figures.alignment = .trailing
        figures.spacing = 3
        figures.detachesHiddenViews = true
        let labels = UI.column([name,kind],spacing:3)
        labels.setHuggingPriority(.init(1), for: .horizontal)
        figures.setHuggingPriority(.required, for: .horizontal)
        var items: [NSView] = [labels, figures]
        if chosen { items.append(check.fixedWidth(18)) }
        addPinned(UI.row(items,spacing:7),inset:12)
        fixedHeight(60)
        toolTip = node.tag + "\n" + detail
        setAccessibilityLabel(node.tag + (chosen ? "，已选中" : ""))
        if !selectable { setAccessibilityRole(.staticText) }
        layer?.borderWidth = chosen ? 1.4 : 0.7
        applyColors(animated: false)
    }
    required init?(coder:NSCoder){nil}

    /// Active connections through this node right now. Updated in place.
    func setLoad(_ count: Int) {
        let text = count > 0 ? "\(count) 连接" : ""
        guard load.stringValue != text else { return }
        load.stringValue = text
        load.isHidden = text.isEmpty
        load.textColor = chosen ? Page.profile.accent : .secondaryLabelColor
        load.toolTip = count > 0 ? "\(count) 个活跃连接" : nil
        loadCount = count
        describe()
    }

    /// Latency in the style of Yacd and SFM: colored text by grade.
    func setLatency(_ text: String, color: NSColor) {
        latency.textColor = color
        guard latencyText != text else { return }
        latencyText = text
        latency.stringValue = text
        latency.isHidden = text.isEmpty
        describe()
    }

    private func describe() {
        setAccessibilityLabel([name, chosen ? "已选中" : "", latencyText,
                               loadCount > 0 ? "\(loadCount) 个活跃连接" : ""].filter { !$0.isEmpty }.joined(separator: "，"))
    }

    private var fillColor: NSColor { chosen ? Page.profile.accent.wash(0.1, dark: 0.18) : NSColor.labelColor.wash(0.033, dark: 0.05) }
    private var edgeColor: NSColor { chosen ? Page.profile.accent.withAlphaComponent(0.75) : NSColor.labelColor.wash(0.085, dark: 0.12) }

    private func applyColors(animated: Bool) {
        restColor = fillColor
        hoverColor = chosen ? Page.profile.accent.wash(0.14, dark: 0.24) : NSColor.labelColor.wash(0.06, dark: 0.09)
        pressedColor = chosen ? Page.profile.accent.wash(0.18, dark: 0.28) : NSColor.labelColor.wash(0.09, dark: 0.13)
        layer?.borderColor = resolved(edgeColor)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, change != .none, allowsInteractionMotion else { return }
        // Start from the other state and settle into this one.
        let accentEdge = resolved(Page.profile.accent.withAlphaComponent(0.75))
        let plainEdge = resolved(NSColor.labelColor.wash(0.085, dark: 0.12))
        let accentFill = resolved(Page.profile.accent.wash(0.1, dark: 0.18))
        let plainFill = resolved(NSColor.labelColor.wash(0.033, dark: 0.05))
        let arriving = change == .arrived
        layer?.add(Motion.basic("borderColor", from: arriving ? plainEdge : accentEdge, to: arriving ? accentEdge : plainEdge,
                                duration: 0.28, curve: Motion.Curve.out), forKey: "edge")
        layer?.add(Motion.basic("backgroundColor", from: arriving ? plainFill : accentFill, to: arriving ? accentFill : plainFill,
                                duration: 0.28, curve: Motion.Curve.out), forKey: "fill")
        if arriving { check.pop(from: 0.3, delay: 0.06) }
    }
}

#if DEBUG
#Preview("策略组", traits:.fixedLayout(width:810,height:640)){
    PolicyScreen(.preview(.ready)) { _ in }
}
#endif
