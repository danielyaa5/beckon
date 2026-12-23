import Foundation

/// Availability reported by Apple, not a direct reachability test.
public enum DeviceAvailability: String, Codable, Sendable {
    case online, offline, unknown

    /// Apple moves an unreachable device back and forth between 201 (offline)
    /// and 203 (pending, no answer yet), so both read as offline.
    public init(status: String?) {
        switch status {
        case "200": self = .online
        case "201", "203": self = .offline
        default: self = .unknown
        }
    }

    public var title: String {
        switch self {
        case .online: "Reported online"
        case .offline: "Offline"
        case .unknown: "Needs refresh"
        }
    }
}

public struct AvailabilitySnapshot: Codable, Equatable, Sendable {
    public var devices: [String: DeviceAvailability]
    public var checkedAt: Date
    public var valid: Bool
    public static let maximumAge: TimeInterval = 15

    public init(devices: [String: DeviceAvailability] = [:], checkedAt: Date = .distantPast, valid: Bool = false) {
        self.devices = devices; self.checkedAt = checkedAt; self.valid = valid
    }

    public var expires: Date { checkedAt.addingTimeInterval(Self.maximumAge) }
    public func state(for id: String, at now: Date = .now) -> DeviceAvailability {
        guard valid, now >= checkedAt.addingTimeInterval(-5), now < expires else { return .unknown }
        return devices[id] ?? .unknown
    }

    /// Whether two snapshots render identically in the app's UI (`valid` and
    /// per-device states match, ignoring the `checkedAt` timestamp).
    public func hasSameDisplayState(as other: AvailabilitySnapshot) -> Bool {
        valid == other.valid && devices == other.devices
    }
}

/// One answer from Apple.
public struct StatusReply: Sendable {
    public var snapshot: AvailabilitySnapshot
    public var thisMac: ThisMacListing
    /// Every device in the reply, without battery or location.
    public var devices: [FoundDevice]

    public init(snapshot: AvailabilitySnapshot, thisMac: ThisMacListing, devices: [FoundDevice] = []) {
        self.snapshot = snapshot; self.thisMac = thisMac; self.devices = devices
    }
}

/// Polling targets one second without overlapping requests; errors reduce traffic.
public struct AvailabilityPollPolicy: Sendable {
    public private(set) var failures = 0
    public init() {}
    public mutating func completed(ok: Bool) -> TimeInterval {
        failures = ok ? 0 : min(failures + 1, 6)
        return ok ? 1 : min(300, 15 * pow(2, Double(failures - 1)))
    }
}

/// The wait between polls. Errors stretch it to five minutes, so a new sign-in
/// or a good answer ends it early instead of leaving "Needs refresh" on screen.
@MainActor
public final class AvailabilityPollPause {
    private var sleep: Task<Void, Never>?
    private var woken = false
    public init() {}

    /// Returns true when `wake()` ended the wait, not the clock.
    public func wait(_ seconds: TimeInterval) async -> Bool {
        if !woken {
            let sleep = Task { do { try await Task.sleep(for: .seconds(seconds)) } catch {} }
            self.sleep = sleep
            await withTaskCancellationHandler { await sleep.value } onCancel: { sleep.cancel() }
            self.sleep = nil
        }
        defer { woken = false }
        return woken
    }

    /// Also counts when no wait is running: the next one then ends at once.
    public func wake() {
        woken = true
        sleep?.cancel()
    }
}

public enum SoundResponse {
    /// A successful transport response is not proof of audible playback.
    public static func validate(_ json: [String: Any]) throws {
        if let errors = json["serviceErrors"] as? [[String: Any]], !errors.isEmpty {
            throw RingError(.server, "Apple couldn't accept the request. Try again later.")
        }
        if let error = json["error"] as? String, !error.isEmpty {
            throw RingError(.server, "Apple couldn't accept the request. Try again later.")
        }
        guard !json.isEmpty else { throw RingError(.uncertain, "Couldn't confirm. The request may have gone through.") }
        if let code = json["statusCode"], String(describing: code) != "200" {
            throw RingError(.server, "Apple couldn't accept the request. Try again later.")
        }
    }
}

/// Status changes update immediately; unchanged data still needs a heartbeat
/// so a widget's previously rendered reading doesn't expire while polling works.
public struct AvailabilityWidgetReloadPolicy: Sendable {
    private var lastReload = Date.distantPast
    public init() {}
    public mutating func shouldReload(previous: AvailabilitySnapshot, current: AvailabilitySnapshot, now: Date) -> Bool {
        guard previous.devices != current.devices || previous.valid != current.valid
                || now.timeIntervalSince(lastReload) >= 10 else { return false }
        lastReload = now
        return true
    }
}
