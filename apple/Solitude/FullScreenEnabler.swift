import AppKit
import SwiftUI

/// Lets the window go full screen. SwiftUI's single `Window` scene, unlike
/// `WindowGroup`, makes one that can't: its green button only zooms.
struct FullScreenEnabler: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { EnablerView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class EnablerView: NSView {
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // SwiftUI sets the behaviour itself, at times of its choosing, so keep putting it back.
            observation = window?.observe(\.collectionBehavior, options: [.initial, .new]) { window, _ in
                MainActor.assumeIsolated {
                    guard !window.collectionBehavior.contains(.fullScreenPrimary) else { return }
                    window.collectionBehavior.remove([.fullScreenNone, .fullScreenAuxiliary])
                    window.collectionBehavior.insert(.fullScreenPrimary)
                }
            }
        }
    }
}
