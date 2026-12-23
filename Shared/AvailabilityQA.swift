#if BECKON_QA
import Foundation
import FindMyRingKit

/// Only compiled into the separate QA app and extension. These calls cannot
/// contact Apple or operate a real device.
enum AvailabilityQA {
    static var folder: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedStore.appGroup)!
    }
    static var configuration: SharedStore.Config {
        var config = SharedStore.Config()
        config.appleID = "qa@example.invalid"
        config.devices = [
            .init(id: "qa-phone", name: "Test iPhone", model: "iPhone", deviceClass: "iPhone", online: true),
            .init(id: "qa-offline", name: "Test Mac", model: "Mac", deviceClass: "Mac", online: false),
            .init(id: "qa-unknown", name: "Unknown device", model: "iPad", deviceClass: "iPad", online: nil),
        ]
        config.favoriteIDs = config.devices.map(\.id)
        config.hiddenIDs = [NewDeviceCase.hidden.id]
        config.lastRefresh = .now
        return config
    }
    static func snapshot() -> AvailabilitySnapshot {
        let url = folder.appendingPathComponent("qa-state.txt")
        let state = (try? String(contentsOf: url, encoding: .utf8)).flatMap(DeviceAvailability.init(rawValue:)) ?? .online
        var states: [String: DeviceAvailability] = ["qa-phone": state, "qa-offline": .offline, "qa-unknown": .unknown]
        if let id = newDevice.device?.id { states[id] = .online }
        if newDevice == .cutShort { states["qa-offline"] = nil }
        return AvailabilitySnapshot(devices: states, checkedAt: .now, valid: true)
    }
    static func set(_ state: DeviceAvailability) {
        try? state.rawValue.write(to: folder.appendingPathComponent("qa-state.txt"), atomically: true, encoding: .utf8)
    }
    /// A device that joins the account while the app runs.
    enum NewDeviceCase: String, CaseIterable {
        case none, ringable, silent, hidden, cutShort = "cut-short"
        var id: String { self == .hidden ? "qa-new-hidden" : "qa-new" }
        var device: FoundDevice? {
            self == .none ? nil : FoundDevice(id: id, name: "New MacBook", model: "MacBook Air", deviceClass: "MacBookAir",
                                              isOnline: true, canRing: self != .silent)
        }
    }
    static var newDevice: NewDeviceCase {
        get {
            let state = try? String(contentsOf: folder.appendingPathComponent("qa-new-device.txt"), encoding: .utf8)
            return state.flatMap(NewDeviceCase.init(rawValue:)) ?? .none
        }
        set { try? newValue.rawValue.write(to: folder.appendingPathComponent("qa-new-device.txt"), atomically: true, encoding: .utf8) }
    }
    /// What Reload list gets.
    static var devices: [FoundDevice] {
        configuration.devices.map {
            FoundDevice(id: $0.id, name: $0.name, model: $0.model, deviceClass: $0.deviceClass ?? "", isOnline: $0.online == true, canRing: true)
        } + [newDevice.device].compactMap { $0 }
    }
    /// What the QA app pretends about the Mac it runs on.
    enum ThisMacCase: String, CaseIterable {
        case listed, findMyOff = "off", otherAccount = "other", unknown, failedReplies = "failed", signedOut = "signed-out"
    }
    static var thisMac: ThisMacCase {
        get {
            let state = try? String(contentsOf: folder.appendingPathComponent("qa-this-mac.txt"), encoding: .utf8)
            return state.flatMap(ThisMacCase.init(rawValue:)) ?? .listed
        }
        set { try? newValue.rawValue.write(to: folder.appendingPathComponent("qa-this-mac.txt"), atomically: true, encoding: .utf8) }
    }
    static func reply() throws -> StatusReply {
        if thisMac == .failedReplies { throw RingError(.server, "Apple couldn't be reached.") }
        return StatusReply(snapshot: snapshot(), thisMac: thisMac == .listed ? .listed : .missing,
                           devices: devices)
    }
    static var findMySwitch: FindMyMacSwitch {
        switch thisMac {
        case .findMyOff: FindMyMacSwitch(isOn: false)
        case .unknown: FindMyMacSwitch(isOn: nil)
        default: FindMyMacSwitch(isOn: true)
        }
    }
    static func receipt() {
        try? Date.now.ISO8601Format().write(to: folder.appendingPathComponent("qa-ring-receipt.txt"), atomically: true, encoding: .utf8)
    }
}
#endif
