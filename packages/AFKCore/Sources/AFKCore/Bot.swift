import Foundation

/// A Claude Code conversation with a name that is always in the sidebar and always does the same job.
/// Unlike a `ScheduledAgent`, which opens a new terminal per run, a bot keeps one conversation.
public struct Bot: Codable, Identifiable, Equatable {
    public static let limit = 24
    public static let instructionsLimit = 2000
    /// Minutes between runs of a repeating bot.
    public static let intervals = 5...1440

    public var id = UUID().uuidString
    public var name: String
    public var profile = "personal"
    public var symbol = "sparkles"
    public var color = "blue"
    public var emoji: String?
    /// Nil starts in the home folder.
    public var directory: String?
    /// What the bot is for, sent as part of Claude Code's system prompt. One line.
    public var instructions: String
    /// The message each run sends; nil sends a generic one.
    public var task: String?
    /// Minutes after midnight. The daily time, or when a repeating bot starts its day.
    public var time: Int?
    /// Repeats every so many minutes between `time` and `until`.
    public var every: Int?
    public var until: Int?
    /// Calendar weekdays, 1 is Sunday.
    public var weekdays = ScheduledAgent.everyDay
    /// Runs first in the bot's folder; Claude only starts when it exits 0.
    public var precheck: String?
    public var enabled = true
    public var created = Date()
    public var lastRun: Date?
    public var lastResult: ScheduledAgent.RunResult?
    /// The Claude Code session id, new whenever the bot starts over.
    public var conversation = UUID().uuidString.lowercased()
    /// False until the conversation has been opened once.
    public var started = false

    public init(name: String, instructions: String) { self.name = name; self.instructions = instructions }

    public var isScheduled: Bool { time != nil || every != nil }
    /// The bot's mark, drawn like a group's.
    public var mark: SessionGroup { SessionGroup(id: id, name: name, symbol: symbol, color: color, emoji: emoji) }

    /// Nil when the bot cannot run as given.
    public var cleaned: Bot? {
        var bot = self
        func line(_ value: String?) -> String? {
            let text = (value ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }.joined(separator: " ")
            return text.isEmpty ? nil : text
        }
        bot.name = SessionMetadata.clean(name) ?? ""
        bot.instructions = line(instructions) ?? ""
        bot.task = line(task); bot.precheck = line(precheck); bot.directory = line(directory)
        bot.emoji = SessionGroup.cleanEmoji(emoji)
        bot.weekdays = weekdays.filter { (1...7).contains($0) }
        let day = 0..<24 * 60
        guard !bot.name.isEmpty, bot.instructions.count <= Self.instructionsLimit, (bot.task?.count ?? 0) <= Self.instructionsLimit,
              (bot.precheck?.count ?? 0) <= 1024, (bot.directory?.count ?? 0) <= 1024,
              SessionGroup.isColor(color), SessionGroup.isSymbol(symbol), UUID(uuidString: conversation) != nil,
              time.map(day.contains) ?? true, until.map(day.contains) ?? true, every.map(Self.intervals.contains) ?? true,
              until == nil || until! > (time ?? 0) else { return nil }
        return bot
    }

    /// The scheduled moment at or before `now` that has not run yet.
    public func due(now: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        guard let every else {
            guard let time else { return nil }
            return ScheduledAgent.due(time: time, weekdays: weekdays, after: max(lastRun ?? created, created), now: now, calendar: calendar)
        }
        let minute = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        guard weekdays.contains(calendar.component(.weekday, from: now)), minute >= (time ?? 0), minute <= (until ?? 24 * 60) else { return nil }
        return now.timeIntervalSince(lastRun ?? created) >= Double(every * 60) ? now : nil
    }
}
