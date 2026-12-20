import AppKit
import Logging
import UserNotifications

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let log = Logger(label: "App")
    private let local = LocalTunnel()
    private lazy var model = HomeViewModel(gateway: ServiceClient(), store: ProfileStore(), tunnel: local)
    private lazy var main = MainWindow(model: model)
    private var status: NSStatusItem!
    private let quickMenu = NSMenu()
    private let serviceMenu = NSMenu(title: "服务")

    func applicationDidFinishLaunching(_ note: Notification) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
        #endif
        setupMenus()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        quickMenu.delegate = self
        status.menu = quickMenu
        main.toggleService = { [weak self] in self?.toggleHome() }
        model.render = { [weak self] in self?.render() }
        model.forceRefresh = { [weak self] in self?.main.render(force: true) }
        model.problem = { [weak self] text in
            if self?.main.window?.isVisible == true && NSApp.isActive { UI.message(text, warning: true) }
            else { self?.notify(text) }
        }
        model.notify = { [weak self] in self?.notify($0) }
        Task { await local.prepare(); render() }
        let center = NotificationCenter.default
        for notification in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector:#selector(visibilityChanged(_:)), name:notification, object:main.window)
        }
        model.observe()
        show(.overview)
        render()
        if !model.startupIssue.isEmpty { UI.message(model.startupIssue, warning: true) }
        log.info("Window ready")
    }

    private func render() {
        let menu = model.menu
        let image = NSImage(systemSymbolName: menu.icon, accessibilityDescription: menu.summary)
        image?.isTemplate = true
        status.button?.image = image
        status.button?.toolTip = "HomoProxy  \(menu.summary)"
        if model.foreground { main.render() }
    }
    func applicationDidBecomeActive(_ notification:Notification) { visibilityChanged(notification) }
    func applicationDidResignActive(_ notification:Notification) { visibilityChanged(notification) }
    func applicationDidHide(_ notification:Notification) { visibilityChanged(notification) }
    func applicationDidUnhide(_ notification:Notification) { visibilityChanged(notification) }

    @objc private func visibilityChanged(_ note:Notification) {
        guard status != nil, let window = main.window else { return }
        let visible = note.name != NSWindow.willCloseNotification && NSApp.isActive && !NSApp.isHidden &&
            window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        model.setForeground(visible)
        if visible { main.render() }
    }
    private func notify(_ reason: String) {
        let content = UNMutableNotificationContent()
        content.title = "HomoProxy"
        content.body = reason
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "gateway", content: content, trigger: nil))
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(nil); return true
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func show(_ page: Page?) {
        if let page { main.show(page) }
        main.showWindow(nil)
        main.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc func toggleHome() {
        if model.homeRequested {
            NSApp.activate()
            let reason = model.running ? "DHCP 和 VM 网关将一起停止。已接管设备可能断网。" :
                "网口恢复后，家庭服务和 DHCP 将保持关闭。"
            guard UI.answer("停止家庭服务？", message:reason,accept:"停止",destructive:true) else { return }
            model.run { try await self.model.command(.stop) }
        } else if !model.connected || (try? model.settings.validated()) == nil {
            show(.gateway)
        } else {
            model.run { try await self.model.command(.start) }
        }
    }
    @objc func toggleDHCP() {
        NSApp.activate()
        let pausing = model.status.dhcpEnabled
        if pausing {
            let reason = model.running ? "设备将无法获取或续用地址。网关继续运行。" :
                "网口恢复后，网关只转发流量，DHCP 保持暂停。"
            guard UI.answer("暂停 DHCP？", message:reason,accept:"暂停",destructive:true) else { return }
        } else {
            var message = "请确认 Mac 已使用固定 IP，主路由器已关闭 DHCP，新地址池避开了旧租约。"
            if !model.status.traffic.running {
                message += "\n\n代理尚未就绪，已接管设备可能无法上网。直连设备仍使用主路由器。"
            }
            guard UI.answer("启用 DHCP？",message:message,accept:"已确认，启用") else { return }
        }
        model.run { try await self.model.command(pausing ? .pauseDhcp : .enableDhcp, confirmed: !pausing) }
    }
    @objc func toggleTunnel() {
        if local.connected { local.stop(); render(); return }
        guard model.connected, (try? model.settings.validated()) != nil else { show(.gateway); return }
        NSApp.activate()
        model.run { try await self.model.startLocal() }
    }

    @objc private func openPage(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String { show(Page(rawValue: name)) }
        else { show(nil) }
    }
    private func addPage(_ page: Page, to menu: NSMenu, key: String = "") {
        let item = menu.addItem(withTitle: page.rawValue, action: #selector(openPage(_:)), keyEquivalent: key)
        item.target = self; item.representedObject = page.rawValue
        item.image = NSImage(systemSymbolName: page.icon, accessibilityDescription: nil)
    }

    @objc private func toggleDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        NSApp.activate()
        model.run { UI.done(try await self.model.toggleDevice(id)) }
    }

    @objc private func selectNode(_ sender: NSMenuItem) {
        guard let group = sender.representedObject as? String else { return }
        let target = sender.title
        model.run { try await self.model.selectNode(group:group,node:target) }
    }

    private func addShortcuts(to menu: NSMenu) {
        let devices = model.deviceShortcuts
        if !devices.isEmpty {
            let choices = NSMenu(title:"设备接管")
            choices.autoenablesItems = false
            for device in devices {
                let item = choices.addItem(withTitle:device.title,action:#selector(toggleDevice(_:)),keyEquivalent:"")
                item.target = self
                item.representedObject = device.id
                item.image = NSImage(systemSymbolName:device.icon,accessibilityDescription:nil)
                item.toolTip = device.id
                item.isEnabled = model.connected && !model.busy
                item.state = device.selected ? .on : .off
            }
            menu.addItem(withTitle:choices.title,action:nil,keyEquivalent:"").submenu = choices
        }
        for group in model.manualGroups {
            let options = NSMenu(title:group.tag)
            options.autoenablesItems = false
            for candidate in group.candidates {
                let item = options.addItem(withTitle:candidate,action:#selector(selectNode(_:)),keyEquivalent:"")
                item.target = self
                item.representedObject = group.tag
                item.state = candidate == group.selected ? .on : .off
                item.isEnabled = !model.busy
            }
            menu.addItem(withTitle:group.tag,action:nil,keyEquivalent:"").submenu = options
        }
        if !devices.isEmpty || !model.manualGroups.isEmpty { menu.addItem(.separator()) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let values = model.menu
        if menu === quickMenu {
            menu.addItem(withTitle: values.summary, action: nil, keyEquivalent: "").isEnabled = false
            if model.running {
                menu.addItem(withTitle: "\(model.devices.count) 台设备    DHCP \(model.dhcpName)", action: nil, keyEquivalent: "").isEnabled = false
            }
            menu.addItem(.separator())
            menu.addItem(withTitle: "打开 HomoProxy", action: #selector(openPage(_:)), keyEquivalent: "").target = self
            for page in [Page.devices, .connections, .gateway, .profile, .rules, .logs] { addPage(page, to: menu) }
            menu.addItem(.separator())
        }
        addShortcuts(to: menu)
        let actions = [
            (values.gatewayTitle, #selector(toggleHome), true),
            (values.dhcpTitle, #selector(toggleDHCP), values.dhcpAllowed),
            (values.tunnelTitle, #selector(toggleTunnel), true)
        ]
        for (title, action, enabled) in actions {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled && !model.busy
        }
        if menu === quickMenu {
            menu.addItem(.separator())
            let quit = menu.addItem(withTitle: "退出管理界面", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            quit.toolTip = "保留正在运行的家庭服务"
        }
    }

    private func setupMenus() {
        let bar = NSMenu()
        func submenu(_ name: String, menu: NSMenu? = nil) -> NSMenu {
            let result = menu ?? NSMenu(title: name)
            bar.addItem(withTitle: name, action: nil, keyEquivalent: "").submenu = result
            return result
        }
        let app = submenu("HomoProxy")
        app.addItem(withTitle: "关于 HomoProxy", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        addPage(.gateway, to: app, key: ",")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 HomoProxy", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出管理界面", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("编辑")
        for (title, action, key) in [("撤销","undo:","z"),("重做","redo:","Z"),("剪切","cut:","x"),("拷贝","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        edit.addItem(.separator())
        edit.addItem(withTitle: "查找", action: #selector(MainWindow.focusSearch(_:)), keyEquivalent: "f")
        let view = submenu("显示")
        let sidebar = view.addItem(withTitle: "显示边栏", action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
        sidebar.keyEquivalentModifierMask = [.command, .control]
        view.addItem(.separator())
        for (i,page) in Page.allCases.enumerated() { addPage(page, to: view, key: String(i+1)) }
        _ = submenu("服务", menu: serviceMenu)
        serviceMenu.delegate = self
        let window = submenu("窗口")
        window.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "打开主窗口", action: #selector(openPage(_:)), keyEquivalent: "0").target = self
        NSApp.windowsMenu = window
        NSApp.mainMenu = bar
    }
}

extension NSApplication {
    @MainActor var manager: AppDelegate? { delegate as? AppDelegate }
}
