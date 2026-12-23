#if os(macOS)
import XCTest
import AFKCore
@testable import AFKHost

final class SessionRestoreTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("afk-restore-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func preferences() throws -> UserDefaults {
        let suite = "afk-restore-" + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
        return preferences
    }

    @MainActor func testStateRoundTripsOwnerOnlyAndCorruptFilesFallBack() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("AFK/Restore.json")
        let id = UUID().uuidString
        var organization = HostController.Organization()
        organization.sessions[id] = .init(label: "API", groupID: nil, hidden: true, profile: .work)
        let state = RestoreState(organization: organization, sessions: [.init(id: id, directory: "/tmp")])
        try RestoreState.write(try JSONEncoder().encode(state), to: file)
        let loaded = try XCTUnwrap(RestoreState.load(from: file))
        XCTAssertEqual(loaded.sessions, state.sessions)
        XCTAssertEqual(loaded.organization.sessions[id]?.label, "API")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["Restore.json"])

        let preferences = try preferences()
        let original = HostController(preferences: preferences)
        let group = try XCTUnwrap(original.createGroup(name: "Saved"))
        original.shutdown()
        let data = try Data(contentsOf: file)
        for corrupt in [data.prefix(data.count / 2), Data("{\"version\":2}".utf8), Data([0xff, 0x00])] {
            try corrupt.write(to: file)
            XCTAssertNil(RestoreState.load(from: file))
            let host = HostController(preferences: preferences, restoreFile: file)
            defer { host.shutdown() }
            XCTAssertEqual(host.groups.map(\.id), [group.id], "A damaged file falls back to preferences")
        }
    }

    func testDirectoryFallsBackToGroupFolderThenHome() {
        let existing: Set<String> = ["/last", NSHomeDirectory() + "/project"]
        let exists = { existing.contains($0) }
        XCTAssertEqual(RestoreState.directory(saved: "/last", groupFolder: "~/project", exists: exists), "/last")
        XCTAssertEqual(RestoreState.directory(saved: "/gone", groupFolder: "~/project", exists: exists), NSHomeDirectory() + "/project")
        XCTAssertEqual(RestoreState.directory(saved: nil, groupFolder: "~/project", exists: exists), NSHomeDirectory() + "/project")
        XCTAssertNil(RestoreState.directory(saved: "/gone", groupFolder: "~/missing", exists: exists))
        XCTAssertNil(RestoreState.directory(saved: nil, groupFolder: nil, exists: exists))
        XCTAssertEqual(RestoreState.directory(saved: "/last", groupFolder: "~/project", hasCommand: true, exists: exists), NSHomeDirectory() + "/project")
        XCTAssertNil(RestoreState.directory(saved: "/last", groupFolder: nil, hasCommand: true, exists: exists))
    }

    @MainActor func testRestoreReopensOnlyOpenSessionsWithTheirOrganization() async throws {
        let root = try temporaryDirectory(), folder = try temporaryDirectory()
        let file = root.appendingPathComponent("Restore.json"), recordings = root.appendingPathComponent("History")
        let preferences = try preferences()
        let first = HostController(preferences: preferences, historyDirectory: recordings, restoreFile: file)
        let group = try XCTUnwrap(first.createGroup(name: "Agents", profile: .work, start: GroupStart(directory: folder.path, command: ":")))
        let grouped = try XCTUnwrap(first.create(profile: .work, groupID: group.id))
        let plain = try XCTUnwrap(first.create())
        let closed = try XCTUnwrap(first.create())
        first.renameSession(id: grouped.id, label: "Claude")
        first.setHidden(id: plain.id, hidden: true)
        plain.feed.append(Data("earlier output\r\n".utf8))
        first.closeAndRemove(id: closed.id)
        XCTAssertEqual(grouped.lastDirectory, folder.path)
        first.prepareToQuit()
        first.shutdown()
        let saved = try XCTUnwrap(RestoreState.load(from: file))
        XCTAssertEqual(saved.sessions.map(\.id), [grouped.id, plain.id])

        let second = HostController(preferences: preferences, historyDirectory: recordings, restoreFile: file)
        defer { second.shutdown() }
        XCTAssertEqual(second.restoreSessions(), 2)
        XCTAssertEqual(second.sessions.map(\.id), [grouped.id, plain.id], "Rows appear before any shell starts")
        XCTAssertEqual(second.pendingStarts[grouped.id]?.command, ":", "A group's own start command runs again")
        XCTAssertEqual(second.pendingStarts[grouped.id]?.directory?.path, folder.path)
        XCTAssertNotNil(second.pendingStarts[plain.id])
        XCTAssertNil(second.pendingStarts[plain.id]?.command, "Ungrouped sessions only get a shell")
        await second.restoreTask?.value
        XCTAssertTrue(second.pendingStarts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".restoring"))
        let claude = second.sessions[0], shell = second.sessions[1]
        XCTAssertEqual(claude.name, "Claude")
        XCTAssertEqual(claude.groupID, group.id)
        XCTAssertEqual(claude.profile, .work)
        XCTAssertFalse(claude.isHidden)
        XCTAssertEqual(claude.lastDirectory, folder.path)
        XCTAssertNil(shell.groupID)
        XCTAssertEqual(shell.profile, .personal)
        XCTAssertTrue(shell.isHidden)
        let replay = String(decoding: try XCTUnwrap(shell.feed.snapshot).compactMap(\.data).reduce(Data(), +), as: UTF8.self)
        XCTAssertTrue(replay.contains("earlier output"))
        XCTAssertTrue(replay.contains(L10n.text("Reabierta por AFK · los procesos anteriores terminaron")))
        var replayed = ""
        let observer = shell.feed.observe(replayHistory: true) { events, _ in replayed += String(decoding: events.compactMap(\.data).reduce(Data(), +), as: UTF8.self) }
        shell.feed.remove(observer)
        let preface = String(decoding: try XCTUnwrap(shell.feed.preface), as: UTF8.self)
        XCTAssertTrue(preface.contains("earlier output"))
        XCTAssertTrue(replayed.hasPrefix(preface), "The Mac view shows it before the recording")
        let reader = try TerminalHistory.Reader(try XCTUnwrap(shell.feed.history).entry)
        var recorded = Data()
        while true { let batch = try reader.next(); if batch.isEmpty { break }; recorded += batch.compactMap(\.data).reduce(Data(), +) }
        XCTAssertFalse(String(decoding: recorded, as: UTF8.self).contains("earlier output"), "Not recorded again, so it never stacks")
        XCTAssertFalse(String(decoding: recorded, as: UTF8.self).contains("AFK ·"))
    }

    @MainActor func testTracksTheShellFolderWithoutItAnnouncingIt() async throws {
        let folder = try temporaryDirectory()
        let host = HostController(preferences: try preferences())
        defer { host.shutdown() }
        let session = try XCTUnwrap(host.create())
        session.claim("local")
        session.localInput(Data("cd '\(folder.path)'\r".utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        // The kernel reports /private/var for /var.
        func current() -> String? { session.lastDirectory.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }
        while current() != folder.resolvingSymlinksInPath().path && ContinuousClock.now < deadline {
            _ = session.refreshDirectory(); try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(current(), folder.resolvingSymlinksInPath().path)
    }

    @MainActor func testQuittingKeepsPreferencesAsSavedWhileShellsClose() async throws {
        let root = try temporaryDirectory(), folder = try temporaryDirectory()
        let file = root.appendingPathComponent("Restore.json")
        let preferences = try preferences()
        let first = HostController(preferences: preferences, restoreFile: file)
        let group = try XCTUnwrap(first.createGroup(name: "Agents", start: GroupStart(directory: folder.path)))
        let session = try XCTUnwrap(first.create(groupID: group.id))
        first.renameSession(id: session.id, label: "Kept")
        first.prepareToQuit()
        first.forceClose(id: session.id)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !first.sessions.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(first.sessions.isEmpty)
        first.shutdown()
        let second = HostController(preferences: preferences, restoreFile: file)
        defer { second.shutdown() }
        XCTAssertEqual(second.restoreSessions(), 1)
        XCTAssertEqual(second.sessions.first?.groupID, group.id)
        XCTAssertEqual(second.sessions.first?.name, "Kept")
    }

    @MainActor func testOtherFailuresKeepTerminalsAndShowTheirOwnError() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("Restore.json"), blocked = root.appendingPathComponent("History")
        XCTAssertTrue(FileManager.default.createFile(atPath: blocked.path, contents: Data()))
        let ids = [UUID().uuidString, UUID().uuidString]
        try RestoreState.write(try JSONEncoder().encode(RestoreState(organization: .init(), sessions: ids.map { .init(id: $0) })), to: file)
        let host = HostController(preferences: try preferences(), historyDirectory: blocked, restoreFile: file)
        defer { host.shutdown() }
        XCTAssertEqual(host.restoreSessions(), 0)
        XCTAssertNotNil(host.error)
        XCTAssertNotEqual(host.error, L10n.format("AFK reabrió %d de %d terminales por el límite de sesiones. Súbelo en Ajustes y vuelve a abrir AFK para reabrir las demás.", 0, 2))
        host.saveRestoreState(wait: true)
        XCTAssertEqual(RestoreState.load(from: file)?.sessions.map(\.id), ids)
    }

    @MainActor func testAMissingGroupFolderOpensAPlainShellWithoutTheCommand() throws {
        let folder = try temporaryDirectory()
        let host = HostController(preferences: try preferences())
        defer { host.shutdown() }
        let group = try XCTUnwrap(host.createGroup(name: "Gone", start: GroupStart(directory: folder.path, command: ":")))
        try FileManager.default.removeItem(at: folder)
        let session = try XCTUnwrap(host.create(groupID: group.id))
        XCTAssertNil(session.startCommand)
        XCTAssertEqual(session.lastDirectory, FileManager.default.homeDirectoryForCurrentUser.path)
        XCTAssertNotNil(host.error)
    }

    @MainActor func testRestoreRespectsTheSessionLimitKeepsTheRestAndRunsOnce() throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("Restore.json")
        let ids = [UUID().uuidString, UUID().uuidString]
        var organization = HostController.Organization()
        organization.sessions[ids[1]] = .init(label: "Later", groupID: nil, hidden: false, profile: .personal)
        let state = RestoreState(organization: organization, sessions: ids.map { .init(id: $0) })
        try RestoreState.write(try JSONEncoder().encode(state), to: file)
        let preferences = try preferences()
        preferences.set(1, forKey: HostController.sessionLimitKey)
        let limited = HostController(preferences: preferences, restoreFile: file)
        XCTAssertEqual(limited.restoreSessions(), 1)
        XCTAssertEqual(limited.sessions.map(\.id), [ids[0]])
        XCTAssertNotNil(limited.error, "One message says what was left out")
        limited.saveRestoreState(wait: true)
        limited.shutdown()
        let kept = try XCTUnwrap(RestoreState.load(from: file))
        XCTAssertEqual(kept.sessions.map(\.id), ids, "Terminals over the limit wait for the next launch")
        XCTAssertEqual(kept.organization.sessions[ids[1]]?.label, "Later")

        preferences.set(false, forKey: HostController.reopenAtLaunchKey)
        let once = HostController(preferences: preferences, restoreFile: file)
        defer { once.shutdown() }
        XCTAssertEqual(once.restoreSessions(), 0)
        preferences.set(true, forKey: HostController.reopenAtLaunchKey)
        XCTAssertEqual(once.restoreSessions(), 0, "The first call used up this launch's restore")
        XCTAssertTrue(once.sessions.isEmpty)
    }

    @MainActor func testWithoutAValidFileNothingReopens() throws {
        let preferences = try preferences()
        let earlier = HostController(preferences: preferences)
        let group = try XCTUnwrap(earlier.createGroup(name: "Kept"))
        XCTAssertNotNil(earlier.create(groupID: group.id))
        earlier.shutdown()
        let file = try temporaryDirectory().appendingPathComponent("Restore.json")
        let host = HostController(preferences: preferences, restoreFile: file)
        defer { host.shutdown() }
        XCTAssertEqual(host.groups.map(\.id), [group.id])
        XCTAssertEqual(host.restoreSessions(), 0)
        XCTAssertTrue(host.sessions.isEmpty)
    }

    func testNewerOrganizationWinsAndTheFileWinsTies() {
        var file = HostController.Organization(), stored = HostController.Organization()
        file.groups = [SessionGroup(name: "File")]; stored.groups = [SessionGroup(name: "Preferences")]
        let now = Date()
        file.saved = now; stored.saved = now
        XCTAssertEqual(RestoreState.newer(file: file, preferences: stored)?.groups.first?.name, "File")
        stored.saved = now.addingTimeInterval(1)
        XCTAssertEqual(RestoreState.newer(file: file, preferences: stored)?.groups.first?.name, "Preferences")
        stored.saved = nil
        XCTAssertEqual(RestoreState.newer(file: file, preferences: stored)?.groups.first?.name, "Preferences", "Written by an older AFK")
        stored.saved = now.addingTimeInterval(-1)
        XCTAssertEqual(RestoreState.newer(file: file, preferences: stored)?.groups.first?.name, "File")
        file.version = 2
        XCTAssertEqual(RestoreState.newer(file: file, preferences: stored)?.groups.first?.name, "Preferences")
        XCTAssertEqual(RestoreState.newer(file: nil, preferences: stored)?.groups.first?.name, "Preferences")
    }

    @MainActor func testSavesAreDebouncedFrozenForQuitAndSkipEndedShells() async throws {
        let file = try temporaryDirectory().appendingPathComponent("Restore.json")
        let host = HostController(preferences: try preferences(), restoreFile: file)
        defer { host.shutdown() }
        let first = try XCTUnwrap(host.create())
        let exiting = try XCTUnwrap(host.create())
        XCTAssertNil(RestoreState.load(from: file), "Saved after a short delay, not on every change")
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(RestoreState.load(from: file)?.sessions.map(\.id), [first.id, exiting.id])

        exiting.claim("local"); exiting.localInput(Data("exit\r".utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while exiting.running && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(exiting.running)
        host.saveRestoreState(wait: true)
        XCTAssertEqual(RestoreState.load(from: file)?.sessions.map(\.id), [first.id], "A shell that exited by itself stays closed")

        host.prepareToQuit()
        let late = try XCTUnwrap(host.create())
        host.renameSession(id: first.id, label: "Renamed")
        try await Task.sleep(for: .milliseconds(1500))
        let frozen = try XCTUnwrap(RestoreState.load(from: file))
        XCTAssertEqual(frozen.sessions.map(\.id), [first.id])
        XCTAssertNil(frozen.organization.sessions[late.id])
        host.quitCancelled(); host.saveRestoreState(wait: true)
        XCTAssertEqual(RestoreState.load(from: file)?.sessions.map(\.id), [first.id, late.id])
    }

    @MainActor func testClosingAReopenedTerminalBeforeItsShellStartsEndsIt() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("Restore.json")
        let id = UUID().uuidString
        try RestoreState.write(try JSONEncoder().encode(RestoreState(organization: .init(), sessions: [.init(id: id)])), to: file)
        let host = HostController(preferences: try preferences(), historyDirectory: root.appendingPathComponent("History"), restoreFile: file)
        defer { host.shutdown() }
        XCTAssertEqual(host.restoreSessions(), 1)
        XCTAssertNotNil(host.pendingStarts[id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + ".restoring"))
        host.closeAndRemove(id: id)
        XCTAssertTrue(host.sessions.isEmpty)
        XCTAssertTrue(host.pendingStarts.isEmpty)
        host.prepareToQuit()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path + ".restoring"), "A normal quit is not a crash")
        await host.restoreTask?.value
        XCTAssertTrue(host.sessions.isEmpty)
        XCTAssertEqual(RestoreState.load(from: file)?.sessions.count, 0)
    }

    @MainActor func testAnInterruptedRestoreSkipsEarlierOutputOnce() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("Restore.json")
        let id = UUID().uuidString
        try RestoreState.write(try JSONEncoder().encode(RestoreState(organization: .init(), sessions: [.init(id: id)])), to: file)
        let marker = file.appendingPathExtension("restoring")
        XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: nil))
        let host = HostController(preferences: try preferences(), historyDirectory: root.appendingPathComponent("History"), restoreFile: file)
        defer { host.shutdown() }
        XCTAssertEqual(host.restoreSessions(), 1)
        XCTAssertTrue(host.pendingStarts.isEmpty, "The shell starts at once, without earlier output")
        XCTAssertNil(host.restoreTask)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    @MainActor func testPreviousOutputIsABoundedCleanTail() throws {
        let recording = try TerminalHistory(root: try temporaryDirectory(), name: "Shell")
        try recording.append(TerminalEvent(size: TerminalSize(columns: 40, rows: 5)))
        for line in 1...300 { try recording.append(TerminalEvent(data: Data("line \(line)\r\n".utf8))) }
        try recording.append(TerminalEvent(data: Data("\u{1b}[?1049h\u{1b}[2Jeditor\u{1b}[?1049l% ".utf8)))
        try recording.synchronize()
        // A power cut can leave half a record at the end.
        let handle = try FileHandle(forWritingTo: recording.entry.directory.appendingPathComponent("output.afk"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0, 0, 1, 0, 1])); try handle.close()
        let output = try XCTUnwrap(TerminalScreen.previousOutput(recording.entry.directory, maxBytes: 4096, maxLines: 10))
        let lines = output.components(separatedBy: "\r\n").map { $0.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression) }
        XCTAssertEqual(lines, ["line 292", "line 293", "line 294", "line 295", "line 296", "line 297", "line 298", "line 299", "line 300", "% ", ""])
        XCTAssertFalse(output.contains("\u{1b}[?1049"))
        XCTAssertFalse(output.contains("editor"))
    }

    func testTailSeeksWithoutWalkingEarlierRecordsAndKeepsGeometry() throws {
        let recording = try TerminalHistory(root: try temporaryDirectory(), name: "Shell")
        try recording.append(TerminalEvent(size: TerminalSize(columns: 100, rows: 30)))
        // Some lengths put a `{` byte in the header; only a real record start may match.
        for line in 0..<20_000 { try recording.append(TerminalEvent(data: Data(String(repeating: "x", count: line % 200 + 1).utf8))) }
        try recording.append(TerminalEvent(size: TerminalSize(columns: 120, rows: 40)))
        for _ in 0..<2_000 { try recording.append(TerminalEvent(data: Data("{\"size\":".utf8))) }
        try recording.synchronize()
        let reader = try TerminalHistory.Reader(recording.entry)
        let started = ContinuousClock.now
        XCTAssertEqual(try reader.seekTail(16 * 1024), TerminalSize(columns: 120, rows: 40))
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(500))
        XCTAssertGreaterThan(reader.offset, reader.length - 16 * 1024)
        var events: [TerminalEvent] = []
        while true { let batch = try reader.next(); if batch.isEmpty { break }; events += batch }
        XCTAssertFalse(events.isEmpty)
        XCTAssertTrue(events.allSatisfy { $0.data == Data("{\"size\":".utf8) })
        XCTAssertEqual(reader.offset, reader.length)
        let whole = try TerminalHistory.Reader(recording.entry)
        XCTAssertNil(try whole.seekTail(whole.length), "A short recording is read from its start")
        XCTAssertEqual(whole.offset, 0)
    }

    @MainActor func testASizeSetBeforeTheShellStartsAppliesWhenItStarts() async throws {
        let session = HostSession()
        defer { session.forceClose() }
        session.claim("local")
        let size = TerminalSize(columns: 160, rows: 48)
        session.localResize(size)
        XCTAssertEqual(session.feed.size, .initial, "No PTY yet")
        session.start()
        XCTAssertEqual(session.feed.size, size, "A reopened terminal fills its pane without a second claim")
    }

    func testReadsOnlyValidClaudeSessionFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("afk-claude-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        func write(_ pid: Int32, _ object: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: root.appendingPathComponent("\(pid).json"))
        }
        try write(10, ["pid": 10, "sessionId": id, "cwd": "/work/api", "kind": "interactive"])
        try write(11, ["pid": 99, "sessionId": id, "cwd": "/work/api"])
        try write(12, ["pid": 12, "sessionId": "x; rm -rf ~", "cwd": "/work"])
        try write(13, ["pid": 13, "sessionId": id, "cwd": "relative"])
        XCTAssertEqual(ClaudeSession.read(pid: 10, root: root), ClaudeSession(id: id.lowercased(), directory: "/work/api"))
        XCTAssertEqual(ClaudeSession.read(pid: 10, root: root)?.resumeCommand, "claude --resume " + id.lowercased())
        let work = ClaudeSession(id: id, directory: "/work/api", account: "/Users/me/.claude-work").valid
        XCTAssertEqual(work?.resumeCommand, "CLAUDE_CONFIG_DIR='/Users/me/.claude-work' claude --resume " + id.lowercased(), "In the account it began in")
        XCTAssertNil(ClaudeSession(id: id, directory: "/work/api", account: "work").valid)
        XCTAssertNil(ClaudeSession.read(pid: 11, root: root), "A file left by another process")
        XCTAssertNil(ClaudeSession.read(pid: 12, root: root), "Never typed into a shell")
        XCTAssertNil(ClaudeSession.read(pid: 13, root: root))
        XCTAssertNil(ClaudeSession.read(pid: 14, root: root))
    }

    @MainActor func testReopensTheClaudeConversationInItsFolderAndKeepsItSaved() async throws {
        let root = try temporaryDirectory(), folder = try temporaryDirectory(), other = try temporaryDirectory()
        let file = root.appendingPathComponent("Restore.json"), recordings = root.appendingPathComponent("History")
        let preferences = try preferences()
        let first = HostController(preferences: preferences, restoreFile: file)
        let group = try XCTUnwrap(first.createGroup(name: "Agents", start: GroupStart(directory: other.path, command: "claude")))
        first.saveRestoreState(wait: true); first.shutdown()
        let claudeID = UUID().uuidString.lowercased(), resumed = UUID().uuidString, shell = UUID().uuidString
        var organization = try XCTUnwrap(RestoreState.load(from: file)).organization
        organization.sessions[resumed] = .init(label: nil, groupID: group.id, hidden: false, profile: nil)
        organization.sessions[shell] = .init(label: nil, groupID: group.id, hidden: false, profile: nil)
        try RestoreState.write(try JSONEncoder().encode(RestoreState(organization: organization, sessions: [
            .init(id: resumed, directory: folder.path, claude: ClaudeSession(id: claudeID, directory: folder.path)),
            .init(id: shell, directory: folder.path)
        ])), to: file)

        let second = HostController(preferences: preferences, historyDirectory: recordings, restoreFile: file)
        defer { second.shutdown() }
        XCTAssertEqual(second.restoreSessions(), 2)
        XCTAssertEqual(second.pendingStarts[resumed]?.command, "claude --resume " + claudeID, "The same conversation, not a new one")
        XCTAssertEqual(second.pendingStarts[resumed]?.directory?.path, folder.path)
        XCTAssertEqual(second.pendingStarts[shell]?.command, "claude", "Without a known conversation the group's command runs")
        XCTAssertEqual(second.pendingStarts[shell]?.directory?.path, other.path)
        second.saveRestoreState(wait: true)
        XCTAssertEqual(RestoreState.load(from: file)?.sessions.first?.claude?.id, claudeID, "A second restart before Claude starts keeps it")
        await second.restoreTask?.value
    }

    @MainActor func testFollowsTheConversationInTheForegroundAndForgetsItWhenTheShellIsBack() async throws {
        let host = HostController(preferences: try preferences())
        defer { host.shutdown() }
        let session = try XCTUnwrap(host.create())
        let found = ClaudeSession(id: UUID().uuidString.lowercased(), directory: "/tmp")
        session.claim("local")
        session.localInput(Data("sleep 30\r".utf8))
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while session.claudeSession == nil && ContinuousClock.now < deadline {
            _ = session.refreshClaudeSession { _ in found }; try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(session.claudeSession, found)
        session.localInput(Data([3]))
        while session.claudeSession != nil && ContinuousClock.now < deadline {
            _ = session.refreshClaudeSession { _ in found }; try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(session.claudeSession, "Only a job in front counts, never the shell itself")
    }
}
#endif
