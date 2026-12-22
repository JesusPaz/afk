#if os(macOS)
import Foundation
import AFKCore

/// A folder where Claude Code (or anything else running as you) adds or changes scheduled agents by
/// dropping a JSON file. AFK reads it, deletes accepted files and leaves a reason beside rejected ones.
/// Its README lists the format, the groups and the current agents, so a Claude session can read it first.
struct AgentInbox {
    let folder: URL
    static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AFK/Agents")
    }
    static let maxFiles = 16
    static let maxBytes = 16 * 1024

    struct Request: Decodable {
        var id: String?
        var name: String
        var group: String
        var prompt: String
        var time: String
        var days: [String]?
        var precheck: String?
        var enabled: Bool?
    }
    static let dayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    /// The agent a request describes, or why it cannot be one. Groups match by id or by name, ignoring case.
    static func agent(from request: Request, groups: [SessionGroup], existing: [ScheduledAgent]) -> Result<ScheduledAgent, Rejection> {
        let wanted = request.group.trimmingCharacters(in: .whitespaces)
        let matches = groups.filter { $0.id == wanted || $0.name.compare(wanted, options: .caseInsensitive) == .orderedSame }
        guard matches.count == 1, let group = matches.first else { return .failure(matches.isEmpty ? .unknownGroup : .ambiguousGroup) }
        let clock = request.time.split(separator: ":").map { Int($0) }
        guard clock.count == 2, let hour = clock[0], let minute = clock[1], (0..<24).contains(hour), (0..<60).contains(minute) else { return .failure(.badTime) }
        var weekdays = ScheduledAgent.everyDay
        if let days = request.days {
            let names = days.map { $0.lowercased().prefix(3) }
            if names == ["wee"] { weekdays = ScheduledAgent.weekdaysOnly }
            else if names != ["dai"] {
                let found = names.compactMap { name in dayNames.firstIndex { $0 == name }.map { $0 + 1 } }
                guard found.count == names.count else { return .failure(.badDays) }
                weekdays = Set(found)
            }
        }
        // Claude tends to wrap long prompts; the shell gets one line.
        let prompt = request.prompt.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        var agent = ScheduledAgent(name: request.name, groupID: group.id, prompt: prompt, time: hour * 60 + minute, weekdays: weekdays, precheck: request.precheck)
        agent.enabled = request.enabled ?? true
        if let id = request.id {
            guard existing.contains(where: { $0.id == id }) else { return .failure(.unknownAgent) }
            agent.id = id
        }
        guard let cleaned = agent.cleaned else { return .failure(.invalid) }
        return .success(cleaned)
    }

    enum Rejection: String, Error {
        case unreadable = "Not valid JSON in the documented format, or larger than 16 KiB."
        case unknownGroup = "No AFK group has that name or id. Use one listed in README.md."
        case ambiguousGroup = "Several groups have that name. Use the group id from README.md."
        case badTime = "time must be HH:MM in 24-hour format."
        case badDays = "days must be names like mon, tue, wed, or [\"daily\"] or [\"weekdays\"]."
        case unknownAgent = "No agent has that id. Leave id out to create a new agent."
        case invalid = "name and prompt are required, the prompt is at most 4000 characters and precheck is one line of at most 1024."
        case full = "AFK already has 32 agents."
    }

    /// Requests waiting in the folder, oldest first, bounded so a flood cannot stall AFK.
    func pending() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? []
        return files.filter { $0.pathExtension == "json" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { modified($0) < modified($1) }
            .prefix(Self.maxFiles).map { $0 }
    }
    private func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }

    func read(_ url: URL) -> Request? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.maxBytes + 1), data.count <= Self.maxBytes else { return nil }
        return try? JSONDecoder().decode(Request.self, from: data)
    }

    func accept(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: errorFile(for: url))
    }
    /// Renamed so it is not read again; the reason is fixed text, never the file's contents.
    func reject(_ url: URL, _ reason: Rejection) {
        let rejected = url.appendingPathExtension("rejected")
        try? FileManager.default.removeItem(at: rejected)
        try? FileManager.default.moveItem(at: url, to: rejected)
        try? Data((reason.rawValue + "\n").utf8).write(to: errorFile(for: url), options: .atomic)
    }
    private func errorFile(for url: URL) -> URL { url.deletingPathExtension().appendingPathExtension("error.txt") }

    /// Rewritten when groups or agents change; owner-only, since it holds your prompts and prechecks.
    func writeReadme(_ text: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent("README.md")
        guard (try? String(contentsOf: url, encoding: .utf8)) != text else { return }
        try? Data(text.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func readme(folder: URL, groups: [SessionGroup], agents: [ScheduledAgent]) -> String {
        let clock = { (time: Int) in String(format: "%02d:%02d", time / 60, time % 60) }
        let days = { (set: Set<Int>) -> String in
            set == ScheduledAgent.everyDay ? "daily" : set == ScheduledAgent.weekdaysOnly ? "weekdays" : set.sorted().map { dayNames[$0 - 1] }.joined(separator: ", ")
        }
        var lines = [
            "# AFK scheduled agents",
            "",
            "AFK opens a terminal in the agent's group at the set time, in the group's start folder, and runs",
            "`claude --session-id <uuid> '<prompt>'` there. The run is an ordinary AFK session: the user can watch",
            "it or keep talking to Claude from the Mac or the iPhone. Runs only happen while the Mac is awake and",
            "AFK is open; a missed run happens once when it comes back, up to 6 hours late.",
            "",
            "## Add or change an agent",
            "",
            "Write one JSON file per agent into this folder (\(folder.path)), for example `k8s-review.json`:",
            "",
            "```json",
            "{",
            "  \"name\": \"k8s review\",",
            "  \"group\": \"Homelab\",",
            "  \"prompt\": \"Review the cluster: failing pods, pending PVCs, cert expiry. Write a short report.\",",
            "  \"time\": \"07:30\",",
            "  \"days\": [\"mon\", \"tue\", \"wed\", \"thu\", \"fri\"],",
            "  \"precheck\": \"kubectl get --raw /readyz\",",
            "  \"enabled\": true",
            "}",
            "```",
            "",
            "- `group`: a group name or id from the list below. Required.",
            "- `time`: 24-hour `HH:MM` in the Mac's time zone.",
            "- `days`: day names (`sun` … `sat`), or `[\"daily\"]` or `[\"weekdays\"]`. Default: daily.",
            "- `precheck`: optional one-line shell command run first in the group's folder; Claude only starts when it exits 0 within 120 s.",
            "- `id`: only to change an existing agent; copy it from the list below. Leave it out to create one.",
            "- The prompt is sent as Claude Code's first message, so it should say what to do and where to write results.",
            "",
            "Within a few seconds AFK deletes the file when it accepts it. When it does not, it renames the file to",
            "`<name>.json.rejected` and writes the reason to `<name>.error.txt`. Check the folder to confirm.",
            "To delete an agent, ask the user to do it in AFK (Settings › Agents on the Mac, or Agents on the iPhone).",
            "",
            "## Keep the Mac awake",
            "",
            "Write `keep-awake.json` here to change when the Mac stays awake. Missing fields keep their value:",
            "",
            "```json",
            "{\"mode\": \"workHours\", \"start\": \"08:00\", \"end\": \"18:00\", \"days\": [\"weekdays\"], \"display\": false, \"whileClaudeWorks\": true}",
            "```",
            "",
            "- `mode`: `off`, `always` or `workHours`. An `end` before `start` runs past midnight.",
            "- `whileClaudeWorks`: also stay awake while any Claude Code on this Mac is busy, released as soon as it is idle.",
            "  So a long task never needs `always`: turn this on and the Mac sleeps again once you finish.",
            "- Accepted within 10 seconds (the file disappears); otherwise `keep-awake.error.txt` says why.",
            "",
            "## Groups",
            "",
        ]
        lines += groups.isEmpty ? ["No groups yet. Ask the user to create one in AFK first."] : groups.map { "- \($0.name) (id `\($0.id)`)" }
        lines += ["", "## Current agents", ""]
        lines += agents.isEmpty ? ["None."] : agents.map { agent in
            let group = groups.first { $0.id == agent.groupID }?.name ?? "missing group"
            var line = "- \(agent.name) (id `\(agent.id)`): \(group), \(days(agent.weekdays)) at \(clock(agent.time))"
            if !agent.enabled { line += ", paused" }
            line += ". Prompt: \(agent.prompt)"
            if let precheck = agent.precheck { line += " Precheck: `\(precheck)`" }
            return line
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The first message of the session that helps the user write an agent.
    static func draftPrompt(folder: URL, description: String?) -> String {
        var text = "Help me create an AFK scheduled agent. Read \(folder.appendingPathComponent("README.md").path) for the format, my groups and my current agents."
        text += " Ask me anything you need to know first, then write the agent file into that folder and check that AFK accepted it."
        if let description { text += " What I want: " + description }
        return text
    }
}
#endif
