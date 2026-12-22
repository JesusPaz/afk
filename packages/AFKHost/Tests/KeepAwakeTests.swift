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
        let keepAwake = KeepAwake(preferences: preferences, claudeWorking: { false })
        defer { keepAwake.stop() }
        XCTAssertFalse(keepAwake.awake)
        XCTAssertEqual(ours(), 0)
        keepAwake.schedule.mode = .always
        XCTAssertTrue(keepAwake.awake)
        XCTAssertEqual(ours(), 1)
        keepAwake.schedule.display = true
        XCTAssertEqual(ours(), 2, "The display assertion joins the system one")
        XCTAssertEqual(KeepAwake(preferences: preferences, claudeWorking: { false }).schedule.mode, .always, "Saved")
        keepAwake.schedule.mode = .off
        XCTAssertFalse(keepAwake.awake)
        XCTAssertEqual(ours(), 0)
    }
    @MainActor func testStaysAwakeWhileClaudeWorksAndReleasesWhenItFinishes() throws {
        let suite = "afk-awake-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        var working = true
        let keepAwake = KeepAwake(preferences: preferences, claudeWorking: { working })
        defer { keepAwake.stop() }
        XCTAssertFalse(keepAwake.awake, "Off unless asked")
        keepAwake.schedule.whileClaudeWorks = true
        XCTAssertTrue(keepAwake.awake); XCTAssertTrue(keepAwake.forClaude)
        XCTAssertEqual(ours(), 1)
        working = false; keepAwake.apply()
        XCTAssertFalse(keepAwake.awake, "Claude finished: the Mac may sleep")
        XCTAssertEqual(ours(), 0)
    }

    @MainActor func testClaudeChangesTheSettingsWithAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("afk-awake-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "afk-awake-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let keepAwake = KeepAwake(preferences: preferences, folder: folder, claudeWorking: { false })
        defer { keepAwake.stop() }
        let file = folder.appendingPathComponent("keep-awake.json")
        try Data(#"{"mode": "workHours", "start": "09:30", "end": "02:00", "days": ["sat", "sun"], "whileClaudeWorks": true}"#.utf8).write(to: file)
        keepAwake.apply()
        XCTAssertEqual(keepAwake.schedule.mode, .workHours)
        XCTAssertEqual(keepAwake.schedule.start, 9 * 60 + 30)
        XCTAssertEqual(keepAwake.schedule.end, 2 * 60)
        XCTAssertEqual(keepAwake.schedule.weekdays, [1, 7])
        XCTAssertTrue(keepAwake.schedule.whileClaudeWorks)
        XCTAssertFalse(keepAwake.schedule.display, "Missing fields keep their value")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try Data(#"{"start": "25:00"}"#.utf8).write(to: file)
        keepAwake.apply()
        XCTAssertEqual(keepAwake.schedule.start, 9 * 60 + 30)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("keep-awake.json.rejected").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("keep-awake.error.txt").path))
    }

    func testAnyBusyClaudeOnlyCountsLiveProcesses() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("afk-claude-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ pid: Int32, _ status: String) throws {
            try Data(#"{"pid": \#(pid), "status": "\#(status)"}"#.utf8).write(to: root.appendingPathComponent("\(pid).json"))
        }
        try write(getpid(), "idle")
        XCTAssertFalse(ClaudeSession.anyBusy(root: root))
        try write(99_999_999, "busy")
        XCTAssertFalse(ClaudeSession.anyBusy(root: root), "A crashed Claude leaves its file behind")
        try write(getpid(), "busy")
        XCTAssertTrue(ClaudeSession.anyBusy(root: root))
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
