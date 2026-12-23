import Foundation

/// A Claude Code prompt that AFK opens as a terminal in a group at set times, on this Mac,
/// with the user's own Claude Code. The run is an ordinary session: watch it, take control or keep talking.
public struct ScheduledAgent: Codable, Identifiable, Equatable {
    public var id = UUID().uuidString
    public var name: String
    public var groupID: String
    /// One line, sent as Claude Code's first message.
    public var prompt: String
    /// Minutes after midnight, in this Mac's time zone.
    public var time: Int
    /// Calendar weekdays, 1 is Sunday. Empty never runs on schedule.
    public var weekdays: Set<Int>
    /// Runs first in the group's folder; Claude only starts when it exits 0, so a quiet day costs nothing.
    public var precheck: String?
    public var enabled = true
    public var created = Date()
    public var lastRun: Date?
    public var lastResult: RunResult?

    public enum RunResult: String, Codable {
        case started, nothingToDo, stillRunning, failed
    }

    /// A run missed while the Mac was asleep or AFK was closed still happens once within this window.
    public static let grace: TimeInterval = 6 * 3600
    /// The latest slot at or before `now` and later than `after`, if it is still within the grace window.
    public static func due(time: Int, weekdays: Set<Int>, after: Date, now: Date, calendar: Calendar) -> Date? {
        guard !weekdays.isEmpty else { return nil }
        var day = calendar.startOfDay(for: now)
        for _ in 0..<8 {
            if weekdays.contains(calendar.component(.weekday, from: day)),
               let slot = calendar.date(byAdding: .minute, value: time, to: day), slot <= now {
                return slot > after && now.timeIntervalSince(slot) <= grace ? slot : nil
            }
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { return nil }
            day = previous
        }
        return nil
    }
    public static let everyDay: Set<Int> = Set(1...7)
    public static let weekdaysOnly: Set<Int> = Set(2...6)

    public init(name: String, groupID: String, prompt: String, time: Int, weekdays: Set<Int> = everyDay, precheck: String? = nil) {
        self.name = name; self.groupID = groupID; self.prompt = prompt
        self.time = time; self.weekdays = weekdays; self.precheck = precheck
    }

    /// Nil when the agent cannot run as given.
    public var cleaned: ScheduledAgent? {
        var agent = self
        agent.name = SessionMetadata.clean(name) ?? ""
        agent.prompt = prompt.trimmingCharacters(in: .whitespaces)
        agent.precheck = precheck.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
        agent.weekdays = weekdays.filter { (1...7).contains($0) }
        guard !agent.name.isEmpty, !agent.prompt.isEmpty, agent.prompt.count <= 4000, !agent.prompt.contains(where: \.isNewline),
              agent.precheck.map({ $0.count <= 1024 && !$0.contains(where: \.isNewline) }) ?? true,
              (0..<24 * 60).contains(time) else { return nil }
        return agent
    }
}
