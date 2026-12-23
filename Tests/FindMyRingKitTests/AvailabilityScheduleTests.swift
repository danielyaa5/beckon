import XCTest
@testable import FindMyRingKit

final class AvailabilityScheduleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func checked(_ results: Bool..., at date: Date? = nil) -> AvailabilitySchedule {
        var s = AvailabilitySchedule()
        for ok in results { s.checked(ok: ok, at: date ?? start) }
        return s
    }

    /// Runs the schedule as the app does and returns when it checked.
    private func checks(_ s: inout AvailabilitySchedule, open: (TimeInterval) -> Bool, until end: TimeInterval,
                        ok: (TimeInterval) -> Bool = { _ in true }) -> [TimeInterval] {
        var times: [TimeInterval] = [], wasOpen = false
        for second in stride(from: 0, through: end, by: 1) {
            let isOpen = open(second)
            if isOpen, !wasOpen { s.nudge(at: at(second)) }
            wasOpen = isOpen
            if s.wait(open: isOpen, at: at(second)) == 0 { times.append(second); s.checked(ok: ok(second), at: at(second)) }
        }
        return times
    }

    func testChecksEveryFiveMinutesWhileClosed() {
        var s = AvailabilitySchedule()
        XCTAssertEqual(checks(&s, open: { _ in false }, until: 1200), [0, 300, 600, 900, 1200])
    }

    func testADayClosedIsUnderThreeHundredRequests() {
        var s = AvailabilitySchedule()
        XCTAssertEqual(checks(&s, open: { _ in false }, until: 86_399).count, 288)
    }

    func testChecksEveryFiveSecondsWhileOpen() {
        var s = AvailabilitySchedule()
        XCTAssertEqual(checks(&s, open: { _ in true }, until: 20), [0, 5, 10, 15, 20])
    }

    func testChecksAtOnceOnOpeningAndSlowsDownAfterClosing() {
        var s = AvailabilitySchedule()
        XCTAssertEqual(checks(&s, open: { (202...213).contains($0) }, until: 600), [0, 202, 207, 212, 512])
    }

    func testOpeningAfterALongTimeClosedChecksAtOnceAndStillHasAReading() {
        var s = checked(true)
        let last = AvailabilitySnapshot(devices: ["phone": .online], checkedAt: start, valid: true)
        s.nudge(at: at(299))
        XCTAssertEqual(s.wait(open: true, at: at(299)), 0)
        XCTAssertEqual(last.state(for: "phone", at: at(299)), .online)
    }

    func testAReadingOutlivesOneMissedCheckButNotTwo() {
        let reading = AvailabilitySnapshot(devices: ["phone": .online], checkedAt: start, valid: true)
        let missedOne = 2 * AvailabilitySchedule.closed, missedTwo = 3 * AvailabilitySchedule.closed
        XCTAssertEqual(reading.state(for: "phone", at: at(missedOne + 30)), .online)
        XCTAssertEqual(reading.state(for: "phone", at: at(missedTwo)), .unknown)
        // The widget draws what it was last sent, which can be a heartbeat older.
        XCTAssertLessThan(AvailabilityWidgetReloadPolicy.heartbeat + missedOne, AvailabilitySnapshot.maximumAge)
    }

    func testOnlyTheFirstFailureWhileClosedKeepsTheReading() {
        XCTAssertTrue(checked(true).keepsReadingIfCheckFails(open: false))
        XCTAssertFalse(checked(true).keepsReadingIfCheckFails(open: true))
        XCTAssertFalse(checked(true, false).keepsReadingIfCheckFails(open: false))
        XCTAssertTrue(checked(false, false, true).keepsReadingIfCheckFails(open: false))
    }

    func testErrorsStretchTheWaitAndNeverShortenIt() {
        var s = checked(true)
        var open: [TimeInterval] = []
        for _ in 0..<7 {
            s.checked(ok: false, at: start)
            open.append(s.wait(open: true, at: start))
            XCTAssertEqual(s.wait(open: false, at: start), 300)
        }
        XCTAssertEqual(open, [15, 30, 60, 120, 240, 300, 300])
        s.checked(ok: true, at: start)
        XCTAssertEqual(s.wait(open: true, at: start), 5)
    }

    /// Each try may be a sign-in, so opening must not add more than one per 15 s.
    func testOpeningAgainAndAgainDuringErrorsIsLimited() {
        var s = AvailabilitySchedule()
        let times = checks(&s, open: { Int($0) % 2 == 0 }, until: 60, ok: { _ in false })
        XCTAssertEqual(times, [0, 15, 30, 45, 60])
    }

    func testASignInEndsALongErrorWait() {
        var s = checked(false, false, false, false)
        s.askNow(at: at(1))
        XCTAssertEqual(s.wait(open: false, at: at(1)), 0)
        XCTAssertEqual(s.failures, 0)
    }

    func testTheNetworkComingBackAfterAFailedWakeUpCheck() {
        var s = checked(true)
        s.nudge(at: at(30_000))
        XCTAssertEqual(s.wait(open: false, at: at(30_000)), 0, "awake")
        s.checked(ok: false, at: at(30_001))
        s.nudge(at: at(30_004))
        XCTAssertEqual(s.wait(open: false, at: at(30_004)), 12, "15 seconds after the error, not 5 minutes")
    }

    func testASurpriseIsFollowedUpQuicklyButNotForever() {
        var s = AvailabilitySchedule()
        var waits: [TimeInterval] = []
        for _ in 0..<7 { s.checked(ok: true, unsettled: true, at: start); waits.append(s.wait(open: false, at: start)) }
        XCTAssertEqual(waits, [5, 5, 5, 5, 300, 300, 300])
        s.checked(ok: true, at: start)
        s.checked(ok: true, unsettled: true, at: start)
        XCTAssertEqual(s.wait(open: false, at: start), 5)
    }

    func testFollowUpsAreEnoughForBothWatches() {
        XCTAssertEqual(AvailabilitySchedule.followUps + 1, ThisMacWatch.confirmations)
        XCTAssertEqual(AvailabilitySchedule.followUps + 1, NewDeviceWatch.confirmations)
        var mac = ThisMacWatch(), unsettled: [Bool] = []
        for _ in 0..<6 { mac.update(.missing, deviceIDs: ["a"], findMy: FindMyMacSwitch(isOn: false)); unsettled.append(mac.isUnsettled) }
        XCTAssertEqual(unsettled, [true, true, true, true, false, false])
        XCTAssertFalse(ThisMacWatch().isUnsettled)
    }

    func testAClockSetBackDoesNotStopTheChecks() {
        XCTAssertEqual(checked(true).wait(open: false, at: at(-90_000)), 300)
        XCTAssertEqual(checked(true).wait(open: true, at: at(-90_000)), 5)
    }
}
