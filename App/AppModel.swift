import AppKit
import FindMyRingKit
import Network
import WidgetKit
import os

/// Sections of the main window's sidebar.
enum WindowSection: Hashable {
    case all, favorites, group(String), hidden, history, settings
}

@MainActor
final class AppModel: ObservableObject {
    /// One model for the app's lifetime, made at launch: launch work (finding
    /// the sign-in, loading devices for the widgets, the shortcut keys) can't
    /// wait for the menu to be opened.
    static let shared = AppModel()

    @Published private(set) var config: SharedStore.Config
    @Published private(set) var history: [SharedStore.RingEvent] = []
    /// The latest outcome, shown at the bottom of the menu.
    @Published var status = ""
    private(set) var availability = AvailabilitySnapshot()
    private var monitorTask: Task<Void, Never>?
    private var pollPause: AvailabilityPollPause?
    private var schedule = AvailabilitySchedule()
    /// Beckon's window, menu and palette while they can be seen.
    private var openViews: Set<ObjectIdentifier> = []
    private var isOpen: Bool { !openViews.isEmpty }
    /// Until a check finishes after opening, the last known statuses show.
    private var checkedSinceOpening = false
    private var lastCheckOK = false
    private var wakeObserver: NSObjectProtocol?
    private let network = NWPathMonitor()
    private var hasNetwork = true
    /// No password is saved, so nothing can be checked or rung.
    @Published private(set) var signedOut = false
    /// Why this Mac can't be rung, even when its warning is dismissed.
    @Published private(set) var thisMacProblem: ThisMacProblem?
    @Published private(set) var thisMacWarningDismissed = ThisMac.dismissal.isOn
    private var thisMacWatch = ThisMacWatch()
    private var newDeviceWatch = NewDeviceWatch()
    private var freshnessTask: Task<Void, Never>?
    private var statusChecking = false
    private var widgetReloadPolicy = AvailabilityWidgetReloadPolicy()
    @Published private(set) var refreshing = false
    /// The target being rung right now.
    @Published private(set) var ringingID: String?
    /// What the main window shows.
    @Published var section: WindowSection = .all

    private let service = FindMyService()
    /// The one automatic list load (when none is saved) was tried this launch.
    private var triedFirstLoad = false
    /// What a failed reload put on the status line, so the next good reload
    /// clears it (and nothing else).
    private var refreshError: String?
    private static let log = Logger(subsystem: "com.danielyakobian.findmy-ring", category: "app")

    private init() {
        SharedStore.prepare()
        config = SharedStore.load()
        history = SharedStore.history()
        availability = SharedStore.availability()
        // Re-save in the current format: since 0.4 the device list keeps no
        // battery, location or place, so this drops any an older version saved.
        if !config.devices.isEmpty { SharedStore.save(config) }
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: Reading

    /// Beckon doesn't ring AirTags (Apple's web Find My can't), so the AirTag
    /// entries in the menu and window open Find My's Items tab instead.
    func openAirTagsInFindMy() {
        if !NSWorkspace.shared.open(URL(string: "findmy://items")!) {
            status = "Couldn't open Find My. Open it from Applications and choose Items."
        }
    }

    var appleID: String { config.appleID ?? "" }
    var hasCredentials: Bool { !appleID.isEmpty && SharedStore.password(appleID: appleID) != nil }
    var favorites: [RingTarget] { config.favorites }
    var hotkeyTarget: RingTarget? { config.hotkeyRingTarget }

    var listLoadedText: String {
        config.lastRefresh.map { "Device list loaded " + $0.formatted(date: .abbreviated, time: .shortened) }
            ?? "Device list not loaded yet"
    }

    /// What a target is ("iPhone 18 Pro"): the app keeps no
    /// battery, location or place to show.
    func detail(_ t: RingTarget) -> String { Describe.detail(t) }
    func isFavorite(_ t: RingTarget) -> Bool { config.isFavorite(t) }
    func isHidden(_ t: RingTarget) -> Bool { config.isHidden(t) }

    /// Name or model matches; favorites first, hidden devices last, and
    /// offline devices after online ones.
    func search(_ query: String) -> [RingTarget] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let all = config.allTargets
        let matches = q.isEmpty ? all : all.filter {
            $0.name.lowercased().contains(q)
                || $0.device.model.lowercased().contains(q)
        }
        return matches.enumerated().sorted { a, b in
            let ka = (isFavorite(a.element) ? 0 : 1, isHidden(a.element) ? 1 : 0,
                      a.element.device.online == false ? 1 : 0, a.offset)
            let kb = (isFavorite(b.element) ? 0 : 1, isHidden(b.element) ? 1 : 0,
                      b.element.device.online == false ? 1 : 0, b.offset)
            return ka < kb
        }.map(\.element)
    }

    func targets(in section: WindowSection) -> [RingTarget] {
        switch section {
        case .all: Self.onlineFirst(config.visibleDevices).map(RingTarget.device)
        case .favorites: favorites
        case .group(let g): Self.onlineFirst(config.visibleDevices.filter { $0.kind.group == g }).map(RingTarget.device)
        case .hidden: config.devices.filter { config.hiddenIDs.contains($0.id) }.map(RingTarget.device)
        case .history, .settings: []
        }
    }

    /// Online devices before offline ones (often long-gone Macs), each group
    /// in Apple's order, as in the menu and palette.
    private static func onlineFirst(_ devices: [SharedStore.CachedDevice]) -> [SharedStore.CachedDevice] {
        devices.filter { $0.online != false } + devices.filter { $0.online == false }
    }

    /// Sidebar groups that have devices, in a fixed order.
    var groups: [String] {
        let present = Set(config.visibleDevices.map(\.kind.group))
        return ["iPhone and iPad", "Mac", "Audio", "Watch", "Other"].filter(present.contains)
    }

    func availabilityState(_ t: RingTarget) -> DeviceAvailability {
        checkedSinceOpening ? availability.state(for: t.id) : availability.devices[t.id] ?? .unknown
    }

    /// Updates the latest availability snapshot while only publishing a SwiftUI
    /// change when `valid` or a device's state actually changed. Re-publishing
    /// every `checkedAt` bump while hidden windows (`MenuBarExtra`,
    /// closed `MainWindow`) are offscreen leaks Swift `ObservationTracking`
    /// registrations over multi-day runs.
    private func setAvailability(_ next: AvailabilitySnapshot) {
        let changed = !availability.hasSameDisplayState(as: next)
        availability = next
        if changed {
            objectWillChange.send()
        }
    }

    func startMonitoring() {
        guard monitorTask == nil, SharedStore.demo == nil else { return }
        freshnessTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                if self.availability.valid && self.availability.expires <= .now {
                    var expired = self.availability
                    expired.valid = false
                    self.setAvailability(expired)
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
        }
        let pause = AvailabilityPollPause()
        pollPause = pause
        schedule = AvailabilitySchedule()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let wait = self.schedule.wait(open: self.isOpen, at: .now)
                // A wake only means: look at the schedule again.
                if wait > 0 { _ = await pause.wait(wait) } else { _ = await self.checkAvailability() }
            }
        }
        watchForWaking()
    }

    /// Checks again right away after Apple accepted a sign-in or a request.
    /// The monitor may be minutes into its wait.
    private func resumeMonitoring() {
        guard monitorTask != nil else { startMonitoring(); return }
        schedule.askNow(at: .now)
        pollPause?.wake()
    }

    /// Called as each of Beckon's views comes into sight or leaves it.
    func setOpen(_ open: Bool, for view: ObjectIdentifier) {
        guard open ? openViews.insert(view).inserted : openViews.remove(view) != nil else { return }
        if !isOpen { checkedSinceOpening = false }
        if open { schedule.nudge(at: .now) }
        pollPause?.wake()
    }

    /// The next check can be minutes away, so waking from sleep starts one. The
    /// network is often not back by then, so its return does too.
    private func watchForWaking() {
        guard wakeObserver == nil else { return }
        let check: @MainActor () -> Void = { [weak self] in
            self?.schedule.nudge(at: .now)
            self?.pollPause?.wake()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in MainActor.assumeIsolated(check) }
        network.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            MainActor.assumeIsolated {
                guard let self, up != self.hasNetwork else { return }
                self.hasNetwork = up
                if up { check() }
            }
        }
        network.start(queue: .main)
    }

    /// A check someone asked for: Refresh status, or just before a ring.
    @discardableResult
    func refreshAvailability() async -> Bool {
        let ok = await checkAvailability(asked: true)
        if ok, monitorTask == nil { startMonitoring() }
        return ok
    }

    /// `asked`: someone waits for the answer, so an error must show.
    private func checkAvailability(asked: Bool = false) async -> Bool {
        if statusChecking {
            while statusChecking && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            // What that check found, not an older reading that still counts.
            return !Task.isCancelled && lastCheckOK
        }
        guard SharedStore.demo == nil else { return false }
        statusChecking = true
        defer { statusChecking = false }
        let started = Date()
        let ok = await readAvailability(asked: asked)
        lastCheckOK = ok ?? false
        // Signed out or another account meanwhile: says nothing about Apple.
        guard ok != nil else { return false }
        schedule.checked(ok: lastCheckOK, unsettled: thisMacWatch.isUnsettled || newDeviceWatch.isUnsettled,
                         at: lastCheckOK ? started : .now)
        if isOpen, !checkedSinceOpening {
            objectWillChange.send()
            checkedSinceOpening = true
        }
        pollPause?.wake()
        return lastCheckOK
    }

    /// nil when the account changed before Apple answered.
    private func readAvailability(asked: Bool) async -> Bool? {
        guard hasCredentials else { updateSignedOut(); return false }
        if signedOut { updateSignedOut() }
        let account = appleID
        do {
            guard let password = SharedStore.password(appleID: account) else { return false }
            let saved = Set(config.devices.map(\.id))
            let reply = try await service.status(appleID: account, password: password, known: saved)
            let fresh = reply.snapshot
            guard !Task.isCancelled, account == appleID else { return nil }
            updateThisMac(reply)
            let changed = widgetReloadPolicy.shouldReload(previous: availability, current: fresh, now: .now)
            setAvailability(fresh)
            SharedStore.saveAvailability(fresh)
            StatusProbe.recordRuntime(fresh)
            if changed {
                WidgetCenter.shared.reloadAllTimelines()
            }
            // Unless the list was reloaded while Apple answered: this reply is older.
            if saved == Set(config.devices.map(\.id)) { addNewDevices(reply, saved: saved) }
            return true
        } catch {
            guard account == appleID else { return nil }
            let rejection = (error as? RingError).flatMap { [.badCredentials, .accountLocked].contains($0.kind) ? $0 : nil }
            if rejection == nil, !asked, schedule.keepsReadingIfCheckFails(open: isOpen) { return false }
            let wasValid = availability.valid
            setAvailability(AvailabilitySnapshot(checkedAt: .now))
            SharedStore.saveAvailability(availability)
            if wasValid { WidgetCenter.shared.reloadAllTimelines() }
            if let rejection { rejectSavedPassword(rejection) }
            return false
        }
    }

    /// Adds devices that joined the account since the list was loaded.
    private func addNewDevices(_ reply: StatusReply, saved: Set<String>) {
        // The first list comes from a full load, not from a status check.
        guard config.lastRefresh != nil else { return }
        let new = Self.cachedDevices(newDeviceWatch.update(reply, saved: saved))
        guard !new.isEmpty else { return }
        commit { $0.add(new) }
        Self.log.notice("Added \(new.count, privacy: .public) new devices; \(self.config.devices.count, privacy: .public) saved")
        FindMyRingShortcuts.updateAppShortcutParameters()
    }

    // MARK: Problems to show

    /// What the menu bar icon marks, if anything.
    var problem: BeckonProblem? {
        .current(signedOut: signedOut, thisMac: thisMacProblem, dismissed: thisMacWarningDismissed)
    }

    /// The warning about this Mac, unless it was dismissed here.
    var thisMacWarning: ThisMacProblem? { thisMacWarningDismissed ? nil : thisMacProblem }

    func setThisMacWarning(dismissed: Bool) {
        thisMacWarningDismissed = dismissed
        if SharedStore.demo == nil { ThisMac.dismissal.isOn = dismissed }
    }

    private func updateSignedOut() {
        let now = SharedStore.isSignedOut(appleID: appleID)
        if signedOut != now { signedOut = now }
        // Another account may list this Mac: start over after the next sign-in.
        if now { setThisMacProblem(nil); thisMacWatch = ThisMacWatch() }
    }

    private func updateThisMac(_ reply: StatusReply) {
        guard !ThisMac.isVirtual else { return }
        thisMacWatch.update(reply.thisMac, deviceIDs: Set(reply.snapshot.devices.keys), findMy: ThisMac.findMySwitch)
        setThisMacProblem(thisMacWatch.problem)
        // Fixed, so a later problem is news again.
        if reply.thisMac == .listed, thisMacWarningDismissed { setThisMacWarning(dismissed: false) }
    }

    private func setThisMacProblem(_ next: ThisMacProblem?) {
        guard thisMacProblem != next else { return }
        thisMacProblem = next
        Self.log.notice("This Mac's Find My problem: \(next.map { String(describing: $0) } ?? "none", privacy: .public)")
    }

    /// Screenshots only: made-up problems, never saved.
    func preview(signedOut: Bool = false, thisMac: ThisMacProblem? = nil) {
        guard SharedStore.demo != nil else { return }
        self.signedOut = signedOut
        thisMacProblem = thisMac
        thisMacWarningDismissed = false
    }

    // MARK: Changing

    private func commit(_ change: (inout SharedStore.Config) -> Void) {
        change(&config)
        SharedStore.save(config)
        WidgetCenter.shared.reloadAllTimelines()
    }

    func toggleFavorite(_ t: RingTarget) {
        commit { c in
            var favs = Set(c.favoriteIDs)
            if favs.contains(t.id) { favs.remove(t.id) } else { favs.insert(t.id) }
            c.favoriteIDs = c.devices.map(\.id).filter(favs.contains)
        }
    }

    func setHidden(_ t: RingTarget, _ hidden: Bool) {
        commit { c in
            c.hiddenIDs.removeAll { $0 == t.id }
            if hidden { c.hiddenIDs.append(t.id) }
        }
    }

    func setHotkeyTarget(_ t: RingTarget?) { commit { $0.hotkeyTarget = t?.id } }

    func setHotkeyText(_ text: String?) {
        guard config.hotkeyText != text else { return }
        commit { $0.hotkeyText = text }
    }

    func reloadHistory() { history = SharedStore.history() }

    func clearHistory() {
        SharedStore.clearHistory()
        reloadHistory()
        WidgetCenter.shared.reloadTimelines(ofKind: "RecentWidget")
    }

    // MARK: Account

    /// Signs in with Apple first and saves the password only once Apple has
    /// accepted it, so a mistyped password never shows as "Signed in" and is
    /// never retried in the background.
    func signIn(appleID raw: String, password: String) async -> Bool {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !id.isEmpty, !password.isEmpty, !refreshing else { return false }
        guard id.contains("@"), id.contains(".") else {
            status = "Enter the email address of your Apple Account."
            return false
        }
        refreshing = true
        defer { refreshing = false }
        status = "Signing in…"
        await service.forget()
        do {
            let found = try await service.devices(appleID: id, password: password)
            try SharedStore.savePassword(password, appleID: id)
            let devices = Self.cachedDevices(found)
            commit {
                $0.appleID = id
                $0.devices = devices
                $0.lastRefresh = .now
            }
            // The list was already fetched during sign-in, even if it is empty.
            // Opening the signed-in view must not immediately fetch it again.
            triedFirstLoad = true
            refreshError = nil
            thisMacWatch = ThisMacWatch()
            updateSignedOut()
            status = devices.isEmpty ? "No ringable devices found." : ""
            FindMyRingShortcuts.updateAppShortcutParameters()
            resumeMonitoring()
            return true
        } catch let error as RingError {
            status = error.message
        } catch {
            status = "Couldn't sign in: \(error.localizedDescription)"
        }
        await service.forget()
        return false
    }

    /// Apple turned the saved password down: it was changed, or the account is
    /// locked. Forget it, so nothing signs in with it again in the background
    /// (repeated rejected sign-ins are what get an Apple Account locked), and
    /// let the menu ask for it again. Devices and favorites stay.
    private func rejectSavedPassword(_ error: RingError) {
        SharedStore.forgetPassword(appleID: appleID)
        updateSignedOut()
        Task { await service.forget() }
        WidgetCenter.shared.reloadAllTimelines()
        status = error.kind == .accountLocked
            ? error.message
            : "Apple didn't accept the saved password. Sign in again."
        Self.log.error("Apple rejected the saved password; forgot it")
    }

    func signOut() {
        monitorTask?.cancel(); monitorTask = nil
        freshnessTask?.cancel(); freshnessTask = nil
        setAvailability(AvailabilitySnapshot())
        SharedStore.clear(appleID: appleID)
        Task { await service.forget() }
        config = SharedStore.load()
        updateSignedOut()
        WidgetCenter.shared.reloadAllTimelines()
        status = "Signed out."
    }

    // MARK: Loading devices

    func refresh() async {
        guard !refreshing else { return }
        guard let password = SharedStore.password(appleID: appleID) else {
            status = "Sign in first."
            return
        }
        refreshing = true
        defer { refreshing = false }
        do {
            let found = try await service.devices(appleID: appleID, password: password)
            let devices = Self.cachedDevices(found)
            // An empty or unreadable reply must not wipe a list that worked:
            // the menu and widgets would go blank until the next reload.
            if devices.isEmpty, !config.devices.isEmpty {
                Self.log.error("Reload returned no ringable devices; kept the \(self.config.devices.count, privacy: .public) saved ones")
                showRefreshError("Apple returned no devices this time, so the last list is kept.")
                return
            }
            commit {
                $0.devices = devices
                $0.lastRefresh = .now
            }
            Self.log.notice("Loaded the device list: \(devices.count, privacy: .public) devices")
            if devices.isEmpty { status = "No ringable devices found." }
            else if let e = refreshError, status == e { status = "" }
            else if status.hasPrefix("Sign") || status.hasPrefix("Couldn't load") { status = "" }
            refreshError = nil
            FindMyRingShortcuts.updateAppShortcutParameters()
            resumeMonitoring()
        } catch let error as RingError {
            showRefreshError(error.message)
            if error.kind == .badCredentials || error.kind == .accountLocked { rejectSavedPassword(error) }
        } catch {
            showRefreshError("Couldn't load devices: \(error.localizedDescription)")
        }
    }

    private static func cachedDevices(_ found: [FoundDevice]) -> [SharedStore.CachedDevice] {
        // Keep only the fields ringing needs, never location or battery data.
        found.filter(\.canRing).map {
            SharedStore.CachedDevice(id: $0.id, name: $0.name, model: $0.model,
                                     deviceClass: $0.deviceClass, online: $0.availability == .unknown ? nil : $0.availability == .online)
        }
    }

    private func showRefreshError(_ message: String) {
        status = message
        refreshError = message
    }

    /// When the menu, palette or window opens. Nothing is reloaded from
    /// Apple here: the list loads at sign-in or on Reload, so the app signs in
    /// only to ring. The one exception is a first load when no list is saved.
    func willAppear() {
        reloadHistory()
        startMonitoring()
        guard hasCredentials, !refreshing, config.devices.isEmpty, !triedFirstLoad else { return }
        triedFirstLoad = true
        Task { await refresh() }
    }

    // MARK: Ringing

    /// Rings one device through iCloud and records it.
    @discardableResult
    func ring(_ t: RingTarget, source: String) async -> Bool {
        guard ringingID == nil else {
            status = "Still ringing the last one…"
            return false
        }
        ringingID = t.id
        defer { ringingID = nil }
        status = "Sending request for \(t.name)…"

        var problem: String?
        var uncertain = false
        if let password = SharedStore.password(appleID: appleID) {
            do {
                // Always recheck inside the action: the visible widget/menu may be stale.
                guard await refreshAvailability() else {
                    status = "Needs refresh. Check your connection and refresh status."
                    return false
                }
                guard availability.state(for: t.id) == .online else {
                    status = availability.state(for: t.id) == .offline
                        ? "Offline. Open Find My to request a sound when it reconnects."
                        : "Needs refresh. Apple hasn't reported availability for this device."
                    return false
                }
                try await service.ring(deviceID: t.device.id, appleID: appleID, password: password)
            } catch let error as RingError {
                problem = error.message
                uncertain = error.kind == .uncertain
                if error.kind == .badCredentials || error.kind == .accountLocked { rejectSavedPassword(error) }
            } catch {
                problem = error.localizedDescription
            }
        } else {
            problem = "Sign in first."
        }

        let ok = problem == nil
        status = problem ?? "Request sent for \(t.name). Playback isn't confirmed."
        SharedStore.record(.init(
            target: t.id, name: t.name, kind: t.kind, date: .now, source: source, ok: ok, note: problem, uncertain: uncertain))
        reloadHistory()
        WidgetCenter.shared.reloadTimelines(ofKind: "RecentWidget")
        Self.log.notice("Ring from \(source, privacy: .public): \(ok ? "sent" : "failed", privacy: .public)")
        return ok
    }

    /// Rings with the on-screen confirmation: for the shortcut key, the
    /// palette, links and Shortcuts, where the menu isn't open.
    func ringWithHUD(_ t: RingTarget, source: String) async {
        RingHUD.shared.show(.ringing(t))
        let ok = await ring(t, source: source)
        RingHUD.shared.show(ok ? .sent(t) : .failed(t.name, status))
    }

    func ringHotkeyTarget() async {
        guard let t = hotkeyTarget else {
            RingHUD.shared.show(.failed(nil, "Star a device in Beckon first."))
            return
        }
        await ringWithHUD(t, source: "Shortcut key")
    }

    /// For links and Shortcuts: an id, or a name (exact, then case-insensitive).
    func target(named name: String) -> RingTarget? {
        let all = config.allTargets
        return config.target(id: name)
            ?? all.first { $0.name == name }
            ?? all.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            ?? all.first { Self.loose($0.name) == Self.loose(name) }
    }

    /// A name with case, curly apostrophes, punctuation and extra spaces
    /// ignored: Siri and typed links rarely match "Daniel’s iPhone" exactly.
    private static func loose(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let kept = lowered.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == " "
        }
        return String(String.UnicodeScalarView(kept))
            .split(separator: " ").joined(separator: " ")
    }
}
