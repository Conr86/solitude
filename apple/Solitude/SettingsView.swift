import EditorKit
import SwiftUI

struct SettingsView: View {
    let backups: Backups

    var body: some View {
        Form {
            WritingSettings()
            AppearanceSettings()
            BackupSettings(backups: backups)
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct WritingSettings: View {
    @AppStorage(PreferenceKey.sessionGoal) private var sessionGoal = 0
    private var editor = EditorPreferences()

    var body: some View {
        Section("Writing") {
            // Empty, not 0, when there's no goal.
            TextField(value: Binding(get: { sessionGoal > 0 ? sessionGoal : nil },
                                     set: { sessionGoal = max(0, $0 ?? 0) }),
                      format: .number, prompt: Text("No goal")) {
                Text("Session goal")
                Text("Words to write each time you open the app.")
            }
            Toggle(isOn: editor.$typewriter) {
                Text("Typewriter scrolling")
                Text("Keeps the line you're writing halfway down the window.")
            }
            Toggle(isOn: editor.$focusParagraph) {
                Text("Highlight the current paragraph")
                Text("Marks the paragraph you're writing in the margin, and mutes the others.")
            }
            Toggle(isOn: editor.$highlightDialogue) {
                Text("Highlight dialogue")
                Text("Colours text inside quotation marks.")
            }
            LabeledContent("Dialogue colour") {
                DialogueSwatches(selection: editor.$dialogueColor)
            }
            .disabled(!editor.highlightDialogue)
        }
    }
}

/// A row of coloured circles, one per dialogue colour, in the current theme.
private struct DialogueSwatches: View {
    @Binding var selection: DialogueColor
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 8) {
            ForEach(DialogueColor.allCases, id: \.self) { color in
                Button { selection = color } label: {
                    Circle()
                        .fill(Color(nsColor: EditorColors.dialogue(color)))
                        .frame(width: 16, height: 16)
                        .padding(3)
                        .overlay {
                            if color == selection {
                                Circle().strokeBorder(.secondary, lineWidth: 1.5)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(color.name)
                .accessibilityLabel(color.name)
                .accessibilityAddTraits(color == selection ? .isSelected : [])
            }
        }
        .opacity(isEnabled ? 1 : 0.4)
    }
}

private struct AppearanceSettings: View {
    @AppStorage(PreferenceKey.theme) private var theme = Theme.system
    private var editor = EditorPreferences()

    var body: some View {
        Section("Appearance") {
            Picker("Theme", selection: $theme) {
                ForEach(Theme.allCases, id: \.self) { Text($0.name) }
            }
            slider("Text size", editor.$textSize, in: 13...28, step: 1) { "\(Int($0)) pt" }
            slider("Line height", editor.$lineHeight, in: 1.3...2.2, step: 0.05) {
                $0.formatted(.number.precision(.fractionLength(2)))
            }
            slider("Column width", editor.$columnWidth, in: 480...960, step: 20) { "\(Int($0)) pt" }
            Button("Reset Text to Defaults") { editor.resetTypography() }
                .disabled(editor.isDefaultTypography)
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, in range: ClosedRange<Double>,
                        step: Double, label: (Double) -> String) -> some View {
        LabeledContent(title) {
            HStack {
                // Rounded here rather than with `step:`, which draws a tick for every step.
                Slider(value: Binding(get: { value.wrappedValue },
                                      set: { value.wrappedValue = ($0 / step).rounded() * step }),
                       in: range)
                    .labelsHidden()
                    .accessibilityLabel(title)
                Text(label(value.wrappedValue))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
            }
            .frame(width: 260)
        }
    }
}

private struct BackupSettings: View {
    let backups: Backups

    var body: some View {
        Section {
            LabeledContent("Back up to") {
                VStack(alignment: .trailing, spacing: 6) {
                    Text(backups.folder.path(percentEncoded: false))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    HStack {
                        Button("Show in Finder") { backups.showInFinder() }
                        Button("Choose…") { backups.chooseFolder() }
                    }
                }
            }
            LabeledContent("Last backup") {
                if let error = backups.lastError {
                    Text(error).foregroundStyle(.red)
                } else if let date = backups.lastBackup {
                    Text(date, format: .dateTime.day().month().hour().minute())
                } else {
                    Text("Never")
                }
            }
        } header: {
            Text("Backups")
        } footer: {
            Text("Solitude saves a copy of all your writing when it opens, every hour, and when it quits. It keeps the 10 newest copies and one a day for 30 days. Each copy is a single file, so the folder can be in iCloud Drive, Dropbox or on another drive.")
                .foregroundStyle(.secondary)
        }
    }
}
