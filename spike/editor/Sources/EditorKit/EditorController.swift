import AppKit

/// Owns the TextKit 1 stack and keeps styling in step with edits and selection.
///
/// Model: every paragraph is styled with its markers hidden, except the
/// paragraph(s) touched by the selection, which are "revealed". After each
/// edit or selection change we restyle only the paragraphs that were edited,
/// the previously revealed paragraph, and the newly revealed one.
public final class EditorController: NSObject, NSTextViewDelegate, NSTextStorageDelegate, NSLayoutManagerDelegate {
    public let textView: EditorTextView
    public let styler = MarkdownStyler()

    private var revealed: NSRange?
    private var pending: [NSRange] = []
    private var isStyling = false

    private var textStorage: NSTextStorage { textView.textStorage! }
    private var layoutManager: NSLayoutManager { textView.layoutManager! }

    public init(text: String) {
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

        storage.delegate = self
        layout.delegate = self
        textView.delegate = self
        textView.typingAttributes = styler.baseAttributes

        isStyling = true
        storage.beginEditing()
        styleParagraphs(in: NSRange(location: 0, length: storage.length), active: nil)
        storage.endEditing()
        isStyling = false
    }

    // MARK: - Edits and selection

    public func textStorage(_ ts: NSTextStorage, didProcessEditing mask: NSTextStorageEditActions,
                            range edited: NSRange, changeInLength delta: Int) {
        guard mask.contains(.editedCharacters), !isStyling else { return }
        revealed = revealed.map { adjust($0, edited: edited, delta: delta, length: ts.length) }
        pending = pending.map { adjust($0, edited: edited, delta: delta, length: ts.length) }
        pending.append(edited)
    }

    public func textDidChange(_ notification: Notification) { refresh() }
    public func textViewDidChangeSelection(_ notification: Notification) { refresh() }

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

    // MARK: - Hiding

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

    // MARK: - Range helpers

    private func clamp(_ r: NSRange, _ length: Int) -> NSRange {
        let loc = min(max(r.location, 0), length)
        return NSRange(location: loc, length: min(r.length, length - loc))
    }

    /// Moves a pre-edit range into post-edit coordinates, growing it if the edit overlaps.
    private func adjust(_ r: NSRange, edited: NSRange, delta: Int, length: Int) -> NSRange {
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

/// Text view that keeps a comfortable measure (line length) and centres it.
/// The container extends past the column into the right margin (the overhang),
/// giving revealed markers room without rewrapping.
public final class EditorTextView: NSTextView {
    public var measure: CGFloat = 680

    public override func setFrameSize(_ newSize: NSSize) {
        let column = min(measure, max(200, newSize.width - 96))
        let inset = max(48, ((newSize.width - column) / 2).rounded(.down))
        let rightMargin = newSize.width - inset - column
        let overhang = max(0, min(column * 0.3, rightMargin - 12))

        if textContainerInset.width != inset {
            textContainerInset = NSSize(width: inset, height: 64)
        }
        if let c = textContainer as? ColumnTextContainer,
           c.columnWidth != column || c.size.width != column + overhang {
            c.columnWidth = column
            c.size = NSSize(width: column + overhang, height: CGFloat.greatestFiniteMagnitude)
        }
        super.setFrameSize(newSize)
    }
}
