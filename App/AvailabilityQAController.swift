#if BECKON_QA
import AppKit
import SwiftUI
import FindMyRingKit

@MainActor
enum AvailabilityQAController {
    static var window: NSWindow?
    static func show() {
        let w = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 520, height: 190), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "Beckon QA · fictional devices only"
        w.contentView = NSHostingView(rootView: VStack(spacing: 16) {
            Text("Test iPhone availability").font(.headline)
            HStack {
                Button("Online") { AvailabilityQA.set(.online) }
                Button("Offline") { AvailabilityQA.set(.offline) }
                Button("Needs refresh") { AvailabilityQA.set(.unknown) }
                Menu("This Mac") {
                    ForEach(AvailabilityQA.ThisMacCase.allCases, id: \.self) { state in
                        Button(state.rawValue) { AvailabilityQA.thisMac = state }
                    }
                }
                Menu("New device") {
                    ForEach(AvailabilityQA.NewDeviceCase.allCases, id: \.self) { state in
                        Button(state.rawValue) { AvailabilityQA.newDevice = state }
                    }
                }
            }
            Text("No Apple connection or real sound requests.").font(.caption)
            Button("Open device window") { MainWindowController.shared.show() }
        }.padding())
        w.center(); w.makeKeyAndOrderFront(nil); window = w
    }
}
#endif
