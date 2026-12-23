import XCTest
@testable import AFKCore

final class CustomizationTests: XCTestCase {
    func testLookAppliesWhatIsValidAndExplainsTheRest() throws {
        let file = ##"{"accent": "#112233", "ready": "blue", "tint": 3, "surprise": 1, "terminal": {"fontSize": 15, "ansi": ["#000000"]}, "sidebar": {"density": "compact", "sections": ["groups"]}, "names": {"bots": "Team"}, "actions": [{"title": "Logs", "command": "tail -f x", "folder": "~/w"}, {"title": "Bad"}, {"title": "Here", "command": "ls", "target": "current"}]}"##
        let (look, problems) = try XCTUnwrap(Look.parse(Data(file.utf8)))
        XCTAssertEqual(look.accent, "#112233")
        XCTAssertNil(look.ready); XCTAssertNil(look.tint); XCTAssertNil(look.terminal.ansi)
        XCTAssertEqual(look.terminal.fontSize, 15)
        XCTAssertEqual(look.density, .compact)
        XCTAssertEqual(look.sections, [.groups, .bots, .terminals], "A section left out still shows, after the chosen ones")
        XCTAssertEqual(look.names["bots"], "Team")
        XCTAssertEqual(look.actions.map(\.title), ["Logs", "Here"])
        XCTAssertEqual(look.actions[0].directory, "~/w")
        XCTAssertEqual(problems.count, 5, "\(problems)")
        XCTAssertNil(Look.parse(Data("{".utf8)))
        XCTAssertEqual(Look.parse(Data("{}".utf8))?.look, Look())
    }
    func testCommandsNeverReachThePhone() throws {
        var look = Look()
        look.actions = [.init(id: "a", title: "Logs", command: "secret", directory: "~/private"), .init(id: "b", title: "Here", command: "x", target: .current)]
        let sent = String(decoding: try JSONEncoder().encode(look.forPhone), as: UTF8.self)
        XCTAssertFalse(sent.contains("secret")); XCTAssertFalse(sent.contains("private"))
        XCTAssertEqual(look.forPhone.actions.map(\.id), ["a"])
    }
    func testNotificationSettingsAreReadOnTheMacOnly() throws {
        let file = #"{"notifications": {"sound": false, "noticesPerHour": 2, "quiet": {"from": "22:00", "to": "07:30"}, "muted": ["Costs"], "command": "private-command"}}"#
        let (look, problems) = try XCTUnwrap(Look.parse(Data(file.utf8)))
        XCTAssertEqual(problems, []); let settings = try XCTUnwrap(look.notifications)
        XCTAssertEqual(settings.sound, false); XCTAssertEqual(settings.noticesPerHour, 2); XCTAssertNil(settings.enabled)
        XCTAssertNil(look.forPhone.notifications)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(look.forPhone), as: UTF8.self).contains("private-command"))
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        func quiet(_ hour: Int, _ minute: Int = 0) -> Bool { settings.isQuiet(calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: hour, minute: minute))!, calendar: calendar) }
        XCTAssertTrue(quiet(22)); XCTAssertTrue(quiet(3)); XCTAssertTrue(quiet(7, 29)); XCTAssertFalse(quiet(7, 30)); XCTAssertFalse(quiet(21, 59))
        for bad in [#"{"quiet": {"from": "22:00"}}"#, #"{"quiet": {"from": "25:00", "to": "07:00"}}"#, #"{"command": "a\nb"}"#, #"{"sound": "no"}"#] {
            XCTAssertEqual(Look.parse(Data("{\"notifications\": \(bad)}".utf8))?.problems.count, 1, bad)
        }
        // A Mac that predates this sends a look without it.
        XCTAssertEqual(try JSONDecoder().decode(Look.self, from: JSONEncoder().encode(Look())), Look())
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(Look()), as: UTF8.self).contains("notifications"))
    }
    func testOnlyTheOfferedAnswersCount() {
        let yesNo = Decision(kind: .yesNo, title: "x", source: "s"), several = Decision(kind: .multiple, title: "x", options: ["a", "b"], source: "s")
        XCTAssertTrue(yesNo.accepts(["yes"])); XCTAssertFalse(yesNo.accepts(["maybe"])); XCTAssertFalse(yesNo.accepts([])); XCTAssertFalse(yesNo.accepts(["yes", "no"]))
        XCTAssertTrue(several.accepts([])); XCTAssertTrue(several.accepts(["b", "a"])); XCTAssertFalse(several.accepts(["a", "a"]))
        XCTAssertNotNil(Decision.webPage("https://github.com/a/b/pull/1"))
        for bad in ["http://a.com", "file:///etc/passwd", "https://github.com@evil.com", "x-apple.systempreferences:x", "https://"] { XCTAssertNil(Decision.webPage(bad), bad) }
    }
    func testBotSchedules() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/Bogota")!
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))! }
        var bot = Bot(name: "Reviews", instructions: "x"); bot.created = date(20, 12)
        XCTAssertNil(bot.due(now: date(21, 12), calendar: calendar), "Only when asked")
        bot.time = 8 * 60
        XCTAssertEqual(bot.due(now: date(21, 9), calendar: calendar), date(21, 8))
        bot.every = 30; bot.until = 18 * 60; bot.weekdays = ScheduledAgent.weekdaysOnly
        XCTAssertNil(bot.due(now: date(20, 14), calendar: calendar), "2026-12-20 is a Sunday")
        XCTAssertNil(bot.due(now: date(21, 7, 59), calendar: calendar))
        XCTAssertNotNil(bot.due(now: date(21, 8), calendar: calendar))
        bot.lastRun = date(21, 8)
        XCTAssertNil(bot.due(now: date(21, 8, 29), calendar: calendar))
        XCTAssertNotNil(bot.due(now: date(21, 8, 30), calendar: calendar))
        XCTAssertNil(bot.due(now: date(21, 18, 1), calendar: calendar))
        bot.enabled = false
        XCTAssertNil(bot.due(now: date(21, 9), calendar: calendar))
    }
    func testTemplatesAreValidAndIndependent() throws {
        XCTAssertEqual(Bot.templates.count, 6)
        for template in Bot.templates {
            XCTAssertNotNil(template.cleaned, template.name)
            let one = template.instantiated(profile: "work"), two = template.instantiated(profile: "work")
            XCTAssertNotEqual(one.id, two.id); XCTAssertNotEqual(one.conversation, two.conversation)
            XCTAssertFalse(one.summary.isEmpty)
        }
        var bad = Bot(name: "x", instructions: "y"); bad.every = 1
        XCTAssertNil(bad.cleaned)
        bad.every = nil; bad.time = 600; bad.until = 500
        XCTAssertNil(bad.cleaned)
        bad.until = nil; bad.color = "#12345G"
        XCTAssertNil(bad.cleaned)
        bad.color = "#123456"; bad.instructions = "two\nlines"
        XCTAssertEqual(bad.cleaned?.instructions, "two lines")
    }
    func testAnAddedLanguageFallsBackAndIgnoresBrokenPlaceholders() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("afk-language-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder); L10n.added = [:] }
        try Data(#"{"Cancelar": "Annuler", "Cada %d min": "Toutes les %@ min"}"#.utf8).write(to: folder.appendingPathComponent("fr.json"))
        L10n.loadAdded(from: folder, preferences: ["fr-CA", "en"])
        XCTAssertEqual(L10n.text("Cancelar"), "Annuler")
        XCTAssertNil(L10n.added["Cada %d min"], "A changed placeholder would garble the text")
        XCTAssertEqual(L10n.placeholders("%@ %s 50%% %1$lld %-5.2f"), ["%@", "%s", "%1$lld", "%-5.2f"], "Any other conversion would read a missing argument")
        L10n.loadAdded(from: folder, preferences: ["de"])
        XCTAssertTrue(L10n.added.isEmpty)
        XCTAssertGreaterThan(L10n.english.count, 140)
    }
    func testOlderHostsAndPhonesStillDecode() throws {
        let old = #"{"type":"sessions","sessions":[{"id":"a","name":"n","running":true,"owner":"","epoch":1}]}"#
        let message = try JSONDecoder().decode(Message.self, from: Data(old.utf8))
        XCTAssertNil(message.sessions?.first?.activity); XCTAssertNil(message.bots); XCTAssertNil(message.look)
    }
}
