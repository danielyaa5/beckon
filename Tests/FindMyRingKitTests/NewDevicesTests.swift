import XCTest
@testable import FindMyRingKit

final class NewDevicesTests: XCTestCase {
    /// Entries as Apple sends them.
    private func entry(_ id: String, sound: Bool? = true, name: String? = nil, status: String = "200") -> [String: Any] {
        var d: [String: Any] = ["id": id, "name": name ?? "Device \(id)", "deviceDisplayName": "MacBook Air",
                                "deviceClass": "MacBookAir", "deviceStatus": status,
                                "batteryLevel": 0.5, "batteryStatus": "Charging",
                                "location": ["latitude": 1.0, "longitude": 2.0, "horizontalAccuracy": 3.0, "timeStamp": 1_000.0]]
        if let sound { d["features"] = ["SND": sound] }
        return d
    }

    private func reply(_ entries: [[String: Any]], thisMac: ThisMacListing = .unclear) -> StatusReply {
        let devices = entries.map { FindMyRing.device($0, batteryAndLocation: false) }
        let states = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0.availability) })
        return StatusReply(snapshot: AvailabilitySnapshot(devices: states, checkedAt: .now, valid: true), thisMac: thisMac, devices: devices)
    }

    func testAddsANewRingableDeviceAtOnce() {
        var watch = NewDeviceWatch()
        let new = watch.update(reply([entry("a"), entry("b"), entry("new", name: "New Mac", status: "201")]), saved: ["a", "b"])
        XCTAssertEqual(new.map(\.id), ["new"])
        XCTAssertEqual(new.first?.name, "New Mac")
        XCTAssertEqual(new.first?.model, "MacBook Air")
        XCTAssertEqual(new.first?.availability, .offline)
        XCTAssertTrue(watch.update(reply([entry("a"), entry("b"), entry("new")]), saved: ["a", "b", "new"]).isEmpty, "only once")
    }

    func testStatusRepliesKeepNoBatteryOrLocation() {
        let status = FindMyRing.device(entry("a"), batteryAndLocation: false)
        XCTAssertNil(status.batteryLevel)
        XCTAssertNil(status.batteryStatus)
        XCTAssertNil(status.location)
        let full = FindMyRing.device(entry("a"), batteryAndLocation: true)
        XCTAssertEqual(full.batteryLevel, 0.5)
        XCTAssertNotNil(full.location)
    }

    func testNeverAddsADeviceThatCannotPlayASound() {
        var watch = NewDeviceWatch()
        for _ in 0..<20 {
            XCTAssertTrue(watch.update(reply([entry("a"), entry("silent", sound: false), entry("unsaid", sound: nil)]), saved: ["a"]).isEmpty)
        }
    }

    func testWaitsForAName() {
        var watch = NewDeviceWatch()
        XCTAssertTrue(watch.update(reply([entry("a"), entry("new", name: "")]), saved: ["a"]).isEmpty)
        XCTAssertEqual(watch.update(reply([entry("a"), entry("new")]), saved: ["a"]).map(\.id), ["new"])
    }

    func testAPartialReplyChangesNothing() {
        var watch = NewDeviceWatch()
        let partial = reply([entry("a"), entry("new")])
        for _ in 1..<NewDeviceWatch.confirmations {
            XCTAssertTrue(watch.update(partial, saved: ["a", "b"]).isEmpty)
        }
        XCTAssertTrue(watch.update(reply([entry("b"), entry("new")]), saved: ["a", "b"]).isEmpty, "a different part starts over")
        XCTAssertTrue(watch.update(partial, saved: ["a", "b"]).isEmpty)
    }

    /// A saved device that left the account must not block new ones for good.
    func testTheSameReplyAgainAndAgainCounts() {
        var watch = NewDeviceWatch()
        let reply = reply([entry("a"), entry("new")])
        for _ in 1..<NewDeviceWatch.confirmations {
            _ = watch.update(reply, saved: ["a", "left"])
            XCTAssertTrue(watch.isUnsettled)
        }
        XCTAssertEqual(watch.update(reply, saved: ["a", "left"]).map(\.id), ["new"])
        XCTAssertFalse(watch.isUnsettled)
        _ = watch.update(reply, saved: ["a", "left", "new"])
        XCTAssertFalse(watch.isUnsettled, "a device that left needs no extra checks")
    }

    func testThisMacsWarningClearsWhenThisMacIsTheNewDevice() {
        let off = FindMyMacSwitch(isOn: false)
        var mac = ThisMacWatch(), new = NewDeviceWatch()
        for _ in 0..<ThisMacWatch.confirmations { mac.update(.missing, deviceIDs: ["a"], findMy: off) }
        XCTAssertEqual(mac.problem, .findMyOff)
        var this = entry("this", name: "Alex's Mac"), other = entry("a")
        this["rawDeviceModel"] = "Mac16,12"; other["rawDeviceModel"] = "Mac14,2"
        let listing = ThisMacListing(devices: [other, this], model: "Mac16,12", name: "Alex's Mac", known: ["a"])
        let r = reply([other, this], thisMac: listing)
        XCTAssertEqual(new.update(r, saved: ["a"]).map(\.id), ["this"])
        mac.update(r.thisMac, deviceIDs: Set(r.snapshot.devices.keys), findMy: off)
        XCTAssertNil(mac.problem)
    }
}
