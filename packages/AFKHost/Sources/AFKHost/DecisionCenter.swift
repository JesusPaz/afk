#if os(macOS)
import Foundation
import AFKCore

/// A question or notice as Claude Code writes it. A field AFK does not know is a mistake, not something
/// to skip: a question that lost its options would be read as a yes or no.
struct DecisionRequest {
    private static let fields: Set<String> = ["title", "detail", "options", "multiple", "ok", "recommended", "link", "key", "urgent", "expires"]
    private struct Body: Decodable {
        var title: String, detail: String?, options: [String]?, multiple: Bool?, ok: Bool?
        var recommended: String?, link: String?, key: String?, urgent: Bool?, expires: Int?
    }
    private let body: Body
    init?(data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], Self.fields.isSuperset(of: object.keys),
              let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        self.body = body
    }
    /// One line without the characters that could make a text read as something else.
    private static func line(_ text: String?) -> String? {
        let words = (text ?? "").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        let shown = String(String.UnicodeScalarView(words.unicodeScalars.filter {
            $0.value == 0x200D || ![.control, .format].contains($0.properties.generalCategory)
        }))
        return shown.isEmpty ? nil : shown
    }
    func decision(id: String, notice: Bool, now: Date) -> Decision? {
        guard let title = Self.line(body.title), title.count <= Decision.titleLimit else { return nil }
        let detail = Self.line(body.detail), options = (body.options ?? []).compactMap(Self.line), minutes = body.expires ?? 24 * 60
        guard (detail?.count ?? 0) <= Decision.detailLimit, (1...10080).contains(minutes) else { return nil }
        let kind: Decision.Kind
        if notice {
            guard body.options == nil, body.multiple != true, body.ok != true, body.recommended == nil else { return nil }
            kind = .notice
        } else if let given = body.options {
            guard body.ok != true, options.count == given.count, Decision.optionCount.contains(options.count), Set(options).count == options.count,
                  options.allSatisfy({ $0.count <= Decision.optionLimit }) else { return nil }
            kind = body.multiple == true ? .multiple : .choice
        } else {
            guard body.multiple != true else { return nil }
            kind = body.ok == true ? .ok : .yesNo
        }
        var decision = Decision(id: id, kind: kind, title: title, detail: detail, options: options, source: "", created: now, expires: now.addingTimeInterval(Double(minutes * 60)))
        if let recommended = Self.line(body.recommended) {
            guard decision.options.contains(recommended) else { return nil }
            decision.recommended = recommended
        }
        if let link = body.link {
            guard Decision.webPage(link) != nil else { return nil }
            decision.link = link
        }
        decision.key = Self.line(body.key).map { String($0.prefix(100)) }; decision.urgent = body.urgent == true
        return decision
    }
}

/// What Claude Code asked and told the person, and what they answered. Answers wait as files until the
/// `afk` command that asked collects them.
@MainActor
public final class DecisionCenter {
    static let recentLimit = 50
    static let pendingPerSource = 5
    static let pendingLimit = 40
    static let defaultNoticesPerHour = 6
    /// An `afk ask` that is still waiting reads its answer within a second.
    static let collection: TimeInterval = 5
    static let keepAnswers: TimeInterval = 7 * 86_400

    private struct Saved: Codable { var version = 1, items: [Decision] }
    private struct Answer: Encodable { var title: String, outcome: String, answer: Value?, note: String? }
    private enum Value: Encodable {
        case one(String), many([String])
        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self { case .one(let text): try container.encode(text); case .many(let list): try container.encode(list) }
        }
    }
    private let folder: URL?
    /// Oldest first.
    private(set) var items: [Decision] = []
    var settings: () -> Look.Notifications = { Look.Notifications() }
    var changed: () -> Void = {}
    /// Something to put in front of the person now.
    var alert: ([Decision]) -> Void = { _ in }
    public var pending: [Decision] { items.filter(\.isPending) }
    /// Answered questions and notices, newest first.
    public var recent: [Decision] { items.filter { !$0.isPending }.reversed() }

    init(folder: URL?) {
        self.folder = folder
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        if let data = folder.flatMap({ try? Data(contentsOf: Self.store($0)) }), let saved = try? decoder.decode(Saved.self, from: data), saved.version == 1 { items = saved.items }
    }
    private static func store(_ folder: URL) -> URL { folder.appendingPathComponent("questions.json") }
    private func file(_ id: String) -> URL? { folder?.appendingPathComponent(id + ".json") }
    private func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        AgentInbox.replace(url, with: data)
    }
    private func save() {
        let finished = items.filter { !$0.isPending }
        if finished.count > Self.recentLimit {
            let old = Set(finished.prefix(finished.count - Self.recentLimit).map(\.id))
            items.removeAll { old.contains($0.id) }
        }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        if let folder, let data = try? encoder.encode(Saved(items: items)) { write(data, to: Self.store(folder)) }
        changed()
    }

    func add(_ request: DecisionRequest, call: AgentInbox.Call, source: String, sessionID: String?, botID: String?, now: Date = Date()) -> AgentInbox.Rejection? {
        guard var item = request.decision(id: call.id, notice: call.verb == "notify", now: now), !items.contains(where: { $0.id == call.id }) else { return .badQuestion }
        item.source = source; item.sessionID = sessionID; item.botID = botID
        let settings = settings()
        let names = [source, sessionID, botID].compactMap { $0 }
        guard settings.enabled != false, !(settings.muted ?? []).contains(where: { muted in names.contains { $0.localizedCaseInsensitiveCompare(muted) == .orderedSame } }) else { return .notificationsOff }
        let same = items.filter { botID != nil ? $0.botID == botID : $0.botID == nil && $0.sessionID == sessionID }
        if item.kind == .notice {
            guard settings.notices != false else { return .notificationsOff }
            let lastHour = same.filter { $0.kind == .notice && now.timeIntervalSince($0.created) < 3600 }
            // Told already; saying it twice helps nobody.
            if lastHour.contains(where: { $0.title == item.title && $0.detail == item.detail }) { return nil }
            guard lastHour.count < settings.noticesPerHour ?? Self.defaultNoticesPerHour else { return .tooManyNotices }
            item.outcome = .told; item.resolved = now
            items.append(item); save()
            // Kept in the list, but never worth breaking the quiet hours.
            if !settings.isQuiet(now) { alert([item]) }
            return nil
        }
        let earlier = same.filter { $0.isPending && item.key != nil && $0.key == item.key }.map(\.id)
        guard same.filter(\.isPending).count - earlier.count < Self.pendingPerSource, pending.count - earlier.count < Self.pendingLimit else { return .tooManyQuestions }
        let quiet = settings.isQuiet(now) && !item.urgent
        if quiet { item.held = true }
        for id in earlier { finish(id, .withdrawn, now: now) }
        items.append(item); save()
        if !quiet { alert([item]) }
        return nil
    }

    /// False when it is not waiting any more or that is not one of its answers.
    @discardableResult func answer(_ id: String, _ answer: [String], now: Date = Date()) -> Bool {
        guard let item = items.first(where: { $0.id == id }), item.isPending, item.expires > now, item.accepts(answer) else { return false }
        finish(id, .answered, item.options.filter(answer.contains), now: now); save(); return true
    }
    /// Ends it without an answer, which is never a yes.
    @discardableResult func close(_ id: String, _ outcome: Decision.Outcome, now: Date = Date()) -> Bool {
        guard items.contains(where: { $0.id == id && $0.isPending }) else { return false }
        finish(id, outcome, now: now); save(); return true
    }
    /// Nobody is left to read the answer.
    func withdraw(where gone: (Decision) -> Bool) {
        let ids = pending.filter(gone).map(\.id)
        guard !ids.isEmpty else { return }
        for id in ids { finish(id, .withdrawn, now: Date()) }
        save()
    }
    private func finish(_ id: String, _ outcome: Decision.Outcome, _ answer: [String]? = nil, now: Date) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].outcome = outcome; items[index].answer = answer; items[index].resolved = now; items[index].held = nil
        let item = items[index]
        let value = answer.map { item.kind == .multiple ? Value.many($0) : Value.one($0.first ?? "") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let url = file(id), let data = try? encoder.encode(Answer(title: item.title, outcome: outcome.rawValue, answer: value,
            note: outcome == .answered ? nil : "The user did not decide. Do not treat this as a yes.")) else { return }
        write(data, to: url)
    }

    /// Once a second: what expired, what quiet hours held back, and answers nobody collected.
    func tick(now: Date = Date()) {
        let expired = pending.filter { $0.expires <= now }.map(\.id)
        for id in expired { finish(id, .expired, now: now) }
        var held: [Decision] = []
        if items.contains(where: { $0.held == true }), !settings().isQuiet(now) {
            for index in items.indices where items[index].held == true { items[index].held = nil; held.append(items[index]) }
        }
        if !expired.isEmpty || !held.isEmpty { save() }
        if !held.isEmpty { alert(held) }
    }
    func removeOldAnswers(now: Date = Date()) {
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where file.lastPathComponent != Self.store(folder).lastPathComponent {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(date) > Self.keepAnswers { try? FileManager.default.removeItem(at: file) }
        }
    }
    /// Answers for bots whose `afk ask` ended before the person decided.
    func uncollected(now: Date = Date()) -> [String: [Decision]] {
        let waiting = items.filter {
            guard $0.botID != nil, $0.outcome == .answered, let resolved = $0.resolved, now.timeIntervalSince(resolved) >= Self.collection else { return false }
            return isUncollected($0)
        }
        return Dictionary(grouping: waiting) { $0.botID ?? "" }
    }
    /// The answer is still a file, so whoever asked has not read it.
    public func isUncollected(_ item: Decision) -> Bool { file(item.id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    func collected(_ id: String) { if let url = file(id) { try? FileManager.default.removeItem(at: url) } }
}

extension HostController {
    public var notifications: Look.Notifications { customizer?.look.notifications ?? Look.Notifications() }

    func connectDecisions() {
        decisions.settings = { [weak self] in self?.notifications ?? Look.Notifications() }
        decisions.changed = { [weak self] in self?.publishSessions(); self?.publishRecentDecisions() }
        decisions.alert = { [weak self] items in
            guard let self else { return }
            self.alert?(items); self.alertPhones(items)
            if let command = self.notifications.command { Self.forward(items, to: command) }
        }
    }
    /// Earlier questions and notices change far less often than sessions, so they travel on their own.
    func publishRecentDecisions(to client: String? = nil) {
        for id in connectedClients where (client == nil || client == id) && access.isTrusted(id) {
            var m = Message("recentDecisions"); m.clientID = id; m.decisions = decisions.recent; relay.send(m)
        }
    }
    /// An open iPhone gets the text here, encrypted. A closed one only gets a push without any, which an open
    /// one ignores: a phone that just lost its network still looks connected.
    private func alertPhones(_ items: [Decision]) {
        guard !remoteAccessPaused else { return }
        let sound = notifications.sound != false && items.contains { $0.kind != .notice }
        for id in connectedClients where access.isTrusted(id) {
            var m = Message("decisionAlert"); m.clientID = id; m.decisions = items; m.sound = sound; relay.send(m)
        }
        if !access.trustedClients.isEmpty { push(access.trustedClients.sorted(), sound) }
    }
    @discardableResult public func answer(decision id: String, _ answer: [String]) -> Bool { decisions.answer(id, answer) }
    public func dismiss(decision id: String) { decisions.close(id, .dismissed) }

    /// What `afk ask`, `afk notify` or `afk cancel` wrote. Nil when done, or why not.
    func receive(_ call: AgentInbox.Call, file: URL) -> AgentInbox.Rejection? {
        if call.verb == "cancel" { return decisions.close(call.id, .withdrawn) ? nil : .unknownQuestion }
        guard let request = agentInbox?.question(file) else { return .badQuestion }
        let session = sessions.first { $0.id == call.session && !removalRequested.contains($0.id) }
        let bot = session?.botID.flatMap { id in bots.first { $0.id == id } }
        return decisions.add(request, call: call, source: bot?.name ?? session?.name ?? "Claude Code", sessionID: session?.id, botID: bot?.id)
    }
    /// The person's own command gets the text in its environment, never inside the command itself.
    private static func forward(_ items: [Decision], to command: String) {
        for item in items {
            let environment = ["AFK_TITLE": item.title, "AFK_DETAIL": item.detail ?? "", "AFK_SOURCE": item.source, "AFK_KIND": item.kind.rawValue,
                               "AFK_OPTIONS": item.options.map(item.label).joined(separator: " / "), "AFK_LINK": item.link ?? ""]
            Task { _ = await runPrecheck(command, directory: FileManager.default.homeDirectoryForCurrentUser, adding: environment) }
        }
    }
    func receiveDecision(_ m: Message, client: String) {
        guard access.isTrusted(client) else { deny(client); return }
        guard let id = m.decisionID else { return }
        guard m.answer.map({ decisions.answer(id, $0) }) ?? decisions.close(id, .dismissed) else {
            sendError("Esa pregunta ya se respondió o venció.", client: client); publishSessions(to: client); return
        }
    }
}
#endif
