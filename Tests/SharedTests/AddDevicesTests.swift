import XCTest
import FindMyRingKit

/// Adding devices to the real saved list. Nothing here reads or writes files.
final class AddDevicesTests: XCTestCase {
    private func device(_ id: String, _ name: String = "Mac") -> SharedStore.CachedDevice {
        .init(id: id, name: name, model: "MacBook Air", deviceClass: "MacBookAir", online: true)
    }

    private var saved: SharedStore.Config {
        var c = SharedStore.Config()
        c.appleID = "alex@example.com"
        c.devices = [device("b", "B"), device("a", "A"), device("c", "C")]
        c.favoriteIDs = ["b", "c"]
        c.hiddenIDs = ["a", "gone"]
        c.hotkeyTarget = "c"
        c.hotkeyText = "⌃⌥⌘R"
        c.lastRefresh = Date(timeIntervalSince1970: 1)
        return c
    }

    func testAddsAfterTheSavedDevicesAndKeepsEverythingElse() {
        var c = saved
        c.add([device("new", "New")])
        XCTAssertEqual(c.devices, saved.devices + [device("new", "New")])
        XCTAssertEqual(c.favoriteIDs, saved.favoriteIDs)
        XCTAssertEqual(c.favorites.map(\.id), ["b", "c"])
        XCTAssertEqual(c.hiddenIDs, saved.hiddenIDs)
        XCTAssertEqual(c.hotkeyTarget, "c")
        XCTAssertEqual(c.hotkeyText, saved.hotkeyText)
        XCTAssertEqual(c.lastRefresh, saved.lastRefresh)
        XCTAssertEqual(c.appleID, saved.appleID)
    }

    func testADeviceHiddenBeforeStaysHidden() {
        var c = saved
        c.add([device("gone", "Old Mac")])
        XCTAssertEqual(c.visibleDevices.map(\.id), ["b", "c"])
        XCTAssertEqual(c.allTargets.map(\.id), ["b", "c", "a", "gone"])
    }

    func testNeverRenamesOrRepeatsASavedDevice() {
        var c = saved
        c.add([device("a", "Renamed"), device("b", "Renamed")])
        XCTAssertEqual(c.devices, saved.devices)
    }

    /// The add changes the list as it is now, so a star or hide made while
    /// Apple was answering survives.
    func testKeepsAStarAndAHideMadeWhileAppleWasAnswering() {
        var c = saved
        c.favoriteIDs = ["b", "a", "c"]
        c.hiddenIDs = ["c"]
        c.add([device("new")])
        XCTAssertEqual(c.favoriteIDs, ["b", "a", "c"])
        XCTAssertEqual(c.hiddenIDs, ["c"])
    }
}
