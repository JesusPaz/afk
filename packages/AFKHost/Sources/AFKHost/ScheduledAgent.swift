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
        "claude --session-id \(session)" + ClaudePermissions.askingOptions + Self.quoted(ClaudePermissions.askingGuide) + " " + Self.quoted(prompt)
    }
    /// Quotes do not stop a prompt from acting on a typed Tab or Escape, so control characters become spaces.
    static func quoted(_ text: String) -> String {
        var plain = text.components(separatedBy: .controlCharacters).joined(separator: " ")
        // Claude Code would read a leading dash as one of its options, such as one that turns permissions off.
        if plain.hasPrefix("-") { plain = " " + plain }
        return "'" + plain.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
#endif
