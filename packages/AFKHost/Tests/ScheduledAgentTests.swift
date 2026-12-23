#if os(macOS)
import XCTest
import AFKCore
@testable import AFKHost

final class ScheduledAgentTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Bogota")!
        return calendar
    }()
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }
    private func agent(time: Int = 7 * 60, weekdays: Set<Int> = ScheduledAgent.everyDay, created: Date) -> ScheduledAgent {
        var agent = ScheduledAgent(name: "k8s", groupID: "g", prompt: "Revisa el cluster", time: time, weekdays: weekdays)
        agent.created = created
        return agent
    }

    func testRunsOncePerSlotAndCatchesUpOnlyWithinGrace() {
        var daily = agent(created: date(20, 12))
        XCTAssertNil(daily.due(now: date(21, 6, 59), calendar: calendar), "Not yet")
        XCTAssertEqual(daily.due(now: date(21, 7), calendar: calendar), date(21, 7))
        XCTAssertEqual(daily.due(now: date(21, 12), calendar: calendar), date(21, 7), "Missed while asleep: runs on wake")
        XCTAssertNil(daily.due(now: date(21, 13, 1), calendar: calendar), "Too late: waits for tomorrow")
        daily.lastRun = date(21, 7)
        XCTAssertNil(daily.due(now: date(21, 9), calendar: calendar), "Once per slot")
        XCTAssertEqual(daily.due(now: date(22, 7, 30), calendar: calendar), date(22, 7))
        XCTAssertNil(agent(created: date(21, 8)).due(now: date(21, 9), calendar: calendar), "A new agent never runs a past time")
        daily.enabled = false
        XCTAssertNil(daily.due(now: date(22, 7, 30), calendar: calendar))
    }

    func testWeekdaysSkipTheWeekend() {
        // 2026-12-19 is a Saturday, 2026-12-21 a Monday.
        let work = agent(weekdays: ScheduledAgent.weekdaysOnly, created: date(18, 12))
        XCTAssertNil(work.due(now: date(19, 8), calendar: calendar))
        XCTAssertNil(work.due(now: date(20, 8), calendar: calendar))
        XCTAssertEqual(work.due(now: date(21, 8), calendar: calendar), date(21, 7))
        XCTAssertNil(agent(weekdays: [], created: date(18, 12)).due(now: date(21, 8), calendar: calendar))
    }

    func testThePromptIsQuotedAndMustBeOneLine() throws {
        var risky = ScheduledAgent(name: "x", groupID: "g", prompt: "it's $(rm -rf ~) `id`", time: 0)
        XCTAssertTrue(risky.command(session: "s").hasPrefix("claude --session-id s --allowedTools 'Bash(afk ask *),"))
        XCTAssertTrue(risky.command(session: "s").hasSuffix(#" 'it'\''s $(rm -rf ~) `id`'"#))
        risky.prompt = "two\nlines"
        XCTAssertNil(risky.cleaned)
        risky.prompt = "  "
        XCTAssertNil(risky.cleaned)
        risky.prompt = "ok"; risky.precheck = "  "
        XCTAssertNil(try XCTUnwrap(risky.cleaned).precheck)
        risky.time = 24 * 60
        XCTAssertNil(risky.cleaned)
    }

    @MainActor func testOpensAClaudeSessionInTheGroupOnlyWhenThePrecheckPasses() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("afk-agent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "afk-agent-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let host = HostController(preferences: preferences)
        defer { host.shutdown() }
        let group = try XCTUnwrap(host.createGroup(name: "Homelab", profile: .work, start: GroupStart(directory: folder.path, command: "claude")))
        XCTAssertFalse(host.saveAgent(ScheduledAgent(name: "k8s", groupID: "missing", prompt: "p", time: 0)))
        XCTAssertTrue(host.saveAgent(ScheduledAgent(name: "Quiet", groupID: group.id, prompt: "p", time: 0, precheck: "test -e nothing-here")))
        XCTAssertTrue(host.saveAgent(ScheduledAgent(name: "k8s", groupID: group.id, prompt: "Revisa el cluster", time: 0, precheck: "test -d .")))
        let quiet = host.agents[0], k8s = host.agents[1]

        host.runAgent(id: quiet.id); host.runAgent(id: k8s.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while host.agents.contains(where: { $0.lastResult == nil || $0.lastResult == .started && host.agentSession($0.id) == nil }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(host.agents.first { $0.id == quiet.id }?.lastResult, .nothingToDo)
        XCTAssertNil(host.agentSession(quiet.id), "Nothing to do opens nothing")
        let session = try XCTUnwrap(host.agentSession(k8s.id))
        XCTAssertEqual(session.name, "k8s")
        XCTAssertEqual(session.groupID, group.id)
        XCTAssertEqual(session.profile, .work)
        XCTAssertEqual(session.lastDirectory, folder.path)
        let command = try XCTUnwrap(session.startCommand)
        XCTAssertTrue(command.hasPrefix("claude --session-id "), "Its own Claude prompt replaces the group's command")
        XCTAssertTrue(command.hasSuffix(" 'Revisa el cluster'"))
        XCTAssertEqual(host.sessions.count, 1)
    }

    @MainActor func testAgentsAreSavedWithTheOrganization() throws {
        let suite = "afk-agent-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let first = HostController(preferences: preferences)
        let group = try XCTUnwrap(first.createGroup(name: "Homelab"))
        XCTAssertTrue(first.saveAgent(ScheduledAgent(name: "k8s", groupID: group.id, prompt: "p", time: 420, weekdays: ScheduledAgent.weekdaysOnly)))
        first.shutdown()
        let second = HostController(preferences: preferences)
        defer { second.shutdown() }
        XCTAssertEqual(second.agents.map(\.name), ["k8s"])
        XCTAssertEqual(second.agents.first?.weekdays, ScheduledAgent.weekdaysOnly)
        second.deleteAgent(id: second.agents[0].id)
        XCTAssertTrue(second.agents.isEmpty)
    }

    @MainActor func testClaudeAddsAgentsByDroppingFilesAndReadsWhyOneWasRejected() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("afk-inbox-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "afk-agent-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let host = HostController(preferences: preferences, agentFolder: folder)
        defer { host.shutdown() }
        let group = try XCTUnwrap(host.createGroup(name: "Homelab"))
        host.readAgentInbox()
        let readme = try String(contentsOf: folder.appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertTrue(readme.contains("Homelab (id `\(group.id)`)"), "Claude learns the groups from the README")

        let good = #"{"name": "k8s review", "group": "homelab", "prompt": "Review the cluster.\nWrite a report.", "time": "07:30", "days": ["mon", "fri"], "precheck": "true"}"#
        try Data(good.utf8).write(to: folder.appendingPathComponent("k8s.json"))
        try Data(#"{"name": "x", "group": "Nope", "prompt": "p", "time": "07:30"}"#.utf8).write(to: folder.appendingPathComponent("bad.json"))
        try Data("not json".utf8).write(to: folder.appendingPathComponent("junk.json"))
        host.readAgentInbox()

        let agent = try XCTUnwrap(host.agents.first)
        XCTAssertEqual(host.agents.count, 1)
        XCTAssertEqual(agent.groupID, group.id)
        XCTAssertEqual(agent.prompt, "Review the cluster. Write a report.", "One line for the shell")
        XCTAssertEqual(agent.time, 7 * 60 + 30)
        XCTAssertEqual(agent.weekdays, [2, 6])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("k8s.json").path), "Accepted files are removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("bad.json.rejected").path))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("bad.error.txt"), encoding: .utf8),
                       AgentInbox.Rejection.unknownGroup.rawValue + "\n")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("junk.error.txt"), encoding: .utf8),
                       AgentInbox.Rejection.unreadable.rawValue + "\n")
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("README.md"), encoding: .utf8).contains("k8s review (id `\(agent.id)`)"))

        // Changing it by id, without making a past time run at once.
        try Data(#"{"id": "\#(agent.id)", "name": "k8s review", "group": "\#(group.id)", "prompt": "p", "time": "06:00", "days": ["weekdays"], "enabled": false}"#.utf8)
            .write(to: folder.appendingPathComponent("edit.json"))
        try Data(#"{"id": "\#(UUID().uuidString)", "name": "k", "group": "Homelab", "prompt": "p", "time": "6:00"}"#.utf8)
            .write(to: folder.appendingPathComponent("stranger.json"))
        host.readAgentInbox()
        XCTAssertEqual(host.agents.count, 1)
        XCTAssertEqual(host.agents[0].weekdays, ScheduledAgent.weekdaysOnly)
        XCTAssertFalse(host.agents[0].enabled)
        XCTAssertNotNil(host.agents[0].lastRun)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("stranger.error.txt"), encoding: .utf8),
                       AgentInbox.Rejection.unknownAgent.rawValue + "\n")

        let draft = try XCTUnwrap(host.draftAgent(groupID: group.id, description: "check pods\n'every' day"))
        XCTAssertEqual(draft.groupID, group.id)
        let command = try XCTUnwrap(draft.startCommand)
        XCTAssertTrue(command.hasPrefix("claude 'Help me create an AFK scheduled agent. Read \(folder.path)/README.md"))
        XCTAssertTrue(command.hasSuffix(#" What I want: check pods '\''every'\'' day'"#))
    }

    @MainActor func testOnlyTrustedPhonesManageAgentsAndMoveSessions() throws {
        let suite = "afk-agent-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let host = HostController(preferences: preferences)
        defer { host.shutdown() }
        let homelab = try XCTUnwrap(host.createGroup(name: "Homelab")), work = try XCTUnwrap(host.createGroup(name: "Work", profile: .work))
        let session = try XCTUnwrap(host.create())
        host.access.setTrustedClients(["phone"])
        for client in ["phone", "guest"] { var m = Message("clientConnected"); m.clientID = client; host.receive(m) }
        func send(_ type: String, from client: String, _ change: (inout Message) -> Void = { _ in }) {
            var m = Message(type); m.clientID = client; change(&m); host.receive(m)
        }
        XCTAssertNil(host.sessionsMessage(for: "guest").agents)
        XCTAssertNil(host.sessionsMessage(for: "guest").canManageAgents)

        var agent = ScheduledAgent(name: "k8s", groupID: homelab.id, prompt: "p", time: 0)
        agent.created = .distantPast
        send("saveAgent", from: "guest") { $0.agent = agent }
        XCTAssertTrue(host.agents.isEmpty)
        send("saveAgent", from: "phone") { $0.agent = agent }
        XCTAssertEqual(host.sessionsMessage(for: "phone").agents?.map(\.name), ["k8s"])
        XCTAssertGreaterThan(try XCTUnwrap(host.agents.first).created, Date().addingTimeInterval(-60), "A phone cannot backdate a run")
        send("deleteAgent", from: "guest") { $0.agentID = agent.id }
        XCTAssertEqual(host.agents.count, 1)

        send("move", from: "guest") { $0.sessionID = session.id; $0.groupID = homelab.id }
        XCTAssertNil(session.groupID)
        send("move", from: "phone") { $0.sessionID = session.id; $0.groupID = work.id }
        XCTAssertEqual(session.groupID, work.id)
        XCTAssertEqual(session.profile, .work, "A group brings its profile")
        send("move", from: "phone") { $0.sessionID = session.id }
        XCTAssertNil(session.groupID)
        XCTAssertEqual(session.profile, .work, "Out of the group, it stays in that profile")
        send("move", from: "phone") { $0.sessionID = session.id; $0.profile = "personal" }
        XCTAssertEqual(session.profile, .personal)
        send("deleteAgent", from: "phone") { $0.agentID = agent.id }
        XCTAssertTrue(host.agents.isEmpty)
    }
}
#endif
