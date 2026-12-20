import AppKit

/// A short form in a document-modal sheet. Problems are reported next to
/// the fields, with a shake, instead of in a second alert. Return confirms
/// and Escape cancels, as in every Mac sheet.
@MainActor final class FormSheet: NSViewController, NSTextFieldDelegate {
    struct Invalid: Error {
        let message: String
        weak var field: NSView?
    }

    private let heading: String
    private let symbol: String
    private let tint: NSColor
    private let fields: [(String, NSView)]
    private let width: CGFloat
    private let actionTitle: String
    private let validate: () throws -> Void
    private let completion: () -> Void
    private let feedback = UI.text("", 12, .medium, .systemRed)
    private var card: Surface?
    private weak var flagged: NSView?

    init(_ title: String, symbol: String, tint: NSColor, fields: [(String, NSView)], width: CGFloat = 420,
         action: String = "保存", validate: @escaping () throws -> Void, completion: @escaping () -> Void) {
        self.heading = title; self.symbol = symbol; self.tint = tint; self.fields = fields
        self.width = width; self.actionTitle = action; self.validate = validate; self.completion = completion
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        view = root
        title = heading
        let tile = IconTile(symbol, size: 30, tint: tint)
        let name = UI.text(heading, 17, .semibold)
        name.isSelectable = false
        let top = UI.row([tile, name, UI.spacer()], spacing: 10)
        let form = UI.form(fields)
        form.column(at: 0).width = 84
        for (_, field) in fields {
            if let text = field as? NSTextField, text.isEditable { text.delegate = self }
        }
        let surface = UI.card([form], padding: Inset.card)
        card = surface
        feedback.isHidden = true
        feedback.cell?.wraps = true
        feedback.maximumNumberOfLines = 2
        let cancel = ActionButton("取消") { [weak self] in self?.dismiss(nil) }
        cancel.keyEquivalent = "\u{1b}"
        let confirm = ActionButton(actionTitle, role: .primary) { [weak self] in self?.commit() }
        for button in [cancel, confirm] { button.widthAnchor.constraint(greaterThanOrEqualToConstant: 76).isActive = true }
        let actions = UI.row([feedback, UI.spacer(), cancel, confirm], spacing: 10)
        let stack = UI.column([top, surface, actions], spacing: 16)
        root.addPinned(stack, inset: 20)
        root.widthAnchor.constraint(equalToConstant: width).isActive = true
        var chain = fields.map(\.1).filter { $0.canBecomeKeyView || $0 is NSControl }
        chain += [cancel, confirm]
        for (from, to) in zip(chain, chain.dropFirst()) { from.nextKeyView = to }
        preferredContentSize = root.fittingSize
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if let first = fields.map(\.1).first(where: { ($0 as? NSTextField)?.isEditable == true }) {
            view.window?.makeFirstResponder(first)
        }
    }

    func controlTextDidChange(_ notification: Notification) { clear() }

    private func clear() {
        guard !feedback.isHidden else { return }
        feedback.crossfadeNextChange(duration: Motion.Duration.exit)
        feedback.isHidden = true
        mark(flagged, invalid: false)
        flagged = nil
    }

    private func mark(_ view: NSView?, invalid: Bool) {
        guard let view else { return }
        view.wantsLayer = true
        view.layer?.cornerRadius = 6
        view.layer?.cornerCurve = .continuous
        view.layer?.borderWidth = invalid ? 1.5 : 0
        view.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.8).cgColor
    }

    private func commit() {
        do {
            try validate()
            dismiss(nil)
            completion()
        } catch let error as Invalid {
            report(error.message, field: error.field)
        } catch {
            report(error.localizedDescription, field: nil)
        }
    }

    private func report(_ message: String, field: NSView?) {
        mark(flagged, invalid: false)
        feedback.crossfadeNextChange()
        feedback.stringValue = message
        feedback.toolTip = message
        feedback.isHidden = false
        flagged = field
        mark(field, invalid: true)
        (field ?? card)?.shake()
        if let field { view.window?.makeFirstResponder(field) }
        NSAccessibility.post(element: feedback, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
