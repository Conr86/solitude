import AppKit

/// Keeps line breaks identical whether a paragraph's markers are hidden or revealed.
///
/// Every line is `columnWidth` wide, except lines with *visible* markers (the
/// revealed paragraph). For those we work out where the line would end if its
/// markers were hidden, then widen the line by the width of the markers on it.
/// The extra width spills into the right margin instead of pushing words down.
/// The container itself is wider than the column to leave room for that.
public final class ColumnTextContainer: NSTextContainer {
    /// Width of the writing column, including line fragment padding.
    public var columnWidth: CGFloat = 680

    public override var isSimpleRectangularTextContainer: Bool { false }

    public override func lineFragmentRect(forProposedRect proposedRect: NSRect,
                                          at characterIndex: Int,
                                          writingDirection baseWritingDirection: NSWritingDirection,
                                          remaining remainingRect: UnsafeMutablePointer<NSRect>?) -> NSRect {
        var rect = super.lineFragmentRect(forProposedRect: proposedRect, at: characterIndex,
                                          writingDirection: baseWritingDirection, remaining: remainingRect)
        let extra = layoutManager?.textStorage.map { revealedMarkerWidth($0, lineStart: characterIndex) } ?? 0
        rect.size.width = min(rect.width, columnWidth + extra)
        return rect
    }

    /// Width of the visible markers on the line starting at `lineStart`, where the
    /// line's extent is what it would be with all markers hidden.
    private func revealedMarkerWidth(_ ts: NSTextStorage, lineStart: Int) -> CGFloat {
        guard lineStart < ts.length else { return 0 }
        let text = ts.mutableString
        let para = MarkdownScanner.lineRange(text, text.paragraphRange(for: NSRange(location: lineStart, length: 0)))
        let rest = NSRange(location: lineStart, length: NSMaxRange(para) - lineStart)
        guard rest.length > 0, hasVisibleMarker(ts, in: rest) else { return 0 }

        // Strip markers from the rest of the paragraph, remembering where each kept char came from.
        let full = ts.attributedSubstring(from: rest)
        let stripped = NSMutableAttributedString()
        var sourceIndex: [Int] = []
        full.enumerateAttribute(.solitudeMarker, in: NSRange(location: 0, length: full.length)) { value, r, _ in
            guard value == nil else { return }
            stripped.append(full.attributedSubstring(from: r))
            sourceIndex.append(contentsOf: r.location..<NSMaxRange(r))
        }

        var indent: CGFloat = 0
        if let ps = ts.attribute(.paragraphStyle, at: lineStart, effectiveRange: nil) as? NSParagraphStyle {
            indent = lineStart == para.location ? ps.firstLineHeadIndent : ps.headIndent
        }

        // Where does the hidden line end?
        var lineEnd = rest.length
        if stripped.length > 0 {
            let available = Double(columnWidth - 2 * lineFragmentPadding - indent)
            let typesetter = CTTypesetterCreateWithAttributedString(stripped)
            let count = CTTypesetterSuggestLineBreak(typesetter, 0, available)
            if count < stripped.length {
                // Markers directly before the next line's first character belong to the next line.
                lineEnd = sourceIndex[count]
                while lineEnd > 0, full.attribute(.solitudeMarker, at: lineEnd - 1, effectiveRange: nil) != nil {
                    lineEnd -= 1
                }
            }
        }

        // Measure that same line as displayed (visible markers included, trailing
        // whitespace excluded since it may hang past the edge) and make the line
        // fragment exactly that wide. Any slack here could let one more word fit.
        let shown = NSMutableAttributedString(attributedString: full.attributedSubstring(from: NSRange(location: 0, length: lineEnd)))
        shown.enumerateAttribute(.solitudeHidden, in: NSRange(location: 0, length: shown.length), options: .reverse) { value, r, _ in
            if value != nil { shown.deleteCharacters(in: r) }
        }
        let trimmed = shown.string.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        let line = CTLineCreateWithAttributedString(shown.attributedSubstring(from: NSRange(location: 0, length: (trimmed as NSString).length)))
        let needed = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) + 2 * lineFragmentPadding + indent
        return max(0, needed - columnWidth) + 0.01
    }

    private func hasVisibleMarker(_ ts: NSTextStorage, in range: NSRange) -> Bool {
        var found = false
        ts.enumerateAttributes(in: range) { attrs, _, stop in
            if attrs[.solitudeMarker] != nil, attrs[.solitudeHidden] == nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }
}
