import AppKit
import FindMyRingKit
import SwiftUI

/// "This Mac can't be rung", in the window with the steps to fix it and in the
/// menu bar popover in short.
struct ThisMacWarning: View {
    @EnvironmentObject var model: AppModel
    let problem: ThisMacProblem
    /// The popover's short version: opens the window for the steps.
    var showSteps: (() -> Void)?

    private var reason: String {
        switch problem {
        case .findMyOff: "Find My Mac is off."
        case .otherAccount: "Find My Mac looks like it’s on under a different Apple Account."
        case .notListed: "It isn’t in Find My for the Apple Account Beckon uses."
        }
    }

    private var steps: [String] {
        let turnOn = "turn on Find My Mac under \(model.appleID)."
        return switch problem {
        case .findMyOff: ["In iCloud settings, " + turnOn]
        case .otherAccount: ["In iCloud settings, turn off Find My Mac. macOS asks for the other account’s password.",
                             "Then " + turnOn]
        case .notListed: ["In iCloud settings, check that Find My Mac is on under \(model.appleID)."]
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("This Mac can’t be rung").font(.system(size: 13, weight: .semibold))
                Text(reason)
                if showSteps == nil {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        Text(steps.count > 1 ? "\(index + 1). \(step)" : step)
                    }
                }
                HStack(spacing: 14) {
                    if let showSteps, problem == .otherAccount {
                        Button("How to fix it…", action: showSteps)
                    } else {
                        Button("Open iCloud settings") { Self.openSettings() }
                    }
                    Button("Don’t warn again") { model.setThisMacWarning(dismissed: true) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(Color.ringText)
                        .help("Only on this Mac. You can turn it back on in Beckon’s settings.")
                }
                .padding(.top, 2)
            }
            .font(.system(size: 13))
            // Only in the popover, whose width is fixed. The window measures
            // its smallest width too, where this made the warning 1,900 points
            // tall and pushed the page out of view.
            .fixedSize(horizontal: false, vertical: showSteps != nil)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        // In the window: room for all the text before the list gets any.
        .layoutPriority(1)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("this-mac-warning")
    }

    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings:icloud")!)
    }
}

/// Above the sign-in form when Beckon was signed in before, for example after
/// moving to a new Mac: the device list comes along, the password doesn't.
struct SignedOutNote: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Beckon is signed out").fontWeight(.semibold)
                Text("Nothing can ring until you sign in again. Your devices and favorites are still saved.")
            }
            .font(.system(size: 13))
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// The menu bar icon, with a dot while something needs attention.
struct MenuBarLabel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.problem == nil {
            Image(systemName: Self.symbol)
        } else {
            Image(nsImage: Self.marked).accessibilityLabel(Self.description(model.problem))
        }
    }

    private static let symbol = "iphone.radiowaves.left.and.right"

    static func description(_ problem: BeckonProblem?) -> String {
        switch problem {
        case nil: "Beckon"
        case .signedOut: "Beckon, signed out"
        case .thisMac: "Beckon, this Mac can’t be rung"
        }
    }

    /// One template image, because the menu bar drops SwiftUI overlays. The
    /// clear ring keeps the dot apart from the symbol at this size.
    static let marked: NSImage = {
        let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)) ?? NSImage()
        let dot: CGFloat = 5.5, ring: CGFloat = 1.5
        let size = NSSize(width: base.size.width + dot / 2, height: base.size.height)
        let image = NSImage(size: size, flipped: false) { _ in
            base.draw(in: NSRect(origin: .zero, size: base.size))
            let spot = NSRect(x: size.width - dot, y: size.height - dot, width: dot, height: dot)
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: spot.insetBy(dx: -ring, dy: -ring)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.black.setFill()
            NSBezierPath(ovalIn: spot).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()
}
