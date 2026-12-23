import AppKit
import SwiftUI

/// Tells the model when the window this sits in can really be seen. The menu's
/// views live on after it closes, and a window can be covered, minimized or on
/// another Space, so onAppear and onDisappear don't tell.
struct OpenTracker: NSViewRepresentable {
    func makeNSView(context: Context) -> TrackerView { TrackerView() }
    func updateNSView(_ view: TrackerView, context: Context) {}

    final class TrackerView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            // Minimizing doesn't always count as a change of occlusion.
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification] {
                center.removeObserver(self, name: name, object: nil)
                if let window { center.addObserver(self, selector: #selector(report), name: name, object: window) }
            }
            report()
        }

        @objc private func report() {
            let seen = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
            AppModel.shared.setOpen(seen, for: ObjectIdentifier(self))
        }
    }
}
