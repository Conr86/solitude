import AppKit
import EditorKit
import SolitudeCore
import SwiftUI

/// The editor for one document, in a scroll view.
struct EditorView: NSViewRepresentable {
    let document: SolitudeCore.Document
    let settings: EditorSettings
    let onEdit: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var binding: DocumentBinding?
    }

    func makeNSView(context: Context) -> NSScrollView {
        let binding = DocumentBinding(document: document, settings: settings, onEdit: onEdit)
        context.coordinator.binding = binding

        let tv = binding.editor.textView
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = true
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isContinuousSpellCheckingEnabled = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.insertionPointColor = .controlAccentColor
        tv.setSelectedRange(NSRange(location: 0, length: 0))

        let scroll = EditorScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.documentView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.binding?.editor.settings = settings
    }
}

/// Gives its text view the keyboard once it's in a window.
private final class EditorScrollView: NSScrollView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // Next turn, once the editor this one replaces has gone: removing that
        // takes the keyboard away from everything.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window, let textView = documentView else { return }
            // Not while a title is being typed in the sidebar (a new document's, say).
            if let editing = window.firstResponder as? NSTextView, editing.isFieldEditor { return }
            window.makeFirstResponder(textView)
        }
    }
}
