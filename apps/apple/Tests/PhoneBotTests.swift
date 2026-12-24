#if os(iOS)
import XCTest
import AFKCore

@MainActor final class PhoneBotTests: XCTestCase {
    func testBotsFollowTheMacAndLeaveWithTheConnection() throws {
        let model = RemoteModel(preferences: UserDefaults(suiteName: UUID().uuidString)!)
        defer { model.suspend() }
        var bot = Bot(name: "Reviews", instructions: "x"); bot.profile = "work"
        var terminal = SessionInfo(id: "bot-terminal", name: "Reviews", running: true, owner: "", epoch: 1); terminal.botID = bot.id; terminal.profile = "work"
        var main = SessionInfo(id: "main", name: "Lead", running: true, owner: "", epoch: 1); main.main = true; main.activity = .working; main.profile = "work"
        var list = Message("sessions"); list.sessions = [main, terminal]; list.canManageAgents = true; list.bots = [bot]
        list.profiles = [ProfileInfo(id: "personal", name: "Personal", groups: []), ProfileInfo(id: "work", name: "Work", groups: [])]
        list.look = Look(); list.look?.accent = "#112233"
        // Through the wire format, as the Mac sends it.
        model.relay.onMessage?(try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(list)))
        XCTAssertTrue(model.profileBots.isEmpty, "Personal has none")
        model.selectProfile("work")
        XCTAssertEqual(model.profileBots.map(\.name), ["Reviews"])
        XCTAssertEqual(model.botSession(bot.id)?.id, "bot-terminal")
        XCTAssertEqual(model.visibleSessions.filter { !model.isBot($0) }.map(\.id), ["main"], "A bot is listed once")
        XCTAssertEqual(model.visibleSessions.first?.activity, .working)
        model.relay.onDisconnect?()
        XCTAssertTrue(model.bots.isEmpty)
        XCTAssertEqual(model.look.accent, "#112233", "Colors do not flash while reconnecting")
    }

    func testAQuestionIsAnsweredOnceAndLeavesWithTheConnection() throws {
        let model = RemoteModel(preferences: UserDefaults(suiteName: UUID().uuidString)!)
        defer { model.suspend() }
        let one = Decision(kind: .yesNo, title: "Merge?", source: "Reviews"), two = Decision(kind: .choice, title: "When?", options: ["Now", "Later"], source: "Lead")
        var list = Message("sessions"); list.sessions = []; list.canManageAgents = true; list.decisions = [one, two]
        let sent = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(list))
        model.relay.onMessage?(sent)
        XCTAssertEqual(model.decisions.map(\.title), ["Merge?", "When?"]); XCTAssertEqual(model.decisions[1].options, ["Now", "Later"])
        model.answer(one.id, ["yes"])
        XCTAssertEqual(model.decisions.map(\.id), [two.id], "It cannot be tapped twice")
        model.relay.onMessage?(sent)
        XCTAssertEqual(model.decisions.count, 2, "The Mac has the last word")
        model.relay.onDisconnect?()
        XCTAssertTrue(model.decisions.isEmpty)
    }

    func testTheNotificationCenterFollowsTheMac() throws {
        let model = RemoteModel(preferences: UserDefaults(suiteName: UUID().uuidString)!)
        defer { model.suspend() }
        var trusted = 0, counts: [Int] = [], alerts: [(items: [Decision], sound: Bool)] = []
        model.onTrusted = { trusted += 1 }; model.onDecisions = { counts.append($0.count) }; model.onAlert = { alerts.append(($0, $1)) }
        func receive(_ m: Message) throws { model.relay.onMessage?(try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(m))) }
        let question = Decision(kind: .yesNo, title: "Merge?", source: "Reviews")
        var told = Decision(kind: .notice, title: "Done", source: "Reviews"); told.outcome = .told
        var guest = Message("sessions"); guest.sessions = []
        try receive(guest); XCTAssertEqual(trusted, 0)
        var list = guest; list.canManageAgents = true; list.decisions = [question]
        try receive(list); try receive(list)
        XCTAssertEqual(trusted, 1, "Asks for permission and registers once per connection"); XCTAssertEqual(counts, [0, 1, 1])
        var recent = Message("recentDecisions"); recent.decisions = [told]
        try receive(recent); try receive(list)
        XCTAssertEqual(model.recentDecisions.map(\.title), ["Done"], "A list does not clear the earlier ones")
        var alert = Message("decisionAlert"); alert.decisions = [question]; alert.sound = true
        try receive(alert); XCTAssertEqual(alerts.map(\.items.first?.title), ["Merge?"]); XCTAssertEqual(alerts.first?.sound, true)
        model.showsDecisions = true
        model.relay.onDisconnect?()
        XCTAssertTrue(model.recentDecisions.isEmpty); XCTAssertEqual(counts, [0, 1, 1, 1], "Losing the connection is not an empty list")
        XCTAssertTrue(model.showsDecisions, "It waits for the Mac to come back")
        try receive(list); XCTAssertEqual(trusted, 2)
        try receive(guest); XCTAssertTrue(model.recentDecisions.isEmpty)
    }

    func testABannerNamesOneQuestionOrCountsSeveral() {
        let one = Decision(kind: .choice, title: "When?", detail: "Tonight is free.", options: ["Now", "Later"], source: "Lead")
        let single = PhoneNotifier.content(for: [one], sound: true), several = PhoneNotifier.content(for: [one, one], sound: false)
        XCTAssertEqual([single.title, single.subtitle, single.body], ["When?", "Lead", "Tonight is free."]); XCTAssertNotNil(single.sound)
        XCTAssertTrue(several.title.contains("2")); XCTAssertNil(several.sound)
    }

    func testAnOlderMacStillWorks() {
        let model = RemoteModel(preferences: UserDefaults(suiteName: UUID().uuidString)!)
        defer { model.suspend() }
        var list = Message("sessions"); list.sessions = [SessionInfo(id: "a", name: "Shell", running: true, owner: "", epoch: 1)]
        model.relay.onMessage?(list)
        XCTAssertEqual(model.visibleSessions.map(\.id), ["a"]); XCTAssertTrue(model.bots.isEmpty); XCTAssertEqual(model.look, Look())
    }
}
#endif
