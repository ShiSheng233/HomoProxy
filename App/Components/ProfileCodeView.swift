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
        // The leading gutter holds the lock beside each managed field.
        textContainerInset = NSSize(width: Self.gutter, height: 12)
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
        if length > 0 {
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
        func valid(_ range: NSRange) -> Bool {
            range.location >= 0 && range.location < length && range.length > 0 && range.length <= length - range.location
        }
        // Managed fields keep their syntax colors, only quieter, so they
        // read as owned by the app rather than disabled. The band and lock
        // drawn behind them carry the meaning.
        let managed = notes.filter { $0.locked && valid($0.range) }.map(\.range).sorted { $0.location < $1.location }
        for range in managed {
            manager.addTemporaryAttributes([.foregroundColor: Syntax.Kind.plain.color(muted: true)], forCharacterRange: range)
        }
        if length <= Self.highlightLimit {
            for token in Syntax.tokens(in: storage.string as NSString) {
                let muted = Self.contains(managed, token.range.location)
                manager.addTemporaryAttributes([.foregroundColor: token.kind.color(muted: muted)], forCharacterRange: token.range)
            }
        }
        // An error nested in an ignored block must remain visible.
        for (i, note) in notes.enumerated() where valid(note.range) {
            var style: [NSAttributedString.Key: Any] = [Self.marker: i]
            if note.blocking {
                style[.foregroundColor] = NSColor.systemRed
                style[.underlineStyle] = NSUnderlineStyle.single.rawValue
                style[.underlineColor] = NSColor.systemRed
            }
            manager.addTemporaryAttributes(style, forCharacterRange: note.range)
        }
        needsDisplay = true
        inspectSelection()
    }

    private static let gutter: CGFloat = 26
    /// Large subscriptions stay plain; the managed bands still show.
    private static let highlightLimit = 400_000

    private static func contains(_ sorted: [NSRange], _ location: Int) -> Bool {
        var low = 0, high = sorted.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let range = sorted[mid]
            if location < range.location { high = mid - 1 }
            else if location >= NSMaxRange(range) { low = mid + 1 }
            else { return true }
        }
        return false
    }

    /// A soft band behind every managed field in view, with a lock in the
    /// gutter on its first line. The field under the pointer deepens.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let manager = layoutManager, let container = textContainer, !notes.isEmpty else { return }
        let origin = textContainerOrigin
        let visible = manager.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let characters = manager.characterRange(forGlyphRange: visible, actualGlyphRange: nil)
        let length = textStorage?.length ?? 0
        let lock = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .medium))
        let tint = Page.profile.accent
        let locked = notes.enumerated().filter { $0.element.locked && $0.element.range.location >= 0 &&
            $0.element.range.length > 0 && NSMaxRange($0.element.range) <= length }
        for (i, note) in locked {
            let range = note.range
            guard NSIntersectionRange(range, characters).length > 0 || NSLocationInRange(characters.location, range) else { continue }
            // A field inside another managed field shares its band.
            if locked.contains(where: { $0.offset != i && NSIntersectionRange($0.element.range, range) == range &&
                                        $0.element.range != range }) { continue }
            let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var firstLine = NSRect.null
            var lastLine = NSRect.null
            manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                            in: container) { line, _ in
                if firstLine.isNull { firstLine = line }
                lastLine = line
            }
            guard !firstLine.isNull else { continue }
            // Start where the field starts and end at its longest line, not
            // at the container edge.
            var right = firstLine.maxX
            manager.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in right = max(right, used.maxX) }
            if firstLine != lastLine { right = max(right, lastLine.maxX) } else { right = firstLine.maxX }
            var box = NSRect(x: firstLine.minX, y: firstLine.minY, width: right - firstLine.minX, height: lastLine.maxY - firstLine.minY)
            box = box.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -5, dy: 0)
            box.size.height -= 1
            let hovered = inspected == i
            tint.wash(hovered ? 0.13 : 0.07, dark: hovered ? 0.2 : 0.11).setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            if let lock {
                let line = firstLine.offsetBy(dx: origin.x, dy: origin.y)
                let size = lock.size
                let mark = NSRect(x: (Self.gutter - size.width) / 2 - 1, y: line.midY - size.height / 2,
                                  width: size.width, height: size.height)
                let image = lock.copy() as? NSImage ?? lock
                image.isTemplate = true
                NSGraphicsContext.current?.saveGraphicsState()
                (hovered ? tint : NSColor.tertiaryLabelColor).set()
                image.draw(in: mark, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                mark.fill(using: .sourceAtop)
                NSGraphicsContext.current?.restoreGraphicsState()
            }
        }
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
        needsDisplay = true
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

/// Minimal JSON with comments coloring: keys, strings, literals, comments.
/// Punctuation and whitespace keep the plain color.
enum Syntax {
    enum Kind {
        case plain, key, string, literal, comment
        func color(muted: Bool) -> NSColor {
            let base: NSColor
            switch self {
            case .plain, .string: base = .labelColor
            case .key: base = Page.profile.accent
            case .literal: base = .hpPlum
            case .comment: base = .secondaryLabelColor
            }
            if !muted { return base }
            return self == .comment ? .tertiaryLabelColor : base.wash(0.5, dark: 0.55)
        }
    }
    struct Token { let range: NSRange; let kind: Kind }

    static func tokens(in text: NSString) -> [Token] {
        let n = text.length
        var result: [Token] = []
        var i = 0
        func at(_ k: Int) -> unichar { k < n ? text.character(at: k) : 0 }
        let quote = unichar(34), slash = unichar(47), star = unichar(42), backslash = unichar(92), newline = unichar(10)
        while i < n {
            let c = at(i)
            if c == quote {
                let start = i
                i += 1
                while i < n, at(i) != quote, at(i) != newline { i += at(i) == backslash ? 2 : 1 }
                i = min(n, i + 1)
                var j = i
                while j < n, [32, 9, 13, 10].contains(at(j)) { j += 1 }
                result.append(Token(range: NSRange(location: start, length: i - start), kind: at(j) == 58 ? .key : .string))
            } else if c == slash, at(i + 1) == slash {
                let start = i
                while i < n, at(i) != newline { i += 1 }
                result.append(Token(range: NSRange(location: start, length: i - start), kind: .comment))
            } else if c == slash, at(i + 1) == star {
                let start = i
                i += 2
                while i < n, !(at(i) == star && at(i + 1) == slash) { i += 1 }
                i = min(n, i + 2)
                result.append(Token(range: NSRange(location: start, length: i - start), kind: .comment))
            } else if (48...57).contains(c) || c == 45 || (97...122).contains(c) {
                let start = i
                while i < n, (48...57).contains(at(i)) || (97...122).contains(at(i)) || [45, 43, 46, 69].contains(at(i)) { i += 1 }
                let word = text.substring(with: NSRange(location: start, length: i - start))
                if word == "true" || word == "false" || word == "null" || Double(word) != nil {
                    result.append(Token(range: NSRange(location: start, length: i - start), kind: .literal))
                }
            } else {
                i += 1
            }
        }
        return result
    }
}
