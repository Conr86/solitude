import AppKit

/// Where the editor's text is kept. The editor reports each change to its text
/// as it happens, in UTF-16 positions, like `NSTextStorage.replaceCharacters(in:with:)`.
@MainActor
public protocol EditorBacking: AnyObject {
    func replaceCharacters(in range: NSRange, with string: String)
}

/// A change to the text that didn't come from the editor. A list of edits
/// applies in order, each to the text the previous one left.
public struct TextEdit: Equatable, Sendable {
    public var range: NSRange
    public var replacement: String

    public init(range: NSRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }
}

/// Owns the TextKit 1 stack and keeps styling in step with edits and selection.
///
/// Model: every paragraph is styled with its markers hidden, except the
/// paragraph(s) touched by the selection, which are "revealed". After each
/// edit or selection change we restyle only the paragraphs that were edited,
/// the previously revealed paragraph, and the newly revealed one.
@MainActor
public final class EditorController: NSObject {
    public let textView: EditorTextView
    public let styler = MarkdownStyler()
    /// Told about every change the user makes. Changes made by `apply(_:)` aren't echoed back.
    public weak var backing: (any EditorBacking)?

    private var revealed: NSRange?
    private var pending: [NSRange] = []
    private var isStyling = false
    private var isApplyingExternal = false

    private var textStorage: NSTextStorage { textView.textStorage! }
    private var layoutManager: NSLayoutManager { textView.layoutManager! }

    /// How the text looks and scrolls. Changing it restyles everything.
    public var settings: EditorSettings {
        didSet { if settings != oldValue { settingsChanged(from: oldValue) } }
    }

    public init(text: String, settings: EditorSettings = EditorSettings()) {
        self.settings = settings
        // Build the stack explicitly so we are on TextKit 1 from the start
        // (rather than relying on the `layoutManager` accessor downgrading it).
        let storage = NSTextStorage(string: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = ColumnTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false // EditorTextView sizes it
        layout.addTextContainer(container)

        textView = EditorTextView(frame: .zero, textContainer: container)
        super.init()

        styler.bodySize = settings.textSize
        styler.lineHeight = settings.lineHeight
        styler.focusParagraph = settings.focusParagraph
        styler.dialogue = settings.dialogue
        textView.showsFocusRule = settings.focusParagraph
        textView.measure = settings.columnWidth
        textView.typewriter = settings.typewriter
        textView.bodyLineHeight = settings.textSize * settings.lineHeight

        storage.delegate = self
        layout.delegate = self
        textView.delegate = self
        textView.typingAttributes = styler.baseAttributes
        textView.placeholderAttributes = styler.placeholderAttributes

        isStyling = true
        storage.beginEditing()
        styleParagraphs(in: NSRange(location: 0, length: storage.length), active: nil)
        storage.endEditing()
        isStyling = false
    }

    // MARK: - Changes from outside

    /// Applies changes made elsewhere (another window on the same document,
    /// later sync). The selection keeps its place in the text around it, and
    /// undo history is cleared, since its positions no longer line up.
    public func apply(_ edits: [TextEdit]) {
        guard !edits.isEmpty else { return }
        // Finish any IME composition first: its marked range can't survive the edit.
        if textView.hasMarkedText() { textView.unmarkText() }

        var selection = textView.selectedRanges.map(\.rangeValue)
        isApplyingExternal = true
        textStorage.beginEditing()
        for edit in edits {
            guard NSMaxRange(edit.range) <= textStorage.length else {
                assertionFailure("edit \(edit.range) is outside the text (\(textStorage.length))")
                break
            }
            textStorage.replaceCharacters(in: edit.range, with: edit.replacement)
            selection = selection.map { Self.transform($0, by: edit) }
        }
        textStorage.endEditing()
        isApplyingExternal = false

        textView.undoManager?.removeAllActions()
        textView.selectedRanges = selection.map { NSValue(range: $0) }
        refresh()
    }

    /// Where a selection ends up after an edit: it moves with the text around
    /// it, and collapses to the edit's start if its text was replaced.
    static func transform(_ r: NSRange, by edit: TextEdit) -> NSRange {
        func move(_ p: Int) -> Int {
            if p <= edit.range.location { return p }
            if p >= NSMaxRange(edit.range) { return p + edit.replacement.utf16.count - edit.range.length }
            return edit.range.location
        }
        let start = move(r.location)
        return NSRange(location: start, length: max(0, move(NSMaxRange(r)) - start))
    }

    // MARK: - Settings

    private func settingsChanged(from old: EditorSettings) {
        textView.showsFocusRule = settings.focusParagraph
        if settings.textSize != old.textSize || settings.lineHeight != old.lineHeight
            || settings.focusParagraph != old.focusParagraph || settings.dialogue != old.dialogue {
            styler.bodySize = settings.textSize
            styler.lineHeight = settings.lineHeight
            styler.focusParagraph = settings.focusParagraph
            styler.dialogue = settings.dialogue
            textView.typingAttributes = styler.baseAttributes
            textView.placeholderAttributes = styler.placeholderAttributes
            pending = [NSRange(location: 0, length: textStorage.length)]
            refresh()
            textView.needsDisplay = true
        }
        textView.measure = settings.columnWidth
        textView.typewriter = settings.typewriter
        textView.bodyLineHeight = settings.textSize * settings.lineHeight
        textView.settingsChanged()
    }

    // MARK: - Restyling

    private func refresh() {
        // Never restyle mid-composition: it would clobber the IME's marked-text attributes.
        guard !isStyling, !textView.hasMarkedText(), textStorage.editedMask.isEmpty else { return }

        let text = textStorage.string as NSString
        let active = text.paragraphRange(for: clamp(textView.selectedRange(), text.length))

        var ranges = pending
        pending = []
        if revealed != active {
            if let old = revealed { ranges.append(old) }
            ranges.append(active)
        }
        revealed = active
        textView.focusRange = active
        guard !ranges.isEmpty else { return }

        isStyling = true
        textStorage.beginEditing()
        for r in ranges { styleParagraphs(in: r, active: active) }
        textStorage.endEditing()
        isStyling = false

        for r in ranges {
            let r = clamp(r, textStorage.length)
            let para = text.paragraphRange(for: r)
            layoutManager.invalidateGlyphs(forCharacterRange: para, changeInLength: 0, actualCharacterRange: nil)
            layoutManager.invalidateLayout(forCharacterRange: para, actualCharacterRange: nil)
        }
        // Left alone, TextKit asks for a redraw only once it has laid the text
        // out again. If the view draws before then, the old colours can stay.
        // This also redraws the rule, which any edit can move.
        textView.needsDisplay = true
    }

    private func styleParagraphs(in range: NSRange, active: NSRange?) {
        let text = textStorage.string as NSString
        let span = text.paragraphRange(for: clamp(range, text.length))
        var loc = span.location
        repeat {
            let para = text.paragraphRange(for: NSRange(location: loc, length: 0))
            guard para.length > 0 else { break }
            let isActive = active.map { para.location >= $0.location && NSMaxRange(para) <= NSMaxRange($0) } ?? false
            styler.style(textStorage, paragraph: para, revealed: isActive)
            loc = NSMaxRange(para)
        } while loc < NSMaxRange(span)
    }

    // MARK: - Range helpers

    private func clamp(_ r: NSRange, _ length: Int) -> NSRange {
        let loc = min(max(r.location, 0), length)
        return NSRange(location: loc, length: min(r.length, length - loc))
    }

    /// Moves a pre-edit range into post-edit coordinates, growing it if the edit
    /// overlaps or touches it. `edited` and `delta` are as `NSTextStorage` reports
    /// them: the edited range after the edit, and the change in length.
    static func adjust(_ r: NSRange, edited: NSRange, delta: Int, length: Int) -> NSRange {
        let preEditEnd = NSMaxRange(edited) - delta
        var loc = r.location
        var end = NSMaxRange(r)
        if end < edited.location {
            // entirely before the edit
        } else if loc > preEditEnd {
            loc += delta
            end += delta
        } else {
            loc = min(loc, edited.location)
            end = max(end + delta, NSMaxRange(edited))
        }
        loc = min(max(loc, 0), length)
        end = min(max(end, loc), length)
        return NSRange(location: loc, length: end - loc)
    }
}

// MARK: - Edits and selection

extension EditorController: NSTextViewDelegate {
    public func textDidChange(_ notification: Notification) { refresh() }
    public func textViewDidChangeSelection(_ notification: Notification) { refresh() }
}

extension EditorController: @MainActor NSTextStorageDelegate {
    public func textStorage(_ ts: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions,
                            range edited: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !isStyling else { return }
        if !isApplyingExternal {
            // Everything outside `edited` is unchanged, so this one replacement
            // covers all the edits in the batch.
            let replaced = NSRange(location: edited.location, length: edited.length - delta)
            backing?.replaceCharacters(in: replaced, with: ts.mutableString.substring(with: edited))
        }
        revealed = revealed.map { Self.adjust($0, edited: edited, delta: delta, length: ts.length) }
        pending = pending.map { Self.adjust($0, edited: edited, delta: delta, length: ts.length) }
        pending.append(edited)
    }
}

// MARK: - Hiding

extension EditorController: @MainActor NSLayoutManagerDelegate {
    public func layoutManager(_ lm: NSLayoutManager,
                              shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                              properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                              characterIndexes charIndexes: UnsafePointer<Int>,
                              font aFont: NSFont,
                              forGlyphRange glyphRange: NSRange) -> Int {
        guard let ts = lm.textStorage else { return 0 }
        var newProps: [NSLayoutManager.GlyphProperty]?
        for i in 0..<glyphRange.length {
            let ci = charIndexes[i]
            guard ci < ts.length, ts.attribute(.solitudeHidden, at: ci, effectiveRange: nil) != nil else { continue }
            if newProps == nil { newProps = Array(UnsafeBufferPointer(start: props, count: glyphRange.length)) }
            newProps![i] = .controlCharacter
        }
        guard let newProps else { return 0 }
        newProps.withUnsafeBufferPointer { buf in
            lm.setGlyphs(glyphs, properties: buf.baseAddress!, characterIndexes: charIndexes,
                         font: aFont, forGlyphRange: glyphRange)
        }
        return glyphRange.length
    }

    /// Hidden characters are control characters with zero advancement. Unlike
    /// `.null` glyphs, these stay on their own line instead of being absorbed
    /// into the end of the previous line.
    public func layoutManager(_ lm: NSLayoutManager, shouldUse action: NSLayoutManager.ControlCharacterAction,
                              forControlCharacterAt charIndex: Int) -> NSLayoutManager.ControlCharacterAction {
        if let ts = lm.textStorage, charIndex < ts.length,
           ts.attribute(.solitudeHidden, at: charIndex, effectiveRange: nil) != nil {
            return .zeroAdvancement
        }
        return action
    }
}

/// Text view that keeps a comfortable measure (line length) and centres it.
/// The container extends past the column into the right margin (the overhang),
/// giving revealed markers room without rewrapping.
@MainActor
public final class EditorTextView: NSTextView {
    /// The column's width, at most. Call `settingsChanged()` after changing it.
    var measure: CGFloat = 680
    /// Keeps the line holding the caret halfway down the visible area while
    /// writing. Call `settingsChanged()` after changing it.
    var typewriter = false
    /// The height of a line of body text, in points.
    var bodyLineHeight: CGFloat = 0
    /// Shown, in these attributes, when there's no text.
    public var placeholder = "Write something…"
    var placeholderAttributes: [NSAttributedString.Key: Any] = [:]

    /// The paragraph(s) holding the cursor, marked by a rule in the left margin.
    /// Whoever sets this redraws the view.
    var focusRange: NSRange?
    /// Whether the rule is drawn.
    var showsFocusRule = true

    /// How far left of the text the rule sits.
    private let ruleOffset: CGFloat = 17

    private var textLeft: CGFloat {
        textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0)
    }

    public override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard showsFocusRule, let rule = focusRuleRect(), rule.intersects(rect) else { return }
        EditorColors.focusRule.setFill()
        rule.fill()
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty, !placeholder.isEmpty {
            let origin = NSPoint(x: textLeft, y: textContainerOrigin.y)
            (placeholder as NSString).draw(at: origin, withAttributes: placeholderAttributes)
        }
    }

    /// From the top of the focused paragraph's first line to the bottom of its
    /// last, not counting paragraph spacing.
    private func focusRuleRect() -> NSRect? {
        guard let focusRange, let lm = layoutManager, let container = textContainer,
              (string as NSString).length > 0 else { return nil }
        var used = NSRect.null
        if focusRange.length > 0 {
            let glyphs = lm.glyphRange(forCharacterRange: focusRange, actualCharacterRange: nil)
            lm.enumerateLineFragments(forGlyphRange: glyphs) { _, usedRect, _, _, _ in
                used = used.union(usedRect)
            }
        } else if lm.extraLineFragmentTextContainer === container {
            used = lm.extraLineFragmentUsedRect // an empty last line
        }
        guard !used.isNull else { return nil }
        return NSRect(x: textLeft - ruleOffset, y: used.minY + textContainerOrigin.y,
                      width: 1, height: used.height)
    }

    private var isSizing = false

    public override func setFrameSize(_ newSize: NSSize) {
        // NSTextView calls this again from inside super (sizing to its
        // container); only the outer call, with the real width, sets the column.
        if isSizing { return super.setFrameSize(newSize) }
        isSizing = true
        defer { isSizing = false }
        let column = min(measure, max(200, newSize.width - 96))
        let inset = max(48, ((newSize.width - column) / 2).rounded(.down))
        let rightMargin = newSize.width - inset - column
        let overhang = max(0, min(column * 0.3, rightMargin - 12))

        let insets = NSSize(width: inset, height: verticalInset)
        if textContainerInset != insets { textContainerInset = insets }
        if let c = textContainer as? ColumnTextContainer,
           c.columnWidth != column || c.size.width != column + overhang {
            c.columnWidth = column
            c.size = NSSize(width: column + overhang, height: CGFloat.greatestFiniteMagnitude)
        }
        super.setFrameSize(newSize)
    }

    // MARK: Typewriter scrolling

    /// The space above and below the text. For typewriter scrolling it's half
    /// the visible height, so even the first and last lines can sit halfway down.
    private var verticalInset: CGFloat {
        guard typewriter, let height = visibleHeight else { return 64 }
        return max(64, ((height - bodyLineHeight) / 2).rounded(.down))
    }

    /// The scroll view's height, not counting what the toolbar covers.
    private var visibleHeight: CGFloat? {
        guard let scroll = enclosingScrollView else { return nil }
        let insets = scroll.contentView.contentInsets
        return scroll.contentView.bounds.height - insets.top - insets.bottom
    }

    /// Fits the column and the space around it to the settings again, keeping
    /// the caret's line in view.
    func settingsChanged() {
        setFrameSize(frame.size)
        sizeToFit()
        scrollRangeToVisible(selectedRange())
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
        guard let clip = superview as? NSClipView else { return }
        clip.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipViewResized),
                                               name: NSView.frameDidChangeNotification, object: clip)
    }

    /// The text view only hears about width changes itself, but the space
    /// typewriter scrolling needs depends on the height.
    @objc private func clipViewResized(_ notification: Notification) {
        if typewriter { settingsChanged() }
    }

    /// AppKit calls this after typing, deleting and moving the caret, but not
    /// after a click, so clicking never moves the text under the mouse.
    public override func scrollRangeToVisible(_ range: NSRange) {
        guard typewriter, range.length == 0, let scroll = enclosingScrollView, let height = visibleHeight,
              let line = lineRect(at: range.location) else { return super.scrollRangeToVisible(range) }
        // The text may have just grown; without its new height the scroll would stop short.
        sizeToFit()
        let clip = scroll.contentView
        var bounds = clip.bounds
        // The view's frame needn't start at zero in the clip view.
        bounds.origin.y = (convert(line, to: clip).midY - height / 2 - clip.contentInsets.top).rounded()
        bounds = clip.constrainBoundsRect(bounds)
        guard bounds.origin != clip.bounds.origin else { return }
        clip.scroll(to: bounds.origin)
        scroll.reflectScrolledClipView(clip)
    }

    /// Where the line holding a caret at `location` is, in the view.
    private func lineRect(at location: Int) -> NSRect? {
        guard let lm = layoutManager, let container = textContainer else { return nil }
        lm.ensureLayout(for: container)
        let length = (string as NSString).length
        let rect: NSRect
        if location >= length, lm.extraLineFragmentTextContainer === container {
            rect = lm.extraLineFragmentUsedRect // an empty last line, or no text at all
        } else if length > 0 {
            let glyph = lm.glyphIndexForCharacter(at: min(location, length - 1))
            rect = lm.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        } else {
            return nil
        }
        return rect.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    /// Every change the user makes (typing, ⌃↩, paste, drop, services) asks
    /// this first. Text that `normalizingInsertedText` would change is turned
    /// away here and inserted again, normalised.
    public override func shouldChangeText(inRanges ranges: [NSValue], replacementStrings strings: [String]?) -> Bool {
        if let strings, strings.count == 1, ranges.count == 1 {
            let normal = normalizingInsertedText(strings[0])
            if normal != strings[0] {
                insertText(normal, replacementRange: ranges[0].rangeValue)
                return false
            }
        }
        return super.shouldChangeText(inRanges: ranges, replacementStrings: strings)
    }
}

/// Text on its way into the document, following docs/MARKDOWN.md:
///
/// - Line endings become `\n`, always.
/// - Text of two or more lines (a pasted passage, not a keystroke) follows the
///   import rules: blank lines (a bare `>` is one, inside a quote) are dropped and trailing spaces and tabs are
///   stripped, since paragraph spacing comes from styling. A line break at
///   the start or end is kept, as one, so the paste still starts or ends a
///   paragraph.
public func normalizingInsertedText(_ text: String) -> String {
    let normal = normalizingLineEndings(text)
    let lines = normal.split(separator: "\n", omittingEmptySubsequences: false)
    let kept = lines.compactMap { line -> Substring? in
        let trimmed = line[..<(line.lastIndex { $0 != " " && $0 != "\t" }.map { line.index(after: $0) } ?? line.startIndex)]
        return trimmed.isEmpty || trimmed == ">" ? nil : trimmed
    }
    guard kept.count >= 2 else { return normal }
    return (normal.hasPrefix("\n") ? "\n" : "") + kept.joined(separator: "\n") + (normal.hasSuffix("\n") ? "\n" : "")
}

/// `text` with `\r\n`, `\r`, U+2028 and U+2029 all turned into `\n`.
public func normalizingLineEndings(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    var afterCR = false
    for scalar in text.unicodeScalars {
        defer { afterCR = scalar == "\r" }
        switch scalar {
        case "\n" where afterCR: continue
        case "\r", "\u{2028}", "\u{2029}": out.append("\n")
        default: out.append(scalar)
        }
    }
    return String(out)
}
