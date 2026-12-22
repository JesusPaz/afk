#if os(macOS)
import XCTest
import IOKit.pwr_mgt
@testable import AFKHost

final class KeepAwakeTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Bogota")!
        return calendar
    }()
    // 2026-12-21 is a Monday, 2026-12-19 a Saturday.
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    func testWorkHoursOnWeekdaysOnly() {
        var schedule = KeepAwakeSchedule()
        XCTAssertFalse(schedule.state(now: date(21, 10), calendar: calendar).awake, "Off by default")
        schedule.mode = .workHours
        XCTAssertFalse(schedule.state(now: date(21, 7, 59), calendar: calendar).awake)
        let morning = schedule.state(now: date(21, 8), calendar: calendar)
        XCTAssertTrue(morning.awake)
        XCTAssertEqual(morning.until, date(21, 18))
        XCTAssertFalse(schedule.state(now: date(21, 18), calendar: calendar).awake)
        XCTAssertFalse(schedule.state(now: date(19, 10), calendar: calendar).awake, "Weekend")
        schedule.mode = .always
        XCTAssertTrue(schedule.state(now: date(19, 3), calendar: calendar).awake)
        XCTAssertNil(schedule.state(now: date(19, 3), calendar: calendar).until)
    }

    func testANightShiftRunsPastMidnightFromTheDayItStarts() {
        var schedule = KeepAwakeSchedule()
        schedule.mode = .workHours; schedule.start = 22 * 60; schedule.end = 6 * 60; schedule.weekdays = [6] // Friday
        let friday = 18
        XCTAssertTrue(schedule.state(now: date(friday, 23), calendar: calendar).awake)
        XCTAssertEqual(schedule.state(now: date(friday + 1, 5), calendar: calendar).until, date(friday + 1, 6), "Saturday morning is Friday's shift")
        XCTAssertFalse(schedule.state(now: date(friday + 1, 23), calendar: calendar).awake, "Saturday's own night is off")
        XCTAssertFalse(schedule.state(now: date(friday, 5), calendar: calendar).awake, "Thursday's shift is off")
    }

    @MainActor func testHoldsAndReleasesThePowerAssertions() throws {
        let suite = "afk-awake-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let keepAwake = KeepAwake(preferences: preferences)
        defer { keepAwake.stop() }
        XCTAssertFalse(keepAwake.awake)
        XCTAssertEqual(ours(), 0)
        keepAwake.schedule.mode = .always
        XCTAssertTrue(keepAwake.awake)
        XCTAssertEqual(ours(), 1)
        keepAwake.schedule.display = true
        XCTAssertEqual(ours(), 2, "The display assertion joins the system one")
        XCTAssertEqual(KeepAwake(preferences: preferences).schedule.mode, .always, "Saved")
        keepAwake.schedule.mode = .off
        XCTAssertFalse(keepAwake.awake)
        XCTAssertEqual(ours(), 0)
    }
    /// AFK's assertions currently held by this process.
    private func ours() -> Int {
        var copy: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&copy) == kIOReturnSuccess, let all = copy?.takeRetainedValue() as? [NSNumber: [[String: Any]]],
              let mine = all[NSNumber(value: getpid())] else { return 0 }
        return mine.filter { $0[kIOPMAssertionNameKey] as? String == "AFK keep awake" }.count
    }
}
#endif
