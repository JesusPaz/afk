#if os(macOS)
import Foundation
import AFKCore

extension ScheduledAgent {
    static let precheckTimeout: TimeInterval = 120

    func due(now: Date, calendar: Calendar = .current) -> Date? {
        guard enabled else { return nil }
        return Self.due(time: time, weekdays: weekdays, after: max(lastRun ?? created, created), now: now, calendar: calendar)
    }

    /// Typed into the run's shell. A fixed session id lets AFK resume this conversation after a restart.
    func command(session: String) -> String {
        "claude --session-id \(session) " + Self.quoted(prompt)
    }
    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
#endif
