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

    func testAnOlderMacStillWorks() {
        let model = RemoteModel(preferences: UserDefaults(suiteName: UUID().uuidString)!)
        defer { model.suspend() }
        var list = Message("sessions"); list.sessions = [SessionInfo(id: "a", name: "Shell", running: true, owner: "", epoch: 1)]
        model.relay.onMessage?(list)
        XCTAssertEqual(model.visibleSessions.map(\.id), ["a"]); XCTAssertTrue(model.bots.isEmpty); XCTAssertEqual(model.look, Look())
    }
}
#endif
