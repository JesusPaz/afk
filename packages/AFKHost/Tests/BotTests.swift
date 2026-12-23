#if os(macOS)
import XCTest
import AFKCore
@testable import AFKHost

@MainActor final class BotTests: XCTestCase {
    private var root: URL!, suite: String!, preferences: UserDefaults!, hosts: [HostController] = [], previousShell: String?
    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("afk-bot-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "afk-bot-" + UUID().uuidString; preferences = UserDefaults(suiteName: suite)
        // The real shell would open the real Claude Code. This one has neither, whoever runs the tests.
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
    private var customize: URL { root.appendingPathComponent("Customize") }
    private func host(restore: Bool = false) -> HostController {
        let host = HostController(preferences: preferences, restoreFile: restore ? root.appendingPathComponent("Restore.json") : nil, agentFolder: inbox, customizeFolder: customize)
        hosts.append(host); return host
    }
    private func wait(_ seconds: Double = 20, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(30)) }
    }
    private func drop(_ json: String, _ host: HostController, _ name: String = "x") throws -> String? {
        try Data(json.utf8).write(to: inbox.appendingPathComponent(name + ".json"))
        host.readAgentInbox()
        defer { try? FileManager.default.removeItem(at: inbox.appendingPathComponent(name + ".error.txt")) }
        return try? String(contentsOf: inbox.appendingPathComponent(name + ".error.txt"), encoding: .utf8).trimmingCharacters(in: .newlines)
    }

    func testABotKeepsOneConversationInItsOwnFolder() async throws {
        let host = host()
        var bot = Bot(name: "Reviews", instructions: "Review what's open"); bot.directory = root.path; bot.profile = "work"
        XCTAssertTrue(host.saveBot(bot))
        let session = try XCTUnwrap(host.openBot(id: bot.id))
        XCTAssertEqual(session.botID, bot.id); session.screen?.append(Data("\u{1b}]0;✳ Something else\u{7}".utf8)); XCTAssertEqual(session.name, "Reviews"); XCTAssertEqual(session.profile, .work)
        XCTAssertEqual(session.lastDirectory, root.path)
        XCTAssertEqual(session.startCommand, bot.command())
        XCTAssertTrue(bot.command().hasPrefix("claude --session-id \(bot.conversation) --allowedTools 'Bash(afk ask *),Bash(afk notify *),Bash(afk answer *),Bash(afk cancel *)' --append-system-prompt 'Review what'\\''s open When you need"))
        XCTAssertTrue(host.openBot(id: bot.id) === session, "Opening it again finds the same terminal")
        XCTAssertTrue(host.bots[0].started)
        XCTAssertTrue(host.bots[0].command(prompt: "go").hasPrefix("claude --resume \(bot.conversation) "), "Later it resumes")
        XCTAssertTrue(host.bots[0].command(prompt: "go").contains(" 'go' || claude --session-id \(bot.conversation) "))
        // It has its own place in the sidebar, so groups cannot take it.
        let group = try XCTUnwrap(host.createGroup(name: "G", profile: .work))
        host.moveSession(id: session.id, groupID: group.id)
        XCTAssertNil(session.groupID)
        host.closeAndRemove(id: session.id)
        XCTAssertEqual(host.bots.count, 1, "Closing the terminal keeps the bot")
        XCTAssertNil(host.botSession(bot.id))
    }

    func testARunReplacesAnIdleTerminalAndSkipsABusyOne() async throws {
        let host = host()
        var bot = Bot(name: "Logs", instructions: ""); bot.directory = root.path; bot.task = "Check now"
        XCTAssertTrue(host.saveBot(bot))
        let first = try XCTUnwrap(host.openBot(id: bot.id))
        host.runBot(id: bot.id)
        XCTAssertEqual(host.bots[0].lastResult, .stillRunning, "Its command has not even started")
        await wait { first.startCommand == nil && !first.busy }
        first.localInput(Data("sleep 1\r".utf8))
        await wait { first.busy }
        host.runBot(id: bot.id)
        XCTAssertEqual(host.bots[0].lastResult, .stillRunning)
        await wait { !first.busy }
        // An agent that crashed while working must not hold the bot back for ever.
        first.screen?.append(Data("\u{1b}]0;⠂ Checking\u{7}".utf8))
        XCTAssertEqual(first.activity, .working); XCTAssertFalse(first.busy)
        first.refreshJob()
        XCTAssertNotEqual(first.activity, .working); XCTAssertFalse(first.hasAgent)
        host.runBot(id: bot.id)
        await wait { host.botSession(bot.id) != nil }
        let second = try XCTUnwrap(host.botSession(bot.id))
        XCTAssertFalse(second === first); XCTAssertFalse(first.running, "Never two on one conversation")
        XCTAssertTrue(second.startCommand?.contains("'Check now'") ?? true)
        XCTAssertEqual(host.bots[0].lastResult, .started)
    }

    func testPrecheckMissingFolderAndTypingHoldARunBack() async throws {
        let host = host()
        var quiet = Bot(name: "Quiet", instructions: "x"); quiet.precheck = "false"; quiet.directory = root.path
        XCTAssertTrue(host.saveBot(quiet)); host.runBot(id: quiet.id)
        await wait { host.bots[0].lastResult != nil }
        XCTAssertEqual(host.bots[0].lastResult, .nothingToDo); XCTAssertNil(host.botSession(quiet.id))
        var lost = Bot(name: "Lost", instructions: "x"); lost.directory = root.path + "/gone"
        XCTAssertTrue(host.saveBot(lost)); XCTAssertNil(host.openBot(id: lost.id))
        XCTAssertNotNil(host.error, "It never runs in another folder")
        var timed = Bot(name: "Timed", instructions: "x"); timed.every = 5; timed.directory = root.path
        XCTAssertTrue(host.saveBot(timed))
        let session = try XCTUnwrap(host.openBot(id: timed.id))
        await wait { session.startCommand == nil }
        session.localInput(Data("half a line".utf8))
        host.runDueBots(now: Date().addingTimeInterval(100))
        XCTAssertNil(host.bots[2].lastRun)
        XCTAssertTrue(session.running)
    }

    func testBotsAndMainSessionsComeBackAfterRelaunch() async throws {
        let first = host(restore: true)
        var bot = Bot(name: "Logs", instructions: "x"); bot.directory = root.path
        XCTAssertTrue(first.saveBot(bot))
        let group = try XCTUnwrap(first.createGroup(name: "G"))
        let plain = try XCTUnwrap(first.create(groupID: group.id)), main = try XCTUnwrap(first.createMain(groupID: group.id))
        XCTAssertEqual(main.startCommand, "claude")
        let open = try XCTUnwrap(first.openBot(id: bot.id))
        first.prepareToQuit(); first.shutdown()
        let second = host(restore: true)
        XCTAssertEqual(second.restoreSessions(), 3)
        XCTAssertEqual(second.bots.map(\.conversation), [bot.conversation])
        XCTAssertEqual(second.sessions.first { $0.isMain }?.id, main.id)
        XCTAssertEqual(second.sessions.first { $0.botID == bot.id }?.id, open.id)
        await wait { second.sessions.allSatisfy { $0.lastDirectory != nil } }
        let restored = try XCTUnwrap(second.botSession(bot.id))
        XCTAssertEqual(restored.lastDirectory, root.path)
        XCTAssertTrue(restored.startCommand?.hasPrefix("claude --resume \(bot.conversation)") ?? true)
        XCTAssertFalse(try XCTUnwrap(second.sessions.first { $0.id == plain.id }).isMain)
    }

    func testABotWhoseFolderIsGoneDoesNotRunElsewhereAfterRelaunch() async throws {
        let first = host(restore: true), folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var bot = Bot(name: "Logs", instructions: "x"); bot.directory = folder.path
        XCTAssertTrue(first.saveBot(bot)); XCTAssertNotNil(first.openBot(id: bot.id))
        first.prepareToQuit(); first.shutdown()
        try FileManager.default.removeItem(at: folder)
        let second = host(restore: true)
        second.restoreSessions()
        await wait { second.sessions.first?.lastDirectory != nil }
        XCTAssertNil(try XCTUnwrap(second.sessions.first).startCommand)
    }

    func testNothingRunsWhenItsFolderIsGone() async throws {
        let host = host(), gone = root.appendingPathComponent("gone").path
        try Data(#"{"actions":[{"id":"c","title":"Clean","command":"touch ran","folder":"\#(gone)"}]}"#.utf8).write(to: customize.appendingPathComponent("afk.json"))
        host.customizer?.refresh()
        XCTAssertNil(host.runAction(id: "c")); XCTAssertNotNil(host.error)
        host.readAgentInbox()
        XCTAssertEqual(try drop(#"{"type":"session","name":"x","command":"touch ran","folder":"\#(gone)"}"#, host), AgentInbox.Rejection.missingFolder.rawValue)
        var bot = Bot(name: "Logs", instructions: "x"); bot.directory = gone; bot.precheck = "touch '\(root.path)/ran'"
        XCTAssertTrue(host.saveBot(bot))
        host.runBot(id: bot.id)
        XCTAssertEqual(host.bots[0].lastResult, .failed); XCTAssertTrue(host.botsStarting.isEmpty)
        XCTAssertTrue(host.sessions.isEmpty)
    }

    func testResumingAPausedBotWaitsForItsNextTime() throws {
        let host = host()
        var bot = Bot(name: "Logs", instructions: "x"); bot.every = 30; bot.enabled = false
        XCTAssertTrue(host.saveBot(bot))
        host.bots[0].lastRun = Date().addingTimeInterval(-86_400)
        bot.enabled = true
        XCTAssertTrue(host.saveBot(bot))
        XCTAssertNil(host.bots[0].due(now: Date()))
    }

    func testTypingDuringThePrecheckKeepsTheTerminal() async throws {
        let host = host()
        var bot = Bot(name: "Logs", instructions: "x"); bot.precheck = "sleep 1"
        XCTAssertTrue(host.saveBot(bot))
        let session = try XCTUnwrap(host.openBot(id: bot.id))
        await wait { session.startCommand == nil && !session.busy }
        host.runBot(id: bot.id)
        session.localInput(Data("half a li".utf8))
        await wait { host.botsStarting.isEmpty }
        XCTAssertEqual(host.bots[0].lastResult, .stillRunning)
        XCTAssertTrue(host.botSession(bot.id) === session && session.running)
    }

    func testABotLeftOverAtTheLimitIsNeverOpenedTwice() throws {
        let first = host(restore: true)
        let bot = Bot(name: "Logs", instructions: "x")
        XCTAssertTrue(first.saveBot(bot)); _ = try XCTUnwrap(first.create())
        XCTAssertNotNil(first.openBot(id: bot.id))
        first.prepareToQuit(); first.shutdown()
        let second = host(restore: true)
        preferences.set(1, forKey: HostController.sessionLimitKey)
        XCTAssertEqual(second.restoreSessions(), 1); XCTAssertNil(second.botSession(bot.id))
        preferences.removeObject(forKey: HostController.sessionLimitKey)
        XCTAssertNotNil(second.openBot(id: bot.id))
        second.prepareToQuit(); second.shutdown()
        let third = host(restore: true)
        XCTAssertEqual(third.restoreSessions(), 2)
        XCTAssertEqual(third.sessions.filter { $0.botID == bot.id }.count, 1)
    }

    func testTypedPromptsHoldNoKeyPresses() {
        XCTAssertEqual(ScheduledAgent.quoted("api\tcheck\u{1b}[A it's\u{3}"), "'api check [A it'\\''s '")
    }

    func testOneMainSessionPerGroupListedFirst() throws {
        let host = host()
        let group = try XCTUnwrap(host.createGroup(name: "G")), other = try XCTUnwrap(host.createGroup(name: "H"))
        let a = try XCTUnwrap(host.create(groupID: group.id)), b = try XCTUnwrap(host.create(groupID: group.id)), loose = try XCTUnwrap(host.create())
        host.setMain(id: a.id, main: true); host.setMain(id: b.id, main: true); host.setMain(id: loose.id, main: true)
        XCTAssertEqual(host.sessions.filter(\.isMain).map(\.id), [b.id], "One per group, and only in a group")
        host.access.setTrustedClients(["phone"])
        XCTAssertEqual(host.visibleSessions(for: "phone").map(\.id), [b.id, a.id, loose.id])
        XCTAssertEqual(host.visibleSessions(for: "phone").first?.main, true)
        host.moveSession(id: b.id, groupID: other.id)
        XCTAssertFalse(b.isMain, "Another group has its own")
    }

    func testClaudeChangesTheWorkspaceByDroppingFiles() throws {
        let host = host(); host.readAgentInbox()
        XCTAssertNil(try drop(##"{"type":"group","name":"API","color":"#112233","symbol":"cloud","profile":"work","command":"codex"}"##, host))
        let group = try XCTUnwrap(host.groups.first)
        XCTAssertEqual(group.color, "#112233"); XCTAssertEqual(host.profile(forGroup: group.id), .work); XCTAssertEqual(host.groupStarts[group.id]?.command, "codex")
        XCTAssertNil(try drop(#"{"type":"group","id":"\#(group.id)","name":"Core"}"#, host))
        XCTAssertEqual(host.groups[0].name, "Core"); XCTAssertEqual(host.groups[0].color, "#112233"); XCTAssertEqual(host.groupStarts[group.id]?.command, "codex")

        XCTAssertNil(try drop(#"{"type":"bot","name":"PRs","instructions":"Look at\nPRs","every":30,"time":"08:00","until":"18:00","days":["weekdays"],"profile":"Work"}"#, host))
        let bot = try XCTUnwrap(host.bots.first)
        XCTAssertEqual(bot.instructions, "Look at PRs"); XCTAssertEqual(bot.profile, "work"); XCTAssertEqual(bot.until, 18 * 60)
        XCTAssertNil(try drop(#"{"type":"bot","id":"\#(bot.id)","every":0,"until":""}"#, host))
        XCTAssertNil(host.bots[0].every); XCTAssertNil(host.bots[0].until); XCTAssertEqual(host.bots[0].name, "PRs"); XCTAssertEqual(host.bots[0].profile, "work")
        XCTAssertEqual(host.bots[0].conversation, bot.conversation, "A new schedule keeps the conversation")
        XCTAssertNil(try drop(#"{"type":"bot","id":"\#(bot.id)","instructions":"Other"}"#, host))
        XCTAssertNotEqual(host.bots[0].conversation, bot.conversation, "New instructions need a new one")

        XCTAssertNil(try drop(#"{"type":"session","name":"Lead","group":"core","main":true,"command":"true"}"#, host))
        let session = try XCTUnwrap(host.sessions.first)
        XCTAssertTrue(session.isMain); XCTAssertEqual(session.name, "Lead"); XCTAssertEqual(session.groupID, group.id)
        XCTAssertNil(try drop(#"{"type":"session","id":"\#(session.id)","name":"Boss"}"#, host))
        XCTAssertEqual(session.name, "Boss")
        XCTAssertEqual(session.environment["AFK_SESSION"], session.id)

        typealias Why = AgentInbox.Rejection
        XCTAssertEqual(try drop(#"{"type":"bot","id":"nope","name":"x"}"#, host), Why.unknownBot.rawValue)
        XCTAssertEqual(try drop(#"{"type":"bot","name":"x","instructions":"y","every":1}"#, host), Why.invalidBot.rawValue)
        XCTAssertEqual(try drop(#"{"type":"session","main":true}"#, host), Why.mainNeedsGroup.rawValue)
        XCTAssertEqual(try drop(#"{"type":"session","id":"nope","name":"x"}"#, host), Why.unknownSession.rawValue)
        XCTAssertEqual(try drop(#"{"type":"group","name":"x","color":"mauve"}"#, host), Why.invalidGroup.rawValue)
        XCTAssertEqual(try drop(#"{"type":"mystery"}"#, host), Why.unreadable.rawValue)

        let state = inbox.appendingPathComponent("state.json")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        host.readAgentInbox()
        let shown = try decoder.decode(AgentInbox.State.self, from: Data(contentsOf: state))
        XCTAssertEqual(shown.sessions.map(\.name), ["Boss"]); XCTAssertEqual(shown.bots.map(\.name), ["PRs"])
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: state.path)[.posixPermissions] as? Int), 0o600)
        XCTAssertNil(try drop(#"{"type":"bot","id":"\#(bot.id)","delete":true}"#, host))
        XCTAssertTrue(host.bots.isEmpty)
    }

    /// The real `afk` command, while AFK answers as it does every second.
    private func afk(_ arguments: [String], input: String? = nil, _ host: HostController) async throws -> (code: Int32, text: String) {
        let process = Process(), pipe = Pipe(), stdin = Pipe()
        process.executableURL = inbox.appendingPathComponent("bin/afk"); process.arguments = arguments
        process.standardOutput = pipe; process.standardError = pipe; process.standardInput = stdin
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data((input ?? "").utf8)); try stdin.fileHandleForWriting.close()
        while process.isRunning { if arguments.first != "state" { host.readAgentInbox() }; try? await Task.sleep(for: .milliseconds(20)) }
        return (process.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    func testClaudeOrganizesEverythingWithOneCommand() async throws {
        let host = host(); host.readAgentInbox()
        let a = try XCTUnwrap(host.create()), b = try XCTUnwrap(host.create()), c = try XCTUnwrap(host.create())
        let done = try await afk(["change", """
            [{"type":"profile","name":"Client"},
             {"type":"group","name":"API","color":"teal","profile":"Client"},
             {"type":"group","name":"Web","profile":"Client","position":1},
             {"type":"session","id":"\(a.id)","name":"It's a","group":"API"},
             {"type":"session","id":"\(b.id)","group":"API","position":1,"main":true},
             {"type":"session","id":"\(c.id)","hidden":true},
             {"type":"look","accent":"#112233","sidebar":{"density":"compact"}}]
            """], host)
        XCTAssertEqual(done.code, 0, done.text); XCTAssertEqual(done.text, "Done.\n")
        XCTAssertEqual(host.groups.map(\.name), ["Web", "API"])
        let api = try XCTUnwrap(host.groups.last)
        XCTAssertEqual(a.name, "It's a"); XCTAssertEqual(a.groupID, api.id); XCTAssertEqual(host.profileName(a.profile), "Client")
        XCTAssertTrue(b.isMain); XCTAssertTrue(c.isHidden)
        XCTAssertEqual(host.sessions.map(\.id), [b.id, a.id, c.id])
        XCTAssertEqual(host.customizer?.look.accent, "#112233"); XCTAssertEqual(host.customizer?.look.density, .compact)

        // The answer comes after the new state is written.
        let state = try await afk(["state"], host)
        XCTAssertTrue(state.text.contains("It's a"))

        let more = try await afk(["change"], input: #"[{"type":"session","id":"\#(a.id)","group":""},{"type":"session","id":"\#(c.id)","show":true},{"type":"group","id":"\#(api.id)","delete":true},{"type":"look","accent":null}]"#, host)
        XCTAssertEqual(more.code, 0, more.text)
        XCTAssertNil(a.groupID); XCTAssertNil(b.groupID, "A deleted group leaves its terminals open"); XCTAssertTrue(b.running)
        XCTAssertFalse(c.isHidden); XCTAssertEqual(host.shown, c.id); XCTAssertEqual(host.groups.map(\.name), ["Web"])
        XCTAssertNil(host.customizer?.look.accent); XCTAssertEqual(host.customizer?.look.density, .compact, "The rest stays")

        // One mistake says which, and does not stop the others.
        let partly = try await afk(["change", #"[{"type":"session","id":"nope","close":true},{"type":"session","id":"\#(a.id)","name":"Yes"},{"type":"look","accent":"red"},7]"#], host)
        XCTAssertEqual(partly.code, 1); XCTAssertEqual(a.name, "Yes")
        XCTAssertTrue(partly.text.contains("Item 1: " + AgentInbox.Rejection.unknownSession.rawValue)); XCTAssertTrue(partly.text.contains("Item 3: accent"))
        XCTAssertTrue(partly.text.contains("Item 4: ")); XCTAssertFalse(partly.text.contains("Item 2"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path).sorted(), ["README.md", "bin", "state.json"], "Nothing is left behind")
    }

    func testClaudeClosesTerminalsButAsksBeforeLosingWork() async throws {
        let host = host(); host.readAgentInbox()
        let idle = try XCTUnwrap(host.create()), working = try XCTUnwrap(host.create())
        await wait { working.lastDirectory != nil && !working.busy }
        working.localInput(Data("sleep 30\r".utf8))
        await wait { working.busy }
        let answer = try await afk(["change", #"[{"type":"session","id":"\#(idle.id)","close":true},{"type":"session","id":"\#(working.id)","close":true}]"#], host)
        XCTAssertEqual(answer.text, "Item 2: " + AgentInbox.Rejection.sessionBusy.rawValue + "\n")
        await wait { host.sessions.count == 1 }
        XCTAssertEqual(host.sessions.map(\.id), [working.id]); XCTAssertTrue(working.running)
        let forced = try await afk(["change", #"{"type":"session","id":"\#(working.id)","close":true,"force":true}"#], host)
        XCTAssertEqual(forced.code, 0)
        await wait { host.sessions.isEmpty }
        XCTAssertTrue(host.sessions.isEmpty)
    }

    func testOnlyAfkRunMayCarryCommands() async throws {
        let host = host(); host.readAgentInbox()
        let group = try XCTUnwrap(host.createGroup(name: "G"))
        for item in [#"{"type":"session","command":"true"}"#, #"{"type":"group","id":"\#(group.id)","command":"true"}"#,
                     #"{"type":"bot","name":"B","instructions":"x","precheck":"true"}"#, #"{"name":"A","group":"G","prompt":"x","time":"07:00","precheck":"true"}"#,
                     #"{"type":"look","actions":[{"title":"X","command":"true"}]}"#] {
            let answer = try await afk(["change", item], host)
            XCTAssertEqual(answer.text, AgentInbox.Rejection.needsRun.rawValue + "\n", item)
        }
        // Nor choose the folder where a command that is already here runs.
        let web = try XCTUnwrap(host.createGroup(name: "Web", start: GroupStart(directory: root.path, command: "true")))
        XCTAssertTrue(host.saveAgent(ScheduledAgent(name: "A", groupID: group.id, prompt: "x", time: 0, weekdays: [1], precheck: "true")))
        var checked = Bot(name: "B", instructions: "x"); checked.precheck = "true"; XCTAssertTrue(host.saveBot(checked))
        for item in [#"{"type":"session","group":"web","folder":"/tmp"}"#, #"{"type":"group","id":"\#(web.id)","folder":"/tmp"}"#, #"{"type":"group","id":"\#(group.id)","folder":"/tmp"}"#,
                     #"{"type":"bot","id":"\#(checked.id)","folder":"/tmp"}"#, #"{"type":"agent","id":"\#(host.agents[0].id)","group":"Web"}"#] {
            let answer = try await afk(["change", item], host)
            XCTAssertEqual(answer.text, AgentInbox.Rejection.needsRun.rawValue + "\n", item)
        }
        XCTAssertEqual(host.groupStarts[web.id]?.directory, root.path)
        host.deleteBot(id: checked.id); host.deleteAgent(id: host.agents[0].id)
        XCTAssertTrue(host.sessions.isEmpty); XCTAssertTrue(host.bots.isEmpty); XCTAssertTrue(host.agents.isEmpty); XCTAssertNil(host.groupStarts[group.id]?.command)
        let run = try await afk(["run", #"{"type":"session","name":"T","command":"true"}"#], host)
        XCTAssertEqual(run.code, 0, run.text); XCTAssertEqual(host.sessions.first?.startCommand, "true")
        XCTAssertEqual(ScheduledAgent.quoted("--dangerously-skip-permissions"), "' --dangerously-skip-permissions'", "A prompt is never one of Claude Code's options")
    }

    func testClaudeManagesBotsAndAgents() async throws {
        let host = host(); host.readAgentInbox()
        let group = try XCTUnwrap(host.createGroup(name: "G"))
        var bot = Bot(name: "B", instructions: "x"); bot.directory = root.path
        XCTAssertTrue(host.saveBot(bot))
        XCTAssertNil(try drop(#"{"type":"bot","id":"\#(bot.id)","open":true}"#, host))
        let terminal = try XCTUnwrap(host.botSession(bot.id))
        XCTAssertEqual(try drop(#"{"type":"session","id":"\#(terminal.id)","name":"No"}"#, host), AgentInbox.Rejection.unknownSession.rawValue)
        XCTAssertNil(try drop(#"{"type":"session","id":"\#(terminal.id)","close":true,"force":true}"#, host))
        XCTAssertNil(host.botSession(bot.id)); XCTAssertEqual(host.bots.count, 1)
        XCTAssertNil(try drop(#"{"name":"A","group":"G","prompt":"look","time":"07:00","precheck":"true"}"#, host))
        let agent = try XCTUnwrap(host.agents.first)
        XCTAssertNil(try drop(#"{"type":"agent","id":"\#(agent.id)","time":"08:30","enabled":false}"#, host))
        XCTAssertEqual(host.agents.first?.time, 8 * 60 + 30); XCTAssertEqual(host.agents.first?.prompt, "look"); XCTAssertEqual(host.agents.first?.enabled, false)
        XCTAssertEqual(host.agents.first?.precheck, "true"); XCTAssertEqual(host.agents.first?.groupID, group.id)
        XCTAssertNil(try drop(#"{"type":"agent","id":"\#(agent.id)","delete":true}"#, host)); XCTAssertTrue(host.agents.isEmpty)
        XCTAssertEqual(try drop(#"{"type":"agent","id":"\#(agent.id)","delete":true}"#, host), AgentInbox.Rejection.unknownAgent.rawValue)
    }

    func testAnswersSayWhetherItReallyHappened() throws {
        let host = host(); host.readAgentInbox()
        typealias Why = AgentInbox.Rejection
        let first = try XCTUnwrap(host.createGroup(name: "One", start: GroupStart(directory: root.path, command: "true"))), second = try XCTUnwrap(host.createGroup(name: "Two"))
        XCTAssertEqual(try drop(#"{"type":"group","name":"One","delete":true}"#, host), Why.unknownGroup.rawValue)
        XCTAssertEqual(host.groups.count, 2, "A name to delete never creates a group")
        host.deleteGroup(id: first.id)
        XCTAssertNil(try drop(#"{"type":"group","id":"\#(second.id)","delete":true}"#, host))
        host.restoreGroup(first, sessionIDs: [])
        XCTAssertEqual(host.groupStarts[first.id]?.command, "true", "Undo still knows the first one")
        // A run that cannot start is not «Done».
        var bot = Bot(name: "B", instructions: "x"); bot.directory = root.appendingPathComponent("gone").path
        XCTAssertTrue(host.saveBot(bot))
        XCTAssertEqual(try drop(#"{"type":"bot","id":"\#(bot.id)","run":true}"#, host), Why.didNotStart.rawValue)
        XCTAssertEqual(try drop(#"{"type":"bot","id":"\#(bot.id)","open":true}"#, host), Why.didNotStart.rawValue)
        XCTAssertEqual(try drop(#"{"type":"bot","id":"\#(bot.id)","run":true,"restart":true}"#, host), Why.oneAtATime.rawValue)
        XCTAssertNil(try drop(#"{"type":"bot","id":"\#(bot.id)","folder":"\#(root.path)","run":true}"#, host))
        XCTAssertEqual(try drop(#"{"type":"bot","id":"\#(bot.id)","run":true}"#, host), Why.alreadyRunning.rawValue)
        XCTAssertTrue(host.saveAgent(ScheduledAgent(name: "A", groupID: first.id, prompt: "old", time: 0, weekdays: [1])))
        XCTAssertNil(try drop(#"{"type":"agent","id":"\#(host.agents[0].id)","prompt":"new","run":true}"#, host))
        XCTAssertEqual(host.agents[0].prompt, "new"); XCTAssertTrue(host.sessions.last?.startCommand?.contains("'new'") == true)
    }

    func testPositionCountsWhatTheSidebarShows() throws {
        let host = host(); host.readAgentInbox()
        let bot = Bot(name: "B", instructions: "x"); XCTAssertTrue(host.saveBot(bot)); _ = try XCTUnwrap(host.openBot(id: bot.id))
        let a = try XCTUnwrap(host.create()), b = try XCTUnwrap(host.create()), c = try XCTUnwrap(host.create())
        func shown() -> [String] { host.sessions.filter { $0.botID == nil }.map(\.id) }
        XCTAssertNil(try drop(#"{"type":"session","id":"\#(c.id)","position":2}"#, host)); XCTAssertEqual(shown(), [a.id, c.id, b.id])
        XCTAssertNil(try drop(#"{"type":"session","id":"\#(b.id)","position":\#(Int.min)}"#, host)); XCTAssertEqual(shown(), [b.id, a.id, c.id])
        XCTAssertNil(try drop(#"{"type":"session","id":"\#(b.id)","position":\#(Int.max)}"#, host)); XCTAssertEqual(shown(), [a.id, c.id, b.id])
        let group = try XCTUnwrap(host.createGroup(name: "G"))
        XCTAssertNil(try drop(#"{"type":"group","id":"\#(group.id)","position":\#(Int.min)}"#, host))
    }

    func testTheAfkCommandIsFoundInItsTerminals() async throws {
        let host = host(); host.readAgentInbox()
        let session = try XCTUnwrap(host.create())
        XCTAssertTrue(session.environment["PATH"]?.hasSuffix(":" + inbox.path + "/bin") == true)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: inbox.path + "/bin/afk"))
    }

    func testPermissionsKeepTheRestOfClaudeSettings() throws {
        let rules = ClaudePermissions.rules
        for text in ["{}", "{\n  \"model\": \"opus\",\n  \"env\": {\"A\": \"1\"}\n}\n", #"{"permissions": {}}"#, #"{"permissions": {"deny": ["Read(./{a,b})"], "allow": ["Bash(ls)"]}, "z": 1.50}"#,
                     #"{"permissions": {"allow": []}}"#, "{\"permissions\": {\n    \"allow\": [\n      \"Bash(ls)\",\n      \"Bash(afk state)\"\n    ]\n  }, \"a\": [1]}"] {
            guard let added = ClaudePermissions.adding(to: text) else { XCTFail(text); continue }
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(added.utf8)) as? [String: Any])
            let allow = try XCTUnwrap((object["permissions"] as? [String: Any])?["allow"] as? [String])
            XCTAssertTrue(rules.allSatisfy(allow.contains)); XCTAssertEqual(Set(allow).count, allow.count)
            XCTAssertEqual(ClaudePermissions.adding(to: added), added, "Twice changes nothing")
            let removed = try XCTUnwrap(ClaudePermissions.removing(from: added))
            XCTAssertFalse(removed.contains("afk"))
        }
        XCTAssertNil(ClaudePermissions.adding(to: "{ // a comment\n}"), "A file it cannot read stays as it is")
        let account = root.appendingPathComponent(".claude"), settings = account.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)
        try Data("{ // mine\n}".utf8).write(to: settings)
        let customizer = Customizer(folder: customize, agentFolder: inbox) { [account] }
        customizer.setClaudeKnowsAFK(true)
        XCTAssertEqual(customizer.unchangedSettings, [settings.path]); XCTAssertTrue(customizer.lacksPermissions)
        XCTAssertEqual(try String(contentsOf: settings, encoding: .utf8), "{ // mine\n}")
        try Data("{}".utf8).write(to: settings); customizer.setClaudeKnowsAFK(true)
        XCTAssertEqual(customizer.unchangedSettings, []); XCTAssertFalse(customizer.lacksPermissions)
        // Through a link, as dotfiles usually are.
        let real = root.appendingPathComponent("real.json"), link = root.appendingPathComponent("settings.json")
        try Data(#"{"model": "opus"}"#.utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertTrue(ClaudePermissions.set(true, in: link))
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertTrue(try String(contentsOf: real, encoding: .utf8).contains(#""model": "opus""#))
    }

    func testCustomizationReloadsAndSurvivesMistakes() throws {
        let host = host(), customizer = try XCTUnwrap(host.customizer)
        let file = customize.appendingPathComponent("afk.json")
        XCTAssertEqual(customizer.look, Look())
        XCTAssertTrue(FileManager.default.fileExists(atPath: customize.appendingPathComponent("README.md").path))
        try Data(##"{"accent":"#112233","actions":[{"id":"t","title":"Test","command":"true"},{"id":"h","title":"Here","command":"ls","target":"current"}]}"##.utf8).write(to: file)
        customizer.refresh()
        XCTAssertEqual(customizer.look.accent, "#112233")
        try Data(##"{"accent":"#44"##.utf8).write(to: file); customizer.refresh()
        XCTAssertEqual(customizer.look.accent, "#112233", "A broken file keeps the last good look")
        XCTAssertFalse(customizer.problems.isEmpty)
        try Data(##"{"accent":"#445566","oops":1,"actions":[{"id":"t","title":"Test","command":"true"}]}"##.utf8).write(to: file); customizer.refresh()
        XCTAssertEqual(customizer.look.accent, "#445566")
        XCTAssertTrue(try String(contentsOf: customize.appendingPathComponent("afk.error.txt"), encoding: .utf8).contains("oops"))
        XCTAssertEqual(host.runAction(id: "t")?.startCommand, "true")
        XCTAssertNil(host.runAction(id: "missing"))

        try Data("<h1>Hi</h1>".utf8).write(to: customize.appendingPathComponent("Panels/Board.html"))
        try Data(#"{"name":"Mine","instructions":"Do it","time":"09:00"}"#.utf8).write(to: customize.appendingPathComponent("Templates/mine.json"))
        customizer.refresh()
        XCTAssertEqual(customizer.panels.map(\.title), ["Board"]); XCTAssertEqual(customizer.templates.map(\.name), ["Mine"])
        customizer.reset()
        XCTAssertEqual(customizer.look, Look()); XCTAssertTrue(customizer.problems.isEmpty)
    }

    func testAskingClaudeToChangeAFKAndTeachingItHow() throws {
        let host = host()
        let command = try XCTUnwrap(host.customize(wish: "it's\nred")?.startCommand)
        XCTAssertTrue(command.hasPrefix("claude 'Help me change my AFK app. Read \(customize.path)/README.md and \(inbox.path)/README.md first."))
        XCTAssertTrue(command.hasSuffix(#" What I want: it'\''s red'"#), command)
        let account = root.appendingPathComponent(".claude-work"), customizer = Customizer(folder: customize, agentFolder: inbox) { [account] }
        XCTAssertFalse(customizer.claudeKnowsAFK)
        customizer.setClaudeKnowsAFK(true)
        let skill = try String(contentsOf: account.appendingPathComponent("skills/afk/SKILL.md"), encoding: .utf8)
        XCTAssertTrue(skill.hasPrefix("---\nname: afk\n")); XCTAssertTrue(skill.contains(inbox.path + "/README.md"))
        // A skill the person wrote under the same name is theirs.
        let other = root.appendingPathComponent(".claude"), file = other.appendingPathComponent("skills/afk/SKILL.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: file)
        let theirs = Customizer(folder: customize, agentFolder: inbox) { [other] }
        XCTAssertFalse(theirs.claudeKnowsAFK)
        theirs.setClaudeKnowsAFK(true); theirs.setClaudeKnowsAFK(false)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "mine")
        customizer.setClaudeKnowsAFK(false)
        XCTAssertFalse(customizer.claudeKnowsAFK)
        XCTAssertFalse(FileManager.default.fileExists(atPath: account.appendingPathComponent("skills/afk").path))
    }

    func testAnActionForTheCurrentTerminalNeedsItsKeyboard() throws {
        let host = host()
        try Data(#"{"actions":[{"id":"h","title":"Here","command":"ls","target":"current"}]}"#.utf8).write(to: customize.appendingPathComponent("afk.json"))
        host.customizer?.refresh()
        let session = try XCTUnwrap(host.create())
        XCTAssertTrue(host.runAction(id: "h", in: session) === session)
        session.release("local")
        XCTAssertNil(host.runAction(id: "h", in: session), "Never types where someone else has control")
        XCTAssertNotNil(host.error); XCTAssertEqual(host.sessions.count, 1)
    }

    func testAPreviewKeepsColorsAndDropsBlankRows() throws {
        let session = HostSession(id: "preview")
        session.screen?.append(Data("one\r\n\r\n\r\n\u{1b}[31mred\u{1b}[0m \u{1b}[1mbold\u{1b}[0m\r\n\r\n".utf8))
        let rows = session.preview(rows: 5)
        XCTAssertEqual(rows.map { $0.map(\.text).joined() }, ["one", "", "red bold"])
        XCTAssertEqual(rows[2].first?.color, .ansi(1)); XCTAssertEqual(rows[2].last?.bold, true)
        XCTAssertEqual(session.preview(rows: 1).count, 1)
        session.screen?.append(Data("\u{1b}[8mhunter2\u{1b}[0m.".utf8))
        XCTAssertEqual(session.preview(rows: 1).first?.map(\.text).joined(), "       .", "Hidden text stays hidden")
    }

    /// The example in the README is what Claude Code copies, so it has to be right.
    func testTheReadmeExamplesAreAccepted() throws {
        let host = host(), customizer = try XCTUnwrap(host.customizer)
        func example(_ text: String, containing word: String) throws -> Data {
            let blocks = text.components(separatedBy: "```json\n").dropFirst().map { $0.components(separatedBy: "```")[0] }
            return Data(try XCTUnwrap(blocks.first { $0.contains(word) }).utf8)
        }
        let parsed = try XCTUnwrap(Look.parse(example(customizer.readme, containing: "overviewColumns")))
        XCTAssertEqual(parsed.problems, []); XCTAssertEqual(parsed.look.actions.count, 2)
        host.readAgentInbox()
        let readme = AgentInbox.readme(folder: inbox, groups: [], agents: [])
        XCTAssertNil(try drop(String(decoding: example(readme, containing: "\"bot\""), as: UTF8.self), host))
        XCTAssertEqual(host.bots.first?.every, 30)
    }

    func testOnlyTrustedPhonesSeeAndUseBots() throws {
        let host = host()
        try Data(#"{"actions":[{"id":"t","title":"Test","command":"private-command"}]}"#.utf8).write(to: customize.appendingPathComponent("afk.json"))
        host.customizer?.refresh()
        host.access.setTrustedClients(["phone"])
        for client in ["phone", "guest"] { var m = Message("clientConnected"); m.clientID = client; host.receive(m) }
        func send(_ type: String, from client: String, _ change: (inout Message) -> Void) { var m = Message(type); m.clientID = client; change(&m); host.receive(m) }
        var bot = Bot(name: "B", instructions: "x"); bot.created = .distantPast; bot.every = 5; bot.directory = root.path
        send("saveBot", from: "guest") { $0.bot = bot }
        XCTAssertTrue(host.bots.isEmpty)
        send("saveBot", from: "phone") { $0.bot = bot }
        XCTAssertEqual(host.bots.count, 1); XCTAssertNil(host.bots[0].due(now: Date()), "A phone cannot backdate a run")
        XCTAssertNil(host.sessionsMessage(for: "guest").bots); XCTAssertEqual(host.sessionsMessage(for: "phone").bots?.count, 1)
        XCTAssertEqual(host.sessionsMessage(for: "guest").look?.actions.count, 0)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(host.sessionsMessage(for: "phone")), as: UTF8.self).contains("private-command"))
        for type in ["openBot", "runBot", "deleteBot"] { send(type, from: "guest") { $0.botID = bot.id } }
        send("runAction", from: "guest") { $0.actionID = "t" }; send("customize", from: "guest") { _ in }
        XCTAssertEqual(host.bots.count, 1); XCTAssertTrue(host.sessions.isEmpty)
        send("openBot", from: "phone") { $0.botID = bot.id }
        XCTAssertEqual(host.sessions.map(\.botID), [bot.id])
        send("runAction", from: "phone") { $0.actionID = "t" }
        XCTAssertEqual(host.sessions.last?.startCommand, "private-command")
        send("deleteBot", from: "phone") { $0.botID = bot.id }
        XCTAssertTrue(host.bots.isEmpty)
    }

    func testFinishedWorkWaitsToBeSeen() throws {
        let host = host(), session = try XCTUnwrap(host.create()), start = Date()
        session.setWorking(true, now: start); session.setWorking(false, now: start.addingTimeInterval(1))
        XCTAssertEqual(session.activity, .idle, "A blink is not work")
        session.setWorking(true, now: start); session.setWorking(false, now: start.addingTimeInterval(60))
        XCTAssertEqual(session.activity, .ready)
        host.viewing = session.id
        XCTAssertEqual(session.activity, .idle)
        session.setWorking(true, now: start); session.setWorking(false, now: start.addingTimeInterval(60))
        XCTAssertEqual(session.activity, .idle, "You were watching")
    }
}
#endif
