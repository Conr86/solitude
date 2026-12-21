import AppKit

public extension NSAttributedString.Key {
    /// Characters carrying this attribute get null glyphs (see EditorController).
    static let solitudeHidden = NSAttributedString.Key("SolitudeHidden")
    /// Every Markdown marker carries this, hidden or not (used for wrap measurement).
    static let solitudeMarker = NSAttributedString.Key("SolitudeMarker")
}

/// The editor's colours: muted body text, with the paragraph being written
/// in full strength. Light and dark values for each.
public enum EditorColors {
    /// Body text away from the cursor.
    public static let body = dynamic(light: 0x4B5563, dark: 0x9CA3AF)
    /// The paragraph holding the cursor.
    public static let focused = dynamic(light: 0x030712, dark: 0xD1D5DB)
    public static let heading = dynamic(light: 0x111827, dark: 0xF3F4F6)
    /// Text inside quotation marks.
    public static func dialogue(_ color: DialogueColor) -> NSColor {
        switch color {
        case .blue: dialogueBlue
        case .teal: dialogueTeal
        case .green: dialogueGreen
        case .amber: dialogueAmber
        case .rose: dialogueRose
        case .violet: dialogueViolet
        }
    }
    private static let dialogueBlue = dynamic(light: 0x0369A1, dark: 0x38BDF8)
    private static let dialogueTeal = dynamic(light: 0x0F766E, dark: 0x2DD4BF)
    private static let dialogueGreen = dynamic(light: 0x15803D, dark: 0x4ADE80)
    private static let dialogueAmber = dynamic(light: 0xB45309, dark: 0xFBBF24)
    private static let dialogueRose = dynamic(light: 0xBE123C, dark: 0xFB7185)
    private static let dialogueViolet = dynamic(light: 0x6D28D9, dark: 0xA78BFA)
    /// The rule in the margin beside the paragraph holding the cursor.
    public static let focusRule = dynamic(light: 0xE5E7EB, dark: 0x374151)
    /// "Write something…" in an empty document.
    public static let placeholder = dynamic(light: 0xADB5BD, dark: 0x6B7280)

    static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return rgb(isDark ? dark : light)
        }
    }

    private static func rgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// Applies fonts/colours for a paragraph's spans and hides or reveals its markers.
@MainActor
public final class MarkdownStyler {
    public var bodySize: CGFloat = 18
    /// Line height as a multiple of the font size.
    public var lineHeight: CGFloat = 1.75
    /// Whether body text is muted away from the cursor. If not, it's all in full strength.
    public var focusParagraph = true
    /// The colour of quoted speech, or nil to leave it untinted.
    public var dialogue: DialogueColor? = .blue

    public init() {
        Self.registerFonts()
    }

    /// Libre Baskerville, bundled with EditorKit. Falls back to the system
    /// serif if the font couldn't be registered.
    func serif(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let name = switch weight {
        case .bold, .heavy, .black: "LibreBaskerville-Bold"
        case .semibold: "LibreBaskerville-SemiBold"
        case .medium: "LibreBaskerville-Medium"
        default: "LibreBaskerville-Regular"
        }
        if let font = NSFont(name: name, size: size) { return font }
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        guard let d = system.fontDescriptor.withDesign(.serif),
              let f = NSFont(descriptor: d, size: size) else { return system }
        return f
    }

    private static let fontsRegistered: Bool = {
        let urls = Bundle.module.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") ?? []
        // Already registered (a second styler, or tests) also counts as success.
        return !urls.isEmpty && urls.allSatisfy { url in
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil) || NSFont(name: "LibreBaskerville-Regular", size: 12) != nil
        }
    }()

    private static func registerFonts() {
        _ = fontsRegistered
    }

    var baseParagraphStyle: NSParagraphStyle {
        let ps = NSMutableParagraphStyle()
        let font = serif(bodySize)
        ps.lineHeightMultiple = lineHeight * bodySize / NSLayoutManager().defaultLineHeight(for: font)
        ps.paragraphSpacing = bodySize * 1.0
        return ps
    }

    public var baseAttributes: [NSAttributedString.Key: Any] {
        [
            .font: serif(bodySize),
            .foregroundColor: focusParagraph ? EditorColors.body : EditorColors.focused,
            .paragraphStyle: baseParagraphStyle,
        ]
    }

    /// For the empty-document hint: the body font, in the placeholder colour.
    public var placeholderAttributes: [NSAttributedString.Key: Any] {
        [.font: serif(bodySize), .foregroundColor: EditorColors.placeholder]
    }

    private func headingFont(_ level: Int) -> NSFont {
        let (scale, weight): (CGFloat, NSFont.Weight) = switch level {
        case 1: (2.0, .bold)
        case 2: (1.333, .bold)
        case 3: (1.111, .semibold)
        default: (1.0, .semibold)
        }
        return serif((bodySize * scale).rounded(), weight: weight)
    }

    /// Quoted speech: from an opening quote to its close, or to the end of
    /// the paragraph if it doesn't close there.
    private static let dialogue = try! NSRegularExpression(
        pattern: "(?:[\"\u{201C}][^\"\u{201D}]*[\"\u{201D}])+|[\"\u{201C}][^\"\u{201D}]*$")

    /// `revealed` is the paragraph holding the cursor: its markers show and
    /// its text is in full strength.
    public func style(_ ts: NSTextStorage, paragraph pr: NSRange, revealed: Bool) {
        guard pr.length > 0 else { return }
        ts.setAttributes(baseAttributes, range: pr)
        if revealed { ts.addAttribute(.foregroundColor, value: EditorColors.focused, range: pr) }
        var isHeading = false

        for span in MarkdownScanner.scan(ts.string as NSString, paragraph: pr) {
            switch span.kind {
            case .heading(let level):
                isHeading = true
                let font = headingFont(level)
                ts.addAttribute(.font, value: font, range: pr)
                ts.addAttribute(.foregroundColor, value: EditorColors.heading, range: pr)
                let ps = baseParagraphStyle.mutableCopy() as! NSMutableParagraphStyle
                ps.paragraphSpacingBefore = level == 1 ? 0 : font.pointSize * 1.0
                ps.paragraphSpacing = font.pointSize * 0.6
                ps.lineHeightMultiple = 1.1
                ts.addAttribute(.paragraphStyle, value: ps, range: pr)

            case .blockquote:
                let ps = baseParagraphStyle.mutableCopy() as! NSMutableParagraphStyle
                ps.firstLineHeadIndent = 28
                ps.headIndent = 28
                ts.addAttribute(.paragraphStyle, value: ps, range: pr)
                if !(revealed && focusParagraph) { ts.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: pr) }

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
        if !isHeading, let dialogue { tintDialogue(ts, paragraph: pr, color: EditorColors.dialogue(dialogue)) }
    }

    /// Dialogue keeps its tint even in the focused paragraph. Markers inside it
    /// keep their own colour, and no kerning, so revealing them can't rewrap.
    private func tintDialogue(_ ts: NSTextStorage, paragraph pr: NSRange, color: NSColor) {
        let text = ts.string as NSString
        var content = pr
        if NSMaxRange(content) > 0, text.character(at: NSMaxRange(content) - 1) == 0x0A { content.length -= 1 }
        for match in Self.dialogue.matches(in: ts.string, range: content) {
            ts.enumerateAttribute(.solitudeMarker, in: match.range) { marker, sub, _ in
                guard marker == nil else { return }
                ts.addAttribute(.foregroundColor, value: color, range: sub)
                ts.addAttribute(.kern, value: -0.025 * bodySize, range: sub)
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
