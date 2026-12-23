#if os(macOS)
import Foundation
import AFKCore

/// Everything about AFK that changes without building it. A person, or Claude Code, edits files in one
/// folder and AFK reads them again as soon as they change.
@MainActor
public final class Customizer: ObservableObject {
    /// A page of the person's own beside the terminal.
    public struct Panel: Identifiable, Equatable {
        public let id: String
        public let html: String
        public var title: String { id }
    }
    public static var defaultFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AFK/Customize")
    }
    static let maxPanels = 12
    static let maxPanelBytes = 1024 * 1024

    public let folder: URL
    private let agentFolder: URL?
    /// Every Claude Code account folder on this Mac.
    private let claudeFolders: () -> [URL]
    @Published public private(set) var look = Look()
    @Published public private(set) var problems: [String] = []
    @Published public private(set) var panels: [Panel] = []
    /// Bot templates added as files, on top of the ones AFK ships.
    @Published public private(set) var templates: [Bot] = []
    /// Changes when a translation is added, so open windows draw their text again.
    @Published public private(set) var languageRevision = 0
    private var stamps: [String: String] = [:]
    public var file: URL { folder.appendingPathComponent("afk.json") }
    private var problemFile: URL { folder.appendingPathComponent("afk.error.txt") }

    public convenience init(folder: URL, agentFolder: URL? = nil) {
        self.init(folder: folder, agentFolder: agentFolder) { ClaudeSession.roots.map { $0.deletingLastPathComponent() } }
    }
    init(folder: URL, agentFolder: URL?, claudeFolders: @escaping () -> [URL]) {
        self.folder = folder; self.agentFolder = agentFolder; self.claudeFolders = claudeFolders
        for name in ["", "Panels", "Templates", "Languages"] {
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        writeReadme(); refresh()
        // A skill installed by an earlier version learns what this one can do.
        for file in claudeFolders().map(Self.skillFile) where Self.isOurs(file) { try? Data(skill.utf8).write(to: file, options: .atomic) }
    }

    /// True when the files under `path` changed since the last look.
    private func changed(_ path: String, _ type: String) -> [URL]? {
        let root = folder.appendingPathComponent(path)
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let files = path.hasSuffix(".json") ? [root] : ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? [])
            .filter { $0.pathExtension == type }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var found: [URL] = [], stamp = ""
        for file in files {
            // URLs remember their attributes; a fresh one reads them again.
            guard let values = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            found.append(file)
            stamp += "\(file.lastPathComponent)|\(values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0)|\(values.fileSize ?? 0)\n"
        }
        guard stamps[path] != stamp else { return nil }
        stamps[path] = stamp; return found
    }
    private func read(_ url: URL, limit: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    public func refresh() {
        if let files = changed("afk.json", "json") { readLook(files.first) }
        if let files = changed("Panels", "html") {
            panels = files.prefix(Self.maxPanels).compactMap { file in
                read(file, limit: Self.maxPanelBytes).map { Panel(id: file.deletingPathExtension().lastPathComponent, html: String(decoding: $0, as: UTF8.self)) }
            }
        }
        if let files = changed("Templates", "json") {
            templates = files.prefix(64).compactMap { file in
                guard let data = read(file, limit: AgentInbox.maxBytes), let item = try? JSONDecoder().decode(BotFile.self, from: data),
                      case .success(var bot) = item.bot(changing: nil) else { return nil }
                bot.id = "template:" + file.deletingPathExtension().lastPathComponent
                return bot
            }
        }
        if changed("Languages", "json") != nil {
            let before = L10n.added
            L10n.loadAdded(from: folder.appendingPathComponent("Languages"))
            if L10n.added != before { languageRevision += 1 }
        }
    }
    private func readLook(_ file: URL?) {
        guard let file else { look = Look(); report([]); return }
        // A file caught half-written, or broken, keeps the look you had.
        guard let data = read(file, limit: 256 * 1024), let parsed = Look.parse(data) else { report(["afk.json is not valid JSON; AFK kept the previous look."]); return }
        if look != parsed.look { look = parsed.look }
        report(parsed.problems)
    }
    /// Changes some settings of `afk.json` and leaves the rest; null removes one. Nil when done, or why not.
    @discardableResult public func change(_ changes: [String: Any]) -> String? {
        func merged(_ old: [String: Any], _ new: [String: Any]) -> [String: Any] {
            new.reduce(into: old) { result, item in
                if item.value is NSNull { result.removeValue(forKey: item.key) }
                else if let inner = item.value as? [String: Any] { result[item.key] = merged(result[item.key] as? [String: Any] ?? [:], inner) }
                else { result[item.key] = item.value }
            }
        }
        let exists = FileManager.default.fileExists(atPath: file.path)
        guard let current = exists ? read(file, limit: 256 * 1024).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) : [:] else {
            return "afk.json is not valid JSON. Fix it first."
        }
        guard let data = try? JSONSerialization.data(withJSONObject: merged(current, changes), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let before = Look.parse((try? JSONSerialization.data(withJSONObject: current)) ?? Data()), let after = Look.parse(data) else { return "Those settings are not valid." }
        let found = after.problems.filter { !before.problems.contains($0) }
        guard found.isEmpty else { return found.joined(separator: "; ") }
        do { try data.write(to: file, options: .atomic) } catch { return "AFK could not write afk.json." }
        refresh(); return nil
    }
    private func report(_ found: [String]) {
        if problems != found { problems = found }
        if found.isEmpty { try? FileManager.default.removeItem(at: problemFile) }
        else { try? Data((found.joined(separator: "\n") + "\n").utf8).write(to: problemFile, options: .atomic) }
    }
    /// Back to AFK's own look. The file is kept beside it in case you want it back.
    public func reset() {
        let previous = folder.appendingPathComponent("afk.previous.json.bak")
        try? FileManager.default.removeItem(at: previous)
        try? FileManager.default.moveItem(at: file, to: previous)
        refresh()
    }

    private static func skillFile(_ root: URL) -> URL { root.appendingPathComponent("skills/afk/SKILL.md") }
    private static let skillMark = "<!-- Written by AFK. Turning the option off in AFK removes this file. -->"
    /// A skill of the same name that the person wrote is never shown as ours, replaced or removed.
    private static func isOurs(_ file: URL) -> Bool { (try? String(contentsOf: file, encoding: .utf8))?.contains(skillMark) == true }
    public var claudeKnowsAFK: Bool { claudeFolders().contains { Self.isOurs(Self.skillFile($0)) } }
    private static func settings(_ root: URL) -> URL { root.appendingPathComponent("settings.json") }
    /// Settings files AFK could not edit, for the person to do it by hand.
    @Published public private(set) var unchangedSettings: [String] = []
    /// The skill is there without its permissions, as an earlier version left it, so Claude Code would keep asking.
    public var lacksPermissions: Bool {
        claudeFolders().contains { Self.isOurs(Self.skillFile($0)) && !ClaudePermissions.granted(in: Self.settings($0)) }
    }
    public static var claudeRules: String { ClaudePermissions.rules.joined(separator: ", ") }
    /// Adds or removes a Claude Code skill, so any session can change AFK when asked.
    public func setClaudeKnowsAFK(_ on: Bool) {
        for root in claudeFolders() {
            let file = Self.skillFile(root), directory = file.deletingLastPathComponent()
            if on {
                guard !FileManager.default.fileExists(atPath: file.path) || Self.isOurs(file) else { continue }
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? Data(skill.utf8).write(to: file, options: .atomic)
            } else if Self.isOurs(file) { try? FileManager.default.removeItem(at: file); rmdir(directory.path) }
            let settings = Self.settings(root)
            unchangedSettings.removeAll { $0 == settings.path }
            if !ClaudePermissions.set(on, in: settings) { unchangedSettings.append(settings.path) }
        }
        objectWillChange.send()
    }
    var skill: String {
        """
        ---
        name: afk
        description: Change the AFK terminal app this session may be running in. Use when the user asks to change AFK's colors, layout, buttons, panels or language, to create or edit AFK bots, groups or scheduled agents, to open, close, rename, group, move, hide or show AFK terminals and sessions, or to make a session a group's main session. Also use it to ask the user for a decision or approval, or to tell them something important, when they may not be looking at this terminal, and when they ask to be notified.
        ---

        Use the `afk` command. Do what the user asked in one go, without asking again, then say what changed.

        1. `afk state` lists every group, session and bot with its id. `$AFK_SESSION` is this terminal's own.
        2. `afk change '<json>'` applies one change or a list, and prints `Done.` or why not:

        ```json
        [
          {"type": "group", "name": "API", "color": "teal"},
          {"type": "session", "id": "…", "name": "Fix login", "group": "API"},
          {"type": "session", "id": "…", "close": true}
        ]
        ```

        To reach the user on their Mac and iPhone, run `afk ask` as a background command; it ends when they answer:

        ```sh
        afk ask '{"title": "Merge PR #42?", "detail": "CI is green. It changes the login timeout.", "key": "pr-42"}'
        ```

        Yes or no by default; `"options": ["Now", "Tonight"]` for a choice, `"multiple": true` for several, `"ok": true` to confirm. Only a yes is a yes: exit 3 means they did not decide. `afk notify '{"title": "…"}'` needs no answer. Interrupt only for a decision that blocks you or news they would want right now; routine results stay in the terminal.

        `afk help` explains every field: groups, profiles, order, main sessions, bots, scheduled agents, look. Read it before anything not shown here. Changes that carry a command to execute go through `afk run`, which asks the user.

        Panels, bot templates and languages are files: `\(folder.path)/README.md`. Outside AFK's terminals the command is `\(agentFolder?.path ?? folder.path)/bin/afk`; the guide is `\(agentFolder?.path ?? folder.path)/README.md`.

        \(Self.skillMark)

        """
    }

    public func writeReadme() {
        AgentInbox.replace(folder.appendingPathComponent("README.md"), with: Data(readme.utf8))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(L10n.english) { AgentInbox.replace(folder.appendingPathComponent("strings.en.json"), with: data) }
    }
    var readme: String {
        """
        # Making AFK yours

        AFK reads this folder again as soon as a file changes. Nothing needs building or restarting, and deleting a file
        brings back AFK's own behavior. Bots, groups and sessions are changed in \(agentFolder?.path ?? "the Agents folder") instead.

        ## afk.json: look, layout and commands

        Every field is optional. This example shows all of them:

        ```json
        {
          "accent": "#7AA2F7",
          "main": "#E0AF68",
          "ready": "#7AA2F7",
          "phone": "#E0AF68",
          "tint": 0.5,
          "window": "#1A1B26",
          "overviewColumns": 3,
          "terminal": {
            "background": "#1A1B26", "foreground": "#C0CAF5", "cursor": "#C0CAF5",
            "ansi": ["#15161E", "#F7768E", "#9ECE6A", "#E0AF68", "#7AA2F7", "#BB9AF7", "#7DCFFF", "#A9B1D6",
                     "#414868", "#F7768E", "#9ECE6A", "#E0AF68", "#7AA2F7", "#BB9AF7", "#7DCFFF", "#C0CAF5"],
            "font": "JetBrainsMono-Regular", "fontSize": 14, "margin": 10, "cornerRadius": 12
          },
          "sidebar": {
            "density": "regular", "sections": ["bots", "terminals", "groups"],
            "activity": "bars", "elapsed": true, "emptyGroups": true
          },
          "names": {"bots": "Team", "terminals": "Shells", "main": "Lead", "overview": "Everything"},
          "actions": [
            {"title": "Run tests", "symbol": "checkmark.circle", "command": "swift test", "target": "current"},
            {"title": "Logs", "symbol": "text.alignleft", "command": "kubectl logs -f deploy/api", "folder": "~/work"}
          ],
          "notifications": {
            "enabled": true, "notices": true, "sound": true, "noticesPerHour": 6,
            "quiet": {"from": "22:00", "to": "07:00"}, "muted": ["AWS costs"],
            "command": "curl -s -H \\"Title: $AFK_SOURCE\\" -d \\"$AFK_TITLE\\" https://ntfy.example.com/my-topic"
          }
        }
        ```

        - Colors are `#RRGGBB`. `main` marks main sessions, `ready` finished work, `phone` that an iPhone is typing.
        - `tint` (0 to 1) is how much the window takes the selected group's color; `window` fixes one color instead.
        - `density`: compact, regular, large. `activity`: bars, dot, text. `font` is an installed font's PostScript name.
        - `actions` appear under the bolt button. `target` is `new` (opens a terminal) or `current` (types into the selected one). `new` actions also show on trusted iPhones.
        - `notifications`: what may interrupt you. `notices` are messages without a question, at most `noticesPerHour` from each bot or terminal. In `quiet` hours questions wait in the list and are shown when they end, except urgent ones. `muted` lists bots and terminals, by name or id, that may not interrupt.
        - `notifications.command` also runs for each alert, for example to forward it to another app. It gets `AFK_TITLE`, `AFK_DETAIL`, `AFK_SOURCE`, `AFK_KIND`, `AFK_OPTIONS` and `AFK_LINK` in its environment; always quote them. Whoever receives it can read the question. Set it through `afk run`.
        - The look also applies on the iPhone, except the font and panels.
        - Keep text readable: at least 4.5:1 contrast between foreground and background.

        Mistakes never break AFK: valid fields apply and `afk.error.txt` explains the rest. Check it after every change.

        ## Panels: your own views

        Each `Panels/<Name>.html` becomes a panel beside the terminal. It is one self-contained page: inline CSS and
        JavaScript, images as data: URIs, no network and no other files. Up to \(Self.maxPanels) panels of 1 MB. AFK gives it:

        - `afk.state`: `{profile, selected, groups, sessions, bots, actions, look}`. Sessions and bots have `id`, `name`,
          `activity` (`working`, `ready`, `idle`) and `group`. Never terminal contents.
        - `window.addEventListener("afk", () => draw(afk.state))` fires when it changes; draw once at load too.
        - `afk.open(sessionId)`, `afk.openBot(botId)`, `afk.runBot(botId)` and `afk.run(actionId)`.

        ## Templates: bots to start from

        Each `Templates/<name>.json` adds a template to New bot, in the same format as a bot in the other folder's README.

        ## Languages

        AFK ships English and Spanish. To add another, or change any wording, write `Languages/<code>.json` (such as `fr.json` or `pt.json`)
        with `{"key": "translation"}`. Copy the keys exactly from `strings.en.json`, whose values are the English text. Keep every
        `%@`, `%d` and `%lld` in the same order; a translation that changes them is ignored, and missing ones stay in English.
        Menus take the new language the next time AFK opens. The iPhone app uses only the languages it ships with.

        """
    }
}
#endif
