#if os(macOS)
import Foundation
import AFKCore

/// A bot as written in JSON by a person or Claude Code, for the drop folder and for template files.
struct BotFile: Decodable {
    var id: String?, name: String?, instructions: String?, task: String?, folder: String?, profile: String?
    var symbol: String?, color: String?, emoji: String?
    var time: String?, until: String?, every: Int?, days: [String]?
    var precheck: String?, enabled: Bool?, delete: Bool?
    var run: Bool?, open: Bool?, restart: Bool?

    /// Only the fields present change; an empty string clears one.
    func bot(changing existing: Bot?) -> Result<Bot, AgentInbox.Rejection> {
        var bot = existing ?? Bot(name: "", instructions: "")
        if let name { bot.name = name }
        if let instructions { bot.instructions = instructions }
        if let task { bot.task = task }
        if let folder { bot.directory = folder }
        if let symbol { bot.symbol = symbol }
        if let color { bot.color = color }
        if let emoji { bot.emoji = emoji }
        if let precheck { bot.precheck = precheck }
        if let enabled { bot.enabled = enabled }
        if let every { bot.every = every == 0 ? nil : every }
        for (text, key) in [(time, \Bot.time), (until, \Bot.until)] {
            guard let text else { continue }
            if text.isEmpty { bot[keyPath: key] = nil; continue }
            guard let minutes = AgentInbox.minutes(text) else { return .failure(.badTime) }
            bot[keyPath: key] = minutes
        }
        if let days {
            guard let weekdays = AgentInbox.weekdays(days) else { return .failure(.badDays) }
            bot.weekdays = weekdays
        }
        guard let cleaned = bot.cleaned, existing != nil || !cleaned.instructions.isEmpty else { return .failure(.invalidBot) }
        return .success(cleaned)
    }
}
#endif
