import AppKit
import UniformTypeIdentifiers

/// Serialize reviews off the UI thread. Superseded edits waiting in this queue
/// skip the parse entirely, even if a large review is still finishing.
private actor ProfileReviewer {
    func review(_ text: String, fileRouting: Bool) throws -> ProfileReview {
        try Task.checkCancellation()
        return try ProfileReview(text, fileRouting: fileRouting)
    }

    func validateSubscription(_ text: String) throws {
        try Task.checkCancellation()
        try ProfileReview.validateSubscription(text)
    }
}

@MainActor final class ProfileScreen: Screen, NSTextViewDelegate, NSTextFieldDelegate {
    private let editor = ProfileCodeView(usingTextLayoutManager: false)
    private let reviewer = ProfileReviewer()
    private var reviewTask: Task<Void, Never>?
    private var canApply = false
    private var needsInitialReview = false
    private var accessSummary: String?
    private var canReuseAccess = false
    private var issue: String?
    private let routing = NSSwitch()
    private var fileRouting: Bool { routing.state == .on }
    private let hint = UI.text("", 12, .regular, .secondaryLabelColor)
    private lazy var references: ActionButton = ActionButton("", symbol: "list.bullet") { [weak self] in
        guard let self else { return }
        self.editor.showNotes(from: self.references)
    }
    private let url = NSSecureTextField()
    private let automatic = NSButton(checkboxWithTitle:"每小时更新",target:nil,action:nil)
    private let notice = UI.text("",12,.medium,.secondaryLabelColor)
    private var loaded: Workspace?
    private var editing = false
    private var previewedURL: String?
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
        editor.configure()
        editor.delegate = self
        editor.onInspect = { [weak self] note in self?.explain(note) }
        editor.ensureReviewed = { [weak self] in self?.reviewBeforeTyping() }
        editor.onLocked = { [weak self] reason in self?.setHint(reason) }
        editor.compositionChanged = { [weak self] in
            self?.edited()
            self?.review(deferred: true)
        }
        file.documentView = editor
        let heading = UI.row([IconTile("slider.horizontal.3", size: 30, tint: Page.profile.accent),
                              UI.text("编辑配置", 17, .semibold), UI.spacer(), notice], spacing: 10)
        notice.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let subscription = UI.card([
            UI.heading("antenna.radiowaves.left.and.right", "订阅", tint: Page.profile.accent, trailing: [automatic]),
            UI.row([url, refreshButton, UI.spacer()], spacing: 8)
        ], padding: 14)
        hint.isSelectable = false
        hint.alignment = .right
        hint.setContentCompressionResistancePriority(.init(200), for: .horizontal)
        references.isHidden = true
        references.imagePosition = .imageLeading
        references.toolTip = "查看受影响的字段并跳转到原文"
        routing.controlSize = .small
        routing.target = self
        routing.action = #selector(changeRouting)
        routing.setAccessibilityLabel("按配置文件路由")
        routing.toolTip = "开启后仅使用配置文件中的路由规则。"
        let routingLabel = UI.text("按配置文件路由", 12)
        routingLabel.isSelectable = false
        routingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let routingControl = UI.row([routingLabel, routing], spacing: 6)
        let source = UI.card([
            UI.heading("curlybraces", "sing-box", tint: Page.profile.accent, trailing: [hint, references, routingControl, load]),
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
        reviewTask?.cancel()
        super.viewWillDisappear()
    }

    private func setHint(_ text: String, error: Bool = false) {
        hint.stringValue = text
        hint.toolTip = text.isEmpty ? nil : text
        hint.textColor = error ? .systemRed : .secondaryLabelColor
    }

    private func explain(_ inspected: ProfileReview.Note?) {
        if let inspected { setHint(inspected.reason, error: inspected.blocking) }
        else if let issue { setHint(issue, error: true) }
        else { setHint(editor.notes.first(where: \.informational)?.reason ?? "") }
    }

    @objc private func changeRouting() {
        if !fileRouting {
            editor.switchMode(fileRouting: false)
            edited()
            review(modeChange: true)
            return
        }
        // Never show an unconfirmed mode as enabled, including after Escape.
        routing.state = .off
        guard let window = view.window, window.isVisible, !applying else { return }
        let before = editor.string
        UI.confirm("按配置文件路由？", message: "按原文件顺序匹配。设备指定出口、应用分流和内置规则将停用。",
                   accept: "开启", in: window) { [weak self] in
            guard let self, !self.applying, self.editor.string.utf8.elementsEqual(before.utf8) else { return }
            self.routing.state = .on
            self.editor.switchMode(fileRouting: true)
            self.edited()
            self.review(modeChange: true)
        }
    }

    private func reviewBeforeTyping() {
        guard needsInitialReview else { return }
        reviewTask?.cancel()
        finishReview(Result { try ProfileReview(editor.string, fileRouting: fileRouting) })
    }

    private func review(deferred: Bool = false, modeChange: Bool = false) {
        reviewTask?.cancel()
        reviewTask = nil
        canApply = false
        needsInitialReview = !deferred && !modeChange
        accessSummary = nil
        issue = nil
        references.isEnabled = false
        if !deferred { references.isHidden = true }
        setHint("")
        refreshControls()
        guard !editor.hasMarkedText() else { return }
        if model.isPreview && !deferred {
            finishReview(Result { try ProfileReview(editor.string, fileRouting: fileRouting) })
            return
        }
        reviewTask = Task { [weak self, reviewer, fileRouting] in
            do {
                if deferred { try await Task.sleep(for: .milliseconds(230)) }
                guard !Task.isCancelled, let source = self?.editor.string else { return }
                let result = try await reviewer.review(source, fileRouting: fileRouting)
                guard !Task.isCancelled, let self, !self.editor.hasMarkedText(),
                      self.editor.string.utf8.elementsEqual(source.utf8) else { return }
                self.finishReview(.success(result))
            } catch {
                guard !Task.isCancelled else { return }
                self?.finishReview(.failure(error))
            }
        }
    }

    private func finishReview(_ result: Result<ProfileReview, Error>) {
        reviewTask = nil
        needsInitialReview = false
        switch result {
        case .success(let review):
            guard editor.install(review) else {
                finishReview(.failure(Validation.message("受管字段的位置已改变，请撤销改动或整体替换配置。")))
                return
            }
            let blocking = review.notes.filter(\.blocking).count
            canApply = blocking == 0
            accessSummary = review.accessSummary
            issue = review.notes.first(where: \.blocking)?.reason
            let count = review.notes.count
            let label = review.notes.contains(where: \.informational) ? "\(count) 项提示" : "接管 \(count) 项"
            references.title = blocking == 0 ? label : "\(blocking) 项需修改"
            references.contentTintColor = blocking == 0 ? nil : .systemRed
            explain(editor.inspectedNote)
        case .failure(let error):
            if case let Validation.message(message) = error { issue = message }
            else { issue = "请检查 JSON 格式。" }
            editor.annotate(editor.locks)
            references.title = "接管 \(editor.locks.count) 项"
            references.contentTintColor = nil
            setHint(issue ?? "", error: true)
        }
        references.isHidden = editor.notes.isEmpty
        references.isEnabled = true
        references.setAccessibilityLabel(references.title + "，查看字段")
        refreshControls()
    }

    func textView(_ textView: NSTextView, shouldChangeTextInRanges affectedRanges: [NSValue],
                  replacementStrings: [String]?) -> Bool {
        editor.permits(affectedRanges.map(\.rangeValue), replacements: replacementStrings)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        editor.inspectSelection()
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
        saveButton.isEnabled = canApply && !applying && !downloading && !model.busy
        refreshButton.isEnabled = !applying && !model.isPreview
        undoButton.isEnabled = !applying && model.workspace.previousProfile != nil
        close.isEnabled = !applying
        reset.isEnabled = !applying
        load.isEnabled = !applying && !model.isPreview
        automatic.isEnabled = !applying
        routing.isEnabled = !applying && !downloading && !editor.hasMarkedText() && !needsInitialReview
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
        loaded = item; editor.replaceSource(item.profile); url.stringValue = item.subscription
        routing.state = item.fileRouting == true ? .on : .off
        canReuseAccess = true
        automatic.state = item.autoUpdate ? .on : .off
        editing = false; previewedURL = nil
        showNotice(model.needsApply ? "已保存在本机，尚未应用" :
            item.updated.map { "已更新 " + formatTime(Int64($0.timeIntervalSince1970)) } ?? "")
        review()
    }
    private func edited() {
        cancelDownload()
        editing = true
        showNotice("待应用")
    }
    func textDidChange(_ notification: Notification) {
        let replaced = editor.recordChange()
        if replaced {
            routing.state = .off
            canReuseAccess = false
            editor.annotate([])
        }
        edited()
        review(deferred: !replaced)
    }
    func controlTextDidChange(_ notification: Notification) { edited() }
    @objc private func automaticChanged() {
        editing = true
        if requestID == nil { showNotice("待应用") }
    }
    private func stage(_ text: String, from source: String? = nil) {
        editor.replaceSource(text)
        routing.state = .off
        canReuseAccess = false
        if source == nil { url.stringValue = ""; automatic.state = .off }
        editing = true; previewedURL = source
        showNotice("待应用")
        review()
    }
    private func importFile() {
        guard !model.isPreview, !applying else { return }
        cancelDownload()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, .plainText] + [UTType(filenameExtension: "jsonc")].compactMap { $0 }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let info = try file.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey])
            guard info.isRegularFile == true, (info.fileSize ?? Int.max) <= 2_097_152 else { throw Validation.message("配置文件不能超过 2 MB。") }
            let bytes = try Data(contentsOf: file)
            let source = String(decoding: bytes, as: UTF8.self)
            guard source.utf8.elementsEqual(bytes) else { throw Validation.message("请使用 UTF-8 配置文件。") }
            stage(source)
        } catch let Validation.message(message) {
            showNotice(message, error: true)
        } catch {
            showNotice("无法读取文件，请选择 UTF-8 配置。", error: true)
        }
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
        downloadTask = Task { [weak self, reviewer] in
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
                try await reviewer.validateSubscription(text)
                guard !Task.isCancelled, let self, self.requestID == request,
                      self.url.stringValue.trimmed.utf8.elementsEqual(source.utf8),
                      self.editor.string.utf8.elementsEqual(original.utf8) else { return }
                self.stage(text, from: source)
            } catch {
                guard !Task.isCancelled, let self, self.requestID == request else { return }
                if case let Validation.message(message) = error {
                    self.showNotice(message, error: true)
                } else {
                    self.showNotice("无法获取订阅。", error: true)
                }
            }
        }
    }
    private func restore() {
        guard !applying, let source = model.workspace.previousProfile else { return }
        cancelDownload()
        stage(source)
    }
    private func apply() {
        guard canApply, !model.busy, !applying, requestID == nil, !editor.hasMarkedText() else { return }
        let source = editor.string, subscription = url.stringValue.trimmed
        let auto = automatic.state == .on
        let mode = fileRouting
        if !subscription.isEmpty && !(previewedURL ?? model.workspace.subscription).utf8.elementsEqual(subscription.utf8) {
            showNotice("请先获取并预览订阅。", error: true); return
        }
        let saved = model.workspace
        let reuse = canReuseAccess && saved.allowEndpointAccess == true && saved.subscription.utf8.elementsEqual(subscription.utf8) &&
            (saved.fileRouting == true) == mode && saved.profile.utf8.elementsEqual(source.utf8)
        if let summary = accessSummary, !reuse {
            guard let window = view.window, window.isVisible else { return }
            UI.confirm("允许端点访问？", message: summary, accept: "允许并应用", destructive: true, in: window) { [weak self] in
                guard let self, self.canApply, self.editor.string.utf8.elementsEqual(source.utf8),
                      self.url.stringValue.trimmed.utf8.elementsEqual(subscription.utf8), self.fileRouting == mode,
                      (self.automatic.state == .on) == auto else { return }
                self.commit(source, subscription: subscription, auto: auto, access: true, mode: mode)
            }
            return
        }
        commit(source, subscription: subscription, auto: auto, access: accessSummary != nil, mode: mode)
    }

    private func commit(_ source: String, subscription: String, auto: Bool, access: Bool, mode: Bool) {
        guard !model.busy, !applying, requestID == nil else { return }
        applying = true
        refreshControls()
        model.run { [self] in
            do {
                try await model.updateProfile(source, subscription: subscription, automatic: auto,
                                              allowEndpointAccess: access, fileRouting: mode)
                applying = false
                loadCurrent()
                if presentingViewController != nil { dismiss(nil) }
            } catch {
                applying = false
                refreshControls()
                if case let Validation.message(message) = error {
                    showNotice(message, error: true)
                } else {
                    showNotice("配置未能应用，请检查并重试。", error: true)
                }
            }
        }
    }
    override func render(force: Bool) {
        guard let loaded else { return }
        let current = model.workspace
        if !applying && !editing && url.stringValue == loaded.subscription &&
            (loaded.profile != current.profile || loaded.subscription != current.subscription ||
             loaded.autoUpdate != current.autoUpdate || loaded.updated != current.updated ||
             loaded.fileRouting != current.fileRouting || loaded.allowEndpointAccess != current.allowEndpointAccess) {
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
