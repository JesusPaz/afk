#if os(macOS)
import Foundation
import IOKit.pwr_mgt

/// When the Mac should stay awake: never, always, or during working hours.
public struct KeepAwakeSchedule: Codable, Equatable {
    public enum Mode: String, Codable, CaseIterable { case off, always, workHours }
    public var mode: Mode = .off
    /// Minutes after midnight. An end before the start runs past midnight.
    public var start = 8 * 60
    public var end = 18 * 60
    /// Calendar weekdays, 1 is Sunday. For a shift past midnight, the day it starts.
    public var weekdays: Set<Int> = Set(2...6)
    /// Also keeps the display on, not only the system.
    public var display = false
    /// Also awake while any Claude Code on this Mac is working, whatever the mode; released when it finishes.
    public var whileClaudeWorks = false
    public init() {}

    /// What Claude Code (or anything running as you) drops as `keep-awake.json` to change these settings.
    /// Missing fields keep their current value.
    struct Request: Decodable {
        var mode: Mode?
        var start: String?
        var end: String?
        var days: [String]?
        var display: Bool?
        var whileClaudeWorks: Bool?
    }
    func applying(_ request: Request) -> KeepAwakeSchedule? {
        var next = self
        func minutes(_ text: String?) -> Int?? {
            guard let text else { return .some(nil) }
            let parts = text.split(separator: ":").map { Int($0) }
            guard parts.count == 2, let hour = parts[0], let minute = parts[1], (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
            return .some(hour * 60 + minute)
        }
        guard let start = minutes(request.start), let end = minutes(request.end) else { return nil }
        if let start { next.start = start }
        if let end { next.end = end }
        if let days = request.days {
            let names = days.map { $0.lowercased().prefix(3) }
            if names == ["wee"] { next.weekdays = Set(2...6) }
            else if names == ["dai"] { next.weekdays = Set(1...7) }
            else {
                let found = names.compactMap { name in AgentInbox.dayNames.firstIndex { $0 == name }.map { $0 + 1 } }
                guard found.count == names.count else { return nil }
                next.weekdays = Set(found)
            }
        }
        next.mode = request.mode ?? mode
        next.display = request.display ?? display
        next.whileClaudeWorks = request.whileClaudeWorks ?? whileClaudeWorks
        return next
    }

    /// Whether the Mac should be awake at `now`, and until when that holds (nil when it holds indefinitely).
    public func state(now: Date, calendar: Calendar = .current) -> (awake: Bool, until: Date?) {
        switch mode {
        case .off: return (false, nil)
        case .always: return (true, nil)
        case .workHours:
            guard start != end, !weekdays.isEmpty else { return (false, nil) }
            let today = calendar.startOfDay(for: now)
            // A shift that started yesterday may still be running after midnight.
            for offset in [-1, 0] {
                guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                      weekdays.contains(calendar.component(.weekday, from: day)),
                      let from = calendar.date(byAdding: .minute, value: start, to: day),
                      let to = calendar.date(byAdding: .minute, value: end + (end < start ? 24 * 60 : 0), to: day),
                      from <= now, now < to else { continue }
                return (true, to)
            }
            return (false, nil)
        }
    }
}

/// AFK's own Amphetamine: holds the same power assertions while the schedule says so.
/// A closed lid still sleeps unless the Mac is on power with an external display, as with any app.
@MainActor public final class KeepAwake: ObservableObject {
    public static let preferenceKey = "keepAwake"
    @Published public var schedule: KeepAwakeSchedule { didSet { save(); apply() } }
    @Published public private(set) var awake = false
    @Published public private(set) var until: Date?
    /// True while awake only because Claude Code is working.
    @Published public private(set) var forClaude = false
    private let folder: URL?
    private let claudeWorking: () -> Bool
    private let preferences: UserDefaults
    private var assertions: [IOPMAssertionID] = []
    private var heldDisplay = false
    private var timer: Timer?

    /// `folder` is where `keep-awake.json` may change the settings; nil reads none.
    public init(preferences: UserDefaults = .standard, folder: URL? = nil, claudeWorking: @escaping () -> Bool = { ClaudeSession.anyBusy() }) {
        self.preferences = preferences; self.folder = folder; self.claudeWorking = claudeWorking
        schedule = preferences.data(forKey: Self.preferenceKey).flatMap { try? JSONDecoder().decode(KeepAwakeSchedule.self, from: $0) } ?? KeepAwakeSchedule()
        apply()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }
    }
    deinit { assertions.forEach { IOPMAssertionRelease($0) } }

    public func apply(now: Date = Date()) {
        readRequest()
        var state = schedule.state(now: now)
        forClaude = !state.awake && schedule.whileClaudeWorks && claudeWorking()
        if forClaude { state = (true, nil) }
        until = state.until
        if state.awake && (!awake || heldDisplay != schedule.display) { hold() }
        else if !state.awake && awake { release() }
    }
    private func hold() {
        release()
        var types = [kIOPMAssertionTypePreventUserIdleSystemSleep]
        if schedule.display { types.append(kIOPMAssertionTypePreventUserIdleDisplaySleep) }
        for type in types {
            var id = IOPMAssertionID(0)
            if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "AFK keep awake" as CFString, &id) == kIOReturnSuccess {
                assertions.append(id)
            }
        }
        awake = !assertions.isEmpty; heldDisplay = schedule.display
    }
    private func release() {
        assertions.forEach { IOPMAssertionRelease($0) }
        assertions = []; awake = false; heldDisplay = false
    }
    /// Accepted files are removed; a rejected one is renamed with a fixed-text reason beside it.
    private func readRequest() {
        guard let folder else { return }
        let file = folder.appendingPathComponent("keep-awake.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let reason = folder.appendingPathComponent("keep-awake.error.txt")
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int ?? .max
        if size <= 4096, let data = try? Data(contentsOf: file), let request = try? JSONDecoder().decode(KeepAwakeSchedule.Request.self, from: data),
           let next = schedule.applying(request) {
            try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: reason)
            if next != schedule { schedule = next }
            return
        }
        let rejected = file.appendingPathExtension("rejected")
        try? FileManager.default.removeItem(at: rejected); try? FileManager.default.moveItem(at: file, to: rejected)
        try? Data("Not valid: mode is off, always or workHours; start and end are HH:MM; days are names like mon or [\"weekdays\"]; at most 4 KiB.\n".utf8).write(to: reason, options: .atomic)
    }
    public func stop() { timer?.invalidate(); release() }
    private func save() {
        if let data = try? JSONEncoder().encode(schedule) { preferences.set(data, forKey: Self.preferenceKey) }
    }
}
#endif
