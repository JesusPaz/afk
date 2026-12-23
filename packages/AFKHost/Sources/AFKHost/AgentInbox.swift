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
        var name: String?
        var group: String?
        var prompt: String?
        var time: String?
        var days: [String]?
        var precheck: String?
        var enabled: Bool?
        var delete: Bool?
        var run: Bool?
    }
    /// Everything a file may ask for: a scheduled agent, or with `type` a change to the workspace.
    enum Item {
        case agent(Request), workspace(WorkspaceRequest), look([String: Any])
        /// Whether it would make AFK execute text of the request's own. Asking for that takes the user's permission.
        var runsCommands: Bool {
            switch self {
            case .agent(let item): item.precheck?.isEmpty == false
            case .workspace(.bot(let item)): item.precheck?.isEmpty == false
            case .workspace(.group(let item)): item.command?.isEmpty == false
            case .workspace(.session(let item)): item.command?.isEmpty == false
            case .workspace(.profile): false
            case .look(let changes): changes["actions"] != nil || (changes["notifications"] as? [String: Any])?["command"] != nil
            }
        }
    }
    enum WorkspaceRequest { case bot(BotFile), group(GroupRequest), session(SessionRequest), profile(ProfileRequest) }
    struct ProfileRequest: Decodable { var name: String }
    struct GroupRequest: Decodable {
        var id: String?, name: String?, profile: String?, symbol: String?, color: String?, emoji: String?, folder: String?, command: String?
        var position: Int?, delete: Bool?
    }
    struct SessionRequest: Decodable {
        var id: String?, name: String?, profile: String?, group: String?, main: Bool?, folder: String?, prompt: String?, command: String?
        var position: Int?, hidden: Bool?, show: Bool?, close: Bool?, force: Bool?
    }
    /// What Claude Code can read to organize the rest: names and states, never terminal contents.
    struct State: Codable, Equatable {
        struct Profile: Codable, Equatable { var id: String, name: String }
        struct Group: Codable, Equatable { var id: String, name: String, profile: String }
        struct Session: Codable, Equatable {
            var id: String, name: String, profile: String, group: String?, main: Bool, bot: String?
            var folder: String?, activity: String, command: String?, hidden: Bool
        }
        /// A question still waiting for the person.
        struct Question: Codable, Equatable { var id: String, title: String, source: String, session: String?, bot: String? }
        var profiles: [Profile], groups: [Group], sessions: [Session], bots: [Bot], questions: [Question]
    }
    static let dayNames = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    /// The agent a request describes, or why it cannot be one. Groups match by id or by name, ignoring case.
    static func agent(from request: Request, groups: [SessionGroup], existing: [ScheduledAgent]) -> Result<ScheduledAgent, Rejection> {
        let old = existing.first { $0.id == request.id }
        guard request.id == nil || old != nil else { return .failure(.unknownAgent) }
        guard let wanted = (request.group ?? old?.groupID)?.trimmingCharacters(in: .whitespaces), let name = request.name ?? old?.name,
              let text = request.prompt ?? old?.prompt else { return .failure(.invalid) }
        let matches = groups.filter { $0.id == wanted || $0.name.compare(wanted, options: .caseInsensitive) == .orderedSame }
        guard matches.count == 1, let group = matches.first else { return .failure(matches.isEmpty ? .unknownGroup : .ambiguousGroup) }
        guard let time = request.time.map(minutes) ?? old?.time else { return .failure(.badTime) }
        guard let weekdays = request.days == nil && old != nil ? old?.weekdays : weekdays(request.days) else { return .failure(.badDays) }
        // Claude tends to wrap long prompts; the shell gets one line.
        let prompt = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        var agent = ScheduledAgent(name: name, groupID: group.id, prompt: prompt, time: time, weekdays: weekdays, precheck: request.precheck ?? old?.precheck)
        if agent.precheck?.isEmpty == true { agent.precheck = nil }
        agent.enabled = request.enabled ?? old?.enabled ?? true
        if let old { agent.id = old.id }
        guard let cleaned = agent.cleaned else { return .failure(.invalid) }
        return .success(cleaned)
    }

    static func minutes(_ text: String) -> Int? {
        let clock = text.split(separator: ":").map { Int($0) }
        guard clock.count == 2, let hour = clock[0], let minute = clock[1], (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return hour * 60 + minute
    }
    static func weekdays(_ days: [String]?) -> Set<Int>? {
        guard let names = days?.map({ $0.lowercased().prefix(3) }), names != ["dai"] else { return ScheduledAgent.everyDay }
        if names == ["wee"] { return ScheduledAgent.weekdaysOnly }
        let found = names.compactMap { name in dayNames.firstIndex { $0 == name }.map { $0 + 1 } }
        return found.count == names.count ? Set(found) : nil
    }

    enum Rejection: String, Error {
        case unreadable = "Not valid JSON in the documented format, or larger than 16 KiB."
        case unknownGroup = "No AFK group has that name or id. Use one listed in README.md."
        case ambiguousGroup = "Several groups have that name. Use the group id from README.md."
        case badTime = "time must be HH:MM in 24-hour format."
        case badDays = "days must be names like mon, tue, wed, or [\"daily\"] or [\"weekdays\"]."
        case unknownAgent = "No agent has that id. Leave id out to create a new agent."
        case invalid = "name and prompt are required, the prompt is at most 4000 characters and precheck is one line of at most 1024."
        case unknownBot = "No bot has that id. Leave id out to create a new bot."
        case unknownProfile = "No AFK profile has that name or id. See state.json."
        case unknownSession = "No open session has that id, or it belongs to a bot. See state.json."
        case mainNeedsGroup = "A main session needs a group."
        case invalidGroup = "A new group needs a name; color is a name from README.md or #RRGGBB; symbol is an SF Symbol name; at most 64 groups."
        case invalidBot = "A bot needs a name; instructions and task are at most 2000 characters; every is 5 to 1440 minutes; until is later than time; color is a name from README.md or #RRGGBB."
        case botsFull = "AFK already has 24 bots."
        case cannotOpen = "AFK could not open the terminal: check the session limit, and that command is one line."
        case sessionBusy = "That terminal is working, so closing it would lose work. Ask the user, then add \"force\": true."
        case alreadyRunning = "It is still working or starting. Nothing changed about its run; try again later."
        case didNotStart = "It could not start: check its folder and AFK's session limit."
        case oneAtATime = "Use only one of run, open and restart."
        case invalidProfile = "A new profile needs a name that no other profile has."
        case needsRun = "This would run a command, or run an existing one in another folder. Send it with `afk run`, which asks the user first."
        case missingFolder = "That folder does not exist on this Mac."
        case full = "AFK already has 32 agents."
        case badQuestion = "Use title (one short line, at most 90 characters), detail (at most 300), and one of: nothing for yes or no, options (2 to 6 different texts of at most 60 characters; add multiple for several) or ok. Optional: recommended (one of the answers), link (https), key, urgent, expires (minutes, 1 to 10080). A notice takes only title, detail, link and key."
        case unknownQuestion = "No question with that id is waiting."
        case notificationsOff = "The user turned these notifications off. Say it in the terminal instead."
        case tooManyQuestions = "The user already has several questions waiting from here. Combine them, or withdraw one with `afk cancel <id>`."
        case tooManyNotices = "That is enough notices from here for this hour. Say the rest in the terminal."
    }

    /// Requests waiting in the folder, oldest first, bounded so a flood cannot stall AFK.
    func pending() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? []
        return files.filter { $0.pathExtension == "json" && !["state.json", "keep-awake.json"].contains($0.lastPathComponent) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { modified($0) < modified($1) }
            .prefix(Self.maxFiles).map { $0 }
    }
    private func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }

    /// Written by `afk change`, which Claude Code may use without asking.
    func isLimited(_ url: URL) -> Bool { url.lastPathComponent.hasPrefix("change-") }
    /// Written by `afk ask`, `afk notify` and `afk cancel`: what it wants, the question's id and the terminal it came from.
    struct Call: Equatable { var verb: String, id: String, session: String? }
    func call(_ url: URL) -> Call? {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2, ["ask", "notify", "cancel"].contains(parts[0]) else { return nil }
        let id = String(parts[1].prefix(36)), session = String(parts[1].dropFirst(37))
        guard UUID(uuidString: id) != nil else { return nil }
        return Call(verb: parts[0], id: id, session: UUID(uuidString: session) == nil ? nil : session)
    }
    func question(_ url: URL) -> DecisionRequest? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: Self.maxBytes)).flatMap(DecisionRequest.init(data:))
    }
    /// One request, or a list applied in order. Nil inside for the ones that make no sense.
    func read(_ url: URL) -> [Item?]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Self.maxBytes + 1), data.count <= Self.maxBytes else { return nil }
        guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return Self.item(data).map { [$0] } }
        guard (1...Self.maxItems).contains(list.count) else { return nil }
        return list.map { item in ((item as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }).flatMap(Self.item) }
    }
    static let maxItems = 64
    private static func item(_ data: Data) -> Item? {
        struct Kind: Decodable { var type: String? }
        let decoder = JSONDecoder()
        guard let kind = try? decoder.decode(Kind.self, from: data) else { return nil }
        switch kind.type {
        case nil, "agent": return (try? decoder.decode(Request.self, from: data)).map(Item.agent)
        case "bot": return (try? decoder.decode(BotFile.self, from: data)).map { .workspace(.bot($0)) }
        case "group": return (try? decoder.decode(GroupRequest.self, from: data)).map { .workspace(.group($0)) }
        case "session": return (try? decoder.decode(SessionRequest.self, from: data)).map { .workspace(.session($0)) }
        case "profile": return (try? decoder.decode(ProfileRequest.self, from: data)).map { .workspace(.profile($0)) }
        case "look":
            var changes = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            changes?.removeValue(forKey: "type")
            return changes.map(Item.look)
        default: return nil
        }
    }

    func accept(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: errorFile(for: url))
    }
    /// Renamed so it is not read again; the reasons are fixed text and setting names, never the file's contents.
    func reject(_ url: URL, _ reasons: [String]) {
        let rejected = url.appendingPathExtension("rejected")
        try? FileManager.default.removeItem(at: rejected)
        try? FileManager.default.moveItem(at: url, to: rejected)
        try? Data((reasons.joined(separator: "\n") + "\n").utf8).write(to: errorFile(for: url), options: .atomic)
    }
    private func errorFile(for url: URL) -> URL { url.deletingPathExtension().appendingPathExtension("error.txt") }

    /// Rewritten when groups or agents change; owner-only, since it holds your prompts and prechecks.
    func writeReadme(_ text: String) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Self.replace(folder.appendingPathComponent("README.md"), with: Data(text.utf8))
    }
    func writeState(_ state: State) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(state) { Self.replace(folder.appendingPathComponent("state.json"), with: data) }
    }
    var toolFolder: URL { folder.appendingPathComponent("bin") }
    /// The `afk` command that AFK's terminals find in their PATH.
    func writeTool() {
        try? FileManager.default.createDirectory(at: toolFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Self.replace(toolFolder.appendingPathComponent("afk"), with: Data(Self.tool.utf8), mode: 0o700)
    }
    static let tool = #"""
        #!/bin/sh
        # Written by AFK. Changes AFK from a terminal and says whether it worked.
        folder=$(cd "$(dirname "$0")/.." && pwd) || exit 1
        usage() {
          echo "afk state            what is open, as JSON"
          echo "afk help             every change you can make"
          echo "afk change '<json>'  organize terminals, groups, bots and the look"
          echo "afk run '<json>'     the same, and may also carry commands to execute"
          echo "afk ask '<json>'     asks the user a short question and waits for the answer"
          echo "afk notify '<json>'  tells the user something short, without waiting"
          echo "afk answer <id>      the answer to an earlier question, if there is one"
          echo "afk cancel <id>      withdraws a question"
        }
        send() {
          kind=$1; shift
          if [ $# -gt 0 ]; then text=$1; elif [ -t 0 ]; then usage; exit 2; else text=$(cat); fi
          name="$kind-${id:-$$-$(date +%s)}"; umask 077
          printf '%s\n' "$text" > "$folder/.$name" && mv "$folder/.$name" "$folder/$name.json" || exit 1
          tries=0
          while [ -e "$folder/$name.json" ]; do
            if [ $tries -ge 100 ]; then rm -f "$folder/$name.json"; echo "AFK did not answer. Is it open?" >&2; exit 1; fi
            tries=$((tries + 1)); sleep 0.1
          done
          [ -e "$folder/$name.json.rejected" ] || return 0
          sleep 0.2; cat "$folder/$name.error.txt" >&2
          rm -f "$folder/$name.json.rejected" "$folder/$name.error.txt"; exit 1
        }
        valid() { case $1 in ""|*[!A-Za-z0-9-]*) return 1 ;; esac; }
        # Reading an answer removes it, which tells AFK it arrived.
        answer() {
          file="$folder/Decisions/$question.json"
          [ -e "$file" ] || return 2
          text=$(cat "$file") && rm -f "$file"; printf '%s\n' "$text"
          case $text in *'"outcome":"answered"'*) exit 0 ;; *) exit 3 ;; esac
        }
        # Everything that started this command. Once any of it is gone nobody would read the answer, so it is left for AFK.
        parents() {
          pid=$PPID; list=; count=0
          while [ "${pid:-1}" -gt 1 ]; do
            list="${list:+$list,}$pid"; count=$((count + 1)); pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
          done
        }
        heard() { [ $count -eq 0 ] || [ "$(ps -o pid= -p "$list" | wc -l)" -eq $count ]; }
        session=; if valid "$AFK_SESSION"; then session="-$AFK_SESSION"; fi
        case $1 in
          state) cat "$folder/state.json" ;;
          help) cat "$folder/README.md" ;;
          change|run) id=; send "$@"; echo "Done." ;;
          notify) shift; id="$(uuidgen)$session"; send notify "$@"; echo "Done." ;;
          ask)
            shift; parents; question=$(uuidgen); id="$question$session"; send ask "$@"
            echo "Waiting for the user. Question id: $question" >&2
            while heard; do answer; sleep 1; done; exit 1 ;;
          answer) valid "$2" || { usage; exit 2; }; question=$2; answer; echo "Not answered yet." >&2; exit 2 ;;
          cancel) valid "$2" || { usage; exit 2; }; id=$2; send cancel "{}"; echo "Done." ;;
          *) usage; exit 2 ;;
        esac

        """#
    static func replace(_ url: URL, with data: Data, mode: Int = 0o600) {
        guard (try? Data(contentsOf: url)) != data else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    static func readme(folder: URL, groups: [SessionGroup], agents: [ScheduledAgent], customizeFolder: URL? = nil) -> String {
        let clock = { (time: Int) in String(format: "%02d:%02d", time / 60, time % 60) }
        let days = { (set: Set<Int>) -> String in
            set == ScheduledAgent.everyDay ? "daily" : set == ScheduledAgent.weekdaysOnly ? "weekdays" : set.sorted().map { dayNames[$0 - 1] }.joined(separator: ", ")
        }
        var lines = [
            "# Changing AFK from Claude Code",
            "",
            "In an AFK terminal, use the `afk` command. Elsewhere it is `\(folder.path)/bin/afk`.",
            "",
            "- `afk state` prints every profile, group, open session and bot with its id, name and activity (`working`, `ready` or `idle`), and the questions waiting. Run it first.",
            "- `afk change '<json>'` applies one change, or a list of up to \(maxItems) in order: `[{…}, {…}]`. It prints `Done.`, or why not; in a list the rest is still applied. It also reads the JSON from standard input.",
            "- `afk run '<json>'` is the same for changes that carry a command to execute: `command`, `precheck` or `actions`, or that move an existing command to another `folder`. Claude Code asks the user first.",
            "",
            "Do what the user asked without asking again, all of it in one list. Your own terminal's session id is in the `AFK_SESSION` environment variable.",
        ] + (customizeFolder.map { ["Colors, layout, extra commands, panels and languages are in \($0.path); its README.md explains them."] } ?? []) + [
            "",
            "Writing the same JSON to a file in this folder also works: AFK deletes it once applied, or renames it to",
            "`<name>.json.rejected` and writes the reason to `<name>.error.txt`.",
            "",
            "## Asking and telling the user",
            "",
            "`afk ask '<json>'` shows a question on the Mac and the iPhone and waits. Run it as a background command, so you are told when it ends; it can take hours.",
            "",
            "```json",
            "{\"title\": \"Merge PR #42?\", \"detail\": \"CI is green and Ana approved. It changes the login timeout.\", \"recommended\": \"yes\", \"link\": \"https://github.com/acme/api/pull/42\", \"key\": \"pr-42\"}",
            "```",
            "",
            "- Yes or no is the default. `\"options\": [\"Now\", \"Tonight\"]` offers 2 to 6 answers, `\"multiple\": true` lets the user pick several, `\"ok\": true` only asks to confirm they read it.",
            "- `title` is the decision itself, at most \(Decision.titleLimit) characters. `detail` is what they need to decide, at most \(Decision.detailLimit). `key` names the subject: asking again with it replaces the waiting question.",
            "- `urgent` also shows it during the user's quiet hours; `expires` is in minutes (a day by default).",
            "- It prints `{\"answer\":\"yes\",\"outcome\":\"answered\",…}` and exits 0. Exit 3 means the user did not decide (`dismissed`, `expired`, `withdrawn`): that is not a yes.",
            "- If your command stopped waiting, `afk answer <id>` prints the answer once. A bot is opened again with it instead.",
            "- `afk cancel <id>` withdraws a question that no longer matters, for example because the user answered in the terminal.",
            "- `afk notify '{\"title\": \"Deploy finished\", \"detail\": \"…\"}'` needs no answer.",
            "",
            "Interrupt only for a decision that blocks you or news the user would want right now. Progress, routine results and",
            "\"nothing found\" stay in the terminal. Never ask what you can find out yourself, and never put secrets in a question.",
            "When and how these appear is `notifications` in `afk.json`.",
            "",
            "## Bots",
            "",
            "A bot is a named Claude Code conversation that is always in the sidebar and always does the same job.",
            "",
            "```json",
            "{",
            "  \"type\": \"bot\",",
            "  \"name\": \"PR reviews\",",
            "  \"instructions\": \"Find open PRs where my review is requested and draft a verdict for each. Never post without asking.\",",
            "  \"task\": \"Check for new review requests.\",",
            "  \"folder\": \"~/work\",",
            "  \"every\": 30, \"time\": \"08:00\", \"until\": \"18:00\", \"days\": [\"weekdays\"],",
            "  \"precheck\": \"gh search prs --review-requested=@me --state=open --json url --jq '.[].url' | grep -q .\",",
            "  \"symbol\": \"checklist\", \"color\": \"#7AA2F7\", \"profile\": \"Work\"",
            "}",
            "```",
            "",
            "- Only `name` and `instructions` are required. `instructions` joins Claude Code's system prompt; `task` is what each run sends.",
            "- Schedule: `time` alone runs once a day; `every` (5 to 1440 minutes) repeats between `time` and `until`. Without them it only runs when asked.",
            "- `precheck` runs first in the bot's folder; Claude only starts when it exits 0, so a quiet check costs nothing.",
            "- To change a bot, add its `id` and only the fields that change. An empty string clears `task`, `precheck`, `folder`, `time` or `until`; `\"every\": 0` stops repeating.",
            "- With its `id`: `\"run\": true` runs its task now, `\"open\": true` opens its terminal, `\"restart\": true` starts a new conversation, `\"delete\": true` removes it. Only delete one the user named.",
            "- Changing `instructions` or `folder` starts a new conversation.",
            "",
            "## Groups",
            "",
            "`{\"type\": \"group\", \"name\": \"API\", \"color\": \"teal\", \"symbol\": \"cloud\", \"folder\": \"~/work/api\", \"command\": \"claude\", \"profile\": \"Work\"}`",
            "",
            "Add `id` to change one. `color` is \(SessionGroup.colors.joined(separator: ", ")) or `#RRGGBB`; `symbol` is any SF Symbol name; `emoji` replaces it.",
            "New terminals in the group start in `folder` and run `command`.",
            "`\"position\": 1` puts it first. `\"delete\": true` removes the group; its terminals stay open, in no group.",
            "`id` is required to change or delete one.",
            "A new profile is `{\"type\": \"profile\", \"name\": \"Client\"}`.",
            "",
            "## Sessions",
            "",
            "- Open one: `{\"type\": \"session\", \"name\": \"Fix login\", \"group\": \"API\", \"prompt\": \"…\"}` starts Claude Code with that prompt; use `command` for any other command, or neither for a plain shell.",
            "- Change one: add its `id` and `name`, `group` (a name or id; `\"\"` takes it out of its group), `profile`, `position` (1 is first) or `hidden`.",
            "- Close one: `{\"type\": \"session\", \"id\": \"…\", \"close\": true}`. A terminal that is working is only closed with `\"force\": true`; use it when the user knows. To close your own, do everything else first and add `force`.",
            "- `\"show\": true` brings it to the front on the Mac.",
            "- `\"main\": true` makes it the group's main session, listed first in its own color. Useful for the one that coordinates the others.",
            "",
            "## Look",
            "",
            "`{\"type\": \"look\", \"accent\": \"#7AA2F7\", \"sidebar\": {\"density\": \"compact\"}}` changes only those settings of `afk.json`; `null` returns one to AFK's own.",
            "",
            "## Scheduled agents",
            "",
            "AFK opens a terminal in the agent's group at the set time, in the group's start folder, and runs",
            "`claude --session-id <uuid> '<prompt>'` there. The run is an ordinary AFK session: the user can watch",
            "it or keep talking to Claude from the Mac or the iPhone. Runs only happen while the Mac is awake and",
            "AFK is open; a missed run happens once when it comes back, up to 6 hours late.",
            "",
            "### Add or change an agent",
            "",
            "Send it with `afk`, or write one JSON file per agent into this folder (\(folder.path)), for example `k8s-review.json`:",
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
            "- `id`: only to change an existing agent, with just the fields that change; copy it from the list below. Leave it out to create one.",
            "- With `\"type\": \"agent\"` and its `id`: `\"run\": true` runs it now, `\"delete\": true` removes it.",
            "- The prompt is sent as Claude Code's first message, so it should say what to do and where to write results.",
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
            "## Current groups",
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
