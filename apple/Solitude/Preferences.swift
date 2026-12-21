import AppKit
import EditorKit
import SwiftUI

/// The `UserDefaults` keys for what the user chooses in Settings.
enum PreferenceKey {
    static let theme = "theme"
    static let textSize = "textSize"
    static let lineHeight = "lineHeight"
    static let columnWidth = "columnWidth"
    static let typewriter = "typewriterScrolling"
    static let focusParagraph = "focusParagraph"
    static let highlightDialogue = "highlightDialogue"
    static let dialogueColor = "dialogueColor"
    static let sessionGoal = "sessionGoal"
    static let exportTitles = "exportTitles"
    static let settingsTab = "settingsTab"
}

enum Theme: String, CaseIterable {
    case system, light, dark

    var name: String {
        switch self {
        case .system: "Match System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    @MainActor func apply() {
        NSApp.appearance = switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// The user's editor settings. A view holding one updates when they change.
struct EditorPreferences: DynamicProperty {
    static let defaults = EditorSettings()

    @AppStorage(PreferenceKey.textSize) var textSize = Double(defaults.textSize)
    @AppStorage(PreferenceKey.lineHeight) var lineHeight = Double(defaults.lineHeight)
    @AppStorage(PreferenceKey.columnWidth) var columnWidth = Double(defaults.columnWidth)
    @AppStorage(PreferenceKey.typewriter) var typewriter = defaults.typewriter
    @AppStorage(PreferenceKey.focusParagraph) var focusParagraph = defaults.focusParagraph
    // Kept apart so turning dialogue off and on again keeps its colour.
    @AppStorage(PreferenceKey.highlightDialogue) var highlightDialogue = defaults.dialogue != nil
    @AppStorage(PreferenceKey.dialogueColor) var dialogueColor = defaults.dialogue ?? .blue

    var settings: EditorSettings {
        EditorSettings(textSize: textSize, lineHeight: lineHeight,
                       columnWidth: columnWidth, typewriter: typewriter,
                       focusParagraph: focusParagraph,
                       dialogue: highlightDialogue ? dialogueColor : nil)
    }

    var isDefaultTypography: Bool {
        var settings = settings
        settings.typewriter = Self.defaults.typewriter
        settings.focusParagraph = Self.defaults.focusParagraph
        settings.dialogue = Self.defaults.dialogue
        return settings == Self.defaults
    }

    func resetTypography() {
        textSize = Double(Self.defaults.textSize)
        lineHeight = Double(Self.defaults.lineHeight)
        columnWidth = Double(Self.defaults.columnWidth)
    }
}
