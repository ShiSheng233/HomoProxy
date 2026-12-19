import AppKit

@MainActor final class MainWindow: NSWindowController, NSToolbarDelegate {
    private let sidebar = Sidebar()
    private let split = NSSplitViewController()
    private let content = NSViewController()
    private let model: HomeViewModel
    private var screen: Screen?
    private var current: Page = .overview
    private var cached = [Page: Screen]()
    private let primary = NSToolbarItem(itemIdentifier: .init("service"))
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
        win.toolbarStyle = .unified
        win.contentMinSize = NSSize(width: 860, height: 555)
        win.setFrameAutosaveName("HomoProxyWindow")
        content.view = NSView()
        let item = NSSplitViewItem(sidebarWithViewController: sidebar)
        item.minimumThickness = 182; item.maximumThickness = 248; item.canCollapse = true
        item.preferredThicknessFraction = 0.21
        split.addSplitViewItem(item); split.addSplitViewItem(NSSplitViewItem(viewController: content))
        win.contentViewController = split
        let toolbar = NSToolbar(identifier: "HomoProxyToolbar")
        toolbar.delegate = self; toolbar.displayMode = .iconAndLabel
        primary.target = self; primary.action = #selector(toggle)
        primary.isBordered = true; primary.autovalidates = false
        win.toolbar = toolbar
        win.center()
        sidebar.choose = { [weak self] page in self?.show(page) }
        show(.overview)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func toggle() { toggleService?() }
    func show(_ page: Page) {
        current = page
        sidebar.mark(page)
        window?.title = page.rawValue
        if let screen, cached[page] === screen { screen.render(force: false); return }
        screen?.view.removeFromSuperview(); screen?.removeFromParent()
        let route: (Page) -> Void = { [weak self] value in self?.show(value) }
        let next: Screen
        if let existing = cached[page] { next = existing }
        else {
            switch page {
            case .overview: next = OverviewScreen(model, route)
            case .devices: next = DevicesScreen(model, route)
            case .gateway: next = GatewayScreen(model, route)
            case .profile: next = ProfileScreen(model, route)
            case .rules: next = RulesScreen(model, route)
            case .connections: next = ConnectionsScreen(model, route)
            case .logs: next = LogScreen(model, route)
            }
            cached[page] = next
        }
        content.addChild(next)
        content.view.addPinned(next.view)
        screen = next
        render()
    }
    func render(force: Bool = false) {
        primary.label = model.menu.gatewayTitle
        primary.toolTip = primary.label
        primary.image = NSImage(systemSymbolName: model.running ? "stop.circle" : "play.circle", accessibilityDescription: primary.label)
        primary.isEnabled = !model.busy
        screen?.render(force: force)
        sidebar.update(model)
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, primary.itemIdentifier]
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarAllowedItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        identifier == primary.itemIdentifier ? primary : nil
    }
}

@MainActor private final class Sidebar: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let live = UI.text("未连接", 12, .medium, .secondaryLabelColor)
    private let indicator = UI.symbol("circle.fill", size: 8)
    var choose: ((Page) -> Void)?
    private var syncing = false
    override func loadView() {
        view = NSView()
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("section"))
        table.addTableColumn(col)
        table.style = .sourceList; table.headerView = nil; table.backgroundColor = .clear

        table.allowsEmptySelection = false; table.rowHeight = 33
        table.dataSource = self; table.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.drawsBackground = false
        let bottom = UI.row([indicator,live,UI.spacer()], spacing: 7)
        for v in [scroll,bottom] { view.addSubview(v); v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            scroll.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -10),
            bottom.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 22),
            bottom.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            bottom.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -18)
        ])
    }
    func numberOfRows(in tableView: NSTableView) -> Int { Page.allCases.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 34 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let page = Page.allCases[row]
        let cell = NSTableCellView()
        let icon = UI.symbol(page.icon).fixedWidth(21)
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
        if let i = Page.allCases.firstIndex(of: page) { table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false) }
    }
    func update(_ model: HomeViewModel) {
        live.stringValue = model.serviceName
        indicator.contentTintColor = !model.status.fault.isEmpty ? .systemOrange : model.connected && model.status.ready ? .systemGreen : .tertiaryLabelColor
    }
}
