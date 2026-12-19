import AppKit
import UniformTypeIdentifiers

@MainActor final class ProfileScreen: Screen, NSTextViewDelegate {
    private let editor = NSTextView()
    private let url = NSSecureTextField()
    private let automatic = NSButton(checkboxWithTitle:"每小时更新",target:nil,action:nil)
    private let notice = UI.text("",12,.medium,.secondaryLabelColor)
    private var loaded: Workspace?
    private var editing = false
    private var previewedURL: String?
    private var stripInbounds = false
    private lazy var saveButton = ActionButton("应用配置",primary:true) { [weak self] in self?.apply() }
    private lazy var refreshButton = ActionButton("获取订阅",symbol:"arrow.clockwise") { [weak self] in self?.download() }
    private lazy var undoButton = ActionButton("恢复上次配置") { [weak self] in self?.restore() }
    override func loadView() {
        super.loadView()
        url.placeholderString = "HTTPS 订阅地址"
        url.cell?.isScrollable = true
        url.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let load = ActionButton("导入文件",symbol:"square.and.arrow.down") { [weak self] in self?.importFile() }
        let reset = ActionButton("还原") { [weak self] in self?.loadCurrent() }
        let file = NSScrollView()
        file.hasVerticalScroller = true; file.hasHorizontalScroller = false
        file.borderType = .bezelBorder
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
        display([UI.card([UI.row([url,refreshButton]),UI.row([automatic,UI.spacer(),notice])]),
                 UI.row([UI.title("sing-box"),UI.spacer(),load]), file.fixedHeight(308),
                 UI.row([undoButton,UI.spacer(),reset,saveButton])])
        loadCurrent()
    }
    private func loadCurrent() {
        let item = model.workspace
        loaded = item; editor.string = item.profile; url.stringValue = item.subscription
        automatic.state = item.autoUpdate ? .on : .off
        editing = false; previewedURL = nil; stripInbounds = item.removeSubscriptionInbounds == true
        undoButton.isEnabled = item.previousProfile != nil
        notice.stringValue = item.updated.map { "已更新 " + $0.formatted(date:.abbreviated,time:.shortened) } ?? ""
    }
    func textDidChange(_ notification: Notification) { editing = true }
    private func stage(_ text: String, remote: Bool) throws {
        let imported = try ProxyProfile(text)
        let cleaned = try imported.prepared(removingInbounds: true)
        if cleaned.removed {
            guard UI.answer("忽略导入的网络入口？",message:"家庭网关和本机代理使用自己的入口。该订阅后续更新时沿用此设置。",accept:"忽略并预览") else { return }
        }
        stripInbounds = remote && cleaned.removed
        editor.string = cleaned.text
        if !remote { url.stringValue = ""; automatic.state = .off }
        editing = true; previewedURL = remote ? url.stringValue.trimmed : nil
        notice.stringValue = "待应用"
    }
    private func importFile() {
        guard !model.isPreview else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json,.plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let info = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
            guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= 2_097_152 else { throw Validation.message("配置文件不能超过 2 MB。") }
            try stage(String(contentsOf:file,encoding:.utf8),remote:false)
        } catch { UI.message(error.localizedDescription,warning:true) }
    }
    private func download() {
        guard !model.isPreview else { return }
        let source = url.stringValue.trimmed
        model.run {
            let text = try await Subscription.fetch(source)
            guard self.url.stringValue.trimmed == source else { return }
            try self.stage(text,remote:true)
        }
    }
    private func restore() {
        guard let source = model.workspace.previousProfile else { return }
        do { try stage(source,remote:false) }
        catch { UI.message(error.localizedDescription,warning:true) }
    }
    private func apply() {
        let source = editor.string, subscription = url.stringValue.trimmed
        let auto = automatic.state == .on
        if !subscription.isEmpty && (previewedURL ?? model.workspace.subscription) != subscription {
            UI.message("请先获取并预览订阅。"); return
        }
        model.run {
            try await self.model.updateProfile(source,subscription:subscription,automatic:auto,removeInbounds:self.stripInbounds)
            self.loadCurrent()
            if self.model.needsApply { self.notice.stringValue = "已保存在本机" }
        }
    }
    override func render(force: Bool) {
        if let loaded, !editing, url.stringValue == loaded.subscription, loaded.profile != model.workspace.profile { loadCurrent() }
        saveButton.isEnabled = !model.busy
        refreshButton.isEnabled = !model.busy && !model.isPreview
    }
}

@MainActor final class RulesScreen: Screen {
    private var key = ""
    override func render(force: Bool) {
        let groups = model.status.traffic.groups
        let next = "\(model.status.revision)" + groups.map { $0.tag+$0.selected }.joined()
        if !force && next == key { return }
        key = next
        let rules = model.settings.rules
        var sections = [NSView]()
        if !groups.isEmpty {
            var nodes: [NSView] = [UI.title("策略组")]
            for group in groups {
                if group.type == "selector" && !group.candidates.isEmpty {
                    let picker = NSPopUpButton()
                    picker.addItems(withTitles:group.candidates)
                    picker.selectItem(withTitle:group.selected)
                    picker.identifier = NSUserInterfaceItemIdentifier(group.tag)
                    picker.target = self; picker.action = #selector(switchNode)
                    nodes.append(UI.row([UI.text(group.tag),UI.spacer(),picker]))
                } else {
                    nodes.append(UI.link("arrow.triangle.2.circlepath",group.tag,group.selected))
                }
            }
            sections.append(UI.card(nodes))
        }
        let create = ActionButton("新建规则",symbol:"plus") { [weak self] in self?.edit(nil) }
        sections.append(UI.row([UI.title("例外规则"),UI.spacer(),create]))
        if rules.isEmpty { sections.append(UI.card([UI.text("跟随 sing-box 配置",13,.regular,.secondaryLabelColor)])) }
        for (i,r) in rules.enumerated() {
            let target = targetName(r.mac)
            let edit = ActionButton("编辑") { [weak self] in self?.edit(i) }
            let remove = ActionButton("删除") { [weak self] in
                guard let self, UI.answer("删除规则？",message:r.value,accept:"删除",destructive:true) else { return }
                var next = self.model.workspace; next.settings.rules.remove(at:i); self.save(next)
            }
            let up = ActionButton("",symbol:"arrow.up") { [weak self] in self?.move(i,by:-1) }
            let down = ActionButton("",symbol:"arrow.down") { [weak self] in self?.move(i,by:1) }
            up.toolTip = "上移"; down.toolTip = "下移"; up.isEnabled = i>0; down.isEnabled = i+1 < rules.count
            let description = UI.column([UI.text(r.value,14,.medium),UI.text(target,12,.regular,.secondaryLabelColor)],spacing:3,fill:false)
            sections.append(UI.card([UI.row([description,UI.spacer(),UI.text(r.outbound,13,.medium,.controlAccentColor),up,down,edit,remove],spacing:6)],padding:12))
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
    @objc private func switchNode(_ button: NSPopUpButton) {
        guard let group = button.identifier?.rawValue, let target = button.titleOfSelectedItem else { return }
        let model = model
        model.run { try await model.selectNode(group:group,node:target) }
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
        let accepted = UI.edit("分流规则",content:form) {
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
