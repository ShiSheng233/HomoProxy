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
    private lazy var family = ActionButton("家庭服务", symbol:"circle.fill") { [weak self] in self?.toggleService?() }
    private lazy var local = ActionButton("本机代理", symbol:"circle.fill") { [weak self] in
        guard self?.model.isPreview == false else { return }
        NSApp.manager?.toggleTunnel()
    }
    private var controls = [NSToolbarItem.Identifier:NSToolbarItem]()
    private var arrangement = [NSToolbarItem.Identifier]()
    private lazy var openGateway = ActionButton("",symbol:"gearshape") { [weak self] in self?.show(.gateway) }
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
        if !model.isPreview { win.setFrameAutosaveName("HomoProxyWindow") }
        content.view = canvas
        canvas.onTintChange = { [weak sidebar] tint in sidebar?.transitionTint = tint }
        let item = NSSplitViewItem(sidebarWithViewController: sidebar)
        item.minimumThickness = 182; item.maximumThickness = 248; item.canCollapse = true
        item.preferredThicknessFraction = 0.21
        split.addSplitViewItem(item); split.addSplitViewItem(NSSplitViewItem(viewController: content))
        win.contentViewController = split
        openGateway.toolTip = "网关设置"
        openGateway.setAccessibilityLabel("网关设置")
        win.center()
        sidebar.choose = { [weak self] page in self?.show(page) }
        show(.overview)
    }
    required init?(coder: NSCoder) { nil }
    func show(_ page: Page) {
        let switching = screen != nil && current != page
        let animate = switching && !model.isPreview && canvas.allowsInteractionMotion
        let direction: CGFloat = (Page.allCases.firstIndex(of:page) ?? 0) > (Page.allCases.firstIndex(of:current) ?? 0) ? -1 : 1
        if let screen, cached[page] === screen { screen.render(force: false); return }
        current = page
        sidebar.mark(page)
        canvas.change(to:page, animated:animate)
        window?.title = page.rawValue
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
        content.view.addPinned(next.view)
        screen = next
        configureToolbar()
        render()
        if animate {
            canvas.layoutSubtreeIfNeeded()
            next.view.revealContent(y:direction*7, page:true)
        }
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
    private func update(_ button:NSButton, color:NSColor, action:String, detail:String) {
        let config = NSImage.SymbolConfiguration(pointSize:9,weight:.bold).applying(.init(paletteColors:[color]))
        button.image = NSImage(systemSymbolName:"circle.fill",accessibilityDescription:detail)?.withSymbolConfiguration(config)
        button.toolTip = action
        button.setAccessibilityLabel(button.title + "，" + detail)
        button.isEnabled = !model.busy
    }
    #if DEBUG
    func beginSample(to page: Page) {
        guard model.isPreview else { return }
        canvas.beginSample(to:page)
        show(page)
    }
    func sampleTransition(at fraction:Double) {
        guard model.isPreview else {return}
        canvas.sample(at:fraction)
        let arrival = min(1,max(0,fraction * TabTransition.duration / InteractionTiming.page))
        screen?.view.alphaValue = 0.50 + 0.50 * (1 - pow(1 - arrival,3))
    }
    func samplePolicy(at fraction: Double) -> CGFloat {
        guard model.isPreview, let policy = screen as? PolicyScreen else { return 0 }
        policy.sampleDisclosure(at:fraction)
        return policy.firstGroupHeight ?? 0
    }
    #endif
    func render(force: Bool = false) {
        let live: NSColor = model.running && model.status.ready ? .hpActive : .tertiaryLabelColor
        update(family,color:model.connected && !model.status.fault.isEmpty ? .systemOrange : live,
               action:model.menu.gatewayTitle,detail:model.serviceName)
        update(local,color:model.tunnel.connected ? .hpActive : .tertiaryLabelColor,
               action:model.menu.tunnelTitle,detail:model.tunnel.title)
        screen?.render(force:force)
    }
    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] { arrangement }
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar) -> [NSToolbarItem.Identifier] { arrangement }
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier identifier:NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag:Bool) -> NSToolbarItem? { controls[identifier] }
}

@MainActor private final class Sidebar: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let tintView = SidebarTint()
    var transitionTint: PageTint? {
        didSet { tintView.transitionTint = transitionTint; tintView.needsDisplay = true }
    }
    var choose: ((Page) -> Void)?
    private var syncing = false
    override func loadView() {
        view = tintView
        tintView.table = table
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section"))
        table.addTableColumn(col)
        table.style = .inset; table.selectionHighlightStyle = .none; table.headerView = nil; table.backgroundColor = .clear

        table.allowsEmptySelection = false; table.rowHeight = 33
        table.dataSource = self; table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.drawsBackground = false
        view.addSubview(scroll)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo:view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo:view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor,constant:12),
            scroll.bottomAnchor.constraint(equalTo:view.bottomAnchor,constant:-12)
        ])
    }
    func numberOfRows(in tableView: NSTableView) -> Int { Page.allCases.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        SidebarRow()
    }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 34 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let page = Page.allCases[row]
        let cell = NSTableCellView()
        let icon = UI.symbol(page.icon,tint:.secondaryLabelColor).fixedWidth(21)
        let label = UI.text(page.rawValue, 13, .medium); label.isSelectable = false
        cell.imageView = icon; cell.textField = label
        cell.addPinned(UI.row([icon,label,UI.spacer()], spacing: 9), inset: 4)
        return cell
    }
    func tableViewSelectionDidChange(_ note: Notification) {
        guard !syncing, Page.allCases.indices.contains(table.selectedRow) else { return }
        choose?(Page.allCases[table.selectedRow])
    }
    func mark(_ page: Page) {
        syncing = true
        defer { syncing = false }
        guard let i = Page.allCases.firstIndex(of: page) else { return }
        tintView.page = page
        table.selectRowIndexes(IndexSet(integer:i),byExtendingSelection:false)
        tintView.needsDisplay = true
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        tintView.needsDisplay = true
    }
}


@MainActor private final class SidebarRow: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

@MainActor private final class SidebarTint:NSView {
    weak var table: NSTableView?
    var page: Page = .overview
    var transitionTint: PageTint?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect:NSRect) {
        let dark = effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
        let tint = transitionTint ?? PageTint(page, dark:dark)
        let shades = [tint.top.withAlphaComponent(0.46), tint.top.withAlphaComponent(0.18), tint.bottom.withAlphaComponent(0.25)]
        NSGradient(colors:shades)?.draw(in:bounds,angle:-70)
        guard let table, table.selectedRow >= 0 else { return }
        var pill = convert(table.rect(ofRow:table.selectedRow),from:table)
        pill.origin.x = 8
        pill.size.width = max(0,bounds.width - 16)
        page.accent.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect:pill.insetBy(dx:0,dy:1),xRadius:10,yRadius:10).fill()
    }
}
