import XCTest
@testable import FindMyRingKit

final class ThisMacTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let phone: [String: Any] = ["id": "phone", "name": "Alex's iPhone", "rawDeviceModel": "iPhone18,1", "deviceClass": "iPhone"]
    private let oldMac: [String: Any] = ["id": "old", "name": "Old iMac", "rawDeviceModel": "iMac21,1", "deviceClass": "iMac"]
    private let thisMac: [String: Any] = ["id": "this", "name": "Alex’s MacBook Air ", "rawDeviceModel": "Mac16,12", "deviceClass": "MacBookAir"]

    private func listing(_ devices: [[String: Any]], known: Set<String> = []) -> ThisMacListing {
        ThisMacListing(devices: devices, model: "Mac16,12", name: "Alex's MacBook Air", known: known)
    }

    private func watch(_ findMy: FindMyMacSwitch, replies: Int = ThisMacWatch.confirmations) -> ThisMacWatch {
        var watch = ThisMacWatch()
        for _ in 0..<replies { watch.update(.missing, deviceIDs: ["phone", "old"], findMy: findMy, now: now) }
        return watch
    }

    // MARK: Is this Mac in the reply?

    func testFindsThisMacByModelAndName() {
        XCTAssertEqual(listing([phone, oldMac, thisMac]), .listed)
        XCTAssertEqual(listing([phone, oldMac]), .missing)
    }

    func testAnotherModelWithThisMacsNameIsNotThisMac() {
        var migrated = oldMac
        migrated["name"] = "Alex's MacBook Air"
        XCTAssertEqual(listing([phone, migrated]), .missing)
    }

    func testStaysUnclearWhenItCannotTell() {
        var renamed = thisMac
        renamed["name"] = "Studio"
        XCTAssertEqual(listing([phone, renamed]), .unclear, "same model, other name")
        var noModel = oldMac
        noModel["rawDeviceModel"] = nil
        XCTAssertEqual(listing([phone, noModel]), .unclear, "a Mac without a model")
        XCTAssertEqual(listing([["id": "x"]]), .unclear, "nothing known about it")
        XCTAssertEqual(listing([]), .unclear, "empty reply")
        XCTAssertEqual(ThisMacListing(devices: [phone], model: "", name: "Mac", known: []), .unclear, "own model unknown")
    }

    func testReplyMissingASavedDeviceIsUnclear() {
        XCTAssertEqual(listing([phone], known: ["phone", "old"]), .unclear)
        XCTAssertEqual(listing([phone, oldMac], known: ["phone", "old"]), .missing)
    }

    func testAccessoryWithoutAModelDoesNotMatter() {
        XCTAssertEqual(listing([phone, ["id": "pods", "name": "AirPods", "deviceClass": "Accessory"]]), .missing)
    }

    // MARK: Which warning

    func testFindMyMacOff() {
        XCTAssertEqual(watch(.init(isOn: false, changedAt: now)).problem, .findMyOff)
    }

    func testFindMyMacOnUnderAnotherAccount() {
        XCTAssertEqual(watch(.init(isOn: true, changedAt: now.addingTimeInterval(-86400))).problem, .otherAccount)
        XCTAssertEqual(watch(.init(isOn: true)).problem, .otherAccount)
    }

    func testUnknownSwitchClaimsNeitherOnNorOff() {
        XCTAssertEqual(watch(.init(isOn: nil)).problem, .notListed)
    }

    func testJustTurnedOnWaitsForAppleToListTheMac() {
        var watch = watch(.init(isOn: true, changedAt: now.addingTimeInterval(-60)))
        XCTAssertNil(watch.problem)
        watch.update(.missing, deviceIDs: ["phone", "old"], findMy: .init(isOn: true, changedAt: now), now: now.addingTimeInterval(301))
        XCTAssertEqual(watch.problem, .otherAccount)
    }

    func testFewRepliesOrAChangingListNeverWarn() {
        XCTAssertNil(watch(.init(isOn: false), replies: ThisMacWatch.confirmations - 1).problem)
        var changing = ThisMacWatch()
        for index in 0..<20 {
            changing.update(.missing, deviceIDs: ["phone", "device-\(index)"], findMy: .init(isOn: false), now: now)
        }
        XCTAssertNil(changing.problem)
    }

    /// A failed request makes no update; an unusable one says `.unclear`.
    func testFailedAndPartialRepliesNeverWarn() {
        var watch = ThisMacWatch()
        for _ in 0..<20 {
            watch.update(listing([]), deviceIDs: [], findMy: .init(isOn: false), now: now)
            watch.update(listing([phone], known: ["phone", "old"]), deviceIDs: ["phone"], findMy: .init(isOn: false), now: now)
        }
        XCTAssertNil(watch.problem)
    }

    // MARK: Clearing and dismissing

    func testClearsOnTheFirstReplyWithThisMac() {
        var watch = watch(.init(isOn: true))
        XCTAssertNotNil(watch.problem)
        watch.update(.listed, deviceIDs: ["phone", "old", "this"], findMy: .init(isOn: true), now: now)
        XCTAssertNil(watch.problem)
        watch.update(.missing, deviceIDs: ["phone", "old"], findMy: .init(isOn: true), now: now)
        XCTAssertNil(watch.problem, "has to be confirmed again")
    }

    func testDismissalStaysWithTheMacItWasMadeOn() {
        let suite = "beckon-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let here = ThisMacDismissal(defaults: defaults, macID: "a")
        XCTAssertFalse(here.isOn)
        here.isOn = true
        XCTAssertTrue(ThisMacDismissal(defaults: defaults, macID: "a").isOn)
        XCTAssertFalse(ThisMacDismissal(defaults: defaults, macID: "b").isOn, "settings moved to another Mac")
        XCTAssertFalse(ThisMacDismissal(defaults: defaults, macID: "").isOn)
        here.isOn = false
        XCTAssertFalse(here.isOn)
    }

    func testWhatTheMenuBarIconMarks() {
        XCTAssertNil(BeckonProblem.current(signedOut: false, thisMac: nil, dismissed: false))
        XCTAssertEqual(BeckonProblem.current(signedOut: false, thisMac: .findMyOff, dismissed: false), .thisMac(.findMyOff))
        XCTAssertNil(BeckonProblem.current(signedOut: false, thisMac: .otherAccount, dismissed: true))
        XCTAssertEqual(BeckonProblem.current(signedOut: true, thisMac: .otherAccount, dismissed: true), .signedOut)
    }

    // MARK: The switch on disk

    func testReadsTheSwitchFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (values, expected) in [(["FMMEnabled": true], true), (["FMMEnabled": false], false), ([:], nil)] as [([String: Bool], Bool?)] {
            let file = folder.appendingPathComponent("switch.plist")
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: file)
            XCTAssertEqual(FindMyMacSwitch(file: file).isOn, expected)
            XCTAssertNotNil(FindMyMacSwitch(file: file).changedAt)
        }
        XCTAssertEqual(FindMyMacSwitch(file: folder.appendingPathComponent("missing.plist")), FindMyMacSwitch(isOn: nil))
    }
}
