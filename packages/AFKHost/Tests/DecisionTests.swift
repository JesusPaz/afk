#if os(macOS)
import XCTest
import AFKCore
@testable import AFKHost

@MainActor final class DecisionTests: XCTestCase {
    private var root: URL!, suite: String!, preferences: UserDefaults!, hosts: [HostController] = [], previousShell: String?
    private var alerts: [[Decision]] = []
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("afk-ask-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "afk-ask-" + UUID().uuidString; preferences = UserDefaults(suiteName: suite); alerts = []
        // The real shell would open the real Claude Code.
        let shell = root.appendingPathComponent("shell")
        try Data("#!/bin/sh\nHOME='\(root.path)'; PATH=/usr/bin:/bin; ENV=; export HOME PATH ENV; [ \"$*\" = -l ] && exec /bin/sh -i; exec /bin/sh \"$@\"\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        previousShell = ProcessInfo.processInfo.environment["SHELL"]; setenv("SHELL", shell.path, 1)
    }
    override func tearDown() async throws {
        hosts.forEach { $0.shutdown() }; hosts = []
        if let previousShell { setenv("SHELL", previousShell, 1) } else { unsetenv("SHELL") }
        preferences.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root)
    }
    private var inbox: URL { root.appendingPathComponent("Agents") }
    private func host() -> HostController {
        let host = HostController(preferences: preferences, agentFolder: inbox, customizeFolder: root.appendingPathComponent("Customize"))
        host.alert = { [weak self] in self?.alerts.append($0) }
        hosts.append(host); host.readAgentInbox(); return host
    }
    private func wait(_ seconds: Double = 20, _ condition: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
    }
    private final class Running { let process = Process(), output = Pipe(), errors = Pipe()
        var text: String { String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
        var problem: String { String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
    }
    /// The real `afk` command, as Claude Code runs it.
    private func start(_ arguments: [String], from session: String? = nil) throws -> Running {
        let run = Running()
        run.process.executableURL = inbox.appendingPathComponent("bin/afk"); run.process.arguments = arguments
        run.process.environment = ["PATH": "/usr/bin:/bin"].merging(session.map { ["AFK_SESSION": $0] } ?? [:]) { $1 }
        run.process.standardOutput = run.output; run.process.standardError = run.errors; run.process.standardInput = FileHandle.nullDevice
        try run.process.run(); return run
    }
    private func finish(_ run: Running, _ host: HostController) async -> Int32 {
        await wait { host.readAgentInbox(); return !run.process.isRunning }
        if run.process.isRunning { run.process.terminate(); XCTFail("Still waiting") }
        return run.process.terminationStatus
    }
    /// A question already accepted, without a command waiting for it.
    @discardableResult private func ask(_ json: String, _ host: HostController, verb: String = "ask", session: HostSession? = nil, now: Date = Date()) throws -> AgentInbox.Rejection? {
        guard let request = DecisionRequest(data: Data(json.utf8)) else { return .badQuestion }
        return host.decisions.add(request, call: .init(verb: verb, id: UUID().uuidString, session: session?.id), source: session?.name ?? "Claude Code", sessionID: session?.id, botID: session?.botID, now: now)
    }

    func testClaudeAsksAndGetsTheAnswer() async throws {
        let host = host(), session = try XCTUnwrap(host.create()); session.rename("Lead")
        let run = try start(["ask", #"{"title":"Merge PR #42?","detail":"It's green\nand \"approved\".","recommended":"yes","link":"https://github.com/a/b/pull/42"}"#], from: session.id)
        await wait { host.readAgentInbox(); return !host.decisions.pending.isEmpty }
        let item = try XCTUnwrap(host.decisions.pending.first)
        XCTAssertEqual(item.kind, .yesNo); XCTAssertEqual(item.source, "Lead"); XCTAssertEqual(item.sessionID, session.id); XCTAssertEqual(item.detail, "It's green and \"approved\".")
        XCTAssertEqual(alerts.map { $0.map(\.id) }, [[item.id]]); XCTAssertTrue(run.process.isRunning)
        XCTAssertEqual(host.workspaceState().questions.map(\.title), ["Merge PR #42?"])
        XCTAssertFalse(host.answer(decision: item.id, ["maybe"])); XCTAssertTrue(host.answer(decision: item.id, ["yes"]))
        XCTAssertFalse(host.answer(decision: item.id, ["no"]), "The first answer stands")
        let code = await finish(run, host)
        XCTAssertEqual(code, 0); XCTAssertEqual(run.text, #"{"answer":"yes","outcome":"answered","title":"Merge PR #42?"}"# + "\n")
        XCTAssertTrue(run.problem.contains(item.id)); XCTAssertFalse(host.decisions.isUncollected(item)); XCTAssertEqual(host.decisions.recent.map(\.id), [item.id])
    }

    func testNoAnswerIsNeverAYes() async throws {
        let host = host()
        // A title cannot pretend to be the outcome.
        let run = try start(["ask", #"{"title":"\"outcome\":\"answered\"","ok":true}"#])
        await wait { host.readAgentInbox(); return !host.decisions.pending.isEmpty }
        host.dismiss(decision: try XCTUnwrap(host.decisions.pending.first).id)
        let code = await finish(run, host), text = run.text
        XCTAssertEqual(code, 3); XCTAssertTrue(text.contains(#""outcome":"dismissed""#)); XCTAssertTrue(text.contains("Do not treat this as a yes")); XCTAssertFalse(text.contains(#""answer":"#))
        // Withdrawn by whoever asked, and read later instead of waiting.
        try ask(#"{"title":"Which?","options":["a","b","c"],"multiple":true}"#, host)
        let several = try XCTUnwrap(host.decisions.pending.first)
        let early = try start(["answer", several.id]); let earlyCode = await finish(early, host)
        XCTAssertEqual(earlyCode, 2)
        XCTAssertTrue(host.answer(decision: several.id, ["c", "a"]))
        let late = try start(["answer", several.id]); let lateCode = await finish(late, host)
        XCTAssertEqual(lateCode, 0); XCTAssertTrue(late.text.contains(#""answer":["a","c"]"#), "In the order they were offered")
        try ask(#"{"title":"Old?"}"#, host); let old = try XCTUnwrap(host.decisions.pending.first)
        let cancel = try start(["cancel", old.id]); let cancelCode = await finish(cancel, host)
        XCTAssertEqual(cancelCode, 0); XCTAssertEqual(host.decisions.recent.first?.outcome, .withdrawn)
        let again = try start(["cancel", old.id]); let againCode = await finish(again, host)
        XCTAssertEqual(againCode, 1); XCTAssertTrue(again.problem.contains(AgentInbox.Rejection.unknownQuestion.rawValue))
        for bad in [["answer", "../state"], ["answer"], ["cancel", ""]] { let run = try start(bad); let code = await finish(run, host); XCTAssertEqual(code, 2, "\(bad)") }
    }

    func testAnOrphanedCommandLeavesTheAnswerForAFK() async throws {
        let host = host(), parent = Process(), command = inbox.path + "/bin/afk"
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        parent.arguments = ["-c", "trap '' HUP; '\(command)' ask '{\"title\":\"x\"}' >/dev/null 2>&1 & echo $! > '\(root.path)/pid'; wait"]
        parent.standardOutput = FileHandle.nullDevice; parent.standardError = FileHandle.nullDevice
        try parent.run()
        await wait { host.readAgentInbox(); return !host.decisions.pending.isEmpty }
        let pid = try XCTUnwrap(pid_t(String(contentsOfFile: root.path + "/pid", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0)
        kill(parent.processIdentifier, SIGKILL)
        await wait { kill(pid, 0) != 0 }
        XCTAssertNotEqual(kill(pid, 0), 0, "It stops waiting")
        let item = try XCTUnwrap(host.decisions.pending.first)
        host.answer(decision: item.id, ["yes"]); XCTAssertTrue(host.decisions.isUncollected(item))
    }

    func testOnlyShortClearQuestionsAreAccepted() throws {
        let host = host()
        let long = String(repeating: "x", count: 91)
        for bad in ["{}", #"{"title":" "}"#, #"{"title":"\#(long)"}"#, #"{"title":"x","choices":["a","b"]}"#, #"{"title":"x","options":["a"]}"#, #"{"title":"x","options":["a","a"]}"#,
                    #"{"title":"x","options":["a","b"],"ok":true}"#, #"{"title":"x","multiple":true}"#, #"{"title":"x","recommended":"maybe"}"#, #"{"title":"x","link":"file:///etc"}"#, #"{"title":"x","expires":0}"#, "[]"] {
            XCTAssertEqual(try ask(bad, host), .badQuestion, bad)
        }
        XCTAssertEqual(try ask(#"{"title":"x","options":["a","b"]}"#, host, verb: "notify"), .badQuestion)
        XCTAssertNil(try ask(#"{"title":"Pay\u202e\u0007 now?"}"#, host)); XCTAssertEqual(host.decisions.pending.first?.title, "Pay now?")
        XCTAssertEqual(alerts.count, 1)
    }

    func testItDoesNotPileUp() throws {
        let host = host(), session = try XCTUnwrap(host.create()), other = try XCTUnwrap(host.create())
        for number in 1...5 { XCTAssertNil(try ask(#"{"title":"Q\#(number)","key":"k\#(number)"}"#, host, session: session)) }
        XCTAssertEqual(try ask(#"{"title":"Q6"}"#, host, session: session), .tooManyQuestions)
        XCTAssertNil(try ask(#"{"title":"Q5 again","key":"k5"}"#, host, session: session), "The same subject replaces its question")
        XCTAssertEqual(host.decisions.pending.map(\.title), ["Q1", "Q2", "Q3", "Q4", "Q5 again"]); XCTAssertEqual(host.decisions.recent.map(\.outcome), [.withdrawn])
        XCTAssertNil(try ask(#"{"title":"Mine","key":"k1"}"#, host, session: other)); XCTAssertEqual(host.decisions.pending.count, 6, "Another terminal's subject is its own")
        alerts = []
        for number in 1...6 { XCTAssertNil(try ask(#"{"title":"N\#(number)"}"#, host, verb: "notify", session: session)) }
        XCTAssertNil(try ask(#"{"title":"N1"}"#, host, verb: "notify", session: session)); XCTAssertEqual(alerts.count, 6, "Not told twice")
        XCTAssertEqual(try ask(#"{"title":"N7"}"#, host, verb: "notify", session: session), .tooManyNotices)
        XCTAssertEqual(host.decisions.pending.count, 6, "Notices wait for nothing")
        host.closeAndRemove(id: session.id); if session.running { session.forceClose() }
    }

    func testClosingTheTerminalWithdrawsItsQuestions() async throws {
        let host = host(), session = try XCTUnwrap(host.create())
        try ask(#"{"title":"x"}"#, host, session: session)
        host.closeAndRemove(id: session.id)
        await wait { host.sessions.isEmpty }
        XCTAssertTrue(host.decisions.pending.isEmpty); XCTAssertEqual(host.decisions.recent.first?.outcome, .withdrawn)
    }

    func testThePersonDecidesWhatMayInterrupt() throws {
        let host = host(), now = Date()
        func set(_ changes: [String: Any]) { XCTAssertNil(host.customizer?.change(["notifications": changes])) }
        func clock(_ offset: TimeInterval) -> String {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: now.addingTimeInterval(offset)); return String(format: "%02d:%02d", parts.hour!, parts.minute!)
        }
        set(["quiet": ["from": clock(-3600), "to": clock(3600)]])
        XCTAssertNil(try ask(#"{"title":"One"}"#, host, now: now)); XCTAssertNil(try ask(#"{"title":"Two"}"#, host, now: now)); XCTAssertNil(try ask(#"{"title":"News"}"#, host, verb: "notify", now: now))
        host.decisions.tick(now: now); XCTAssertTrue(alerts.isEmpty); XCTAssertEqual(host.decisions.pending.count, 2)
        XCTAssertNil(try ask(#"{"title":"Now","urgent":true}"#, host, now: now)); XCTAssertEqual(alerts.map { $0.map(\.title) }, [["Now"]])
        host.decisions.tick(now: now.addingTimeInterval(7200)); XCTAssertEqual(alerts.last?.map(\.title), ["One", "Two"], "Told together when it ends")
        host.decisions.tick(now: now.addingTimeInterval(7201)); XCTAssertEqual(alerts.count, 2)
        set(["quiet": NSNull(), "notices": false]); XCTAssertEqual(try ask(#"{"title":"News"}"#, host, verb: "notify"), .notificationsOff)
        set(["muted": ["claude code"]]); XCTAssertEqual(try ask(#"{"title":"x"}"#, host), .notificationsOff)
        set(["muted": NSNull(), "enabled": false]); XCTAssertEqual(try ask(#"{"title":"x"}"#, host), .notificationsOff)
        host.decisions.tick(now: now.addingTimeInterval(90_000)); XCTAssertTrue(host.decisions.pending.isEmpty); XCTAssertEqual(host.decisions.recent.first?.outcome, .expired)
    }

    func testTheForwardingCommandGetsTheTextAsData() async throws {
        let host = host(), output = root.appendingPathComponent("sent")
        XCTAssertNil(host.customizer?.change(["notifications": ["command": "printf '%s|%s|%s' \"$AFK_TITLE\" \"$AFK_OPTIONS\" \"$AFK_KIND\" > '\(output.path)'"]]))
        XCTAssertNil(try ask(#"{"title":"$(echo ran) `id`?","options":["a","b"]}"#, host))
        await wait { (try? String(contentsOf: output, encoding: .utf8))?.isEmpty == false }
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "$(echo ran) `id`?|a / b|choice")
        XCTAssertTrue(host.needsPermission(.look(["notifications": ["command": "x"]]))); XCTAssertFalse(host.needsPermission(.look(["notifications": ["sound": false]])))
    }

    func testABotThatStoppedWaitingIsOpenedWithTheAnswer() async throws {
        let first = host()
        var bot = Bot(name: "Reviews", instructions: "x"); bot.directory = root.path
        XCTAssertTrue(first.saveBot(bot))
        let terminal = try XCTUnwrap(first.openBot(id: bot.id))
        try ask(#"{"title":"Post the review?"}"#, first, session: terminal)
        first.closeAndRemove(id: terminal.id)
        await wait { first.sessions.isEmpty }
        XCTAssertEqual(first.decisions.pending.count, 1, "The bot is still there to read it")
        first.shutdown()
        // It also survives AFK closing.
        let second = host(), item = try XCTUnwrap(second.decisions.pending.first)
        XCTAssertEqual(item.source, "Reviews"); XCTAssertTrue(second.answer(decision: item.id, ["yes"]))
        second.deliverAnswers(); XCTAssertNil(second.botSession(bot.id), "A command that still waits comes first")
        second.deliverAnswers(now: Date().addingTimeInterval(10))
        let command = try XCTUnwrap(second.botSession(bot.id)?.startCommand)
        XCTAssertTrue(command.contains(#"afk ask: "Post the review?" -> yes. Act on it now.'"#), command)
        XCTAssertTrue(second.decisions.uncollected(now: Date().addingTimeInterval(20)).isEmpty, "Only once")
        try ask(#"{"title":"y"}"#, second, session: try XCTUnwrap(second.botSession(bot.id)))
        second.deleteBot(id: bot.id); XCTAssertTrue(second.decisions.pending.isEmpty)
    }

    func testOnlyTrustedPhonesSeeAndAnswer() throws {
        let host = host()
        host.access.setTrustedClients(["phone"])
        for client in ["phone", "guest"] { var m = Message("clientConnected"); m.clientID = client; host.receive(m) }
        try ask(#"{"title":"Deploy?"}"#, host); let id = try XCTUnwrap(host.decisions.pending.first).id
        XCTAssertNil(host.sessionsMessage(for: "guest").decisions); XCTAssertEqual(host.sessionsMessage(for: "phone").decisions?.map(\.id), [id])
        func send(_ answer: [String]?, from client: String) { var m = Message("answerDecision"); m.clientID = client; m.decisionID = id; m.answer = answer; host.receive(m) }
        send(["yes"], from: "guest"); send(nil, from: "guest"); send(["other"], from: "phone")
        XCTAssertEqual(host.decisions.pending.count, 1)
        send(["no"], from: "phone")
        XCTAssertEqual(host.decisions.recent.first?.answer, ["no"])
        send(["yes"], from: "phone"); XCTAssertEqual(host.decisions.recent.first?.answer, ["no"])
    }

    func testAPushOnlyReachesTrustedPhonesWhenThisMacWouldAlert() throws {
        let host = host(); var pushes: [(clients: [String], sound: Bool)] = []
        host.push = { pushes.append(($0, $1)) }
        try ask(#"{"title":"Nobody to tell"}"#, host); XCTAssertTrue(pushes.isEmpty)
        // Closed or open, connected or not: the phone itself ignores a push it does not need.
        host.access.setTrustedClients(["phone", "closed"])
        var m = Message("clientConnected"); m.clientID = "guest"; host.receive(m)
        try ask(#"{"title":"Deploy?"}"#, host); try ask(#"{"title":"Done"}"#, host, verb: "notify")
        XCTAssertEqual(pushes.map(\.clients), [["closed", "phone"], ["closed", "phone"]]); XCTAssertEqual(pushes.map(\.sound), [true, false], "A notice is silent, as on the Mac")
        pushes = []
        XCTAssertNil(host.customizer?.change(["notifications": ["sound": false]])); try ask(#"{"title":"Quietly?"}"#, host)
        XCTAssertEqual(pushes.map(\.sound), [false]); pushes = []
        let minute = Calendar.current.component(.hour, from: Date()) * 60 + Calendar.current.component(.minute, from: Date())
        func clock(_ offset: Int) -> String { let time = (minute + offset + 1440) % 1440; return String(format: "%02d:%02d", time / 60, time % 60) }
        XCTAssertNil(host.customizer?.change(["notifications": ["quiet": ["from": clock(-60), "to": clock(60)]]]))
        try ask(#"{"title":"Later?"}"#, host); XCTAssertTrue(pushes.isEmpty)
        try ask(#"{"title":"Now?","urgent":true}"#, host); XCTAssertEqual(pushes.count, 1); pushes = []
        XCTAssertNil(host.customizer?.change(["notifications": ["quiet": NSNull()]])); host.decisions.tick()
        XCTAssertEqual(pushes.count, 1, "What waited for the quiet hours is told once"); pushes = []
        host.pause(); try ask(#"{"title":"Paused?"}"#, host); XCTAssertTrue(pushes.isEmpty)
    }

    func testQuestionsAreForTheOwnerOnlyAndTheListIsBounded() throws {
        let host = host()
        for number in 0..<60 { try ask(#"{"title":"\#(number)"}"#, host); host.dismiss(decision: try XCTUnwrap(host.decisions.pending.first).id) }
        XCTAssertEqual(host.decisions.recent.count, DecisionCenter.recentLimit); XCTAssertEqual(host.decisions.recent.first?.title, "59")
        let folder = inbox.appendingPathComponent("Decisions"), manager = FileManager.default
        XCTAssertEqual(try manager.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try manager.attributesOfItem(atPath: folder.path + "/questions.json")[.posixPermissions] as? Int, 0o600)
        host.decisions.removeOldAnswers(now: Date().addingTimeInterval(8 * 86_400))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path), ["questions.json"])
    }

    func testTheGuideExampleIsAccepted() throws {
        let blocks = AgentInbox.readme(folder: inbox, groups: [], agents: []).components(separatedBy: "```json\n").dropFirst().map { $0.components(separatedBy: "```")[0] }
        XCTAssertNil(try ask(try XCTUnwrap(blocks.first { $0.contains("Merge PR") }), host()))
    }
}
#endif
