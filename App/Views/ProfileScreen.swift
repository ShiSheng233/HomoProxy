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
    private lazy var saveButton = ActionButton("应用配置",role:.primary) { [weak self] in self?.apply() }
    private lazy var refreshButton = ActionButton("获取订阅",symbol:"arrow.clockwise") { [weak self] in self?.download() }
    private lazy var undoButton = ActionButton("恢复上次配置") { [weak self] in self?.restore() }
    private lazy var load = ActionButton("导入文件",symbol:"square.and.arrow.down") { [weak self] in self?.importFile() }
    private lazy var close = ActionButton("取消") { [weak self] in self?.cancel() }
    private lazy var reset = ActionButton("还原") { [weak self] in self?.loadCurrent() }

    override func loadView() {
        super.loadView()
        url.placeholderString = "HTTPS 订阅地址"
        url.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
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
        let heading = UI.row([IconTile("slider.horizontal.3", size: 30, tint: Page.profile.accent),
                              UI.text("编辑配置", 17, .semibold), UI.spacer(), notice], spacing: 10)
        notice.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let subscription = UI.card([
            UI.heading("antenna.radiowaves.left.and.right", "订阅", tint: Page.profile.accent, trailing: [automatic]),
            UI.row([url, refreshButton, UI.spacer()], spacing: 8)
        ], padding: 14)
        let source = UI.card([
            UI.heading("curlybraces", "sing-box", tint: Page.profile.accent, trailing: [load]),
            code(file.fixedHeight(292))
        ], padding: 14)
        display([heading, subscription, source, UI.row([undoButton,UI.spacer(),reset,close,saveButton])])
        loadCurrent()
    }
    /// A recessed well for the JSON, the way code sits in Xcode's inspectors.
    private func code(_ scroll: NSView) -> NSView {
        let well = NSView()
        well.wantsLayer = true
        well.layer?.cornerRadius = Radius.control
        well.layer?.cornerCurve = .continuous
        well.layer?.backgroundColor = NSColor.labelColor.wash(0.04, dark: 0.08).cgColor
        well.layer?.borderWidth = 0.5
        well.layer?.borderColor = NSColor.labelColor.wash(0.08, dark: 0.12).cgColor
        well.addPinned(scroll, inset: 2)
        return well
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
        if notice.stringValue != text { notice.crossfadeNextChange() }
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

#if DEBUG
#Preview("代理配置", traits: .fixedLayout(width: 810, height: 670)) {
    ProfileScreen(.preview(.ready)) { _ in }
}
#endif
