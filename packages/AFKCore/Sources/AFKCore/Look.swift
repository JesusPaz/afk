import Foundation

/// How AFK looks and which extra commands it offers, read from `afk.json` so a person, or Claude Code,
/// can change the app without building it. Nil always means AFK's own default.
public struct Look: Codable, Equatable {
    public struct Terminal: Codable, Equatable {
        public var background: String?
        public var foreground: String?
        public var cursor: String?
        /// The sixteen ANSI colors, or nil for the default palette.
        public var ansi: [String]?
        public var font: String?
        public var fontSize: Double?
        public var margin: Double?
        public var cornerRadius: Double?
        public init() {}
    }
    public struct Sidebar: Codable, Equatable {
        public var density: Density?
        public var sections: [Section]?
        public var activity: Activity?
        public var elapsed: Bool?
        public var emptyGroups: Bool?
        public init() {}
    }
    public enum Density: String, Codable, CaseIterable { case compact, regular, large }
    public enum Section: String, Codable, CaseIterable { case bots, terminals, groups }
    public enum Activity: String, Codable, CaseIterable { case bars, dot, text }
    /// A command the person can run with one click.
    public struct Action: Codable, Equatable, Identifiable {
        public enum Target: String, Codable { case new, current }
        public var id: String
        public var title: String
        public var symbol: String
        /// Empty when sent to a phone: commands never leave the Mac.
        public var command: String
        public var target: Target
        public var directory: String?
        public init(id: String, title: String, symbol: String = "bolt", command: String, target: Target = .new, directory: String? = nil) {
            self.id = id; self.title = title; self.symbol = symbol; self.command = command; self.target = target; self.directory = directory
        }
    }
    /// When and how Claude Code may interrupt. Nil means AFK's own default.
    public struct Notifications: Codable, Equatable {
        public var enabled: Bool?
        /// Short messages that need no answer.
        public var notices: Bool?
        public var sound: Bool?
        public var noticesPerHour: Int?
        /// Minutes after midnight. Both or neither; `quietTo` before `quietFrom` runs past midnight.
        public var quietFrom: Int?
        public var quietTo: Int?
        /// Names or ids of bots and terminals that may not interrupt.
        public var muted: [String]?
        /// The person's own command, run for each alert, such as one that forwards it to another app.
        public var command: String?
        public init() {}
        public func isQuiet(_ date: Date, calendar: Calendar = .current) -> Bool {
            guard let quietFrom, let quietTo else { return false }
            let now = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
            return quietFrom <= quietTo ? (quietFrom..<quietTo).contains(now) : now >= quietFrom || now < quietTo
        }
    }
    public var accent: String?
    public var main: String?
    public var ready: String?
    public var phone: String?
    /// How strongly the window takes the selected group's color, 0 to 1.
    public var tint: Double?
    /// A fixed window color instead of the group's.
    public var window: String?
    public var overviewColumns: Int?
    public var terminal = Terminal()
    public var sidebar = Sidebar()
    /// Replacement titles for AFK's own words.
    public var names: [String: String] = [:]
    public var actions: [Action] = []
    /// Optional, so a phone still reads the look of a Mac that predates it.
    public var notifications: Notifications?
    public static let nameKeys = ["bots", "terminals", "main", "overview"]
    public static let actionLimit = 24
    public init() {}

    public var density: Density { sidebar.density ?? .regular }
    public var sections: [Section] {
        let chosen = sidebar.sections ?? [.bots, .terminals, .groups]
        return chosen + Section.allCases.filter { !chosen.contains($0) }
    }
    /// What a phone may see: the look and the names of the actions, never their commands or folders.
    public var forPhone: Look {
        var look = self
        look.notifications = nil
        look.actions = actions.filter { $0.target == .new }.map { Action(id: $0.id, title: $0.title, symbol: $0.symbol, command: "") }
        return look
    }

    /// Reads what it can and explains the rest, so one mistake never discards the whole file.
    public static func parse(_ data: Data) -> (look: Look, problems: [String])? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var look = Look(), problems: [String] = [], notifications = Notifications()
        /// `apply` returns false when the value is not valid.
        func read(_ object: [String: Any], _ prefix: String, _ fields: [String: (needs: String, apply: (Any) -> Bool)]) {
            for (key, value) in object.sorted(by: { $0.key < $1.key }) {
                guard let field = fields[key] else { problems.append("\(prefix)\(key): unknown setting"); continue }
                if !field.apply(value) { problems.append("\(prefix)\(key): \(field.needs)") }
            }
        }
        func color(_ set: @escaping (String) -> Void) -> (String, (Any) -> Bool) {
            ("must be a color like \"#A8C4FF\"", { guard let text = $0 as? String, SessionGroup.rgb(text) != nil else { return false }; set(text); return true })
        }
        func number(_ range: ClosedRange<Double>, _ set: @escaping (Double) -> Void) -> (String, (Any) -> Bool) {
            ("must be a number from \(range.lowerBound.formatted(.number.locale(Locale(identifier: "en")))) to \(range.upperBound.formatted(.number.locale(Locale(identifier: "en"))))",
             { guard let value = $0 as? Double, range.contains(value) else { return false }; set(value); return true })
        }
        func flag(_ set: @escaping (Bool) -> Void) -> (String, (Any) -> Bool) {
            ("must be true or false", { guard let value = $0 as? Bool else { return false }; set(value); return true })
        }
        func choice<T: RawRepresentable & CaseIterable>(_ type: T.Type, _ set: @escaping (T) -> Void) -> (String, (Any) -> Bool) where T.RawValue == String {
            ("must be one of " + T.allCases.map(\.rawValue).joined(separator: ", "),
             { guard let value = ($0 as? String).flatMap(T.init(rawValue:)) else { return false }; set(value); return true })
        }
        func section(_ prefix: String, _ fields: [String: (needs: String, apply: (Any) -> Bool)]) -> (String, (Any) -> Bool) {
            ("must be an object", { guard let inner = $0 as? [String: Any] else { return false }; read(inner, prefix + ".", fields); return true })
        }
        func clock(_ value: Any) -> Int? {
            let parts = ((value as? String) ?? "").split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
            guard parts.count == 2, let hour = parts[0], let minute = parts[1], (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
            return hour * 60 + minute
        }
        let quiet: (needs: String, apply: (Any) -> Bool) = ("must be like {\"from\": \"22:00\", \"to\": \"07:00\"}", {
            guard let hours = $0 as? [String: Any], hours.count == 2, let from = hours["from"].flatMap(clock), let to = hours["to"].flatMap(clock), from != to else { return false }
            notifications.quietFrom = from; notifications.quietTo = to; return true
        })
        let muted: (needs: String, apply: (Any) -> Bool) = ("must list names or ids of bots and terminals", {
            guard let names = $0 as? [String], names.count <= 64 else { return false }
            notifications.muted = names; return true
        })
        let forward: (needs: String, apply: (Any) -> Bool) = ("must be a one-line command", {
            guard let text = ($0 as? String)?.trimmingCharacters(in: .whitespaces), !text.isEmpty, text.count <= 1024, !text.contains(where: \.isNewline) else { return false }
            notifications.command = text; return true
        })
        let notificationFields: [String: (needs: String, apply: (Any) -> Bool)] = [
            "enabled": flag { notifications.enabled = $0 }, "notices": flag { notifications.notices = $0 }, "sound": flag { notifications.sound = $0 },
            "noticesPerHour": number(0...60) { notifications.noticesPerHour = Int($0) },
            "quiet": quiet, "muted": muted, "command": forward,
        ]
        read(object, "", [
            "notifications": section("notifications", notificationFields),
            "accent": color { look.accent = $0 }, "main": color { look.main = $0 },
            "ready": color { look.ready = $0 }, "phone": color { look.phone = $0 }, "window": color { look.window = $0 },
            "tint": number(0...1) { look.tint = $0 },
            "overviewColumns": number(1...6) { look.overviewColumns = Int($0) },
            "terminal": section("terminal", [
                "background": color { look.terminal.background = $0 }, "foreground": color { look.terminal.foreground = $0 },
                "cursor": color { look.terminal.cursor = $0 },
                "ansi": ("must be 16 colors like \"#A8C4FF\"", {
                    guard let list = $0 as? [String], list.count == 16, list.allSatisfy({ SessionGroup.rgb($0) != nil }) else { return false }
                    look.terminal.ansi = list; return true
                }),
                "font": ("must be an installed font's PostScript name", {
                    guard let name = $0 as? String, !name.isEmpty, name.count <= 100 else { return false }
                    look.terminal.font = name; return true
                }),
                "fontSize": number(8...32) { look.terminal.fontSize = $0 },
                "margin": number(0...40) { look.terminal.margin = $0 },
                "cornerRadius": number(0...40) { look.terminal.cornerRadius = $0 },
            ]),
            "sidebar": section("sidebar", [
                "density": choice(Density.self) { look.sidebar.density = $0 },
                "activity": choice(Activity.self) { look.sidebar.activity = $0 },
                "elapsed": flag { look.sidebar.elapsed = $0 },
                "emptyGroups": flag { look.sidebar.emptyGroups = $0 },
                "sections": ("must list bots, terminals and groups in the order you want", {
                    let values = ($0 as? [String])?.map(Section.init(rawValue:)) ?? [nil]
                    guard !values.contains(where: { $0 == nil }), Set(values).count == values.count else { return false }
                    look.sidebar.sections = values.compactMap { $0 }; return true
                }),
            ]),
            "names": ("must be an object with any of " + nameKeys.joined(separator: ", "), {
                guard let names = $0 as? [String: String], names.keys.allSatisfy(nameKeys.contains) else { return false }
                look.names = names.compactMapValues { SessionMetadata.clean($0) }; return true
            }),
            "actions": ("must be a list of at most \(actionLimit) actions", {
                guard let list = $0 as? [[String: Any]], list.count <= actionLimit else { return false }
                for (index, item) in list.enumerated() {
                    let command = (item["command"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
                    let symbol = item["symbol"] as? String ?? "bolt", target = item["target"] as? String ?? "new"
                    guard let title = SessionMetadata.clean(item["title"] as? String), !command.isEmpty, command.count <= 1024,
                          !command.contains(where: \.isNewline), SessionGroup.isSymbol(symbol), let place = Action.Target(rawValue: target) else {
                        problems.append("actions[\(index)]: needs a title and a one-line command; target is new or current"); continue
                    }
                    let id = item["id"] as? String ?? title
                    guard !look.actions.contains(where: { $0.id == id }) else { problems.append("actions[\(index)]: repeats the id \(id)"); continue }
                    look.actions.append(Action(id: id, title: title, symbol: symbol, command: command, target: place, directory: item["folder"] as? String))
                }
                return true
            }),
        ])
        if notifications != Notifications() { look.notifications = notifications }
        return (look, problems)
    }
}
