import AppKit
import UniformTypeIdentifiers

@MainActor final class ProfileScreen: Screen, NSTextViewDelegate, NSTextFieldDelegate {
    private let editor = NSTextView()
    private let url = NSSecureTextField()
    private let automatic = NSButton(checkboxWithTitle:"每小时更新",target:nil,action:nil)
    private let notice = UI.text("",12,.medium,.secondaryLabelColor)
    private var loaded: Workspace?
    private var editing = false
    private var previewedURL: String?
    private var stripInbounds = false
    private var applying = false
    private var downloadTask: Task<Void, Never>?
    private var requestID: UUID?
    private lazy var saveButton = ActionButton("应用配置",primary:true) { [weak self] in self?.apply() }
    private lazy var refreshButton = ActionButton("获取订阅",symbol:"arrow.clockwise") { [weak self] in self?.download() }
    private lazy var undoButton = ActionButton("恢复上次配置") { [weak self] in self?.restore() }
    private lazy var load = ActionButton("导入文件",symbol:"square.and.arrow.down") { [weak self] in self?.importFile() }
    private lazy var close = ActionButton("取消") { [weak self] in self?.cancel() }
    private lazy var reset = ActionButton("还原") { [weak self] in self?.loadCurrent() }

    override func loadView() {
        super.loadView()
        url.placeholderString = "HTTPS 订阅地址"
        url.delegate = self
        automatic.target = self
        automatic.action = #selector(automaticChanged)
        url.cell?.isScrollable = true
        url.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        url.widthAnchor.constraint(lessThanOrEqualToConstant:360).isActive = true
        let urlWidth = url.widthAnchor.constraint(equalToConstant:360)
        urlWidth.priority = .defaultHigh; urlWidth.isActive = true
        close.keyEquivalent = "\u{1b}"
        let file = NSScrollView()
        file.hasVerticalScroller = true; file.hasHorizontalScroller = false
        file.borderType = .noBorder; file.scrollerStyle = .overlay; file.autohidesScrollers = true; file.drawsBackground = false
        editor.drawsBackground = false
        editor.isRichText = false
        editor.font = .monospacedSystemFont(ofSize:12,weight:.regular)
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.allowsUndo = true
        editor.textContainerInset = NSSize(width:10,height:12)
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.delegate = self
        editor.setAccessibilityLabel("sing-box 配置")
        file.documentView = editor
        display([UI.card([UI.row([UI.text("订阅",13,.medium), url, refreshButton, UI.spacer(), automatic])]),
                 UI.row([UI.title("sing-box"),notice,UI.spacer(),load]), UI.card([file.fixedHeight(304)],padding:10),
                 UI.row([undoButton,UI.spacer(),reset,close,saveButton])])
        loadCurrent()
    }
    override func viewWillDisappear() {
        cancelDownload()
        super.viewWillDisappear()
    }
    private func cancel() {
        guard !applying else { return }
        cancelDownload()
        if presentingViewController != nil { dismiss(nil) } else { loadCurrent() }
    }
    private func showNotice(_ text: String, error: Bool = false) {
        notice.stringValue = text
        notice.toolTip = text
        notice.textColor = error ? .systemRed : .secondaryLabelColor
    }
    private func refreshControls() {
        let downloading = requestID != nil
        let title = downloading ? "取消下载" : "获取订阅"
        if refreshButton.title != title {
            refreshButton.title = title
            refreshButton.image = NSImage(systemSymbolName: downloading ? "xmark.circle" : "arrow.clockwise",
                                          accessibilityDescription: nil)
        }
        saveButton.isEnabled = !applying && !downloading && !model.busy
        refreshButton.isEnabled = !applying && !model.isPreview
        undoButton.isEnabled = !applying && model.workspace.previousProfile != nil
        close.isEnabled = !applying
        reset.isEnabled = !applying
        load.isEnabled = !applying && !model.isPreview
        automatic.isEnabled = !applying
        url.isEnabled = !applying
        if editor.isEditable == applying { editor.isEditable = !applying }
    }
    private func cancelDownload() {
        guard requestID != nil else { return }
        requestID = nil
        downloadTask?.cancel()
        downloadTask = nil
        showNotice(editing ? "待应用" : "已取消下载")
        refreshControls()
    }
    private func loadCurrent() {
        guard !applying else { return }
        cancelDownload()
        let item = model.workspace
        loaded = item; editor.string = item.profile; url.stringValue = item.subscription
        automatic.state = item.autoUpdate ? .on : .off
        editing = false; previewedURL = nil; stripInbounds = item.removeSubscriptionInbounds == true
        showNotice(model.needsApply ? "已保存在本机，尚未应用" :
            item.updated.map { "已更新 " + formatTime(Int64($0.timeIntervalSince1970)) } ?? "")
        refreshControls()
    }
    private func edited() {
        cancelDownload()
        editing = true
        showNotice("待应用")
    }
    func textDidChange(_ notification: Notification) { edited() }
    func controlTextDidChange(_ notification: Notification) { edited() }
    @objc private func automaticChanged() {
        editing = true
        if requestID == nil { showNotice("待应用") }
    }
    private func stage(_ text: String, from source: String? = nil, request: UUID? = nil) throws {
        let imported = try ProxyProfile(text)
        let cleaned = try imported.prepared(removingInbounds: true)
        if cleaned.removed {
            guard UI.answer("忽略导入的网络入口？",message:"家庭网关和本机代理使用自己的入口。该订阅后续更新时沿用此设置。",accept:"忽略并预览") else {
                if requestID == request { showNotice(editing ? "待应用" : "") }
                return
            }
        }
        // An alert can run a nested event loop. Recheck after it returns.
        guard requestID == request, source == nil || source == url.stringValue.trimmed else { return }
        stripInbounds = source != nil && cleaned.removed
        editor.string = cleaned.text
        if source == nil { url.stringValue = ""; automatic.state = .off }
        editing = true; previewedURL = source
        showNotice("待应用")
    }
    private func importFile() {
        guard !model.isPreview, !applying else { return }
        cancelDownload()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json,.plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let info = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
            guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= 2_097_152 else { throw Validation.message("配置文件不能超过 2 MB。") }
            try stage(String(contentsOf:file,encoding:.utf8))
        } catch { UI.message(error.localizedDescription,warning:true) }
    }
    private func download() {
        guard !model.isPreview, !applying else { return }
        if requestID != nil {
            cancelDownload()
            return
        }
        let source = url.stringValue.trimmed
        let original = editor.string
        let request = UUID()
        requestID = request
        showNotice("正在获取订阅…")
        refreshControls()
        // Previewing is private to this sheet. It must never block the
        // household controls or commit a profile without an explicit Apply.
        downloadTask = Task { [weak self] in
            defer {
                if let self, self.requestID == request {
                    self.requestID = nil
                    self.downloadTask = nil
                    self.refreshControls()
                }
            }
            do {
                try Task.checkCancellation()
                let text = try await Subscription.fetch(source)
                guard !Task.isCancelled, let self, self.requestID == request,
                      self.url.stringValue.trimmed == source, self.editor.string == original else { return }
                try self.stage(text, from: source, request: request)
            } catch {
                guard !Task.isCancelled, let self, self.requestID == request else { return }
                self.showNotice(error.localizedDescription, error: true)
            }
        }
    }
    private func restore() {
        guard !applying, let source = model.workspace.previousProfile else { return }
        cancelDownload()
        do { try stage(source) }
        catch { UI.message(error.localizedDescription,warning:true) }
    }
    private func apply() {
        guard !model.busy, !applying, requestID == nil else { return }
        let source = editor.string, subscription = url.stringValue.trimmed
        let auto = automatic.state == .on
        if !subscription.isEmpty && (previewedURL ?? model.workspace.subscription) != subscription {
            showNotice("请先获取并预览订阅。", error: true); return
        }
        applying = true
        refreshControls()
        model.run { [self] in
            do {
                try await model.updateProfile(source, subscription: subscription, automatic: auto, removeInbounds: stripInbounds)
                applying = false
                loadCurrent()
                if presentingViewController != nil { dismiss(nil) }
            } catch {
                applying = false
                refreshControls()
                showNotice(error.localizedDescription, error: true)
            }
        }
    }
    override func render(force: Bool) {
        guard let loaded else { return }
        let current = model.workspace
        if !applying && !editing && url.stringValue == loaded.subscription &&
            (loaded.profile != current.profile || loaded.subscription != current.subscription ||
             loaded.autoUpdate != current.autoUpdate || loaded.updated != current.updated) {
            loadCurrent()
        } else {
            refreshControls()
        }
    }
}

@MainActor final class RulesScreen: Screen {
    private var key = ""
    private var editing = false
    private lazy var manage: ActionButton = ActionButton("编辑",symbol:"pencil") { [weak self] in
        guard let self else { return }
        self.editing.toggle()
        self.manage.title = self.editing ? "完成" : "编辑"
        self.render(force:true)
        self.scroll.contentView.revealContent(x:self.editing ? 5 : -5)
    }
    private lazy var create = ActionButton("新建规则",symbol:"plus") { [weak self] in self?.edit(nil) }

    override func render(force: Bool) {
        if titleActions.isEmpty { titleActions = [manage,create] }
        let next = "\(model.status.revision)"
        if !force && next == key { return }
        key = next
        let rules = model.settings.rules
        var sections = [NSView]()
        if rules.isEmpty {
            sections.append(UI.card([UI.text("跟随 sing-box 配置",13,.regular,.secondaryLabelColor)]))
        } else {
            var entries = [NSView]()
            for (i,r) in rules.enumerated() {
                let target = targetName(r.mac)
                if !entries.isEmpty { entries.append(UI.separator()) }
                let ordinal = UI.text("\(i + 1)",12,.medium,.secondaryLabelColor,mono:true).fixedWidth(22)
                let description = UI.column([UI.text(r.value,14,.medium),UI.text(target,12,.regular,.secondaryLabelColor)],spacing:3,fill:false)
                var line:[NSView] = [ordinal,description,UI.spacer(),UI.text(r.outbound,13,.medium,Page.rules.accent)]
                if editing {
                    let edit = ActionButton("",symbol:"pencil") { [weak self] in self?.edit(i) }
                    let remove = ActionButton("",symbol:"trash") { [weak self] in
                        guard let self, UI.answer("删除规则？",message:r.value,accept:"删除",destructive:true) else { return }
                        var next = self.model.workspace; next.settings.rules.remove(at:i); self.save(next)
                    }
                    let up = ActionButton("",symbol:"arrow.up") { [weak self] in self?.move(i,by:-1) }
                    let down = ActionButton("",symbol:"arrow.down") { [weak self] in self?.move(i,by:1) }
                    up.toolTip = "上移";down.toolTip = "下移";edit.toolTip = "编辑";remove.toolTip = "删除"
                    up.isEnabled = i>0;down.isEnabled = i+1<rules.count
                    line += [up,down,edit,remove]
                }
                entries.append(UI.row(line,spacing:8))
            }
            sections.append(UI.card(entries))
        }
        display(sections)
    }
    private func targetName(_ mac: String) -> String {
        if mac.isEmpty { return "全局" }
        if mac == "local" { return "本机" }
        return model.devices.first(where:{ $0.mac == mac })?.title(model.settings.devices[mac] ?? Policy()) ?? mac
    }
    private func move(_ i: Int, by delta: Int) {
        var w = model.workspace
        guard w.settings.rules.indices.contains(i+delta) else { return }
        w.settings.rules.swapAt(i,i+delta)
        save(w)
    }
    private func edit(_ index: Int?) {
        let original = index.map { model.settings.rules[$0] } ?? RoutingRule()
        let type = NSPopUpButton(), scope = NSPopUpButton(), node = NSPopUpButton()
        var scopes = ["","local"] + model.devices.map(\.mac)
        if !scopes.contains(original.mac) { scopes.append(original.mac) }
        for item in scopes {
            let choice = NSMenuItem(title:targetName(item),action:nil,keyEquivalent:"")
            choice.toolTip = item; scope.menu?.addItem(choice)
        }
        scope.selectItem(at:scopes.firstIndex(of:original.mac) ?? 0)
        let kinds: [String] = ["domain","domain_suffix","ip_cidr"]
        type.addItems(withTitles:["完整域名","域名后缀","IP 网段"])
        type.selectItem(at:kinds.firstIndex(of:original.kind) ?? 1)
        let field = UI.field(original.value,placeholder:"example.com")
        let tags = model.tags
        guard !tags.isEmpty else { UI.message("请先导入代理配置。"); return }
        node.addItems(withTitles:tags); node.selectItem(at:tags.firstIndex(of:original.outbound) ?? 0)
        let form = UI.form([("适用设备",scope),("匹配方式",type),("目标",field),("出口",node)])
        let accepted = UI.edit("分流规则",content:form,width:374) {
            if field.stringValue.trimmed.isEmpty { throw Validation.message("请输入域名或 IP 网段。") }
        }
        if accepted {
            var w = model.workspace
            let v = RoutingRule(mac:scopes[scope.indexOfSelectedItem],kind:kinds[type.indexOfSelectedItem],value:field.stringValue.trimmed,outbound:tags[node.indexOfSelectedItem])
            if let index { w.settings.rules[index] = v } else { w.settings.rules.append(v) }
            save(w)
        }
    }
}

#if DEBUG
#Preview("代理配置", traits: .fixedLayout(width: 810, height: 670)) {
    ProfileScreen(.preview(.ready)) { _ in }
}
#Preview("分流规则", traits: .fixedLayout(width: 810, height: 670)) {
    RulesScreen(.preview(.ready)) { _ in }
}
#endif
