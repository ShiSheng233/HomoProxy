import AppKit

/// DNS for the sing-box profile, in the shape of Surge's DNS window: the
/// servers on the left, local mappings on the right. It edits only the
/// profile's `dns` member; everything else in the document stays as typed.
@MainActor final class DNSSheet: Screen, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private var settings = DNSSettingsViewModel(profile: "")
    private var original = DNSSettingsViewModel(profile: "")
    private let followDefault = NSButton(radioButtonWithTitle: "跟随网关默认", target: nil, action: nil)
    private let custom = NSButton(radioButtonWithTitle: "自定义服务器", target: nil, action: nil)
    private let servers = GroupSection("服务器")
    private let mappings = GroupSection("本地映射")
    private let table = NSTableView()
    private let problem = UI.text("", 12, .medium, .systemRed)
    private let finalPicker = NSPopUpButton()
    private lazy var addServer = ActionButton("添加服务器", symbol: "plus") { [weak self] in self?.appendServer() }
    private lazy var addMapping = ActionButton("", symbol: "plus", role: .icon) { [weak self] in self?.appendMapping() }
    private lazy var removeMapping = ActionButton("", symbol: "minus", role: .icon) { [weak self] in self?.deleteMapping() }
    private lazy var cancel = ActionButton("取消") { [weak self] in self?.dismiss(nil) }
    private lazy var apply = ActionButton("应用", primary: true) { [weak self] in self?.save() }
    private var addressFields: [NSTextField: Int] = [:]
    private static let kinds: [(DNSSettingsViewModel.Kind, String)] = [
        (.udp, "UDP"), (.tcp, "TCP"), (.https, "HTTPS"), (.tls, "TLS"), (.quic, "QUIC"), (.h3, "HTTP/3")
    ]

    override func loadView() {
        super.loadView()
        settings = DNSSettingsViewModel(profile: model.workspace.profile)
        original = settings
        let heading = UI.row([IconTile("server.rack", size: 30, tint: Page.profile.accent), UI.text("DNS", 17, .semibold), UI.spacer()], spacing: 10)
        for radio in [followDefault, custom] {
            radio.target = self
            radio.action = #selector(changeMode(_:))
        }
        followDefault.toolTip = DNSSettingsViewModel.defaultDescription
        finalPicker.target = self
        finalPicker.action = #selector(chooseFinal)
        finalPicker.setAccessibilityLabel("默认服务器")
        finalPicker.widthAnchor.constraint(lessThanOrEqualToConstant: 200).isActive = true

        for (id, title, width) in [("domain", "域名", 170.0), ("address", "地址", 150.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = 80
            table.addTableColumn(column)
        }
        table.style = .inset
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("本地映射")
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.fixedHeight(250)
        addMapping.toolTip = "添加映射"
        removeMapping.toolTip = "移除所选映射"
        mappings.setTrailing([addMapping, removeMapping])
        mappings.setRows([scroll], padding: 0)

        let rest = NSView()
        rest.setContentHuggingPriority(.init(1), for: .vertical)
        let left = UI.column([servers, rest], spacing: 0)
        let right = UI.column([mappings], spacing: 14)
        let columns = UI.row([left, right], spacing: 16)
        columns.alignment = .top
        columns.distribution = .fillEqually
        problem.isSelectable = false
        problem.lineBreakMode = .byTruncatingTail
        let buttons = UI.row([problem, UI.spacer(), cancel, apply], spacing: 8)
        cancel.keyEquivalent = "\u{1b}"
        display([heading, UI.card([columns], padding: 14), buttons])
        rebuildForm()
    }

    // MARK: State

    private var editable: Bool { settings.editable && !model.busy }

    private func rebuildForm() {
        followDefault.state = settings.mode == .profile ? .on : .off
        custom.state = settings.mode == .custom ? .on : .off
        for control in [followDefault, custom] { control.isEnabled = editable }
        buildServers()
        table.reloadData()
        updateControls()
    }

    private func updateControls() {
        let custom = settings.mode == .custom
        addMapping.isEnabled = editable && custom
        removeMapping.isEnabled = editable && custom && table.selectedRow >= 0
        table.isEnabled = editable && custom
        table.alphaValue = custom ? 1 : 0.5
        let message = settings.reason ?? settings.validationMessage
        problem.stringValue = message ?? ""
        problem.textColor = settings.reason != nil ? .secondaryLabelColor : .systemRed
        problem.toolTip = message
        apply.isEnabled = editable && settings.validationMessage == nil && settings != original
    }

    private func buildServers() {
        addressFields.removeAll()
        var rows: [NSView] = [UI.row([followDefault, UI.spacer()]), UI.row([custom, UI.spacer()])]
        if settings.mode == .custom {
            for (index, server) in settings.servers.enumerated() where server.kind != .hosts {
                rows.append(serverRow(server, index: index))
            }
            let usable = settings.servers.filter { $0.kind != .hosts }
            finalPicker.removeAllItems()
            for server in usable {
                finalPicker.addItem(withTitle: server.address.isEmpty ? server.tag : server.address)
                finalPicker.lastItem?.representedObject = server.tag
            }
            if let index = usable.firstIndex(where: { $0.tag == settings.final }) { finalPicker.selectItem(at: index) }
            finalPicker.isEnabled = editable && !usable.isEmpty
            addServer.isEnabled = editable
            rows.append(UI.row([addServer, UI.spacer()]))
            if !usable.isEmpty {
                let label = UI.text("默认", 12, .regular, .secondaryLabelColor)
                label.isSelectable = false
                rows.append(UI.row([label, UI.spacer(), finalPicker], spacing: 10))
            }
        }
        servers.setRows(rows)
    }

    private func serverRow(_ server: DNSSettingsViewModel.Server, index: Int) -> NSView {
        guard server.editable, let kindIndex = Self.kinds.firstIndex(where: { $0.0 == server.kind }) else {
            let name = UI.text(server.kind.rawValue.uppercased(), 12, .semibold, .secondaryLabelColor)
            let value = UI.text(server.address.isEmpty ? server.tag : server.address, 12, .medium, mono: true)
            return UI.row([name.fixedWidth(64), value, UI.spacer()], spacing: 8)
        }
        let kind = NSPopUpButton()
        kind.controlSize = .small
        kind.addItems(withTitles: Self.kinds.map(\.1))
        kind.selectItem(at: kindIndex)
        kind.tag = index
        kind.target = self
        kind.action = #selector(changeKind(_:))
        kind.isEnabled = editable
        kind.setAccessibilityLabel("协议")
        kind.fixedWidth(82)
        let field = UI.field(server.address, placeholder: placeholder(server.kind))
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.controlSize = .small
        field.delegate = self
        field.isEnabled = editable
        field.setAccessibilityLabel("服务器地址")
        addressFields[field] = index
        let remove = ActionButton("", symbol: "minus.circle", role: .icon) { [weak self] in self?.deleteServer(index) }
        remove.toolTip = "移除服务器"
        remove.isEnabled = editable
        return UI.row([kind, field, remove], spacing: 6)
    }

    private func placeholder(_ kind: DNSSettingsViewModel.Kind) -> String {
        switch kind {
        case .https, .h3: "dns.google"
        case .tls, .quic: "1.1.1.1"
        default: "223.5.5.5"
        }
    }

    #if DEBUG
    /// Fills the form with sample servers and mappings for the offline gallery.
    func previewCustom() {
        settings.mode = .custom
        settings.servers = [.init(tag: "dns-1", kind: .https, address: "dns.alidns.com"),
                            .init(tag: "dns-2", kind: .udp, address: "223.5.5.5")]
        settings.final = "dns-1"
        settings.hosts = [.init(domain: "nas.home", addresses: ["192.168.1.10"]),
                          .init(domain: "printer.home", addresses: ["192.168.1.129"])]
        rebuildForm()
    }
    #endif

    // MARK: Actions

    @objc private func changeMode(_ sender: NSButton) {
        settings.mode = sender === custom ? .custom : .profile
        if settings.mode == .custom, settings.servers.allSatisfy({ $0.kind == .hosts }) { appendServer(reveal: false) }
        rebuildForm()
        servers.revealContent(y: 4)
    }

    private func appendServer(reveal: Bool = true) {
        let tag = DNSSettingsViewModel.newServerTag(existing: settings.servers.map(\.tag))
        settings.servers.append(.init(tag: tag, kind: .udp))
        if settings.final == nil { settings.final = tag }
        rebuildForm()
        if reveal, let field = addressFields.first(where: { $0.value == settings.servers.count - 1 })?.key {
            view.window?.makeFirstResponder(field)
        }
    }

    private func deleteServer(_ index: Int) {
        guard settings.servers.indices.contains(index) else { return }
        let tag = settings.servers.remove(at: index).tag
        if settings.final == tag { settings.final = settings.servers.first { $0.kind != .hosts }?.tag }
        rebuildForm()
    }

    @objc private func changeKind(_ sender: NSPopUpButton) {
        guard settings.servers.indices.contains(sender.tag), Self.kinds.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.servers[sender.tag].kind = Self.kinds[sender.indexOfSelectedItem].0
        updateControls()
    }

    @objc private func chooseFinal() {
        settings.final = finalPicker.selectedItem?.representedObject as? String
        updateControls()
    }

    func controlTextDidChange(_ note: Notification) {
        guard let field = note.object as? NSTextField, let index = addressFields[field],
              settings.servers.indices.contains(index) else { return }
        settings.servers[index].address = field.stringValue.trimmed
        updateControls()
    }

    private func appendMapping() {
        settings.hosts.append(.init(domain: "", addresses: []))
        table.reloadData()
        let row = settings.hosts.count - 1
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.editColumn(0, row: row, with: nil, select: true)
        updateControls()
    }

    private func deleteMapping() {
        let rows = table.selectedRowIndexes.filteredIndexSet { settings.hosts.indices.contains($0) }
        guard !rows.isEmpty else { return }
        for row in rows.reversed() { settings.hosts.remove(at: row) }
        table.reloadData()
        updateControls()
    }

    private func save() {
        guard settings.validationMessage == nil else { problem.shake(); return }
        let next = settings
        let model = model
        model.run { [weak self] in
            try await model.saveDNS(next)
            self?.dismiss(nil)
            UI.done("DNS 已更新")
        }
    }

    override func render(force: Bool) {
        guard isViewLoaded else { return }
        updateControls()
    }

    // MARK: Mappings table

    func numberOfRows(in tableView: NSTableView) -> Int { settings.mode == .custom ? settings.hosts.count : 0 }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard settings.hosts.indices.contains(row), let id = column?.identifier.rawValue else { return nil }
        let mapping = settings.hosts[row]
        let field = NSTextField(string: id == "domain" ? mapping.domain : mapping.addresses.joined(separator: ", "))
        field.isBordered = false
        field.drawsBackground = false
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.placeholderString = id == "domain" ? "nas.home" : "192.168.1.10"
        field.isEditable = editable
        field.lineBreakMode = .byTruncatingTail
        field.tag = row
        field.identifier = .init(id)
        field.target = self
        field.action = #selector(editMapping(_:))
        field.setAccessibilityLabel(id == "domain" ? "域名" : "地址")
        return field
    }

    @objc private func editMapping(_ sender: NSTextField) {
        guard settings.hosts.indices.contains(sender.tag) else { return }
        let text = sender.stringValue.trimmed
        if sender.identifier?.rawValue == "domain" {
            settings.hosts[sender.tag].domain = text
        } else {
            settings.hosts[sender.tag].addresses = text.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
        }
        updateControls()
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }
}
