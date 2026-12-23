#if os(macOS)
import Foundation
import AFKCore

extension Bot {
    /// Typed into the bot's shell in its own folder, so a shell function that picks an account there still applies.
    /// Resuming fails when nothing was ever said, and then the same conversation starts from scratch.
    func command(prompt: String? = nil) -> String {
        let system = [instructions, ClaudePermissions.askingGuide].filter { !$0.isEmpty }.joined(separator: " ")
        var rest = ClaudePermissions.askingOptions + ScheduledAgent.quoted(system)
        if let prompt { rest += " " + ScheduledAgent.quoted(prompt) }
        let fresh = "claude --session-id \(conversation)" + rest
        return started ? "claude --resume \(conversation)\(rest) || \(fresh)" : fresh
    }
    var runPrompt: String { task ?? L10n.text("Haz ahora tu revisión habitual según tus instrucciones y resume lo que encuentres.") }
}

extension HostController {
    /// Someone typing in a bot's terminal is not interrupted by its schedule.
    static let botQuiet: TimeInterval = 120

    /// Adds or replaces a bot. False when it cannot run as given or there are too many.
    @discardableResult public func saveBot(_ bot: Bot) -> Bool {
        guard var bot = bot.cleaned, profiles.contains(WorkspaceProfile(rawValue: bot.profile)) else { return false }
        if let index = bots.firstIndex(where: { $0.id == bot.id }) {
            let old = bots[index]
            bot.created = old.created; bot.lastRun = old.lastRun; bot.lastResult = old.lastResult
            bot.conversation = old.conversation; bot.started = old.started
            // Editing never makes a past time run at once.
            if bot.time != old.time || bot.weekdays != old.weekdays || bot.every != old.every || (bot.enabled && !old.enabled) { bot.lastRun = Date() }
            // Claude Code keeps a conversation with the folder it began in, and its instructions too.
            if bot.directory != old.directory || bot.instructions != old.instructions { bot.startOver() }
            bots[index] = bot
            if let session = botSession(bot.id) {
                session.profile = WorkspaceProfile(rawValue: bot.profile)
                if bot.name != old.name { session.rename(bot.name) }
            }
        } else {
            guard bots.count < Bot.limit else { return false }
            bots.append(bot)
        }
        organizationChanged(); return true
    }
    public func deleteBot(id: String) {
        if let session = botSession(id) { closeAndRemove(id: session.id) }
        forgetUnrestored(bot: id)
        bots.removeAll { $0.id == id }; organizationChanged()
        decisions.withdraw { $0.botID == id }
    }
    public func moveBot(id: String, offset: Int) {
        guard let index = bots.firstIndex(where: { $0.id == id }) else { return }
        let peers = bots.indices.filter { bots[$0].profile == bots[index].profile }
        guard let position = peers.firstIndex(of: index) else { return }
        bots.swapAt(index, peers[max(0, min(peers.count - 1, position + offset))]); organizationChanged()
    }
    /// The bot's terminal, while it is open.
    public func botSession(_ id: String) -> HostSession? {
        sessions.first { $0.botID == id && $0.running && !$0.closing && !removalRequested.contains($0.id) }
    }
    /// Opens the bot's conversation, or returns the terminal that already holds it.
    @discardableResult public func openBot(id: String) -> HostSession? {
        if let session = botSession(id) { return session }
        return botsStarting.contains(id) ? nil : startBot(id: id, prompt: nil)
    }
    /// Forgets the conversation; the bot keeps its name, instructions and schedule.
    public func restartBot(id: String) {
        guard let index = bots.firstIndex(where: { $0.id == id }), !botsStarting.contains(id) else { return }
        bots[index].startOver(); organizationChanged()
        reopenBot(id: id, prompt: nil)
    }
    /// Runs the bot's task now; its schedule is unchanged.
    public func runBot(id: String) { launchBot(id: id, at: Date()) }
    func runDueBots(now: Date = Date()) {
        for bot in bots {
            guard let slot = bot.due(now: now) else { continue }
            // Try again shortly rather than taking the terminal from whoever is typing in it.
            if let input = botSession(bot.id)?.lastInput, now.timeIntervalSince(input) < Self.botQuiet { continue }
            launchBot(id: bot.id, at: slot)
        }
    }
    private func finishBot(_ id: String, _ result: ScheduledAgent.RunResult?, at time: Date? = nil) {
        guard let index = bots.firstIndex(where: { $0.id == id }) else { return }
        if let time { bots[index].lastRun = max(bots[index].lastRun ?? .distantPast, time) }
        if let result { bots[index].lastResult = result }
        organizationChanged()
    }
    private func launchBot(id: String, at slot: Date) {
        guard let bot = bots.first(where: { $0.id == id }), !botsStarting.contains(id) else { return }
        guard botSession(id).map({ !$0.busy && $0.startCommand == nil }) ?? true else { finishBot(id, .stillRunning, at: slot); return }
        // A slot counts as run once tried, so a failure never retries every few seconds.
        finishBot(id, nil, at: slot)
        guard let precheck = bot.precheck else { reopenBot(id: id, prompt: bot.runPrompt); return }
        guard let directory = existingDirectory(bot.directory) else { missingFolder(of: bot); return }
        botsStarting.insert(id)
        let began = Date()
        Task { [weak self] in
            let passed = await Self.runPrecheck(precheck, directory: directory ?? FileManager.default.homeDirectoryForCurrentUser)
            guard let self else { return }
            self.botsStarting.remove(id)
            if !passed { self.finishBot(id, .nothingToDo); return }
            // The person may have started talking to it, or be halfway through a line.
            if let session = self.botSession(id), session.busy || (session.lastInput ?? .distantPast) > began { self.finishBot(id, .stillRunning) }
            else { self.reopenBot(id: id, prompt: bot.runPrompt) }
        }
    }
    /// Opens a bot again with the answers it stopped waiting for, once it is free.
    func deliverAnswers(now: Date = Date()) {
        for (id, answers) in decisions.uncollected(now: now) {
            guard let bot = bots.first(where: { $0.id == id }), !botsStarting.contains(id), existingDirectory(bot.directory) != nil else { continue }
            let session = botSession(id)
            if let session, session.busy || session.startCommand != nil || now.timeIntervalSince(session.lastInput ?? .distantPast) < Self.botQuiet { continue }
            guard session != nil || !atSessionLimit else { continue }
            let list = answers.map { item in
                let answer = item.answer ?? []
                return "\"\(item.title)\" -> " + (answer.isEmpty ? "none of them" : answer.joined(separator: ", "))
            }.joined(separator: "; ")
            answers.forEach { decisions.collected($0.id) }
            reopenBot(id: id, prompt: "The user answered what you asked with afk ask: \(list). Act on it now.")
        }
    }
    /// Two Claude Code processes must never share a conversation, so the previous terminal ends first.
    /// Starting again, instead of typing into it, never mixes the task with a half-written line.
    private func reopenBot(id: String, prompt: String?) {
        guard let old = botSession(id) else { startBot(id: id, prompt: prompt); return }
        botsStarting.insert(id)
        closeAndRemove(id: old.id)
        Task { [weak self] in
            for _ in 0..<300 where old.running { try? await Task.sleep(for: .milliseconds(50)) }
            guard let self else { return }
            self.botsStarting.remove(id)
            if old.running { self.finishBot(id, .failed) } else { self.startBot(id: id, prompt: prompt) }
        }
    }
    private func missingFolder(of bot: Bot) {
        error = L10n.format("La carpeta de %@ no existe. Cámbiala en el bot.", bot.name)
        finishBot(bot.id, .failed)
    }
    /// Nil when a folder was asked for and is not there: its command must not run somewhere else.
    private func existingDirectory(_ path: String?) -> URL?? {
        guard let path else { return .some(nil) }
        return startDirectory(GroupStart(directory: path)).map { .some($0) }
    }
    @discardableResult private func startBot(id: String, prompt: String?) -> HostSession? {
        guard let bot = bots.first(where: { $0.id == id }) else { return nil }
        guard let directory = existingDirectory(bot.directory) else { missingFolder(of: bot); return nil }
        forgetUnrestored(bot: id)
        guard let session = create(name: bot.name, profile: WorkspaceProfile(rawValue: bot.profile), directory: directory,
                                   run: bot.command(prompt: prompt), bot: id) else { finishBot(id, .failed); return nil }
        // Its own name, not the title Claude Code gives the conversation.
        session.rename(bot.name)
        if let index = bots.firstIndex(where: { $0.id == id }) { bots[index].started = true }
        finishBot(id, prompt == nil ? nil : .started)
        return session
    }

    // MARK: Customization

    /// Runs one of the person's own commands from `afk.json`.
    @discardableResult public func runAction(id: String, in session: HostSession? = nil, profile: WorkspaceProfile = .personal, groupID: String? = nil, local: Bool = true) -> HostSession? {
        guard let action = customizer?.look.actions.first(where: { $0.id == id }) else { return nil }
        if action.target == .current {
            guard local, let session, session.lease.owner == "local" else {
                error = L10n.text("Elige una terminal en la que estés escribiendo para usar esta acción."); return nil
            }
            session.localInput(Data((action.command + "\r").utf8)); return session
        }
        guard let directory = existingDirectory(action.directory) else {
            error = L10n.format("La carpeta de la acción %@ no existe.", action.title); return nil
        }
        return create(name: action.title, profile: profile, groupID: groupID, local: local, directory: directory, run: action.command)
    }
    /// Opens Claude Code to change AFK itself: its look, bots, groups, commands and panels.
    @discardableResult public func customize(wish: String?, profile: WorkspaceProfile = .personal, local: Bool = true) -> HostSession? {
        guard let customizer, let inbox = agentInbox else { return nil }
        customizer.writeReadme(); readAgentInbox()
        var prompt = "Help me change my AFK app. Read \(customizer.folder.appendingPathComponent("README.md").path) and \(inbox.folder.appendingPathComponent("README.md").path) first."
        prompt += " Ask me what you need, make the change and check that AFK accepted it."
        let wish = (wish ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if !wish.isEmpty { prompt += " What I want: " + wish.prefix(1000) }
        return create(name: L10n.text("Personalizar AFK"), profile: profile, local: local, directory: customizer.folder, run: "claude " + ScheduledAgent.quoted(prompt))
    }

    /// What Claude Code asked for. Nil when done, or why not.
    func apply(_ item: AgentInbox.Item) -> String? {
        switch item {
        case .workspace(let request): return apply(request)?.rawValue
        case .look(let changes): return customizer?.change(changes)
        case .agent(let request):
            if request.delete == true {
                guard let id = request.id, agents.contains(where: { $0.id == id }) else { return AgentInbox.Rejection.unknownAgent.rawValue }
                deleteAgent(id: id); return nil
            }
            switch AgentInbox.agent(from: request, groups: groups, existing: agents) {
            case .failure(let reason): return reason.rawValue
            case .success(let agent):
                guard saveAgent(agent) else { return AgentInbox.Rejection.full.rawValue }
                guard request.run == true else { return nil }
                guard !agentsStarting.contains(agent.id) else { return AgentInbox.Rejection.alreadyRunning.rawValue }
                runAgent(id: agent.id)
                return started(agents.first { $0.id == agent.id }?.lastResult, pending: agentsStarting.contains(agent.id))?.rawValue
            }
        }
    }
    /// Whether a run that was just asked for is under way.
    private func started(_ result: ScheduledAgent.RunResult?, pending: Bool) -> AgentInbox.Rejection? {
        if pending || result == .started { return nil }
        return result == .stillRunning ? .alreadyRunning : .didNotStart
    }
    /// Whether it would run a command of its own, or one that is already here in a folder of its choosing.
    func needsPermission(_ item: AgentInbox.Item) -> Bool {
        if item.runsCommands { return true }
        switch item {
        case .workspace(.session(let session)):
            guard session.id == nil, session.folder != nil, session.prompt == nil, let name = session.group else { return false }
            return groups.contains { ($0.id == name || $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame) && groupStarts[$0.id]?.command != nil }
        case .workspace(.group(let group)):
            guard let id = group.id, group.folder != nil else { return false }
            return groupStarts[id]?.command != nil || agents.contains { $0.groupID == id && $0.precheck != nil }
        case .workspace(.bot(let bot)): return bot.folder != nil && bots.contains { $0.id == bot.id && $0.precheck != nil }
        // Its precheck runs in the folder of its group.
        case .agent(let agent): return agent.group != nil && agents.contains { $0.id == agent.id && $0.precheck != nil }
        default: return false
        }
    }
    func apply(_ request: AgentInbox.WorkspaceRequest) -> AgentInbox.Rejection? {
        func profile(_ name: String?) -> WorkspaceProfile? {
            guard let name else { return .personal }
            return profiles.first { $0.rawValue == name || profileName($0).localizedCaseInsensitiveCompare(name) == .orderedSame }
        }
        func group(_ name: String) -> Result<SessionGroup, AgentInbox.Rejection> {
            let found = groups.filter { $0.id == name || $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
            return found.count == 1 ? .success(found[0]) : .failure(found.isEmpty ? .unknownGroup : .ambiguousGroup)
        }
        switch request {
        case .bot(let item):
            if item.delete == true {
                guard let id = item.id, bots.contains(where: { $0.id == id }) else { return .unknownBot }
                deleteBot(id: id); return nil
            }
            guard [item.run, item.open, item.restart].filter({ $0 == true }).count <= 1 else { return .oneAtATime }
            let existing = item.id.flatMap { id in bots.first { $0.id == id } }
            if item.id != nil && existing == nil { return .unknownBot }
            guard item.profile == nil || profile(item.profile) != nil else { return .unknownProfile }
            switch item.bot(changing: existing) {
            case .failure(let reason): return reason
            case .success(var bot):
                if let wanted = profile(item.profile), item.profile != nil { bot.profile = wanted.rawValue }
                guard existing != nil || bots.count < Bot.limit else { return .botsFull }
                guard saveBot(bot) else { return .invalidBot }
                guard item.run == true || item.open == true || item.restart == true else { return nil }
                guard !botsStarting.contains(bot.id) else { return .alreadyRunning }
                if item.run == true {
                    runBot(id: bot.id)
                    return started(bots.first { $0.id == bot.id }?.lastResult, pending: botsStarting.contains(bot.id))
                }
                if item.restart == true { restartBot(id: bot.id) } else { openBot(id: bot.id) }
                return botsStarting.contains(bot.id) || botSession(bot.id) != nil ? nil : .didNotStart
            }
        case .profile(let item): return createProfile(name: item.name) == nil ? .invalidProfile : nil
        case .group(let item):
            guard let target = profile(item.profile) else { return .unknownProfile }
            if item.delete == true {
                guard let id = item.id, groups.contains(where: { $0.id == id }) else { return .unknownGroup }
                deleteGroup(id: id); return nil
            }
            guard item.color.map(SessionGroup.isColor) ?? true, item.symbol.map(SessionGroup.isSymbol) ?? true else { return .invalidGroup }
            let start = GroupStart(directory: item.folder, command: item.command)
            guard let id = item.id else {
                guard let name = item.name,
                      createGroup(name: name, symbol: item.symbol ?? "diamond", color: item.color ?? "blue", emoji: item.emoji, profile: target, start: start) != nil else { return .invalidGroup }
                if let position = item.position, let id = groups.last?.id { moveGroup(id: id, position: position) }
                return nil
            }
            guard var changed = groups.first(where: { $0.id == id }) else { return .unknownGroup }
            changed.name = item.name ?? changed.name; changed.symbol = item.symbol ?? changed.symbol
            changed.color = item.color ?? changed.color; changed.emoji = item.emoji ?? changed.emoji
            updateGroup(changed)
            if item.folder != nil || item.command != nil {
                let old = groupStarts[id]
                setGroupStart(id: id, start: GroupStart(directory: item.folder ?? old?.directory, command: item.command ?? old?.command))
            }
            if item.profile != nil { moveGroup(id: id, profile: target) }
            if let position = item.position { moveGroup(id: id, position: position) }
            return nil
        case .session(let item):
            var destination: SessionGroup?
            // A bot's terminal can be closed or shown like any other; the rest belongs to the bot.
            if item.close == true || item.show == true, let found = sessions.first(where: { $0.id == item.id && !removalRequested.contains($0.id) }), item.close == true || found.botID != nil {
                if item.close != true { shown = found.id; return nil }
                guard !found.busy || item.force == true else { return .sessionBusy }
                closeAndRemove(id: found.id); return nil
            }
            guard item.close != true else { return .unknownSession }
            if let name = item.group, !name.isEmpty {
                switch group(name) { case .success(let found): destination = found; case .failure(let reason): return reason }
            }
            guard let target = profile(item.profile) else { return .unknownProfile }
            guard item.main != true || destination != nil || sessions.first(where: { $0.id == item.id })?.groupID != nil else { return .mainNeedsGroup }
            let session: HostSession
            if let id = item.id {
                guard let found = sessions.first(where: { $0.id == id && !removalRequested.contains(id) }), found.botID == nil else { return .unknownSession }
                session = found
                if let name = item.name { session.rename(name) }
                if let destination { moveSession(id: id, groupID: destination.id) }
                else {
                    if item.group != nil { moveSession(id: id, groupID: nil) }
                    if item.profile != nil { moveSession(id: id, profile: target) }
                }
            } else {
                let command = item.prompt.map { "claude " + ScheduledAgent.quoted($0.split(whereSeparator: \.isNewline).joined(separator: " ")) } ?? item.command
                guard let directory = existingDirectory(item.folder) else { return .missingFolder }
                guard command.map({ $0.count <= 4000 && !$0.contains(where: \.isNewline) }) ?? true, !atSessionLimit,
                      let created = create(name: item.name ?? "Shell", profile: target, groupID: destination?.id,
                                           directory: directory, run: command) else { return .cannotOpen }
                session = created
            }
            if let main = item.main { setMain(id: session.id, main: main) }
            if let hidden = item.hidden { setHidden(id: session.id, hidden: hidden) }
            if let position = item.position { moveSession(id: session.id, position: position) }
            if item.show == true { setHidden(id: session.id, hidden: false); shown = session.id }
            return nil
        }
    }
    /// Names and states, for a Claude Code session that organizes the others. Never terminal contents.
    func workspaceState() -> AgentInbox.State {
        AgentInbox.State(
            profiles: profiles.map { .init(id: $0.rawValue, name: profileName($0)) },
            groups: groups.map { .init(id: $0.id, name: $0.name, profile: self.profile(forGroup: $0.id).rawValue) },
            sessions: sessions.filter { $0.running && !removalRequested.contains($0.id) }.map {
                .init(id: $0.id, name: $0.name, profile: $0.profile.rawValue, group: $0.groupID, main: $0.isMain, bot: $0.botID,
                      folder: $0.lastDirectory, activity: $0.activity.rawValue, command: $0.job, hidden: $0.isHidden)
            },
            bots: bots,
            questions: decisions.pending.map { .init(id: $0.id, title: $0.title, source: $0.source, session: $0.sessionID, bot: $0.botID) })
    }

    func receiveBot(_ m: Message, client: String) {
        guard access.isTrusted(client) else { deny(client); return }
        func opened(_ session: HostSession?) {
            guard session == nil else { return }
            sendError("El Mac no pudo abrir la terminal.", client: client)
        }
        switch m.type {
        case "saveBot":
            guard var bot = m.bot, UUID(uuidString: bot.id) != nil else { return }
            // The phone cannot backdate a schedule into running at once, nor choose the conversation.
            if !bots.contains(where: { $0.id == bot.id }) { bot.created = Date(); bot.lastRun = Date(); bot.lastResult = nil; bot.startOver() }
            if !saveBot(bot) { sendError("El Mac no pudo guardar el bot. Revisa sus datos.", client: client); publishSessions(to: client) }
        case "deleteBot": if let id = m.botID { deleteBot(id: id) }
        case "runBot": if let id = m.botID { runBot(id: id) }
        case "restartBot": if let id = m.botID { restartBot(id: id) }
        case "openBot":
            guard let id = m.botID else { return }
            // Said aloud, or the phone would wait for a terminal that may never open.
            guard !botsStarting.contains(id) else { sendError("El bot está comprobando si hay trabajo. Inténtalo en un momento.", client: client); return }
            opened(openBot(id: id))
        case "createMain": if let id = m.groupID { opened(createMain(groupID: id)) }
        case "runAction":
            guard let id = m.actionID, customizer?.look.actions.contains(where: { $0.id == id && $0.target == .new }) == true else { return }
            guard let placement = requestedPlacement(m, client: client) else {
                sendError("El grupo o el perfil ya no existe en el Mac. Elige otro.", client: client); return
            }
            opened(runAction(id: id, profile: placement.profile, groupID: placement.groupID, local: false))
        case "customize": opened(customize(wish: m.message, profile: m.profile.map(WorkspaceProfile.init(rawValue:)).flatMap { profiles.contains($0) ? $0 : nil } ?? .personal, local: false))
        default: break
        }
    }
}

extension Bot {
    mutating func startOver() { conversation = UUID().uuidString.lowercased(); started = false }
}
#endif
