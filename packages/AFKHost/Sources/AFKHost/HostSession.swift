#if os(macOS)
import Foundation
import Combine
import Darwin
import SwiftTerm
import AFKCore

public struct WorkspaceProfile: RawRepresentable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let personal = Self(rawValue: "personal")
    public static let work = Self(rawValue: "work")
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

@MainActor
public final class HostSession: ObservableObject, Identifiable {
    public let id: String
    @Published public private(set) var userLabel: String?
    @Published public private(set) var reportedTitle: String?
    @Published public private(set) var context: String?
    @Published public internal(set) var groupID: String?
    @Published public internal(set) var profile: WorkspaceProfile = .personal
    @Published public internal(set) var isHidden = false
    /// The group's main session: the same terminal, listed first and in its own color.
    @Published public internal(set) var isMain = false
    /// The bot whose conversation this terminal holds.
    @Published public internal(set) var botID: String?
    @Published public private(set) var activity = SessionActivity.idle
    @Published public private(set) var workingSince: Date?
    /// The command in front, for terminals without an agent.
    @Published public private(set) var job: String?
    /// True while an agent such as Claude Code owns the title.
    @Published public private(set) var hasAgent = false
    /// Whether the person has this terminal in front of them, so finished work needs no mark.
    var isViewed: () -> Bool = { false }
    /// When anyone last typed here.
    private(set) var lastInput: Date?
    /// Added to the shell's environment.
    var environment: [String: String] = [:]
    @Published public private(set) var closing = false
    @Published public private(set) var inputError: String?
    public var name: String { userLabel ?? shownTitle ?? context ?? "Terminal · " + id.prefix(4).uppercased() }
    // Claude Code and other agents put a glyph before their title: ✳ when idle, a spinner while working.
    // It becomes `activity`; kept in the name, every spinner frame would redraw and republish the lists.
    private static func splitGlyph(_ title: String) -> (glyph: UnicodeScalar?, text: String) {
        guard let first = title.unicodeScalars.first, title.dropFirst().first == " ",
              first.properties.generalCategory == .otherSymbol || first == "\u{B7}" else { return (nil, title) }
        return (first, String(title.dropFirst(2)))
    }
    private func titleReported(_ title: String) {
        let clean = SessionMetadata.clean(title), parts = clean.map(Self.splitGlyph)
        if hasAgent != (parts?.glyph != nil) { hasAgent.toggle(); metadataChanged() }
        setWorking(parts?.glyph.map { $0 != "\u{2733}" } ?? false)
        if parts?.text != reportedTitle { reportedTitle = parts?.text; metadataChanged() }
    }
    func setWorking(_ working: Bool, now: Date = Date()) {
        if working {
            guard activity != .working else { return }
            activity = .working; workingSince = now
        } else {
            guard activity == .working else { return }
            // A blink between two turns, or work you watched, leaves nothing to come back to.
            let worth = now.timeIntervalSince(workingSince ?? now) >= 3 && !isViewed()
            activity = worth ? .ready : .idle; workingSince = nil
        }
        metadataChanged()
    }
    /// Someone else, not this Mac, is typing.
    public var phoneControls: Bool { running && !lease.owner.isEmpty && lease.owner != "local" }
    public func preview(rows: Int) -> [[PreviewRun]] { screen?.preview(rows: rows) ?? [] }
    public func markSeen() { if activity == .ready { activity = .idle; metadataChanged() } }
    func refreshJob() {
        let now = running && !closing ? process.foregroundName : nil
        if now != job { job = now; metadataChanged() }
        // An agent that crashed leaves its last title behind; the shell in front means it is gone.
        if process.foregroundJob == nil {
            setWorking(false)
            if hasAgent { hasAgent = false; metadataChanged() }
        }
    }
    // Codex appends " | <directory>" to its title; the context already says where the shell is.
    private var shownTitle: String? {
        guard let title = reportedTitle else { return nil }
        // Shells title an idle terminal "user@host:folder". On this Mac only the folder says anything;
        // over SSH the host is what tells two terminals apart.
        if let place = title.range(of: #"^[^\s@:]+@[^\s:]+:\s*"#, options: .regularExpression), place.upperBound < title.endIndex,
           let host = title[place].split(separator: "@").last?.prefix(while: { $0 != ":" && $0 != "." }),
           host.caseInsensitiveCompare(Self.hostName) == .orderedSame {
            return String(title[place.upperBound...])
        }
        guard let separator = title.range(of: " | ", options: .backwards) else { return title }
        let suffix = String(title[separator.upperBound...])
        let home = FileManager.default.homeDirectoryForCurrentUser.lastPathComponent
        guard suffix == context || suffix == home, separator.lowerBound > title.startIndex else { return title }
        return String(title[..<separator.lowerBound])
    }
    static var hostName: String {
        var name = [CChar](repeating: 0, count: 256)
        gethostname(&name, name.count - 1)
        return String(String(cString: name).prefix { $0 != "." })
    }
    private var metadataTask: Task<Void, Never>?
    private(set) var startCommand: String?
    private var startCommandTask: Task<Void, Never>?
    public let feed: TerminalFeed
    @Published public private(set) var running = true
    @Published public private(set) var lease = ControlLease()
    public var onEvent: ((Message) -> Void)?
    public var onState: (() -> Void)?
    let screen: TerminalScreen?
    private let temporaryScreenDirectory: URL?
    private let process = PTYProcess()
    private var pendingOutput = Data()
    private var outputTask: Task<Void, Never>?
    private var acknowledgedInputs: [UInt64] = []
    private var inputEpoch: UInt64 = 0
    private var localSequence: UInt64 = 0
    private var localSize = TerminalSize.initial
    // The size asked for before the shell existed, applied once it starts.
    private var requestedSize: TerminalSize?
    private var lastRenewal = ProcessInfo.processInfo.systemUptime
    public var info: SessionInfo {
        var value = SessionInfo(id: id, name: name, running: running, owner: lease.owner, epoch: lease.epoch)
        value.context = context; value.closing = closing
        value.main = isMain; value.botID = botID; value.activity = activity; value.workingSince = workingSince
        value.job = hasAgent ? nil : job
        return value
    }
    public func rename(_ label: String?) { userLabel = SessionMetadata.clean(label); onState?() }
    private func metadataChanged() {
        guard metadataTask == nil else { return }
        metadataTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.metadataTask = nil; self?.onState?()
        }
    }

    public init(id: String = UUID().uuidString, name: String = "Shell", history: TerminalHistory? = nil) {
        self.id = id; feed = TerminalFeed(history: history)
        if name != "Shell" && !name.hasPrefix("Terminal ") { userLabel = SessionMetadata.clean(name) }
        let directory = history?.entry.directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("AFK-screen-" + UUID().uuidString)
        temporaryScreenDirectory = history == nil ? directory : nil
        screen = TerminalScreen(directory: directory)
        _ = feed.observe { [weak screen] events, _ in
            for event in events {
                if let data = event.data { screen?.append(data) }
                if let size = event.size { screen?.resize(size) }
            }
        }
        screen?.response = { [weak self] bytes in
            guard let self, self.lease.owner != "local", !self.lease.owner.isEmpty else { return }
            var reply = Message("terminalResponse", sessionID: self.id)
            reply.data = bytes.base64EncodedString(); reply.owner = self.lease.owner; reply.epoch = self.lease.epoch
            self.onEvent?(reply)
        }
        screen?.titleChanged = { [weak self] title in
            self?.titleReported(title)
        }
        screen?.directoryChanged = { [weak self] directory in
            guard let self, let directory, let url = URL(string: directory), url.isFileURL else { return }
            let isHome = url.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
            let clean = SessionMetadata.clean(isHome ? "~" : url.lastPathComponent)
            if self.context != clean { self.context = clean; self.metadataChanged() }
        }
        process.onData = { [weak self] in self?.received($0) }
        process.onExit = { [weak self] in self?.exited($0) }
    }
    deinit { if let temporaryScreenDirectory { try? FileManager.default.removeItem(at: temporaryScreenDirectory) } }
    /// Starts the shell in `directory` (home when nil) and types `command` once the prompt is drawn,
    /// as if the user had, so leaving the command returns to the shell instead of ending the session.
    public func start(directory: URL? = nil, command: String? = nil) {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("AFK_") && $0.key != "DATABASE_URL" }
        environment["TERM"] = "xterm-256color"; environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "AFK"
        environment.removeValue(forKey: "TERM_PROGRAM_VERSION")
        environment.merge(self.environment) { $1 }
        let directory = directory ?? FileManager.default.homeDirectoryForCurrentUser
        if !process.start(shell: shell, environment: environment.map { "\($0.key)=\($0.value)" }, directory: directory.path) { exited(-1); return }
        lastDirectory = directory.path
        startCommand = command
        // A reopened terminal is claimed and sized before its shell starts.
        if let size = requestedSize { requestedSize = nil; applySize(size) }
    }
    /// Where the shell was last seen, kept after it ends so AFK can reopen it there.
    private(set) var lastDirectory: String?
    func refreshDirectory() -> Bool {
        guard let now = process.currentDirectory, now != lastDirectory else { return false }
        lastDirectory = now; return true
    }
    /// The Claude Code conversation in the foreground, kept so AFK can resume it after a restart.
    /// Cleared once the shell is back in front, so a terminal that left Claude reopens as a shell.
    private(set) var claudeSession: ClaudeSession?
    /// True while something other than the shell is in front and is not an idle Claude Code prompt.
    var busy: Bool { process.foregroundJob.map { activity == .working || !hasAgent && ClaudeSession.running(pid: $0) == nil || ClaudeSession.isBusy(pid: $0) } ?? false }
    func refreshClaudeSession(lookup: (pid_t) -> ClaudeSession? = ClaudeSession.running) -> Bool {
        guard running, !closing else { return false }
        let now = process.foregroundJob.flatMap(lookup)
        guard now != claudeSession else { return false }
        claudeSession = now; return true
    }
    /// Ends a session whose shell was never started.
    func cancelStart() { exited(-1) }
    /// Shows earlier output above the first prompt. Call before `start`.
    func showPrevious(_ bytes: Data) { feed.sequence += 1; feed.showPreface(bytes) }
    public func claim(_ client: String) {
        guard running, !closing else { return }
        lease.claim(client); localSequence = 0; lastRenewal = ProcessInfo.processInfo.systemUptime; publishControl()
        if client == "local" { applySize(localSize) }
    }
    public func release(_ client: String) { guard lease.owner == client else { return }; lease.release(client); publishControl() }
    public func renew(_ client: String, epoch: UInt64) {
        if lease.owner == client && lease.epoch == epoch { lastRenewal = ProcessInfo.processInfo.systemUptime }
    }
    public func expireControl() {
        if !lease.owner.isEmpty && lease.owner != "local" && ProcessInfo.processInfo.systemUptime - lastRenewal > 30 { release(lease.owner) }
    }
    @discardableResult
    public func input(_ bytes: Data, client: String, epoch: UInt64, sequence: UInt64) -> Bool {
        guard running, !closing, !bytes.isEmpty, bytes.count <= 8192, lease.accept(client: client, epoch: epoch, sequence: sequence) else { return false }
        lastRenewal = ProcessInfo.processInfo.systemUptime; lastInput = Date()
        guard process.send(bytes) else { return false }
        if inputEpoch != epoch { acknowledgedInputs.removeAll(); inputEpoch = epoch }
        acknowledgedInputs.append(sequence)
        if acknowledgedInputs.count > 256 { acknowledgedInputs.removeFirst() }
        return true
    }
    public func acknowledgesInput(client: String, epoch: UInt64, sequence: UInt64) -> Bool {
        running && lease.owner == client && lease.epoch == epoch && inputEpoch == epoch && acknowledgedInputs.contains(sequence)
    }
    public func localResize(_ size: TerminalSize) {
        guard size.isValid else { return }
        localSize = size
        if lease.owner == "local" { applySize(size) }
    }
    public func resize(_ size: TerminalSize, client: String, epoch: UInt64, sequence: UInt64) {
        guard running, size.isValid, lease.accept(client: client, epoch: epoch, sequence: sequence) else { return }
        applySize(size)
    }
    private func applySize(_ size: TerminalSize) {
        guard running, size != feed.size else { return }
        guard process.resize(columns: size.columns, rows: size.rows) else { requestedSize = size; return }
        requestedSize = nil
        flushOutput()
        feed.sequence += 1; feed.resize(size)
        var message = Message("resized", sessionID: id)
        message.sequence = feed.sequence; message.columns = size.columns; message.rows = size.rows
        onEvent?(message)
    }
    public func localInput(_ bytes: Data) {
        guard running, !closing, lease.owner == "local" else { return }
        // Reject before sending any part when this paste exceeds the PTY queue.
        guard process.canAccept(bytes.count) else {
            inputError = L10n.text("La entrada es demasiado grande. No se envió; pega un bloque más pequeño.")
            return
        }
        inputError = nil
        for start in stride(from: 0, to: bytes.count, by: 8192) {
            localSequence += 1
            guard input(bytes.subdata(in: start..<min(start + 8192, bytes.count)),
                        client: "local", epoch: lease.epoch, sequence: localSequence) else {
                inputError = L10n.text("No se pudo enviar toda la entrada. Revisa la terminal antes de continuar.")
                return
            }
        }
    }
    public func terminate() {
        guard running, !closing else { return }
        flushOutput()
        feed.synchronizeHistory()
        closing = true; lease.claim(""); publishControl(); process.terminate()
    }
    public func forceClose() { guard running else { return }; closing = true; lease.claim(""); publishControl(); process.terminate(force: true) }
    private func publishControl() {
        var message = Message("control", sessionID: id); message.owner = lease.owner; message.epoch = lease.epoch; onEvent?(message); onState?()
    }
    private func received(_ bytes: Data) {
        // Typed before the prompt, the kernel would echo the command above it a second time.
        if startCommand != nil {
            startCommandTask?.cancel()
            startCommandTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, let command = self.startCommand, self.running, !self.closing else { return }
                self.startCommand = nil
                _ = self.process.send(Data((command + "\r").utf8))
            }
        }
        if pendingOutput.count + bytes.count > 64 * 1024 { flushOutput() }
        pendingOutput.append(bytes)
        guard outputTask == nil else { return }
        outputTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            self?.flushOutput()
        }
    }
    func flushOutput() {
        outputTask?.cancel(); outputTask = nil
        guard !pendingOutput.isEmpty else { return }
        let bytes = pendingOutput; pendingOutput.removeAll()
        feed.sequence += 1; feed.append(bytes)
        var message = Message("output", sessionID: id); message.sequence = feed.sequence; message.data = bytes.base64EncodedString(); onEvent?(message)
    }
    private func exited(_ status: Int32) {
        flushOutput()
        feed.synchronizeHistory()
        running = false; closing = false; activity = .idle; workingSince = nil; job = nil; lease.claim("")
        var message = Message("exit", sessionID: id); message.message = "Sesión terminada (\(status))."; onEvent?(message); onState?()
    }
}
#endif
