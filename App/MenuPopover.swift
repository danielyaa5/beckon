import AppKit
import SwiftUI

/// The menu-bar popover, design 3: search on top, favorites with ⌘1–⌘9,
/// recent rings, and the global shortcut key.
struct MenuPopover: View {
    @EnvironmentObject var model: AppModel
    @State private var query = ""
    @State private var selected = 0
    @State private var windowAnchor = NSView()
    @State private var hoveringAirTags = false
    @FocusState private var searchFocused: Bool

    private var results: [RingTarget] { Array(model.search(query).prefix(7)) }

    private var nonFavorites: [RingTarget] {
        let favIDs = Set(model.favorites.map(\.id))
        return model.config.allTargets.filter { !favIDs.contains($0.id) && !model.isHidden($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !model.hasCredentials {
                SignInForm()
            } else {
                searchField
                if query.isEmpty {
                    if let problem = model.thisMacWarning {
                        ThisMacWarning(problem: problem) { openWindow(.all) }
                    }
                    favoritesSection
                    otherDevicesSection
                    emptyDevicesSection
                    airTagsRow
                    recentSection
                    hotkeyLine
                } else {
                    resultsSection
                }
                // Always there, so the menu doesn't grow while it's open
                // (a MenuBarExtra window can clip what appears later).
                statusLine
            }
            footer
        }
        .padding(10)
        .frame(width: 360)
        .background(MenuWindowAnchor(view: windowAnchor))
        .background(OpenTracker())
        .onAppear {
            model.willAppear()
            searchFocused = true
        }
    }

    private func openWindow(_ section: WindowSection? = nil) {
        // Hide this popup before the main window becomes key. Looking up the
        // key window after opening Beckon would hide the main window instead.
        windowAnchor.window?.orderOut(nil)
        MainWindowController.shared.show(section)
    }

    // MARK: Search

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search devices", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { ringResult(selected) }
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.escape) {
                    guard !query.isEmpty else { return .ignored }
                    query = ""
                    return .handled
                }
                .onChange(of: query) { selected = 0 }
            Text("⌘K").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        .background {
            Button("Search") { searchFocused = true }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
            Button("Star") {
                if results.indices.contains(selected) {
                    model.toggleFavorite(results[selected])
                }
            }
            .keyboardShortcut("s", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
        }
    }

    private var resultsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            if results.isEmpty {
                Text("No matches").foregroundStyle(.secondary).padding(8)
            }
            ForEach(Array(results.enumerated()), id: \.element.id) { index, t in
                let isSelected = index == selected
                SearchResultRow(target: t, isSelected: isSelected, onRing: { ringResult(index) })
                    .onHover { if $0 { selected = index } }
            }
        }
    }

    private func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        selected = (selected + delta + results.count) % results.count
    }

    private func ringResult(_ index: Int) {
        guard results.indices.contains(index) else { return }
        let t = results[index]
        Task { await model.ring(t, source: "Menu") }
    }

    // MARK: Favorites and Devices

    @ViewBuilder private var favoritesSection: some View {
        if !model.favorites.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                SectionLabel(text: "Favorites")
                ForEach(Array(model.favorites.prefix(9).enumerated()), id: \.element.id) { index, t in
                    QuickRow(target: t, number: index + 1)
                }
            }
        }
    }

    @ViewBuilder private var otherDevicesSection: some View {
        if !nonFavorites.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if !model.favorites.isEmpty {
                    Divider().padding(.vertical, 2)
                }
                HStack {
                    SectionLabel(text: model.favorites.isEmpty ? "Devices" : "Other Devices")
                    Spacer()
                    if model.favorites.isEmpty {
                        Text("Click ★ to favorite").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(nonFavorites.prefix(5)), id: \.id) { t in
                    QuickRow(target: t, number: nil)
                }
                if nonFavorites.count > 5 {
                    Button {
                        openWindow(.all)
                    } label: {
                        HStack(spacing: 4) {
                            Text("Show more…")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.ringText)
                            Spacer()
                            Text("\(nonFavorites.count - 5) more")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open Beckon to see all devices")
                }
            }
        }
    }

    @ViewBuilder private var emptyDevicesSection: some View {
        if model.favorites.isEmpty && nonFavorites.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                SectionLabel(text: "Devices")
                Text(model.refreshing ? "Loading your devices…" : "No devices yet. Refresh below.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(8)
            }
        }
    }

    // MARK: Recent

    private var recentTargets: [RingTarget] {
        var seen = Set<String>()
        return Array(model.history.compactMap { event -> RingTarget? in
            guard seen.insert(event.target).inserted else { return nil }
            return model.config.target(id: event.target)
        }.prefix(3))
    }

    @ViewBuilder private var recentSection: some View {
        if !recentTargets.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Divider().padding(.bottom, 4)
                SectionLabel(text: "Recent")
                ForEach(recentTargets) { target in
                    RecentRow(target: target)
                }
            }
        }
    }

    /// AirTags open in Find My's Items tab: Beckon can't ring them, since
    /// Apple's web Find My doesn't reach items.
    private var airTagsRow: some View {
        Button {
            windowAnchor.window?.orderOut(nil)
            model.openAirTagsInFindMy()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "airtag")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Find your AirTags")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Open Items in Find My")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 42)
            .background(Color.primary.opacity(hoveringAirTags ? 0.07 : 0.035), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveringAirTags = $0 }
        .help("Open Find My’s Items tab")
    }

    // MARK: Shortcut key and footer

    @ViewBuilder private var hotkeyLine: some View {
        if let key = Hotkeys.text(for: .ringFavorite), let t = model.hotkeyTarget {
            VStack(alignment: .leading, spacing: 0) {
                Divider().padding(.bottom, 6)
                HStack(spacing: 6) {
                    Keycap(text: key)
                    Text("rings \(t.name) from anywhere").font(.system(size: 11.5)).lineLimit(1)
                    Spacer()
                    Button("Change") { openWindow(.settings) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.ringText)
                }
                .padding(.horizontal, 8)
            }
        }
    }

    /// The latest outcome, or when the list was last loaded. One line, so the
    /// menu keeps its height.
    private var statusLine: some View {
        HStack(spacing: 6) {
            if model.refreshing || model.ringingID != nil { ProgressView().controlSize(.mini) }
            Text(statusText)
                .font(.system(size: 11.5))
                .foregroundStyle(model.status.isEmpty ? .tertiary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(model.status)
        }
        .frame(height: 16)
        .padding(.horizontal, 8)
    }

    private var statusText: String {
        if !model.status.isEmpty { return model.status }
        return model.refreshing ? "Loading your device list…" : ""
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Divider()
            CheckForUpdatesButton()
            HStack(spacing: 8) {
                Button("Open Beckon…") { openWindow() }
                    .keyboardShortcut("o", modifiers: .command)
                Spacer()
                if model.hasCredentials {
                    Button { Task { await model.refreshAvailability() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh device status")
                    .accessibilityLabel("Refresh device status")
                    .disabled(model.refreshing)
                }
                Button("Find My") { NSWorkspace.shared.open(URL(string: "findmy://")!) }
                    .help("Open Find My to request a sound when an offline device reconnects")
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q", modifiers: .command)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12.5))
            .padding(.horizontal, 6)
        }
    }
}

/// Keeps a reference to this view's own menu window, independent of focus.
private struct MenuWindowAnchor: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// One favorite: click (or ⌘ + its number) rings it.
/// One favorite: click (or ⌘ + its number) rings it; star icon toggles favorite.
private struct QuickRow: View {
    @EnvironmentObject var model: AppModel
    let target: RingTarget
    /// 1–9: its ⌘-number shortcut, if this is a numbered favorite.
    var number: Int? = nil
    @State private var hovering = false
    @State private var hoveringStar = false

    private var isFavorite: Bool { model.isFavorite(target) }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                model.toggleFavorite(target)
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.system(size: 12))
                    .foregroundStyle(starColor)
                    .frame(width: 20, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringStar = $0 }
            .help(isFavorite ? "Remove \(target.name) from favorites" : "Add \(target.name) to favorites")
            .accessibilityLabel(isFavorite ? "Remove \(target.name) from favorites" : "Add \(target.name) to favorites")

            Button { Task { await model.ring(target, source: "Menu") } } label: {
                HStack(spacing: 8) {
                    Image(systemName: target.kind.symbol)
                        .font(.system(size: 13))
                        .foregroundStyle(model.availabilityState(target) == .online ? Color.ringText : Color.secondary)
                        .frame(width: 18)
                    Text(target.name).font(.system(size: 13)).lineLimit(1).layoutPriority(1)
                    Spacer(minLength: 6)
                    Text(model.availabilityState(target).title).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                    if model.ringingID == target.id {
                        ProgressView().controlSize(.small).frame(width: 30)
                    } else if let number {
                        Keycap(text: "⌘\(number)").frame(minWidth: 30)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(OptionalShortcut(number: number))
            .disabled(model.ringingID != nil || model.availabilityState(target) != .online)
        }
        .padding(.horizontal, 6)
        .frame(height: 36)
        .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 7))
        .onHover { hovering = $0 }
        .help("Ring \(target.name)")
        .contextMenu {
            Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                model.toggleFavorite(target)
            }
        }
    }

    private var starColor: Color {
        if isFavorite { return Color.yellow }
        if hoveringStar { return Color.yellow.opacity(0.9) }
        if hovering { return Color.secondary }
        return Color.secondary.opacity(0.4)
    }
}

private struct OptionalShortcut: ViewModifier {
    let number: Int?
    func body(content: Content) -> some View {
        if let number {
            content.keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
        } else {
            content
        }
    }
}

private struct RecentRow: View {
    @EnvironmentObject var model: AppModel
    let target: RingTarget
    @State private var hovering = false

    var body: some View {
        Button { Task { await model.ring(target, source: "Menu") } } label: {
            HStack(spacing: 10) {
                Image(systemName: "clock").font(.system(size: 12))
                    .foregroundStyle(.secondary).frame(width: 18)
                Text(target.name).font(.system(size: 12.5)).lineLimit(1)
                Spacer()
                Text(model.availabilityState(target).title).font(.system(size: 11)).foregroundStyle(.secondary)
                if model.ringingID == target.id { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity).frame(height: 32)
            .background(hovering ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Ring \(target.name)")
        .accessibilityLabel("Ring \(target.name)")
        .contextMenu {
            Button(model.isFavorite(target) ? "Remove from Favorites" : "Add to Favorites") {
                model.toggleFavorite(target)
            }
        }
        .disabled(model.ringingID != nil || model.availabilityState(target) != .online)
    }
}

private struct SearchResultRow: View {
    @EnvironmentObject var model: AppModel
    let target: RingTarget
    let isSelected: Bool
    let onRing: () -> Void
    @State private var hoveringStar = false

    private var isFavorite: Bool { model.isFavorite(target) }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                model.toggleFavorite(target)
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .font(.system(size: 12))
                    .foregroundStyle(starColor)
                    .frame(width: 20, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringStar = $0 }
            .help(isFavorite ? "Remove from favorites" : "Add to favorites")
            .accessibilityLabel(isFavorite ? "Remove \(target.name) from favorites" : "Add \(target.name) to favorites")

            Button(action: onRing) {
                HStack(spacing: 8) {
                    Image(systemName: target.kind.symbol).frame(width: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(target.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Text(model.availabilityState(target).title)
                            .font(.system(size: 11.5)).opacity(0.85).lineLimit(1)
                    }
                    Spacer()
                    if model.ringingID == target.id {
                        ProgressView().controlSize(.small)
                    } else if isSelected {
                        Text("↩ Ring").font(.system(size: 12, weight: .semibold))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.ringingID != nil || model.availabilityState(target) != .online)
        }
        .padding(.horizontal, 6)
        .frame(height: 44)
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .background(isSelected ? Color.ringFill : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button(isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                model.toggleFavorite(target)
            }
        }
    }

    private var starColor: Color {
        if isFavorite { return isSelected ? Color.white : Color.yellow }
        if hoveringStar { return isSelected ? Color.white : Color.yellow.opacity(0.9) }
        return isSelected ? Color.white.opacity(0.7) : Color.secondary.opacity(0.4)
    }
}

struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 2)
    }
}

/// Sign-in, used by the menu and the window.
struct SignInForm: View {
    @EnvironmentObject var model: AppModel
    var large = false
    @State private var email = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.signedOut, !model.config.devices.isEmpty {
                SignedOutNote().padding(.bottom, large ? 8 : 2)
            }
            if large {
                Label("Apple Account", systemImage: "person.crop.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.ringText)
            }
            Text(large ? "Connect your devices" : "Sign in with your Apple Account")
                .font(.system(size: large ? 22 : 14, weight: .bold))
            Text("Use your Apple Account email and regular password. Your password stays in this Mac's Keychain.")
                .font(.system(size: large ? 13 : 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Email address").font(.system(size: 12, weight: .medium))
                .padding(.top, large ? 8 : 0)
            TextField("name@example.com", text: $email)
                .textFieldStyle(.roundedBorder)
                .textContentType(.username)
                .autocorrectionDisabled()
                .controlSize(large ? .large : .regular)
                .disabled(model.refreshing)
            Text("Password").font(.system(size: 12, weight: .medium))
            SecureField("Apple Account password", text: $password)
                .textContentType(.password)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
                .controlSize(large ? .large : .regular)
                .disabled(model.refreshing)
            Button(action: submit) {
                Text(model.refreshing ? "Signing in…" : "Sign in")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.ringFill)
            .controlSize(large ? .large : .regular)
            .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty || model.refreshing)
            if large {
                Label("Use your regular password, not an app-specific password.", systemImage: "lock.shield")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !model.status.isEmpty {
                Text(model.status)
                    .font(.callout)
                    .foregroundStyle(model.refreshing ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("signInStatus")
            }
        }
        .frame(width: large ? 332 : nil, alignment: .leading)
        .onAppear { email = model.appleID }
    }

    private func submit() {
        guard !email.isEmpty, !password.isEmpty, !model.refreshing else { return }
        Task {
            if await model.signIn(appleID: email, password: password) {
                password = ""
            }
        }
    }
}
