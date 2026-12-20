import AppKit

@MainActor final class MainWindow: NSWindowController, NSToolbarDelegate {
    private let sidebar = Sidebar()
    private let split = NSSplitViewController()
    private let content = NSViewController()
    private let canvas = AmbientCanvas()
    private let model: HomeViewModel
    private var screen: Screen?
    private var current: Page = .overview
    private var cached = [Page: Screen]()
    private var rates = RateHistory()
    private lazy var family = ServiceButton("家庭服务") { [weak self] in self?.toggleService?() }
    private lazy var local = ServiceButton("本机代理") { [weak self] in
        guard self?.model.isPreview == false else { return }
        NSApp.manager?.toggleTunnel()
    }
    private var controls = [NSToolbarItem.Identifier:NSToolbarItem]()
    private var arrangement = [NSToolbarItem.Identifier]()
    private lazy var openGateway = ActionButton("",symbol:"gearshape") { [weak self] in self?.show(.gateway) }
    private static let lastPage = "HomoProxy.lastPage"
    var toggleService: (() -> Void)?

    init(model: HomeViewModel) {
        self.model = model
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1056, height: 716),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: true)
        super.init(window: win)
        win.isReleasedWhenClosed = false
        win.title = Page.overview.rawValue
        win.titleVisibility = .visible
        win.titlebarAppearsTransparent = true
        win.toolbarStyle = .unified
        win.contentMinSize = NSSize(width: 860, height: 555)
        win.tabbingMode = .disallowed
        if !model.isPreview { win.setFrameAutosaveName("HomoProxyWindow") }
        content.view = canvas
        ToastCenter.shared.host = canvas
        sidebar.field = canvas
        canvas.onFieldChange = { [weak sidebar] in sidebar?.fieldChanged() }
        let item = NSSplitViewItem(sidebarWithViewController: sidebar)
        item.minimumThickness = 190; item.maximumThickness = 260; item.canCollapse = true
        item.preferredThicknessFraction = 0.21
        split.addSplitViewItem(item); split.addSplitViewItem(NSSplitViewItem(viewController: content))
        win.contentViewController = split
        openGateway.toolTip = "网关设置"
        openGateway.setAccessibilityLabel("网关设置")
        win.center()
        sidebar.choose = { [weak self] page in self?.show(page) }
        let saved = model.isPreview ? nil : UserDefaults.standard.string(forKey: Self.lastPage).flatMap(Page.init(rawValue:))
        show(saved ?? .overview)
    }
    required init?(coder: NSCoder) { nil }

    func show(_ page: Page) {
        let switching = screen != nil && current != page
        let animate = switching && !model.isPreview && canvas.allowsInteractionMotion
        let forward = (Page.allCases.firstIndex(of:page) ?? 0) > (Page.allCases.firstIndex(of:current) ?? 0)
        if let screen, cached[page] === screen { screen.render(force: false); return }
        if !model.isPreview { UserDefaults.standard.set(page.rawValue, forKey: Self.lastPage) }
        let anchors = (from: sidebar.anchor(for: current), to: sidebar.anchor(for: page))
        current = page
        sidebar.mark(page, animated: animate)
        canvas.change(to:page, animated:animate, from:anchors.from, to:anchors.to)
        window?.title = page.rawValue
        if window?.attachedSheet == nil, let field = window?.firstResponder as? NSView, field.isDescendant(of: canvas) {
            window?.makeFirstResponder(nil)
        }
        screen?.view.removeFromSuperview(); screen?.removeFromParent()
        let route: (Page) -> Void = { [weak self] value in self?.show(value) }
        let next: Screen
        if let existing = cached[page] { next = existing }
        else {
            switch page {
            case .overview: next = OverviewScreen(model, route)
            case .devices: next = DevicesScreen(model, route)
            case .gateway: next = GatewayScreen(model, route)
            case .profile: next = PolicyScreen(model, route)
            case .rules: next = RulesScreen(model, route)
            case .connections: next = ConnectionsScreen(model, route)
            case .logs: next = LogScreen(model, route)
            }
            cached[page] = next
        }
        next.usesWindowCanvas = true
        content.addChild(next)
        content.view.addSubview(next.view, positioned: .below, relativeTo: content.view.subviews.first { $0 is ToastView })
        next.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            next.view.leadingAnchor.constraint(equalTo: content.view.leadingAnchor),
            next.view.trailingAnchor.constraint(equalTo: content.view.trailingAnchor),
            next.view.topAnchor.constraint(equalTo: content.view.topAnchor),
            next.view.bottomAnchor.constraint(equalTo: content.view.bottomAnchor)
        ])
        screen = next
        configureToolbar()
        render()
        if animate {
            canvas.layoutSubtreeIfNeeded()
            let parts = next.motionParts
            if parts.isEmpty { next.view.revealContent(y: forward ? -6 : 6, page: true) }
            else { next.view.revealSequence(parts, y: forward ? -6 : 6, step: 0.045) }
        }
    }

    /// The responder chain reaches the window controller, so ⌘F works on
    /// whichever page is showing.
    @objc func focusSearch(_ sender: Any?) {
        guard let field = screen?.searchField else { NSSound.beep(); return }
        window?.makeFirstResponder(field)
        field.selectText(nil)
    }
    @objc func showPage(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let page = Page(rawValue: name) else { return }
        show(page)
    }

    private func configureToolbar() {
        guard let window,let screen else { return }
        // Preserve the system sidebar toggle and both service controls. Only
        // contextual actions change when moving between screens.
        if let toolbar = window.toolbar {
            for (index,item) in toolbar.items.enumerated().reversed() where item.itemIdentifier.rawValue.hasPrefix("page-") {
                toolbar.removeItem(at:index)
                controls.removeValue(forKey:item.itemIdentifier)
            }
        }
        arrangement = [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace]
        func add(_ button:NSButton,_ key:String,priority:NSToolbarItem.VisibilityPriority = .standard) {
            let id = NSToolbarItem.Identifier(key)
            let item = NSToolbarItem(itemIdentifier:id)
            item.label = button.title.isEmpty ? (button.toolTip ?? key) : button.title
            item.toolTip = button.toolTip
            button.sizeToFit()
            item.view = button
            item.visibilityPriority = priority
            item.isBordered = false
            item.autovalidates = false
            controls[id] = item
            arrangement.append(id)
        }
        let pageTools: [NSButton] = current == .overview ? [openGateway] : screen.titleActions
        for (i,button) in pageTools.enumerated() { add(button,"page-\(i)") }
        arrangement.append(.space)
        if let toolbar = window.toolbar {
            arrangement.append(contentsOf:[.init("family"),.init("local")])
            let index = toolbar.items.firstIndex(where:{ $0.itemIdentifier == .space }) ?? 3
            for i in pageTools.indices {
                toolbar.insertItem(withItemIdentifier:.init("page-\(i)"),at:index+i)
            }
            return
        }
        add(family,"family",priority:.high)
        add(local,"local",priority:.high)
        let toolbar = NSToolbar(identifier:"HomoProxy")
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
    }

    #if DEBUG
    func beginSample(to page: Page) {
        guard model.isPreview else { return }
        sidebar.beginGlideSample()
        canvas.beginSample(to:page, from:sidebar.anchor(for:current), to:sidebar.anchor(for:page))
        show(page)
    }
    func sampleTransition(at fraction:Double) {
        guard model.isPreview else {return}
        canvas.sample(at:fraction)
        if let screen {
            let parts = screen.motionParts
            for (index, part) in (parts.isEmpty ? [screen.view] : parts).enumerated() {
                let time = fraction * TabTransition.duration - Double(index) * 0.035
                let t = fraction >= 1 ? 1 : min(1, max(0, time / (InteractionTiming.page * 0.7)))
                part.alphaValue = 1 - pow(1 - t, 2)
            }
        }
        sidebar.sampleGlide(at: fraction)
    }
    func samplePolicy(at fraction: Double) -> CGFloat {
        guard model.isPreview, let policy = screen as? PolicyScreen else { return 0 }
        policy.sampleDisclosure(at:fraction)
        return policy.firstGroupHeight ?? 0
    }
    var visibleScreen: Screen? { screen }
    #endif

    func render(force: Bool = false) {
        let fault = model.connected && !model.status.fault.isEmpty
        let live: NSColor = model.running && model.status.ready ? .hpActive : .tertiaryLabelColor
        family.update(color: fault ? .systemOrange : live, on: model.running && model.status.ready,
                      busy: model.busy, action: model.menu.gatewayTitle, detail: model.serviceName)
        local.update(color: model.tunnel.connected ? .hpActive : .tertiaryLabelColor, on: model.tunnel.connected,
                     busy: false, action: model.menu.tunnelTitle, detail: model.tunnel.title)
        family.isEnabled = !model.busy
        local.isEnabled = !model.busy
        updateSidebar()
        screen?.render(force:force)
    }

    private func updateSidebar() {
        let traffic = model.status.traffic
        let live = model.running && model.status.ready && traffic.running
        rates.update(traffic, live: live, sampleTime: model.sampleTime)
        var sample = rates.samples.last
        #if DEBUG
        if model.isPreview && live { sample = RateHistory.previewSamples().last }
        #endif
        var badges: [Page: String] = [:]
        if model.connected && !model.devices.isEmpty { badges[.devices] = "\(model.devices.count)" }
        if live { badges[.connections] = "\(traffic.tcpConnections + traffic.udpConnections)" }
        let alerts: Set<Page> = model.connected && !model.status.fault.isEmpty ? [.logs] : []
        sidebar.update(badges: badges, alerts: alerts)
        sidebar.footer.show(download: sample?.download, upload: sample?.upload, live: live,
                            state: model.serviceName, color: model.running && model.status.ready ? .hpActive : .tertiaryLabelColor)
    }

    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] { arrangement }
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] { arrangement }
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier identifier:NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag:Bool) -> NSToolbarItem? { controls[identifier] }
}

/// A title-bar service switch. The dot changes color once when the state
/// changes and sends a single ring when the service comes up. While a
/// command runs, a small spinner takes the dot's place.
@MainActor final class ServiceButton: NSButton {
    private let block: () -> Void
    private let dot = StatusDot(diameter: 8)
    private let spinner = NSProgressIndicator()
    private var on: Bool?

    init(_ title: String, block: @escaping () -> Void) {
        self.block = block
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        let blank = NSImage(size: NSSize(width: 10, height: 10))
        image = blank
        imagePosition = .imageLeading
        imageHugsTitle = true
        target = self
        action = #selector(activate)
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = true
        addSubview(dot)
        addSubview(spinner)
        dot.translatesAutoresizingMaskIntoConstraints = true
        setContentHuggingPriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func activate() { block() }

    override func layout() {
        super.layout()
        let titleRect = cell?.titleRect(forBounds: bounds) ?? bounds
        let size = attributedTitle.size()
        let titleX = titleRect.midX - size.width / 2
        let center = NSPoint(x: max(10, titleX - 10), y: bounds.midY)
        dot.frame = NSRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
        spinner.frame = NSRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)
    }

    func update(color: NSColor, on next: Bool, busy: Bool, action: String, detail: String) {
        let changed = on != nil && on != next
        dot.set(color, animated: changed, ripple: changed && next)
        on = next
        toolTip = action
        setAccessibilityLabel(title + "，" + detail)
        if busy { spinner.startAnimation(nil); dot.isHidden = true }
        else { spinner.stopAnimation(nil); dot.isHidden = false }
    }
}

// MARK: - Sidebar

@MainActor private final class Sidebar: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = GlideTable()
    private let tintView = SidebarTint()
    let footer = SidebarFooter()
    private var badges: [Page: String] = [:]
    private var alerts: Set<Page> = []
    weak var field: AmbientCanvas? {
        didSet { tintView.field = field }
    }
    func fieldChanged() { tintView.needsDisplay = true }

    /// The center of a page's row in window coordinates, where a tab
    /// change starts or ends its color drop.
    func anchor(for page: Page) -> NSPoint? {
        guard isViewLoaded, view.window != nil, !view.isHiddenOrHasHiddenAncestor, view.bounds.width > 40,
              let row = Page.allCases.firstIndex(of: page), row < table.numberOfRows else { return nil }
        let rect = table.rect(ofRow: row)
        guard !rect.isEmpty else { return nil }
        return table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    }
    var choose: ((Page) -> Void)?
    private var syncing = false
    private var page: Page = .overview

    override func loadView() {
        view = tintView
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section"))
        table.addTableColumn(col)
        table.style = .inset; table.headerView = nil
        table.allowsEmptySelection = false; table.rowHeight = 34
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.pillInset = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        table.pillRadius = 10
        table.dataSource = self; table.delegate = self
        table.setAccessibilityLabel("页面")
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        view.addSubview(scroll)
        view.addSubview(footer)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo:view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo:view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor,constant:10),
            scroll.bottomAnchor.constraint(equalTo:footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo:view.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo:view.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo:view.bottomAnchor)
        ])
    }
    func numberOfRows(in tableView: NSTableView) -> Int { Page.allCases.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PlainRow() }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let page = Page.allCases[row]
        let cell = (tableView.makeView(withIdentifier: .init("page"), owner: nil) as? SidebarCell) ?? SidebarCell()
        cell.identifier = .init("page")
        cell.set(page, badge: badges[page], alert: alerts.contains(page), selected: page == self.page)
        return cell
    }
    func tableViewSelectionDidChange(_ note: Notification) {
        guard !syncing, Page.allCases.indices.contains(table.selectedRow) else { return }
        choose?(Page.allCases[table.selectedRow])
    }

    func mark(_ next: Page, animated: Bool) {
        syncing = true
        defer { syncing = false }
        guard let i = Page.allCases.firstIndex(of: next) else { return }
        let previous = page
        page = next
        tintView.page = next
        table.selectionColor = next.accent.wash(0.15, dark: 0.24)
        if table.selectedRow != i { table.selectRowIndexes(IndexSet(integer:i),byExtendingSelection:false) }
        for row in [Page.allCases.firstIndex(of: previous), i].compactMap({ $0 }) {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell)?.setSelected(Page.allCases[row] == next, animated: animated)
        }
        tintView.needsDisplay = true
    }

    func update(badges next: [Page: String], alerts nextAlerts: Set<Page>) {
        guard next != badges || nextAlerts != alerts else { return }
        badges = next
        alerts = nextAlerts
        table.enumerateAvailableRowViews { [weak self] row, index in
            guard let self, let cell = row.view(atColumn: 0) as? SidebarCell else { return }
            let page = Page.allCases[index]
            cell.set(page, badge: self.badges[page], alert: self.alerts.contains(page), selected: page == self.page)
        }
    }

    #if DEBUG
    private var glideSample: (startY: CGFloat, insets: NSEdgeInsets)?
    func beginGlideSample() { glideSample = (table.glide.frame.minY, table.pillInset) }
    func sampleGlide(at fraction: Double) {
        guard let sample = glideSample, table.selectedRow >= 0 else { return }
        // GlideTable lays out the mark again during bitmap capture. Offset its
        // placement inputs, then restore the exact original insets on landing.
        let targetY = table.rect(ofRow: table.selectedRow).minY + sample.insets.top
        let t = min(1, max(0, fraction * TabTransition.duration / Motion.Duration.large))
        let offset = (sample.startY - targetY) * pow(1 - t, 3) * cos(.pi * t)
        var insets = sample.insets
        insets.top += offset
        insets.bottom -= offset
        table.pillInset = insets
        table.placeSelection(animated: false)
        if t >= 1 { glideSample = nil }
    }
    #endif
}

@MainActor private final class SidebarCell: NSTableCellView {
    private var tile = IconTile("circle", size: 22, tint: .secondaryLabelColor)
    private let label = UI.text("", 13, .medium)
    private let count = UI.text("", 11, .semibold, .secondaryLabelColor, mono: true)
    private let alertDot = StatusDot(diameter: 7)
    private var page: Page?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.isSelectable = false
        count.isSelectable = false
        count.alignment = .right
        textField = label
        let row = UI.row([tile, label, UI.spacer(), alertDot, count], spacing: 9)
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            row.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        alertDot.set(.systemOrange, animated: false)
    }
    required init?(coder: NSCoder) { nil }

    func set(_ next: Page, badge: String?, alert: Bool, selected: Bool) {
        if page != next {
            page = next
            label.stringValue = next.rawValue
            tile.set(next.icon, tint: next.accent, prominent: true)
        }
        count.stringValue = badge ?? ""
        count.isHidden = badge == nil
        alertDot.isHidden = !alert
        setAccessibilityLabel([next.rawValue, badge, alert ? "有故障" : nil].compactMap { $0 }.joined(separator: "，"))
        setSelected(selected, animated: false)
    }

    func setSelected(_ selected: Bool, animated: Bool) {
        label.font = .systemFont(ofSize: 13, weight: selected ? .semibold : .medium)
        if selected && animated { tile.bounce() }
    }
}

/// Live rates at the bottom of the sidebar. Numbers update in place.
@MainActor final class SidebarFooter: NSView {
    private let dot = StatusDot(diameter: 7)
    private let state = UI.text("", 11, .medium, .secondaryLabelColor)
    private let down = UI.text("—", 11.5, .semibold, mono: true)
    private let up = UI.text("—", 11.5, .semibold, mono: true)
    private var wasLive: Bool?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for label in [state, down, up] { label.isSelectable = false }
        let header = UI.row([dot, state, UI.spacer()], spacing: 6)
        func reading(_ symbol: String, _ value: NSTextField, _ tint: NSColor) -> NSStackView {
            value.setContentCompressionResistancePriority(.required, for: .horizontal)
            let row = UI.row([UI.symbol(symbol, size: 9, tint: tint).fixedWidth(10), value], spacing: 3)
            row.setHuggingPriority(.required, for: .horizontal)
            return row
        }
        let speeds = UI.row([reading("arrow.down", down, Page.overview.accent), UI.spacer(), reading("arrow.up", up, .hpPlum)], spacing: 8)
        let line = HairlineView()
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let stack = UI.column([line, header, speeds], spacing: 7)
        stack.setCustomSpacing(10, after: line)
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { nil }

    func show(download: Double?, upload: Double?, live: Bool, state text: String, color: NSColor) {
        func format(_ rate: Double?) -> String {
            guard live, let rate else { return "—" }
            let value = RateScale.format(rate)
            return value.number + " " + value.unit
        }
        let changed = wasLive != nil && wasLive != live
        wasLive = live
        dot.set(color, animated: changed, ripple: changed && live)
        state.stringValue = text
        down.stringValue = format(download)
        up.stringValue = format(upload)
        setAccessibilityLabel("\(text)，下载 \(down.stringValue)，上传 \(up.stringValue)")
    }
}

/// The sidebar shows the same color field as the page, so the bands line
/// up across the divider at rest and during a tab change. It keeps a little
/// of the sidebar material showing through.
@MainActor private final class SidebarTint:NSView {
    var page: Page = .overview
    weak var field: AmbientCanvas?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect:NSRect) {
        NSColor(white: isDarkAppearance ? 0.103 : 0.944, alpha: 0.6).setFill()
        dirtyRect.fill(using: .sourceOver)
        if let field, let context = NSGraphicsContext.current?.cgContext {
            field.paintField(in: context, view: self, dirty: dirtyRect, opacity: 0.94)
        } else {
            let tint = PageTint(page, dark:isDarkAppearance)
            NSGradient(colors:[tint.top.withAlphaComponent(0.5), tint.bottom.withAlphaComponent(0.3)])?.draw(in:bounds,angle:-70)
        }
    }
}
