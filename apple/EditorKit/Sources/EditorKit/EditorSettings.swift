import CoreGraphics

/// How the editor looks and scrolls: what the user can change.
public struct EditorSettings: Equatable, Sendable {
    /// Body text size in points. Headings scale with it.
    public var textSize: CGFloat
    /// Line height as a multiple of the text size.
    public var lineHeight: CGFloat
    /// Width of the writing column, at most, in points.
    public var columnWidth: CGFloat
    /// Keeps the line being written halfway down the window.
    public var typewriter: Bool
    /// Marks the paragraph holding the cursor with a rule in the margin, and
    /// mutes the others.
    public var focusParagraph: Bool
    /// The colour of text inside quotation marks, or nil to leave it like the
    /// text around it.
    public var dialogue: DialogueColor?

    public init(textSize: CGFloat = 18, lineHeight: CGFloat = 1.75,
                columnWidth: CGFloat = 680, typewriter: Bool = false,
                focusParagraph: Bool = true, dialogue: DialogueColor? = .blue) {
        self.textSize = textSize
        self.lineHeight = lineHeight
        self.columnWidth = columnWidth
        self.typewriter = typewriter
        self.focusParagraph = focusParagraph
        self.dialogue = dialogue
    }
}

/// The colours dialogue can be in. Each has a light and a dark value, chosen
/// to read well on its background.
public enum DialogueColor: String, CaseIterable, Sendable {
    case blue, teal, green, amber, rose, violet

    public var name: String { rawValue.capitalized }
}
