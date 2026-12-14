import AppKit
import EditorKit
import SolitudeCore
import SwiftUI

/// The editor for one document, in a scroll view.
struct EditorView: NSViewRepresentable {
    let document: SolitudeCore.Document

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var binding: DocumentBinding?
    }

    func makeNSView(context: Context) -> NSScrollView {
        let binding = DocumentBinding(document: document)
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

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.documentView = tv
        DispatchQueue.main.async {
            // Not while a title is being typed in the sidebar (a new document's, say).
            if let editing = tv.window?.firstResponder as? NSTextView, editing.isFieldEditor { return }
            tv.window?.makeFirstResponder(tv)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}
