#if os(macOS)
import Foundation
import AFKCore

extension ScheduledAgent {
    /// A run missed while the Mac was asleep or AFK was closed still happens once within this window.
    static let grace: TimeInterval = 6 * 3600
    static let precheckTimeout: TimeInterval = 120

    /// The latest scheduled time at or before `now` that has not run yet, if it is still within the grace window.
    func due(now: Date, calendar: Calendar = .current) -> Date? {
        guard enabled, !weekdays.isEmpty else { return nil }
        let after = max(lastRun ?? created, created)
        var day = calendar.startOfDay(for: now)
        for _ in 0..<8 {
            if weekdays.contains(calendar.component(.weekday, from: day)),
               let slot = calendar.date(byAdding: .minute, value: time, to: day), slot <= now {
                return slot > after && now.timeIntervalSince(slot) <= Self.grace ? slot : nil
            }
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { return nil }
            day = previous
        }
        return nil
    }

    /// Typed into the run's shell. A fixed session id lets AFK resume this conversation after a restart.
    func command(session: String) -> String {
        "claude --session-id \(session) " + Self.quoted(prompt)
    }
    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
#endif
