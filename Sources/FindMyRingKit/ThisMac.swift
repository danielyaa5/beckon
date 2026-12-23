import Foundation

/// Whether the Mac Beckon runs on is in Apple's device list.
public enum ThisMacListing: Equatable, Sendable {
    case listed, missing
    /// The reply doesn't settle it, so nobody gets warned.
    case unclear

    /// `model` is the hardware model ("Mac16,1"). Names alone don't decide:
    /// they go stale and repeat. `known` holds the saved list's device IDs; a
    /// reply without one of them may be cut short.
    public init(devices: [[String: Any]], model: String, name: String, known: Set<String>) {
        let ids = Set(devices.compactMap { $0["id"] as? String })
        guard !model.isEmpty, !ids.isEmpty, ids.isSuperset(of: known) else { self = .unclear; return }
        var sameModel = false
        for device in devices {
            let rawModel = device["rawDeviceModel"] as? String ?? ""
            let kind = (device["deviceClass"] as? String ?? "").lowercased()
            // A Mac (or something unnamed) without a model could be this one.
            if rawModel.isEmpty {
                if kind.isEmpty || kind.contains("mac") { self = .unclear; return }
                continue
            }
            guard rawModel.caseInsensitiveCompare(model) == .orderedSame else { continue }
            if Self.plain(device["name"] as? String ?? "") == Self.plain(name) { self = .listed; return }
            sameModel = true
        }
        // The same model under another name: renamed, or a second Mac like it.
        self = sameModel ? .unclear : .missing
    }

    private static func plain(_ name: String) -> String {
        name.replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// The Mac's own Find My switch. It belongs to the whole Mac, not to one user,
/// and doesn't say which Apple Account turned it on.
public struct FindMyMacSwitch: Equatable, Sendable {
    /// nil when macOS doesn't say.
    public var isOn: Bool?
    public var changedAt: Date?

    public init(isOn: Bool?, changedAt: Date? = nil) {
        self.isOn = isOn; self.changedAt = changedAt
    }

    public init(file: URL = URL(fileURLWithPath: "/Library/Preferences/com.apple.FindMyMac.plist")) {
        // Read the file itself: UserDefaults would serve a cached copy.
        let values = (try? Data(contentsOf: file)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        self.init(isOn: values?["FMMEnabled"] as? Bool, changedAt: attributes?[.modificationDate] as? Date)
    }
}

/// Why this Mac can't be rung.
public enum ThisMacProblem: Equatable, Sendable {
    case findMyOff
    /// On, but Apple doesn't list the Mac for the account Beckon uses.
    case otherAccount
    /// Not listed, and macOS doesn't say whether Find My Mac is on.
    case notListed
}

/// Turns Apple's replies into a warning. It takes several matching replies in a
/// row to raise one and a single reply with this Mac in it to clear it. Failed
/// requests never get here, so they change nothing.
public struct ThisMacWatch: Sendable {
    public static let confirmations = 5
    /// How long Apple gets to list a Mac after Find My Mac changed on it.
    public static let settling: TimeInterval = 5 * 60

    public private(set) var problem: ThisMacProblem?
    private var misses = 0
    /// Whether more replies are needed to tell.
    public var isUnsettled: Bool { (1..<Self.confirmations).contains(misses) }
    private var missedIn: Set<String> = []

    public init() {}

    public mutating func update(_ listing: ThisMacListing, deviceIDs: Set<String>,
                                findMy: @autoclosure () -> FindMyMacSwitch, now: Date = .now) {
        guard listing == .missing else {
            self = ThisMacWatch()
            return
        }
        misses = deviceIDs == missedIn ? misses + 1 : 1
        missedIn = deviceIDs
        guard misses >= Self.confirmations else { return }
        let findMy = findMy()
        switch findMy.isOn {
        case false?: problem = .findMyOff
        case true?:
            let age = findMy.changedAt.map(now.timeIntervalSince) ?? .infinity
            problem = (0..<Self.settling).contains(age) ? nil : .otherAccount
        case nil: problem = .notListed
        }
    }
}

/// "Don't warn again". Tied to the Mac, because Migration Assistant
/// copies settings to the next one.
public struct ThisMacDismissal {
    public static let key = "thisMacWarningOffFor"
    private let defaults: UserDefaults
    private let macID: String

    public init(defaults: UserDefaults, macID: String) {
        self.defaults = defaults; self.macID = macID
    }

    public var isOn: Bool {
        get { !macID.isEmpty && defaults.string(forKey: Self.key) == macID }
        nonmutating set {
            if newValue { defaults.set(macID, forKey: Self.key) } else { defaults.removeObject(forKey: Self.key) }
        }
    }
}

/// What the menu bar icon marks. Being signed out can't be dismissed: nothing
/// rings until it's fixed.
public enum BeckonProblem: Equatable, Sendable {
    case signedOut
    case thisMac(ThisMacProblem)

    public static func current(signedOut: Bool, thisMac: ThisMacProblem?, dismissed: Bool) -> BeckonProblem? {
        if signedOut { return .signedOut }
        guard let thisMac, !dismissed else { return nil }
        return .thisMac(thisMac)
    }
}
