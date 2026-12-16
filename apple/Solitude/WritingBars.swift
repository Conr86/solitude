import SolitudeCore
import SwiftUI

/// "3,212 words"
private func wordsLabel(_ count: Int) -> String {
    "\(count.formatted()) \(count == 1 ? "word" : "words")"
}

/// Under the editor: the document's word count, between the chapters before
/// and after it (if it's in a manuscript).
struct EditorBar: View {
    let model: AppModel

    var body: some View {
        if let id = model.selection, let docId = model.outline.node(id)?.docId {
            let (previous, next) = model.chapters
            HStack(spacing: 24) {
                // Equal sides keep the count in the middle.
                Group {
                    if let previous {
                        button(previous, symbol: "chevron.left", help: "Previous chapter (⌥⌘←)", trailing: false)
                    } else {
                        Color.clear.frame(height: 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(model.wordCounts.words[docId].map(wordsLabel) ?? " ")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Group {
                    if let next {
                        button(next, symbol: "chevron.right", help: "Next chapter (⌥⌘→)", trailing: true)
                    } else {
                        Color.clear.frame(height: 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private func button(_ chapter: Node, symbol: String, help: String, trailing: Bool) -> some View {
        Button { model.openChapter(chapter) } label: {
            HStack(spacing: 6) {
                if !trailing { Image(systemName: symbol) }
                Text(chapter.title).lineLimit(1).truncationMode(.tail)
                if trailing { Image(systemName: symbol) }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel("\(trailing ? "Next" : "Previous") chapter: \(chapter.title)")
    }
}

/// At the bottom of the sidebar: how far this session is towards its goal.
/// Takes no space when there's no goal.
struct SessionBar: View {
    let model: AppModel
    @AppStorage(PreferenceKey.sessionGoal) private var goal = 0

    var body: some View {
        if goal > 0 {
            let words = model.wordCounts.session
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Session")
                    Spacer()
                    if words >= goal {
                        Image(systemName: "checkmark").accessibilityLabel("Goal reached")
                    }
                    Text("\(words.formatted()) / \(goal.formatted())").monospacedDigit()
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                ProgressView(value: Double(min(words, goal)), total: Double(goal))
                    .controlSize(.small)
                    .tint(words >= goal ? .green : .accentColor)
                    .accessibilityLabel("Session goal")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .contextMenu {
                Button("Start New Session") { model.startSession() }
            }
            .help("Words added since you opened Solitude. Right-click to start a new session.")
        }
    }
}

/// At the top of the sidebar while a project is open: the way back to the
/// whole tree, and the manuscript's length.
struct ProjectHeader: View {
    let model: AppModel

    var body: some View {
        if let id = model.project, let project = model.outline.node(id) {
            VStack(alignment: .leading, spacing: 10) {
                Button { model.closeProject() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                        Text("All Writing")
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Back to all your writing (⌥⌘↑)")
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.title).font(.title3.weight(.semibold)).lineLimit(2)
                    Text(wordsLabel(model.outline.manuscriptWords(of: id, model.wordCounts.words)))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .help("Words in the manuscript")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 16)
        }
    }
}
