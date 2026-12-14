import AppKit

public extension NSAttributedString.Key {
    /// Characters carrying this attribute get null glyphs (see EditorController).
    static let solitudeHidden = NSAttributedString.Key("SolitudeHidden")
    /// Every Markdown marker carries this, hidden or not (used for wrap measurement).
    static let solitudeMarker = NSAttributedString.Key("SolitudeMarker")
}

/// Applies fonts/colours for a paragraph's spans and hides or reveals its markers.
@MainActor
public final class MarkdownStyler {
    public var bodySize: CGFloat = 18

    public init() {}

    func serif(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        guard let d = system.fontDescriptor.withDesign(.serif),
              let f = NSFont(descriptor: d, size: size) else { return system }
        return f
    }

    var baseParagraphStyle: NSParagraphStyle {
        let ps = NSMutableParagraphStyle()
        ps.lineHeightMultiple = 1.3
        ps.paragraphSpacing = bodySize * 0.6
        return ps
    }

    public var baseAttributes: [NSAttributedString.Key: Any] {
        [
            .font: serif(bodySize),
            .foregroundColor: NSColor.textColor,
            .paragraphStyle: baseParagraphStyle,
        ]
    }

    private func headingFont(_ level: Int) -> NSFont {
        let scale: CGFloat = switch level {
        case 1: 1.6
        case 2: 1.35
        case 3: 1.15
        default: 1.0
        }
        return serif((bodySize * scale).rounded(), weight: .semibold)
    }

    public func style(_ ts: NSTextStorage, paragraph pr: NSRange, revealed: Bool) {
        guard pr.length > 0 else { return }
        ts.setAttributes(baseAttributes, range: pr)

        for span in MarkdownScanner.scan(ts.string as NSString, paragraph: pr) {
            switch span.kind {
            case .heading(let level):
                let font = headingFont(level)
                ts.addAttribute(.font, value: font, range: pr)
                let ps = baseParagraphStyle.mutableCopy() as! NSMutableParagraphStyle
                ps.paragraphSpacingBefore = font.pointSize * 0.8
                ps.lineHeightMultiple = 1.1
                ts.addAttribute(.paragraphStyle, value: ps, range: pr)

            case .blockquote:
                let ps = baseParagraphStyle.mutableCopy() as! NSMutableParagraphStyle
                ps.firstLineHeadIndent = 28
                ps.headIndent = 28
                ts.addAttribute(.paragraphStyle, value: ps, range: pr)
                ts.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: pr)

            case .sceneBreak:
                ts.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: span.content)
                if !revealed {
                    let ps = baseParagraphStyle.mutableCopy() as! NSMutableParagraphStyle
                    ps.alignment = .center
                    ps.paragraphSpacingBefore = bodySize * 0.6
                    ts.addAttribute(.paragraphStyle, value: ps, range: pr)
                    ts.addAttribute(.kern, value: bodySize * 0.6, range: span.content)
                }

            case .bold:
                applyTraits(ts, span.content, .bold)
            case .italic:
                applyTraits(ts, span.content, .italic)
            case .boldItalic:
                applyTraits(ts, span.content, [.bold, .italic])
            case .escape:
                break
            }

            for marker in span.markers {
                ts.addAttribute(.solitudeMarker, value: true, range: marker)
                if revealed {
                    ts.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: marker)
                } else {
                    ts.addAttribute(.solitudeHidden, value: true, range: marker)
                }
            }
        }
    }

    private func applyTraits(_ ts: NSTextStorage, _ range: NSRange, _ traits: NSFontDescriptor.SymbolicTraits) {
        guard range.length > 0 else { return }
        ts.enumerateAttribute(.font, in: range) { value, sub, _ in
            let font = value as? NSFont ?? serif(bodySize)
            let d = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
            ts.addAttribute(.font, value: NSFont(descriptor: d, size: font.pointSize) ?? font, range: sub)
        }
    }
}
