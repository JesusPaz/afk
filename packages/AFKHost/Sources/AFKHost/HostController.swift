#if os(macOS)
import Foundation
import Combine
import AFKCore

/// Where a group's new terminals start and what they run first. Empty means the home folder and a plain shell.
public struct GroupStart: Codable, Equatable {
    public var directory: String?
    public var command: String?
    public init(directory: String? = nil, command: String? = nil) {
        self.directory = Self.clean(directory); self.command = Self.clean(command)
    }
    private static func clean(_ value: String?) -> String? {
        guard let value, !value.contains(where: \.isNewline) else { return nil }
        let text = String(value.trimmingCharacters(in: .whitespaces).prefix(1024))
        return text.isEmpty ? nil : text
    }
}

public struct HostSecret: Codable {
    public let id: String
    public let token: String
    public init(id: String = UUID().uuidString, token: String) { self.id = id; self.token = token }
}

@MainActor
public final class HostController: ObservableObject {
    public let relay = SecureHostRelay()
    @Published public private(set) var sessions: [HostSession] = []
    @Published public private(set) var groups: [SessionGroup] = []
    @Published public private(set) var groupProfiles: [String: WorkspaceProfile] = [:]
    @Published public private(set) var customProfiles: [String: String] = [:]
    @Published public private(set) var groupStarts: [String: GroupStart] = [:]
    @Published public private(set) var agents: [ScheduledAgent] = []
    // The session each agent last opened, so a run that is still going is never started twice.
    private var agentSessions: [String: String] = [:]
    private(set) var agentsStarting: Set<String> = []
    let agentInbox: AgentInbox?
    @Published public internal(set) var bots: [Bot] = []
    // Bots waiting for a precheck or for their previous terminal to end.
    var botsStarting: Set<String> = []
    public let customizer: Customizer?
    private var lookSubscription: AnyCancellable?
    /// What Claude Code asked or told the person.
    public let decisions: DecisionCenter
    /// Puts questions and notices in front of the person on this Mac.
    public var alert: (([Decision]) -> Void)?
    /// Wakes phones whose app is closed.
    lazy var push: ([String], Bool) -> Void = { [weak self] in self?.relay.push(to: $0, sound: $1) }
    /// Asks the window to show the questions; it clears it.
    @Published public var showsDecisions = false
    /// A terminal Claude Code asked to bring to the front; the window clears it.
    @Published public var shown: String?
    /// The terminal in front of the person on this Mac; finished work there needs no mark.
    public var viewing: String? {
        didSet { if viewing != oldValue { sessions.first { $0.id == viewing }?.markSeen() } }
    }
    public static var defaultAgentFolder: URL { AgentInbox.defaultFolder }
    public var profiles: [WorkspaceProfile] {
        [.personal, .work] + customProfiles.keys.sorted().map { WorkspaceProfile(rawValue: $0) }
    }
    struct Organization: Codable {
        var version = 1
        var groups: [SessionGroup] = []
        var sessions: [String: Metadata] = [:]
        var groupProfiles: [String: WorkspaceProfile]?
        var customProfiles: [String: String]?
        var groupStarts: [String: GroupStart]?
        var agents: [ScheduledAgent]?
        var bots: [Bot]?
        /// When this was last changed, to pick the newer of preferences and the restore file.
        var saved: Date?
    }
    struct Metadata: Codable {
        var label: String?
        var groupID: String?
        var hidden: Bool
        var profile: WorkspaceProfile?
        var main: Bool?
        var bot: String?
    }
    private var organization = Organization()
    // Sessions the user closed. They leave the UI at once and finish exiting in the background.
    @Published public private(set) var removalRequested: Set<String> = []
    private var deletedGroupPositions: [String: Int] = [:]
    private var deletedGroupStarts: [String: GroupStart] = [:]
    @Published public private(set) var host: HostIdentity?
    @Published public private(set) var pairing: Pairing?
    @Published public private(set) var clients: [PairedClient] = []
    @Published public var error: String?
    @Published public private(set) var connectionStatus = L10n.text("Acceso remoto desconectado")
    @Published public private(set) var connecting = false
    @Published public private(set) var remoteAccessPaused: Bool
    public private(set) var accessRevision: UInt64 = 0
    public let access: RemoteAccess
    @Published public private(set) var connectedClients: Set<String> = []
    private struct ViewTransfer {
        let id: String
        let session: String
        var data: Data?
        var offset = 0
        var sequence: UInt64 = 0
    }
    private var views: [String: ViewTransfer] = [:]
    private let history: AccessHistory
    public var accessEvents: [AccessEvent] { history.events }
    private let historyDirectory: URL?
    private let restoreFile: URL?
    private var restoreQueue: [RestoreState.Session] = []
    // Saved terminals not reopened yet: over the session limit, or not reached. Kept for next launch.
    private var unrestored: [RestoreState.Session] = []
    private(set) var pendingStarts: [String: (directory: URL?, command: String?)] = [:]
    // Conversations being resumed, still saved until Claude Code reports them again (or a minute passes),
    // so a second restart right away does not lose them.
    private var resuming: [String: (session: ClaudeSession, ticks: Int)] = [:]
    private(set) var restoreTask: Task<Void, Never>?
    // Changes when AFK launches, so phones know a session id now names a new shell.
    private let hostEpoch = UUID().uuidString
    private var ticks = 0
    private var restoreSave: Task<Void, Never>?
    private var restoreFrozen = false
    private let restoreWrites = DispatchQueue(label: "afk.restore-state")
    private let preferences: UserDefaults
    private var restoredConnection = false
    private var recoveryServer: String?
    private var retryDelay: TimeInterval = 2
    private var nextConnectionAttempt: TimeInterval = 0
    private var base: URL?
    private var secret: HostSecret?
    private var timer: Timer?
    private let pairingUnlock = LocalDeviceUnlock()
    private let trustUnlock = LocalDeviceUnlock()
    private var pairingGeneration = UUID()
    private var lockObserver: NSObjectProtocol?
    private var statusSubscription: AnyCancellable?

    /// `restoreFile` records the open terminals so `restoreSessions()` can reopen them; nil keeps nothing.
    /// `agentFolder` is where Claude Code drops agent files; nil reads none.
    public init(preferences: UserDefaults = .standard, access: RemoteAccess? = nil, historyDirectory: URL? = nil, restoreFile: URL? = nil, agentFolder: URL? = nil, customizeFolder: URL? = nil) {
        self.historyDirectory = historyDirectory
        agentInbox = agentFolder.map(AgentInbox.init)
        decisions = DecisionCenter(folder: agentFolder?.appendingPathComponent("Decisions"))
        customizer = customizeFolder.map { Customizer(folder: $0, agentFolder: agentFolder) }
        self.restoreFile = restoreFile
        self.preferences = preferences
        let state = restoreFile.flatMap(RestoreState.load)
        let stored = preferences.data(forKey: "sessionOrganization").flatMap { try? JSONDecoder().decode(Organization.self, from: $0) }
        if let saved = RestoreState.newer(file: state?.organization, preferences: stored), saved.version == 1 {
            organization = saved; groups = saved.groups; groupProfiles = saved.groupProfiles ?? [:]
            customProfiles = saved.customProfiles ?? [:]; groupStarts = saved.groupStarts ?? [:]
            agents = saved.agents ?? []; bots = saved.bots ?? []
        }
        // Without a valid file nothing reopens: preferences cannot say which shells were open.
        restoreQueue = state?.sessions ?? []
        self.access = access ?? RemoteAccess(); history = AccessHistory(preferences: preferences)
        remoteAccessPaused = preferences.bool(forKey: "remoteAccessPaused")
        connectDecisions()
        relay.onPairingEnded = { [weak self] in self?.pairing = nil }
        lockObserver = DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.cancelPairing(); self?.trustUnlock.invalidate(); self?.accessRevision += 1
            }
        }
        relay.onMessage = { [weak self] in self?.receive($0) }
        relay.onDisconnect = { [weak self] in
            guard let self else { return }
            self.views.removeAll()
            for session in self.sessions where session.lease.owner != "local" { session.release(session.lease.owner) }
        }
        lookSubscription = customizer?.$look.dropFirst().removeDuplicates().sink { [weak self] _ in
            // The new value is stored right after this callback.
            Task { @MainActor in self?.publishSessions() }
        }
        statusSubscription = relay.$status.sink { [weak self] in self?.connectionStatus = $0 }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }
    deinit { if let lockObserver { DistributedNotificationCenter.default().removeObserver(lockObserver) } }
    public static let sessionLimitKey = "sessionLimit"
    public static let defaultSessionLimit = 24
    public static let sessionLimitRange = 1...64
    public var sessionLimit: Int {
        let stored = preferences.integer(forKey: Self.sessionLimitKey)
        return stored == 0 ? Self.defaultSessionLimit : min(max(stored, Self.sessionLimitRange.lowerBound), Self.sessionLimitRange.upperBound)
    }
    @discardableResult
    /// `local` is false for phone requests: their missing-folder notice goes to the phone, not to this Mac.
    public func create(name: String = "Shell", id: String = UUID().uuidString, profile: WorkspaceProfile = .personal, groupID: String? = nil, local: Bool = true,
                       directory: URL? = nil, deferStart: Bool = false, run: String? = nil, bot: String? = nil) -> HostSession? {
        guard profiles.contains(profile) else { return nil }
        let groupID = groups.contains(where: { $0.id == groupID }) ? groupID : nil
        if let existing = sessions.first(where: { $0.id == id }) { return existing }
        guard !atSessionLimit else { error = L10n.format("Has llegado al límite de %d sesiones. Puedes cambiarlo en Ajustes.", sessionLimit); return nil }
        let recording: TerminalHistory?
        do { recording = try historyDirectory.map { try TerminalHistory(root: $0, name: String(name.prefix(60))) } }
        catch { self.error = error.localizedDescription; return nil }
        let session = HostSession(id: id, name: String(name.prefix(60)), history: recording)
        session.profile = profile
        session.onEvent = { [weak self] in self?.forward($0) }
        session.botID = bot
        session.isViewed = { [weak self] in
            guard let self else { return false }
            return self.viewing == id || self.views.values.contains { $0.session == id }
        }
        // Lets whatever runs here, such as Claude Code, tell AFK which terminal it is in.
        session.environment = ["AFK_SESSION": id]
        if let agentInbox { 
            session.environment["AFK_GUIDE"] = agentInbox.folder.appendingPathComponent("README.md").path
            // Last, so it never hides a command of the person's own.
            session.environment["PATH"] = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin") + ":" + agentInbox.toolFolder.path
        }
        if let metadata = organization.sessions[id] {
            session.rename(metadata.label)
            session.groupID = groups.contains(where: { $0.id == metadata.groupID }) ? metadata.groupID : nil
            session.isHidden = metadata.hidden
            session.isMain = metadata.main == true && session.groupID != nil
            session.botID = metadata.bot.flatMap { id in bots.contains { $0.id == id } ? id : nil }
            session.profile = session.groupID.map { self.profile(forGroup: $0) } ?? metadata.profile ?? .personal
        } else if let groupID {
            session.groupID = groupID; session.profile = self.profile(forGroup: groupID)
        }
        session.onState = { [weak self, weak session] in
            guard let self, let session else { return }
            if !session.running && self.removalRequested.contains(session.id) { self.removeEnded(id: session.id) }
            else { self.objectWillChange.send(); self.persistOrganization(); self.publishSessions() }
        }
        // Start from where the session finally landed, so placement and start never diverge.
        let start = session.groupID.flatMap { groupStarts[$0] }
        // A reopened session's own folder wins over its group's.
        let directory = directory ?? startDirectory(start)
        // A command meant for a folder that is gone would run somewhere else: open a plain shell.
        let command = start?.directory != nil && startDirectory(start) == nil ? nil : run ?? start?.command
        if local, directory == nil, let path = start?.directory { error = L10n.format("La carpeta %@ no existe. La terminal se abrió en tu carpeta personal.", path) }
        sessions.append(session); persistOrganization()
        if deferStart { pendingStarts[id] = (directory, command) } else { session.start(directory: directory, command: command) }
        publishSessions(); return session
    }
    public static var defaultRestoreFile: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AFK/Restore.json")
    }
    public static let reopenAtLaunchKey = "reopenSessionsAtLaunch"
    public var reopensAtLaunch: Bool { preferences.object(forKey: Self.reopenAtLaunchKey) as? Bool ?? true }
    /// Reopens, once per launch, the terminals that were open when AFK last ran, each in its last
    /// folder. Rows appear at once; each shell starts once the end of its recording is drawn above it,
    /// or after two seconds. Their processes are gone: only a group's own start command runs again.
    @discardableResult public func restoreSessions() -> Int {
        let queue = restoreQueue; restoreQueue = []
        guard reopensAtLaunch, sessions.isEmpty else { return 0 }
        var seen = Set<String>()
        unrestored = queue.filter { UUID(uuidString: $0.id) != nil && seen.insert($0.id).inserted }
        let total = unrestored.count
        var limited = false
        for item in unrestored {
            guard !atSessionLimit else { limited = true; break }
            let metadata = organization.sessions[item.id]
            let groupID = metadata?.groupID.flatMap { id in groups.contains { $0.id == id } ? id : nil }
            let start = groupID.flatMap { groupStarts[$0] }
            // A Claude Code conversation resumes in its own folder instead of running the group's command.
            let bot = metadata?.bot.flatMap { id in bots.first { $0.id == id } }
            // Two terminals must never hold one bot's conversation.
            if let bot, botSession(bot.id) != nil { unrestored.removeAll { $0.id == item.id }; continue }
            let claude = bot != nil ? nil : item.claude?.valid.flatMap { RestoreState.directory(saved: $0.directory, groupFolder: nil) != nil ? $0 : nil }
            let directory = bot.map { startDirectory(GroupStart(directory: $0.directory))?.path } ?? claude?.directory ?? RestoreState.directory(saved: item.directory, groupFolder: start?.directory, hasCommand: start?.command != nil)
            let profile = metadata?.profile.flatMap { profiles.contains($0) ? $0 : nil } ?? .personal
            // On another failure create shows why; the terminal stays saved for the next launch.
            guard create(id: item.id, profile: profile, groupID: groupID, directory: directory.map { URL(fileURLWithPath: $0) }, deferStart: true) != nil else { continue }
            if let claude { pendingStarts[item.id]?.command = claude.resumeCommand; resuming[item.id] = (claude, 0) }
            // A bot picks up its own conversation, whatever its terminal was last doing, but never in another folder.
            if let bot { pendingStarts[item.id]?.command = bot.directory == nil || startDirectory(GroupStart(directory: bot.directory)) != nil ? bot.command() : nil }
            unrestored.removeAll { $0.id == item.id }
        }
        if limited {
            error = L10n.format("AFK reabrió %d de %d terminales por el límite de sesiones. Súbelo en Ajustes y vuelve a abrir AFK para reabrir las demás.", sessions.count, total)
        }
        let ids = sessions.map(\.id), root = historyDirectory
        let fresh = Set(sessions.compactMap { $0.feed.history?.entry.id })
        // A crash while drawing earlier output must not repeat at every launch: skip it once.
        let marker = restoreFile?.appendingPathExtension("restoring")
        guard let root, !ids.isEmpty, marker.map({ !FileManager.default.fileExists(atPath: $0.path) }) ?? true else {
            if let marker { try? FileManager.default.removeItem(at: marker) }
            startRestored(); return ids.count
        }
        if let marker { _ = FileManager.default.createFile(atPath: marker.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2)); self?.startRestored()
        }
        restoreTask = Task.detached(priority: .userInitiated) { [weak self] in
            var recordings: [String: URL] = [:]
            for entry in (try? TerminalHistory.entries(root: root)) ?? [] {
                // The newest recording of each session from before this launch.
                if let id = entry.sessionID, ids.contains(id), !fresh.contains(entry.id), recordings[id] == nil { recordings[id] = entry.directory }
            }
            await withTaskGroup(of: Void.self) { group in
                for (id, directory) in recordings {
                    group.addTask {
                        let tail = TerminalScreen.previousOutput(directory)
                        await self?.startRestored(id: id, previous: tail)
                    }
                }
            }
            await self?.startRestored()
            if let marker { try? FileManager.default.removeItem(at: marker) }
        }
        return ids.count
    }
    private var restoredMarker: String {
        "\u{1b}[2m" + L10n.text("Reabierta por AFK · los procesos anteriores terminaron") + "\u{1b}[0m\r\n\r\n"
    }
    /// Starts a reopened shell under its earlier output; later calls for the same id do nothing.
    private func startRestored(id: String, previous: String? = nil) {
        guard let start = pendingStarts.removeValue(forKey: id), let session = sessions.first(where: { $0.id == id }) else { return }
        session.showPrevious(Data(((previous ?? "") + restoredMarker).utf8))
        session.start(directory: start.directory, command: start.command)
    }
    private func startRestored() { for id in sessions.map(\.id) where pendingStarts[id] != nil { startRestored(id: id) } }
    /// A reopened shell closed before it started simply ends.
    private func cancelStart(id: String) {
        if pendingStarts.removeValue(forKey: id) != nil { sessions.first(where: { $0.id == id })?.cancelStart() }
    }
    /// Saves what reopens next launch, then stops updating it while the shells are closed for quitting.
    /// Preferences stay as saved too, so closing the shells cannot make them look newer than the file.
    public func prepareToQuit() { saveRestoreState(wait: true); restoreFrozen = true; pendingStarts.keys.forEach(cancelStart); clearRestoring() }
    public func quitCancelled() { restoreFrozen = false; persistOrganization() }
    /// A quit before the earlier output is drawn is not a crash.
    private func clearRestoring() { if let restoreFile { try? FileManager.default.removeItem(at: restoreFile.appendingPathExtension("restoring")) } }
    private func scheduleRestoreSave() {
        guard restoreFile != nil, !restoreFrozen, restoreSave == nil else { return }
        restoreSave = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.restoreSave = nil; self?.saveRestoreState()
        }
    }
    func saveRestoreState(wait: Bool = false) {
        restoreSave?.cancel(); restoreSave = nil
        guard let restoreFile, !restoreFrozen else { return }
        // Ended and closing sessions stay closed.
        let open = sessions.filter { $0.running && !$0.closing && !removalRequested.contains($0.id) }
        let state = RestoreState(organization: organization, sessions: Array((open.map {
            RestoreState.Session(id: $0.id, directory: $0.lastDirectory ?? pendingStarts[$0.id]?.directory?.path,
                                 claude: $0.claudeSession ?? resuming[$0.id]?.session)
        } + unrestored).prefix(Self.sessionLimitRange.upperBound)))
        guard let data = try? JSONEncoder().encode(state) else { return }
        // Best effort: preferences still keep the organization if this write fails.
        // A stale file would reopen the wrong terminals; without one, nothing reopens.
        let write: @Sendable () -> Void = {
            do { try RestoreState.write(data, to: restoreFile) } catch { try? FileManager.default.removeItem(at: restoreFile) }
        }
        if wait { restoreWrites.sync(execute: write) } else { restoreWrites.async(execute: write) }
    }
    var atSessionLimit: Bool { sessions.filter({ $0.running && !removalRequested.contains($0.id) }).count >= sessionLimit }
    /// The group's start folder when it exists; nil means home.
    /// A bot opened again, or deleted, no longer needs the terminal left over from an earlier launch.
    func forgetUnrestored(bot id: String) { unrestored.removeAll { organization.sessions[$0.id]?.bot == id } }
    func startDirectory(_ start: GroupStart?) -> URL? {
        guard let path = start?.directory else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue ? url : nil
    }
    private func persistOrganization() {
        for session in sessions {
            do { try session.feed.history?.updateMetadata(name: session.name, context: session.context,
                group: groups.first(where: { $0.id == session.groupID }), sessionID: session.id) }
            catch { self.error = error.localizedDescription }
        }
        guard !restoreFrozen else { return }
        organization.groups = groups
        organization.groupProfiles = groupProfiles
        organization.customProfiles = customProfiles
        organization.groupStarts = groupStarts
        organization.agents = agents
        organization.bots = bots
        let previous = organization.sessions
        organization.sessions = Dictionary(uniqueKeysWithValues: sessions.map {
            ($0.id, Metadata(label: $0.userLabel, groupID: $0.groupID, hidden: $0.isHidden, profile: $0.profile, main: $0.isMain ? true : nil, bot: $0.botID))
        })
        for item in unrestored where organization.sessions[item.id] == nil { organization.sessions[item.id] = previous[item.id] }
        organization.saved = Date()
        if let data = try? JSONEncoder().encode(organization) { preferences.set(data, forKey: "sessionOrganization") }
        scheduleRestoreSave()
    }
    func organizationChanged() { persistOrganization(); publishSessions() }
    public func profileName(_ profile: WorkspaceProfile) -> String {
        customProfiles[profile.rawValue] ?? L10n.text(profile == .work ? "Trabajo" : "Personal")
    }
    @discardableResult public func createProfile(name: String) -> WorkspaceProfile? {
        guard let name = SessionMetadata.clean(name), customProfiles.count < 62,
              !profiles.contains(where: { profileName($0).localizedCaseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        let profile = WorkspaceProfile(rawValue: UUID().uuidString)
        customProfiles[profile.rawValue] = name
        organizationChanged()
        return profile
    }
    @discardableResult public func dropSessions(_ ids: [String], groupID: String?, profile: WorkspaceProfile) -> Bool {
        guard !ids.isEmpty, profiles.contains(profile),
              groupID == nil || groups.contains(where: { $0.id == groupID && self.profile(forGroup: $0.id) == profile }),
              ids.allSatisfy({ id in sessions.contains { $0.id == id && $0.profile == profile && !$0.closing } }) else { return false }
        for session in sessions where ids.contains(session.id) && session.botID == nil { place(session, groupID: groupID) }
        organizationChanged()
        return true
    }
    public func renameSession(id: String, label: String?) { sessions.first(where: { $0.id == id })?.rename(label) }
    public func setHidden(id: String, hidden: Bool) {
        sessions.first(where: { $0.id == id })?.isHidden = hidden; organizationChanged()
    }
    private func place(_ session: HostSession, groupID: String?) {
        if session.groupID != groupID { session.isMain = false }
        session.groupID = groupID
    }
    /// Marks the group's one main session. It changes how the session is listed, nothing else.
    public func setMain(id: String, main: Bool) {
        guard let session = sessions.first(where: { $0.id == id }), let groupID = session.groupID, session.botID == nil else { return }
        if main { for other in sessions where other.groupID == groupID { other.isMain = false } }
        session.isMain = main; organizationChanged()
    }
    /// Opens the group's main session with the group's own command, or Claude Code when it has none.
    @discardableResult public func createMain(groupID: String) -> HostSession? {
        guard groups.contains(where: { $0.id == groupID }),
              let session = create(profile: profile(forGroup: groupID), groupID: groupID, run: groupStarts[groupID]?.command ?? "claude") else { return nil }
        setMain(id: session.id, main: true); return session
    }
    public func moveSession(id: String, groupID: String?) {
        guard groupID == nil || groups.contains(where: { $0.id == groupID }),
              let session = sessions.first(where: { $0.id == id }), session.botID == nil else { return }
        place(session, groupID: groupID)
        if let groupID { session.profile = profile(forGroup: groupID) }
        organizationChanged()
    }
    public func profile(forGroup id: String) -> WorkspaceProfile { groupProfiles[id] ?? .personal }
    public func moveSession(id: String, profile: WorkspaceProfile) {
        guard profiles.contains(profile), let session = sessions.first(where: { $0.id == id }), session.botID == nil else { return }
        session.profile = profile
        if let groupID = session.groupID, self.profile(forGroup: groupID) != profile { place(session, groupID: nil) }
        organizationChanged()
    }
    public func moveGroup(id: String, profile: WorkspaceProfile) {
        guard profiles.contains(profile), groups.contains(where: { $0.id == id }) else { return }
        groupProfiles[id] = profile
        for session in sessions where session.groupID == id { session.profile = profile }
        organizationChanged()
    }
    @discardableResult public func createGroup(name: String, symbol: String = "folder", color: String = "blue", emoji: String? = nil, profile: WorkspaceProfile = .personal, start: GroupStart = GroupStart()) -> SessionGroup? {
        guard profiles.contains(profile), let name = SessionMetadata.clean(name), groups.count < 64 else { return nil }
        let group = SessionGroup(name: name, symbol: SessionGroup.isSymbol(symbol) ? symbol : "folder",
                                 color: SessionGroup.isColor(color) ? color : "blue", emoji: emoji)
        groups.append(group); groupProfiles[group.id] = profile
        if start != GroupStart() { groupStarts[group.id] = start }
        // The next new group starts from the same folder and command.
        if let data = try? JSONEncoder().encode(start) { preferences.set(data, forKey: Self.lastGroupStartKey) }
        organizationChanged(); return group
    }
    static let lastGroupStartKey = "lastGroupStart"
    public var lastGroupStart: GroupStart {
        preferences.data(forKey: Self.lastGroupStartKey).flatMap { try? JSONDecoder().decode(GroupStart.self, from: $0) } ?? GroupStart()
    }
    public func setGroupStart(id: String, start: GroupStart) {
        guard groups.contains(where: { $0.id == id }) else { return }
        groupStarts[id] = start == GroupStart() ? nil : start
        organizationChanged()
    }
    public func updateGroup(_ group: SessionGroup) {
        guard let index = groups.firstIndex(where: { $0.id == group.id }), let name = SessionMetadata.clean(group.name) else { return }
        groups[index] = SessionGroup(id: group.id, name: name, symbol: SessionGroup.isSymbol(group.symbol) ? group.symbol : "folder",
                                    color: SessionGroup.isColor(group.color) ? group.color : "blue", emoji: group.emoji)
        organizationChanged()
    }
    public func deleteGroup(id: String) {
        if let index = groups.firstIndex(where: { $0.id == id }) { deletedGroupPositions[id] = index }
        groups.removeAll { $0.id == id }
        groupProfiles.removeValue(forKey: id)
        deletedGroupStarts[id] = groupStarts.removeValue(forKey: id)
        for session in sessions where session.groupID == id { place(session, groupID: nil) }
        organizationChanged()
    }
    public func restoreGroup(_ group: SessionGroup, sessionIDs: [String], profile: WorkspaceProfile = .personal) {
        guard !groups.contains(where: { $0.id == group.id }), groups.count < 64 else { return }
        let index = min(groups.count, deletedGroupPositions.removeValue(forKey: group.id) ?? groups.count)
        groups.insert(group, at: index)
        groupProfiles[group.id] = profile
        if let start = deletedGroupStarts.removeValue(forKey: group.id) { groupStarts[group.id] = start }
        for session in sessions where session.profile == profile && session.groupID == nil && sessionIDs.contains(session.id) { session.groupID = group.id }
        organizationChanged()
    }
    public func reorderGroup(id: String, offset: Int) {
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        let peers = groups.indices.filter { profile(forGroup: groups[$0].id) == profile(forGroup: id) }
        guard let position = peers.firstIndex(of: index) else { return }
        let destination = peers[max(0, min(peers.count - 1, position + offset))]
        groups.swapAt(index, destination); organizationChanged()
    }
    public func reorderSession(id: String, offset: Int) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        let peers = sessions.indices.filter { sessions[$0].profile == sessions[index].profile && sessions[$0].groupID == sessions[index].groupID && sessions[$0].isHidden == sessions[index].isHidden }
        guard let position = peers.firstIndex(of: index) else { return }
        let destination = peers[max(0, min(peers.count - 1, position + offset))]
        sessions.swapAt(index, destination); organizationChanged()
    }
    /// Moves it to a place among its neighbors, counting from 1.
    func moveSession(id: String, position: Int) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        // Only what the sidebar lists there, in its order: the main session is always first.
        let slots = sessions.indices.filter {
            let peer = sessions[$0]
            return peer.id == id || (peer.profile == session.profile && peer.groupID == session.groupID && peer.isHidden == session.isHidden
                && peer.running && peer.botID == nil && !removalRequested.contains(peer.id))
        }
        let others = slots.map { sessions[$0] }.filter { $0.id != id }
        var peers = others.filter(\.isMain) + others.filter { !$0.isMain }
        peers.insert(session, at: min(peers.count, max(1, position) - 1))
        for (slot, peer) in zip(slots, peers) { sessions[slot] = peer }
        organizationChanged()
    }
    func moveGroup(id: String, position: Int) {
        guard let group = groups.first(where: { $0.id == id }) else { return }
        let slots = groups.indices.filter { profile(forGroup: groups[$0].id) == profile(forGroup: id) }
        var peers = slots.map { groups[$0] }.filter { $0.id != id }
        peers.insert(group, at: min(peers.count, max(1, position) - 1))
        for (slot, peer) in zip(slots, peers) { groups[slot] = peer }
        organizationChanged()
    }
    public func closeAndRemove(id: String) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        removalRequested.insert(id); cancelStart(id: id); saveRestoreState()
        guard session.running else { removeEnded(id: id); return }
        // The session may already be closing, so publish here instead of relying on terminate().
        publishSessions(); session.terminate()
        // Nobody sees the session any more, so a job that ignores SIGHUP must not keep it alive.
        Task { [weak self, weak session] in
            try? await Task.sleep(for: self?.closeGracePeriod ?? .zero)
            guard let self, let session, session.running, self.removalRequested.contains(id) else { return }
            self.forceClose(id: id)
        }
    }
    // Long enough for an editor or an agent CLI to save its state after SIGHUP.
    var closeGracePeriod = Duration.seconds(10)
    var killGracePeriod = Duration.seconds(2)
    public func forceClose(id: String) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        removalRequested.insert(id); cancelStart(id: id); saveRestoreState(); publishSessions(); session.forceClose()
        // A process that survives SIGKILL (another user's, or stuck in the kernel) comes back
        // as «Closing…», so it stays visible and can be forced again.
        Task { [weak self, weak session] in
            try? await Task.sleep(for: self?.killGracePeriod ?? .zero)
            guard let self, let session, session.running, self.removalRequested.remove(id) != nil else { return }
            self.publishSessions()
        }
    }
    public func removeEnded(id: String) {
        guard let session = sessions.first(where: { $0.id == id }), !session.running else { return }
        session.flushOutput(); session.feed.synchronizeHistory(); persistOrganization()
        views = views.filter { $0.value.session != id }; access.remove(session: id)
        // A bot outlives its terminal and still gets its answer.
        decisions.withdraw { $0.botID == nil && $0.sessionID == id }
        session.onState = nil; session.onEvent = nil
        sessions.removeAll { $0.id == id }; removalRequested.remove(id); organizationChanged()
    }
    public func restoreConnection(server: String) async {
        guard !restoredConnection else { return }
        restoredConnection = true
        // No server is configured until the owner enters one.
        guard !remoteAccessPaused, !server.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        await connect(server: server)
    }
    // Only resume(server:) turns remote access back on, so pairing, retries and the
    // iPhone cannot reopen it after it was switched off on this Mac.
    public func connect(server: String, credentials: HostSecret? = nil, automatic: Bool = false) async {
        guard !connecting, !remoteAccessPaused else { return }
        connecting = true; recoveryServer = server
        defer {
            connecting = false
            nextConnectionAttempt = ProcessInfo.processInfo.systemUptime + retryDelay
            retryDelay = min(30, retryDelay * 2)
        }
        do {
            let url = try ServerAddress.parse(server)
            let saved: HostSecret? = try credentials ?? (base == url ? secret : nil) ?? SecretStore.read("host:\(url.absoluteString)")
            let identity = try saved ?? HostSecret(token: SecretStore.randomToken())
            if credentials == nil && saved == nil { try SecretStore.write(identity, account: "host:\(url.absoluteString)") }
            if base != nil && (base != url || secret?.id != identity.id) {
                // Changing server cuts every device off, but remote access stays on.
                stopRemoteAccess(); remoteAccessPaused = false; preferences.set(false, forKey: "remoteAccessPaused")
            }
            let h = try await relay.connect(url, id: identity.id, token: identity.token, name: Host.current().localizedName ?? "Mac")
            base = url; secret = identity; host = h; error = nil; restoreTrustedAccess()
        } catch { if !automatic { self.error = error.localizedDescription } }
    }
    public func cancelPairing() {
        pairingGeneration = UUID(); pairingUnlock.invalidate(); pairing = nil
        do { try relay.cancelInvitation() } catch { self.error = error.localizedDescription }
    }
    public func beginPairing(server: String) async {
        cancelPairing()
        guard !remoteAccessPaused else { error = L10n.text("Activa el acceso remoto en Conexión."); return }
        let generation = pairingGeneration
        if !relay.connected { await connect(server: server) }
        guard generation == pairingGeneration, !Task.isCancelled, error == nil else { return }
        do {
            try await pairingUnlock.require()
            guard generation == pairingGeneration, !Task.isCancelled else { return }
            await makePairing()
        } catch { self.error = error.localizedDescription }
    }
    public func approvePairing(_ id: UUID) async {
        error = nil
        do {
            try await pairingUnlock.require()
            try relay.approvePairing(id)
            clients = relay.clients; restoreTrustedAccess()
        } catch { self.error = error.localizedDescription }
    }
    public func makePairing() async {
        guard base != nil, secret != nil else { error = L10n.text("Conecta el Mac al relay primero."); return }
        let current = pairingGeneration
        do {
            let invitation = try await relay.invitation()
            pairing = invitation
        } catch { if pairingGeneration == current { self.error = error.localizedDescription } }
    }
    public func refreshClients(server: String? = nil) async {
        do {
            if let server, !relay.connected {
                let url = try ServerAddress.parse(server)
                if let identity: HostSecret = try SecretStore.read("host:\(url.absoluteString)") {
                    try relay.restoreTrust(url, id: identity.id, token: identity.token)
                }
            }
            clients = relay.clients; restoreTrustedAccess()
        } catch { self.error = error.localizedDescription }
    }
    public func revoke(_ id: String) async {
        accessRevision += 1
        access.remove(client: id); releaseControl(id); record(.revoked, client: id); publishSessions()
        do { try await relay.revoke(id); await refreshClients() }
        catch {
            clients = relay.clients; self.error = error.localizedDescription
            if !relay.connected { remoteAccessPaused = true; preferences.set(true, forKey: "remoteAccessPaused") }
        }
    }
    public func pause() {
        trustUnlock.invalidate()
        cancelPairing()
        accessRevision += 1
        remoteAccessPaused = true; preferences.set(true, forKey: "remoteAccessPaused")
        access.removeAll(); relay.disconnect(); pairing = nil
        do { try relay.clearFullAccess() } catch { self.error = error.localizedDescription }
        do { try relay.cancelInvitation() } catch { self.error = error.localizedDescription }
        record(.stopped)
    }
    public func resume(server: String) async {
        remoteAccessPaused = false; preferences.set(false, forKey: "remoteAccessPaused")
        await connect(server: server)
    }
    public func disconnect() { recoveryServer = nil; relay.disconnect() }
    public func shutdown() { restoreFrozen = true; restoreSave?.cancel(); restoreSave = nil; pendingStarts.keys.forEach(cancelStart); clearRestoring(); recoveryServer = nil; trustUnlock.invalidate(); accessRevision += 1; relay.disconnect(); sessions.forEach { $0.forceClose() }; timer?.invalidate() }
    public func stopRemoteAccess() { pause() }
    public func revokeAllDevices() {
        pause()
        do { try relay.revokeAll(); clients = relay.clients; record(.revoked) }
        catch { self.error = error.localizedDescription }
    }
    public var hardwareIdentity: Bool { relay.trust?.state.identity.isHardwareBacked == true }
    public func supportsTrustedAccess(_ client: String) -> Bool {
        hardwareIdentity && relay.trust?.state.peers.first(where: { $0.id == client })?.biometricIdentity == true
    }
    private func restoreTrustedAccess() {
        let peers = relay.trust?.state.peers ?? []
        access.setTrustedClients(Set(peers.filter { $0.fullAccess == true && $0.biometricIdentity == true && hardwareIdentity }.map(\.id)))
    }
    public func setTrustedAccess(_ client: String, enabled: Bool) async {
        let revision = accessRevision
        do {
            if enabled { try await trustUnlock.require() }
            guard accessRevision == revision else { return }
            try relay.setFullAccess(client, enabled: enabled)
            accessRevision += 1
            access.remove(client: client)
            if !enabled { releaseControl(client) }
            restoreTrustedAccess()
            record(enabled ? .shared : .permissionsRemoved, client: client); publishSessions(); publishRecentDecisions(to: client)
        } catch { self.error = error.localizedDescription }
    }
    public func upgradeIdentity(server: String) async {
        let revision = accessRevision
        do {
            try await trustUnlock.require()
            guard accessRevision == revision else { return }
            accessRevision += 1; access.removeAll()
            try relay.upgradeIdentity()
            clients = relay.clients
            await connect(server: server)
        } catch { self.error = error.localizedDescription }
    }
    public func setAccess(client: String, session: String, level: SessionAccess, duration: TimeInterval = 3600, allowClose: Bool = false) {
        guard relay.clients.contains(where: { $0.id == client }), sessions.contains(where: { $0.id == session }) else { return }
        access.set(client: client, session: session, level: level, duration: duration, allowClose: allowClose)
        if level != .control { sessions.first(where: { $0.id == session })?.release(client) }
        record(level == .none ? .permissionsRemoved : .shared, client: client, session: session)
        publishSessions(to: client)
    }
    public func setCreation(client: String, duration: TimeInterval?) {
        guard relay.clients.contains(where: { $0.id == client }) else { return }
        access.setCreation(client: client, duration: duration)
        record(duration == nil ? .permissionsRemoved : .creationGranted, client: client)
        publishSessions(to: client)
    }
    private func record(_ kind: AccessEvent.Kind, client: String? = nil, session: String? = nil) {
        history.record(kind, client: client, session: session); objectWillChange.send()
    }
    private func releaseControl(_ client: String) { sessions.forEach { $0.release(client) } }
    public func checkConnection(force: Bool = false) {
        guard !remoteAccessPaused, let server = recoveryServer else { return }
        let now = ProcessInfo.processInfo.systemUptime
        relay.checkConnection(now: now, force: force)
        if relay.connected { retryDelay = 2; nextConnectionAttempt = 0; return }
        guard !connecting, !relay.isConnecting, force || now >= nextConnectionAttempt else { return }
        nextConnectionAttempt = now + retryDelay
        Task { [weak self] in
            guard let self, !self.remoteAccessPaused, self.recoveryServer == server else { return }
            await self.connect(server: server, automatic: true)
        }
    }
    func tick() {
        checkConnection()
        do { try relay.expireInvitationIfNeeded() } catch { self.error = error.localizedDescription }
        let expired = access.expire()
        for (client, session) in expired { record(.expired, client: client, session: session) }
        var moved = false
        ticks += 1
        for session in sessions {
            if ticks % 3 == 0 { session.feed.history?.synchronizeInBackground() }
            if session.running && session.refreshDirectory() { moved = true }
            if ticks % 3 == 0 && session.running && session.refreshClaudeSession() { moved = true }
            if session.running { session.refreshJob() }
            if let item = resuming[session.id] {
                if session.claudeSession != nil || item.ticks >= 60 || !session.running { resuming.removeValue(forKey: session.id); moved = true }
                else { resuming[session.id]?.ticks += 1 }
            }
            let owner = session.lease.owner
            if owner != "local" && !owner.isEmpty && access.level(client: owner, session: session.id) != .control { session.release(owner) }
            session.expireControl()
        }
        if !expired.isEmpty { publishSessions() }
        if moved { scheduleRestoreSave() }
        customizer?.refresh()
        if ticks % 5 == 0 || agentInbox?.pending().isEmpty == false { readAgentInbox() }
        if ticks % 15 == 0 { runDueAgents(); runDueBots() }
        decisions.tick(); deliverAnswers()
        if ticks % 3600 == 1 { decisions.removeOldAnswers() }
    }
    // MARK: Scheduled agents

    /// Adds or replaces an agent. False when it cannot run as given or its group is gone.
    @discardableResult public func saveAgent(_ agent: ScheduledAgent) -> Bool {
        guard var agent = agent.cleaned, groups.contains(where: { $0.id == agent.groupID }) else { return false }
        if let index = agents.firstIndex(where: { $0.id == agent.id }) {
            // Editing never makes a past time run at once.
            agent.lastRun = agents[index].lastRun; agent.lastResult = agents[index].lastResult
            if agent.time != agents[index].time || agent.weekdays != agents[index].weekdays { agent.lastRun = Date() }
            agents[index] = agent
        } else {
            guard agents.count < 32 else { return false }
            agents.append(agent)
        }
        organizationChanged(); return true
    }
    public func deleteAgent(id: String) { agents.removeAll { $0.id == id }; agentSessions.removeValue(forKey: id); organizationChanged() }
    /// The session the agent opened last, while it is still open.
    public func agentSession(_ id: String) -> HostSession? {
        agentSessions[id].flatMap { session in sessions.first { $0.id == session && $0.running && !removalRequested.contains($0.id) } }
    }
    /// Runs the agent now, outside its schedule; its next scheduled time is unchanged.
    public func runAgent(id: String) { launchAgent(id: id, at: Date()) }
    func runDueAgents(now: Date = Date()) {
        for agent in agents { if let slot = agent.due(now: now) { launchAgent(id: agent.id, at: slot) } }
    }
    private func finishAgent(_ id: String, _ result: ScheduledAgent.RunResult, at time: Date? = nil) {
        guard let index = agents.firstIndex(where: { $0.id == id }) else { return }
        if let time { agents[index].lastRun = max(agents[index].lastRun ?? .distantPast, time) }
        agents[index].lastResult = result; organizationChanged()
    }
    private func launchAgent(id: String, at slot: Date) {
        guard let agent = agents.first(where: { $0.id == id }), !agentsStarting.contains(id) else { return }
        // A slot counts as run once tried, so a failure never retries every few seconds.
        // The last run's conversation may stay open for you to read; only one still working blocks a new run.
        guard agentSession(id).map({ !$0.busy && $0.startCommand == nil }) ?? true else { finishAgent(id, .stillRunning, at: slot); return }
        guard groups.contains(where: { $0.id == agent.groupID }), !atSessionLimit else { finishAgent(id, .failed, at: slot); return }
        finishAgent(id, agent.lastResult ?? .started, at: slot)
        guard let precheck = agent.precheck else { openAgentSession(agent); return }
        agentsStarting.insert(id)
        let directory = startDirectory(groupStarts[agent.groupID]) ?? FileManager.default.homeDirectoryForCurrentUser
        Task { [weak self] in
            let passed = await Self.runPrecheck(precheck, directory: directory)
            guard let self else { return }
            self.agentsStarting.remove(id)
            guard let agent = self.agents.first(where: { $0.id == id }) else { return }
            if passed { self.openAgentSession(agent) } else { self.finishAgent(id, .nothingToDo) }
        }
    }
    private func openAgentSession(_ agent: ScheduledAgent) {
        let conversation = UUID().uuidString.lowercased()
        let directory = startDirectory(groupStarts[agent.groupID])
        guard let session = create(name: agent.name, profile: profile(forGroup: agent.groupID), groupID: agent.groupID,
                                   directory: directory, run: agent.command(session: conversation)) else { finishAgent(agent.id, .failed); return }
        agentSessions[agent.id] = session.id
        finishAgent(agent.id, .started)
    }
    /// Adds what Claude Code left in the agent folder and refreshes its README.
    func readAgentInbox() {
        guard let inbox = agentInbox else { return }
        var answers: [(file: URL, problems: [String])] = []
        for file in inbox.pending() {
            if let call = inbox.call(file) { answers.append((file, receive(call, file: file).map { [$0.rawValue] } ?? [])); continue }
            let items = inbox.read(file) ?? [nil]
            var problems: [String] = []
            for (index, item) in items.enumerated() {
                let problem: String?
                if let item { problem = inbox.isLimited(file) && needsPermission(item) ? AgentInbox.Rejection.needsRun.rawValue : apply(item) }
                else { problem = AgentInbox.Rejection.unreadable.rawValue }
                if let problem { problems.append(items.count == 1 ? problem : "Item \(index + 1): \(problem)") }
            }
            answers.append((file, problems))
        }
        inbox.writeTool()
        inbox.writeReadme(AgentInbox.readme(folder: inbox.folder, groups: groups, agents: agents, customizeFolder: customizer?.folder))
        inbox.writeState(workspaceState())
        // Answered last, so whoever waits for it reads the new state.
        for answer in answers { if answer.problems.isEmpty { inbox.accept(answer.file) } else { inbox.reject(answer.file, answer.problems) } }
    }
    /// Opens Claude Code in a group to help write an agent into the agent folder. Nil without that folder.
    @discardableResult public func draftAgent(groupID: String?, description: String?, local: Bool = true) -> HostSession? {
        guard let inbox = agentInbox else { return nil }
        readAgentInbox()
        let groupID = groups.contains(where: { $0.id == groupID }) ? groupID : nil
        let wish = description.map { $0.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : String($0.prefix(1000)) }
        let command = "claude " + ScheduledAgent.quoted(AgentInbox.draftPrompt(folder: inbox.folder, description: wish))
        return create(name: L10n.text("Nuevo agente"), profile: groupID.map(profile(forGroup:)) ?? .personal, groupID: groupID, local: local,
                      directory: groupID.flatMap { startDirectory(groupStarts[$0]) }, run: command)
    }
    /// Exit 0 within the timeout passes. Its output is discarded: AFK never keeps terminal contents.
    nonisolated static func runPrecheck(_ command: String, directory: URL, adding extra: [String: String] = [:]) async -> Bool {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
            process.arguments = ["-lc", command]
            process.currentDirectoryURL = directory
            process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AFK_") && $0.key != "DATABASE_URL" }.merging(extra) { $1 }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            process.terminationHandler = { continuation.resume(returning: $0.terminationReason == .exit && $0.terminationStatus == 0) }
            do { try process.run() } catch { continuation.resume(returning: false); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + ScheduledAgent.precheckTimeout) { if process.isRunning { process.terminate() } }
        }
    }
    func visibleSessions(for client: String) -> [SessionInfo] {
        let order = Dictionary(uniqueKeysWithValues: groups.enumerated().map { ($0.element.id, $0.offset) })
        func rank(_ session: HostSession) -> (Int, Int) { (session.groupID.flatMap { order[$0] } ?? groups.count, session.isMain ? 0 : 1) }
        return sessions.sorted { rank($0) < rank($1) }.compactMap { session in
            guard !removalRequested.contains(session.id), access.level(client: client, session: session.id) != .none else { return nil }
            var info = session.info
            info.group = groups.first(where: { $0.id == session.groupID })
            info.profile = session.profile.rawValue
            info.canRemove = access.canClose(client: client, session: session.id)
            info.canControl = access.level(client: client, session: session.id) == .control
            info.canTerminate = access.canClose(client: client, session: session.id)
            info.controlExpiresAt = access.controlUntil(client: client, session: session.id)
            return info
        }
    }
    /// Trusted devices see every profile and group, empty ones included. Everyone else, temporary
    /// creators too, only sees the profiles and groups their authorized sessions already reveal,
    /// plus Personal for creators since they can always create there.
    func visibleProfiles(for client: String, sessions visible: [SessionInfo]) -> [ProfileInfo] {
        let trusted = access.isTrusted(client), creator = access.canCreate(client: client)
        return profiles.compactMap { profile in
            guard trusted || (creator && profile == .personal) || visible.contains(where: { $0.profile == profile.rawValue }) else { return nil }
            let shown = groups.filter { group in
                self.profile(forGroup: group.id) == profile && (trusted || visible.contains { $0.group?.id == group.id })
            }
            return ProfileInfo(id: profile.rawValue, name: profileName(profile), groups: shown)
        }
    }
    func sessionsMessage(for client: String) -> Message {
        var m = Message("sessions"); m.sessions = visibleSessions(for: client); m.clientID = client; m.hostEpoch = hostEpoch
        m.canCreate = access.canCreate(client: client)
        // Agents run unattended, so only devices you trust with everything see or change them.
        if access.isTrusted(client) { m.canManageAgents = true; m.agents = agents; m.bots = bots; m.decisions = decisions.pending }
        m.profiles = visibleProfiles(for: client, sessions: m.sessions ?? [])
        m.look = customizer?.look.forPhone
        if !access.isTrusted(client) { m.look?.actions = [] }
        return m
    }
    func publishSessions(to client: String? = nil) {
        objectWillChange.send()
        for id in connectedClients where client == nil || client == id { relay.send(sessionsMessage(for: id)) }
    }
    /// A remote create lands in the named group's profile, else the named profile, else Personal.
    /// It may only name what this device can already see, and a stale choice is rejected rather
    /// than starting a shell, folder or command somewhere else.
    func requestedPlacement(_ m: Message, client: String) -> (profile: WorkspaceProfile, groupID: String?)? {
        let visible = visibleProfiles(for: client, sessions: visibleSessions(for: client))
        let profile = m.profile.map(WorkspaceProfile.init(rawValue:))
        guard let groupID = m.groupID else {
            let target = profile ?? .personal
            return target == .personal || visible.contains(where: { $0.id == target.rawValue }) ? (target, nil) : nil
        }
        let owner = self.profile(forGroup: groupID)
        guard visible.contains(where: { $0.id == owner.rawValue && $0.groups.contains { $0.id == groupID } }),
              profile == nil || profile == owner else { return nil }
        return (owner, groupID)
    }
    private func forward(_ message: Message) {
        guard let session = message.sessionID else { return }
        for client in connectedClients where access.level(client: client, session: session) != .none {
            if message.type == "terminalResponse", message.owner != client { continue }
            if let view = views[client], view.session == session, ["output", "resized"].contains(message.type) {
                if view.data == nil, let hostSession = sessions.first(where: { $0.id == session }) { sendViewport(client: client, session: hostSession) }
                continue
            }
            var m = message; m.clientID = client; relay.send(m)
        }
    }
    func deny(_ client: String, session: String? = nil) {
        if let view = views[client], access.level(client: client, session: view.session) == .none {
            views.removeValue(forKey: client)
        }
        record(.denied, client: client, session: session)
        sendError("El Mac no ha autorizado esta operación.", client: client)
        publishSessions(to: client)
    }
    func sendError(_ text: String, client: String, session: String? = nil) {
        var m = Message("error", sessionID: session); m.clientID = client; m.message = text; relay.send(m)
    }
    private func sendViewport(client: String, session: HostSession) {
        do {
            guard let screen = session.screen else { throw CocoaError(.fileReadUnknown) }
            let data = try JSONEncoder().encode(screen.snapshot(sequence: session.feed.sequence))
            guard data.count <= 8 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
            views[client]?.data = data; views[client]?.offset = 0; views[client]?.sequence = session.feed.sequence
            sendViewportPart(client: client)
        } catch { sendError("No se pudo leer el historial completo del Mac.", client: client, session: session.id) }
    }
    private func sendViewportPart(client: String) {
        guard var view = views[client], let data = view.data,
              let session = sessions.first(where: { $0.id == view.session }) else { return }
        let end = min(data.count, view.offset + 24 * 1024)
        var reply = Message("viewport", sessionID: view.session)
        reply.viewportID = view.id; reply.clientID = client; reply.sequence = view.sequence
        reply.data = data.subdata(in: view.offset..<end).base64EncodedString()
        reply.historyOffset = UInt64(end); reply.historyLength = UInt64(data.count); reply.historyComplete = end == data.count
        reply.owner = session.lease.owner; reply.epoch = session.lease.epoch; reply.inputAcknowledgements = true
        view.offset = end; views[client] = view
        relay.send(reply)
    }
    func receive(_ m: Message) {
        guard let client = m.clientID else { return }
        if m.type == "clientConnected" {
            connectedClients.insert(client); clients = relay.clients; record(.connected, client: client); publishSessions(to: client); publishRecentDecisions(to: client); return
        }
        if m.type == "clientDisconnected" { views.removeValue(forKey: client); connectedClients.remove(client); releaseControl(client); record(.disconnected, client: client); return }
        guard connectedClients.contains(client) else { return }
        tick()
        if m.type == "list" { publishSessions(to: client); return }
        if m.type == "create" {
            guard let id = m.sessionID, UUID(uuidString: id) != nil else { return }
            // A phone-chosen ID must be new: it may not adopt a session or its saved organization.
            guard access.canCreate(client: client), !sessions.contains(where: { $0.id == id }), organization.sessions[id] == nil else { deny(client); return }
            guard let placement = requestedPlacement(m, client: client) else {
                sendError("El grupo o el perfil ya no existe en el Mac. Elige otro.", client: client); publishSessions(to: client); return
            }
            guard !atSessionLimit else { sendError("El Mac llegó a su límite de sesiones. Cierra alguna o cambia el límite en el Mac.", client: client); return }
            guard let created = create(name: m.name ?? "Shell", id: id, profile: placement.profile, groupID: placement.groupID, local: false) else {
                sendError("El Mac no pudo abrir la terminal.", client: client); return
            }
            if let start = placement.groupID.flatMap({ groupStarts[$0] }), start.directory != nil, startDirectory(start) == nil {
                sendError("La carpeta del grupo no existe en el Mac. La terminal se abrió en tu carpeta personal.", client: client)
            }
            access.created(client: client, session: created.id)
            record(.shared, client: client, session: created.id); publishSessions(); return
        }
        if ["saveAgent", "deleteAgent", "runAgent", "draftAgent"].contains(m.type) { receiveAgent(m, client: client); return }
        if ["saveBot", "deleteBot", "openBot", "runBot", "restartBot", "runAction", "customize", "createMain"].contains(m.type) { receiveBot(m, client: client); return }
        if m.type == "answerDecision" { receiveDecision(m, client: client); return }
        guard let session = sessions.first(where: { $0.id == m.sessionID }), access.level(client: client, session: session.id) != .none else { deny(client); return }
        if ["claim", "renew", "input", "resize"].contains(m.type), access.level(client: client, session: session.id) != .control { deny(client, session: session.id); return }
        if ["terminate", "closeAndRemove"].contains(m.type), !access.canClose(client: client, session: session.id) { deny(client, session: session.id); return }
        switch m.type {
        case "viewportNext":
            guard let view = views[client], view.session == session.id, view.id == m.viewportID,
                  view.sequence == m.sequence, UInt64(view.offset) == m.historyOffset else { return }
            if let data = view.data, view.offset == data.count {
                views[client]?.data = nil
                if session.feed.sequence > view.sequence { sendViewport(client: client, session: session) }
            } else { sendViewportPart(client: client) }
        case "historyPage":
            guard let view = views[client], view.session == session.id, view.id == m.viewportID,
                  let request = m.requestID, UUID(uuidString: request) != nil else { return }
            do {
                guard let screen = session.screen, screen.error == nil, let archive = screen.archive else { throw CocoaError(.fileReadUnknown) }
                let page: (start: UInt64, rows: [TerminalRow])
                // Phones that predate larger pages reject anything over 64 rows.
                let limit = m.historyLimit ?? 64
                if let before = m.historyBefore { page = try archive.page(before: before, limit: limit) }
                else if let after = m.historyStart { page = try archive.page(after: after, limit: limit) }
                else { return }
                var reply = Message("historyPage", sessionID: session.id)
                reply.clientID = client; reply.viewportID = view.id; reply.requestID = request
                reply.historyStart = page.start; reply.historyBefore = page.start + UInt64(page.rows.count); reply.historyRows = page.rows
                relay.send(reply)
            } catch {
                var reply = Message("historyError", sessionID: session.id)
                reply.clientID = client; reply.viewportID = view.id; reply.requestID = request
                reply.message = "El historial no está disponible. La pantalla en vivo sigue conectada."
                relay.send(reply)
            }
        case "setMain":
            guard access.isTrusted(client) else { deny(client, session: session.id); return }
            setMain(id: session.id, main: !session.isMain)
        case "attach":
            session.markSeen()
            views.removeValue(forKey: client)
            if let id = m.viewportID {
                guard UUID(uuidString: id) != nil else { return }
                session.flushOutput()
                views[client] = ViewTransfer(id: id, session: session.id)
                record(.viewed, client: client, session: session.id)
                sendViewport(client: client, session: session)
                return
            }
            session.flushOutput()
            record(.viewed, client: client, session: session.id)
            guard let bytes = session.feed.snapshot else {
                sendError("El historial supera el límite del POC. La sesión continúa en el Mac; abre una nueva para compartirla.", client: client, session: session.id); return
            }
            var reply = Message("snapshot", sessionID: session.id); reply.clientID = client; reply.events = bytes; reply.sequence = session.feed.sequence
            reply.inputAcknowledgements = true
            reply.owner = session.lease.owner; reply.epoch = session.lease.epoch; reply.columns = session.feed.size.columns; reply.rows = session.feed.size.rows; relay.send(reply)
        case "claim":
            access.claimed(client: client, session: session.id); session.claim(client); record(.controlTaken, client: client, session: session.id)
        case "release": session.release(client)
        case "renew": session.renew(client, epoch: m.epoch ?? 0)
        case "input":
            guard let data = m.data.flatMap({ Data(base64Encoded: $0) }), let epoch = m.epoch, let sequence = m.sequence else { return }
            if session.input(data, client: client, epoch: epoch, sequence: sequence) { access.acceptedInput(client: client, session: session.id) }
            if session.acknowledgesInput(client: client, epoch: epoch, sequence: sequence) {
                var ack = Message("inputAck", sessionID: session.id)
                ack.clientID = client; ack.epoch = epoch; ack.sequence = sequence; relay.send(ack)
            }
        case "resize":
            guard let columns = m.columns, let rows = m.rows, let epoch = m.epoch, let sequence = m.sequence else { return }
            session.resize(TerminalSize(columns: columns, rows: rows), client: client, epoch: epoch, sequence: sequence)
        case "terminate": session.terminate()
        case "closeAndRemove": closeAndRemove(id: session.id)
        case "move":
            // Same rule as agents: organizing is for trusted devices, which already see every group.
            guard access.isTrusted(client), !session.closing, session.botID == nil else { deny(client, session: session.id); return }
            if let groupID = m.groupID {
                guard groups.contains(where: { $0.id == groupID }) else {
                    sendError("El grupo o el perfil ya no existe en el Mac. Elige otro.", client: client); publishSessions(to: client); return
                }
                moveSession(id: session.id, groupID: groupID)
            } else {
                place(session, groupID: nil)
                moveSession(id: session.id, profile: m.profile.map(WorkspaceProfile.init(rawValue:)).flatMap { profiles.contains($0) ? $0 : nil } ?? session.profile)
            }
        default: break
        }
    }
    private func receiveAgent(_ m: Message, client: String) {
        guard access.isTrusted(client) else { deny(client); return }
        switch m.type {
        case "saveAgent":
            guard var agent = m.agent, UUID(uuidString: agent.id) != nil else { return }
            // The phone cannot backdate a schedule into running at once.
            if !agents.contains(where: { $0.id == agent.id }) { agent.created = Date(); agent.lastRun = nil; agent.lastResult = nil }
            if !saveAgent(agent) { sendError("El Mac no pudo guardar el agente. Revisa el grupo y la instrucción.", client: client); publishSessions(to: client) }
        case "deleteAgent":
            if let id = m.agentID { deleteAgent(id: id) }
        case "runAgent":
            if let id = m.agentID { runAgent(id: id) }
        case "draftAgent":
            guard !atSessionLimit else { sendError("El Mac llegó a su límite de sesiones. Cierra alguna o cambia el límite en el Mac.", client: client); return }
            if draftAgent(groupID: m.groupID, description: m.message, local: false) == nil { sendError("El Mac no pudo abrir la terminal.", client: client) }
        default: break
        }
    }
}
#endif
