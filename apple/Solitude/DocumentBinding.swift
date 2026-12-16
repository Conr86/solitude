import AppKit
import EditorKit
import SolitudeCore

/// Keeps an editor and a core `Document` in step: the user's edits go to the
/// document as they happen, and changes made through other handles on the
/// same document come back into the editor.
@MainActor
final class DocumentBinding: EditorBacking {
    let document: Document
    let editor: EditorController
    /// Called after every change to the text, from here or elsewhere.
    private let onEdit: @MainActor () -> Void

    init(document: Document, settings: EditorSettings = EditorSettings(),
         onEdit: @escaping @MainActor () -> Void = {}) {
        self.document = document
        self.onEdit = onEdit
        // Read the text and attach the listener together, on this thread, so
        // no change can land between them.
        editor = EditorController(text: document.text(), settings: settings)
        editor.backing = self
        document.setListener(listener: Listener { [weak self] edits in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.apply(edits) }
            } else {
                // Nothing changes text off the main thread yet. When sync does,
                // these edits must be rebased over local ones made meanwhile.
                DispatchQueue.main.async { self?.apply(edits) }
            }
        })
    }

    isolated deinit {
        document.setListener(listener: nil)
    }

    private func apply(_ edits: [EditorKit.TextEdit]) {
        editor.apply(edits)
        onEdit()
    }

    func replaceCharacters(in range: NSRange, with string: String) {
        do {
            try document.splice(start: UInt64(range.location), deleteLen: UInt64(range.length), insert: string)
            onEdit()
        } catch {
            // The editor and the document disagree, which is a bug. Show what
            // the document holds, since that is what gets saved. Not now: the
            // text storage is mid-edit.
            assertionFailure("splice \(range) failed: \(error)")
            NSLog("Solitude: editor out of step with document %@: %@", document.id(), "\(error)")
            DispatchQueue.main.async { [self] in
                let all = NSRange(location: 0, length: (editor.textView.string as NSString).length)
                editor.apply([EditorKit.TextEdit(range: all, replacement: document.text())])
            }
        }
    }
}

/// Hears the core's changes and hands them on in the editor's terms.
private final class Listener: TextListener {
    let onChange: @Sendable ([EditorKit.TextEdit]) -> Void

    init(_ onChange: @escaping @Sendable ([EditorKit.TextEdit]) -> Void) {
        self.onChange = onChange
    }

    func textChanged(edits: [SolitudeCore.TextEdit]) {
        onChange(edits.map {
            EditorKit.TextEdit(range: NSRange(location: Int($0.start), length: Int($0.deleteLen)),
                               replacement: $0.insert)
        })
    }
}
