import AppKit

/// Only the layout manager is annotated. The editor's string, undo history,
/// insertion point and pasted text remain independent of a review.
@MainActor final class ProfileCodeView: NSTextView, NSLayoutManagerDelegate, NSMenuDelegate {
    typealias Note = ProfileReview.Note
    private static let marker = NSAttributedString.Key("HomoProxy.profile.note")
    private var hoverArea: NSTrackingArea?
    private var inspected: Int?
    private var generation = 0
    private(set) var notes: [Note] = []
    private var edits = ProfileReview.Editing()
    var locks: [Note] { edits.locks }
    var inspectedNote: Note? { inspected.map { notes[$0] } }
    var onInspect: ((Note?) -> Void)?
    var onLocked: ((String) -> Void)?
    var ensureReviewed: (() -> Void)?
    var compositionChanged: (() -> Void)?

    func configure() {
        drawsBackground = false
        isRichText = false
        font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textColor = .textColor
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        allowsUndo = true
        textContainerInset = NSSize(width: 10, height: 12)
        isVerticallyResizable = true
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true
        layoutManager?.delegate = self
        setAccessibilityLabel("sing-box 配置")
    }

    // TextKit normally omits temporary attributes for offscreen drawing.
    nonisolated func layoutManager(_ layoutManager: NSLayoutManager,
                                  shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any],
                                  forDrawingToScreen toScreen: Bool, atCharacterIndex charIndex: Int,
                                  effectiveRange effectiveCharRange: NSRangePointer?) -> [NSAttributedString.Key: Any]? {
        attrs
    }

    func annotate(_ next: [Note]) {
        guard let manager = layoutManager, let storage = textStorage else { return }
        let length = storage.length
        if !notes.isEmpty, length > 0 {
            let all = NSRange(location: 0, length: length)
            for key in [Self.marker, .foregroundColor, .underlineStyle, .underlineColor] {
                manager.removeTemporaryAttribute(key, forCharacterRange: all)
            }
        }
        generation &+= 1
        inspected = nil
        toolTip = nil
        setAccessibilityHelp(nil)
        notes = next
        // An error nested in an ignored block must remain visible.
        for blocking in [false, true] {
            var attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: blocking ? NSColor.systemRed : NSColor.secondaryLabelColor
            ]
            if blocking {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attributes[.underlineColor] = NSColor.systemRed
            }
            for (i, note) in notes.enumerated() where note.blocking == blocking {
                let range = note.range
                guard range.location >= 0, range.location < length,
                      range.length > 0, range.length <= length - range.location else { continue }
                var style = note.informational ? [:] : attributes
                style[Self.marker] = i
                manager.addTemporaryAttributes(style, forCharacterRange: range)
            }
        }
        inspectSelection()
    }

    func replaceSource(_ source: String) {
        if hasMarkedText() { super.unmarkText() }
        string = source
        edits.replace(with: source)
        annotate([])
    }

    func install(_ review: ProfileReview) -> Bool {
        guard !hasMarkedText(), edits.install(review) else { return false }
        annotate(review.notes)
        return true
    }

    func switchMode(fileRouting: Bool) {
        edits.switchMode(fileRouting: fileRouting)
        annotate(locks)
    }

    private func refused(_ ranges: [NSRange]) {
        let protected = locks.last { note in
            ranges.contains { range in
                guard range.location != NSNotFound else { return false }
                if range.length == 0 { return NSLocationInRange(range.location, note.range) }
                return NSIntersectionRange(note.range, range).length > 0
            }
        }
        let reason = protected?.reason ?? "灰色字段由应用管理。"
        onLocked?(reason)
        setAccessibilityHelp(reason)
    }

    func permits(_ ranges: [NSRange], replacements: [String]?) -> Bool {
        guard let replacements else { return true }
        ensureReviewed?()
        let length = textStorage?.length ?? 0
        let whole = NSRange(location: 0, length: length)
        let wholeSelected = selectedRange() == whole && !hasMarkedText() &&
            undoManager?.isUndoing != true && undoManager?.isRedoing != true
        guard edits.propose(ranges, replacements: replacements, wholeSelected: wholeSelected) else {
            refused(ranges)
            return false
        }
        return true
    }

    // A composition can begin before the usual delegate callback. Never
    // install marked text inside a managed range, even temporarily.
    override func setMarkedText(_ value: Any, selectedRange selection: NSRange, replacementRange replacement: NSRange) {
        ensureReviewed?()
        let target = replacement.location != NSNotFound ? replacement : hasMarkedText() ? markedRange() : selectedRange()
        guard ProfileReview.shiftedLocks(locks, ranges: [target], lengths: [target.length], size: textStorage?.length ?? 0) != nil else {
            refused([target])
            return
        }
        super.setMarkedText(value, selectedRange: selection, replacementRange: replacement)
        if hasMarkedText() {
            _ = recordChange()
            compositionChanged?()
        }
    }

    override func unmarkText() {
        let wasMarked = hasMarkedText()
        super.unmarkText()
        if wasMarked {
            _ = recordChange()
            compositionChanged?()
        }
    }

    func recordChange() -> Bool {
        generation &+= 1
        switch edits.record(string) {
        case .changed: return false
        case .replaced: return true
        case .refused(let range):
            string = edits.text
            setSelectedRange(NSRange(location: range.location, length: 0))
            annotate(locks)
            refused([range])
            return false
        }
    }

    func inspectSelection() {
        inspect(at: selectedRange().location)
    }

    private func inspect(at offset: Int) {
        var match: Int?
        if !notes.isEmpty, offset >= 0, offset < (textStorage?.length ?? 0),
           let i = layoutManager?.temporaryAttribute(Self.marker, atCharacterIndex: offset, effectiveRange: nil) as? Int,
           notes.indices.contains(i) {
            match = i
        }
        guard match != inspected else { return }
        inspected = match
        let note = match.map { notes[$0] }
        let explanation = note.map { $0.path + "\n" + $0.reason }
        toolTip = explanation
        setAccessibilityHelp(explanation)
        onInspect?(note)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !notes.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        inspect(at: characterIndexForInsertion(at: point))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        inspectSelection()
    }

    private final class NoteMenu: NSMenu {
        var indexes = 0..<0
        var generation = 0
    }

    func showNotes(from button: NSButton) {
        guard !notes.isEmpty else { return }
        let menu = noteMenu(notes.indices)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
    }

    private func noteMenu(_ range: Range<Int>) -> NoteMenu {
        let menu = NoteMenu(title: "配置提示")
        menu.generation = generation
        menu.indexes = range
        menu.delegate = self
        menu.autoenablesItems = false
        return menu
    }

    // A large subscription can repeat the same managed setting for every
    // outbound. Create only the menu entries that are actually opened.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let menu = menu as? NoteMenu, menu.generation == generation, menu.items.isEmpty else { return }
        let range = menu.indexes
        let page = 30
        if range.count > page {
            let step = max(page, (range.count + page - 1) / page)
            for lower in stride(from: range.lowerBound, to: range.upperBound, by: step) {
                let upper = min(lower + step, range.upperBound)
                let item = menu.addItem(withTitle: "\(lower + 1) – \(upper)", action: nil, keyEquivalent: "")
                item.submenu = noteMenu(lower..<upper)
            }
            return
        }
        for i in range {
            let note = notes[i]
            let symbol = note.blocking ? "exclamationmark.triangle.fill" : note.informational ? "info.circle" : "lock"
            let item = MenuAction.item(note.path, symbol: symbol) { [weak self, generation] in
                guard let self, generation == self.generation, let size = self.textStorage?.length,
                      note.range.location >= 0, note.range.location < size,
                      note.range.length > 0, note.range.length <= size - note.range.location else { return }
                self.window?.makeFirstResponder(self)
                self.setSelectedRange(note.range)
                self.scrollRangeToVisible(note.range)
                self.inspectSelection()
            }
            item.subtitle = note.reason
            item.toolTip = note.reason
            menu.addItem(item)
        }
    }
}
