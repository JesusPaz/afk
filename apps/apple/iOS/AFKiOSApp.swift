import SwiftUI
import AVFoundation
import VisionKit
import Speech
import AFKCore

@main
struct AFKiOSApp: App {
    @UIApplicationDelegateAdaptor private var notifier: PhoneNotifier
    private var model: RemoteModel { notifier.model }
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            PhoneHome(model: model).task { model.restore() }
                .modifier(PrivacyCover())
                .onChange(of: phase) { _, next in
                    if next == .background { model.suspend() }
                    else if next == .active { model.activate() }
                }
        }
    }
}

struct PhoneHome: View {
    @ObservedObject var model: RemoteModel
    @State private var showPair = false
    @State private var closeTarget: SessionInfo?
    @State private var collapsedGroupIDs: Set<String> = []
    @State private var choosingNewTerminal = false
    @State private var showAgents = false
    @State private var choosingBot = false
    @State private var customizing = false
    @State private var editingBot: Bot?
    @State private var opened: SessionInfo?
    /// A bot asked to open; its terminal arrives with the next list.
    @State private var openingBot: String?
    private var activeSessions: [SessionInfo] { model.visibleSessions.filter { $0.running && !model.isBot($0) } }
    private var groups: [SessionGroup] { model.groups }
    private var profileBinding: Binding<String> {
        Binding(get: { model.currentProfile?.id ?? "" }, set: { model.selectProfile($0) })
    }
    // Mirrors the Mac's profile tabs, which become a menu beyond four profiles.
    @ViewBuilder private var profilePicker: some View {
        let picker = Picker(L10n.text("Perfil"), selection: profileBinding) {
            ForEach(model.profiles) { Text(model.profileName($0)).tag($0.id) }
        }.accessibilityIdentifier("phone-profile")
        if model.profiles.count > 4 { picker.pickerStyle(.menu) } else { picker.pickerStyle(.segmented) }
    }
    private func newTerminal() {
        // Nothing to choose from, or a Mac too old to place it: create at once, as before.
        if !model.profiles.isEmpty && (model.profiles.count > 1 || !groups.isEmpty) { choosingNewTerminal = true }
        else { model.create(profile: model.currentProfile?.id) }
    }
    private func title(_ session: SessionInfo) -> String { session.name }
    @ViewBuilder private func sessionRow(_ session: SessionInfo, hidden: Bool = false) -> some View {
        Group {
            if hidden {
                HStack {
                    sessionLabel(session, showGroup: true)
                    Spacer()
                    Button(L10n.text("Mostrar")) { model.showSession(session.id) }.buttonStyle(.bordered)
                }
            } else {
                NavigationLink {
                    PhoneTerminal(model: model, session: session, title: title(session))
                } label: { sessionLabel(session, showGroup: !session.running) }
                .disabled(!model.hostAvailable || session.closing == true)
            }
        }
        .contextMenu {
            if hidden { Button(L10n.text("Mostrar"), systemImage: "eye") { model.showSession(session.id) } }
            else { Button(L10n.text("Ocultar en este dispositivo"), systemImage: "eye.slash") { model.hideSession(session.id) } }
            if model.canMoveSessions && session.running {
                SessionMoveMenu(model: model, session: session)
                if session.group != nil {
                    Button(L10n.text(session.main == true ? "Dejar de ser principal" : "Hacer sesión principal"), systemImage: "crown") { model.toggleMain(session.id) }
                }
            }
            Button(model.closeActionTitle(session), role: .destructive) {
                if session.running { closeTarget = session } else { model.closeSession(session.id) }
            }.disabled(!model.canCloseSession(session))
        }
    }
    private func sessionLabel(_ session: SessionInfo, showGroup: Bool) -> some View {
        HStack(spacing: 12) {
            let look = model.look
            if session.main == true { Image(systemName: "crown.fill").foregroundStyle(look.mainColor).frame(width: 20) }
            else { SessionGroupMark(group: session.group) }
            VStack(alignment: .leading, spacing: 3) {
                Text(title(session)).font(.body.weight(session.main == true ? .semibold : .regular)).lineLimit(2)
                    .foregroundStyle(session.main == true ? AnyShapeStyle(look.mainColor) : AnyShapeStyle(.primary))
                let detail = [showGroup ? session.group?.name : nil, session.context == session.name ? nil : session.context, session.job,
                              model.sessions.filter { $0.name == session.name && $0.context == session.context }.count > 1 ? String(session.id.prefix(4)) : nil]
                    .compactMap { $0 }.filter { !$0.isEmpty }
                if !detail.isEmpty { Text(detail.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 4)
            if session.closing == true || !session.running {
                Text(L10n.text(session.running ? "Cerrando…" : "Terminada")).font(.caption).foregroundStyle(.secondary)
            } else { ActivityStatus(activity: session.activity ?? .idle, since: session.workingSince) }
        }.frame(minHeight: 44).padding(.vertical, look.rowPadding)
            .accessibilityElement(children: .combine)
    }
    private var look: Look { model.look }
    private func open(_ bot: Bot) {
        if let session = model.botSession(bot.id) { opened = session } else { openingBot = bot.id; model.openBot(bot.id) }
    }
    @ViewBuilder private var botSection: some View {
        if model.canManageAgents {
            Section {
                ForEach(model.profileBots) { bot in PhoneBotRow(model: model, bot: bot, opening: openingBot == bot.id, open: { open(bot) }, edit: { editingBot = bot }) }
                if model.profileBots.isEmpty {
                    Button(L10n.text("Nuevo bot…"), systemImage: "sparkles") { choosingBot = true }.disabled(!model.hostAvailable)
                }
            } header: {
                HStack {
                    Text(look.name("bots", "Bots")); Spacer()
                    if !model.profileBots.isEmpty {
                        Button(L10n.text("Nuevo bot…"), systemImage: "plus") { choosingBot = true }.labelStyle(.iconOnly).disabled(!model.hostAvailable)
                    }
                }
            }
        }
    }
    /// Nil when whoever asked has no terminal left. A bot can open its own again.
    private func opener(_ item: Decision) -> (() -> Void)? {
        let bot = model.bots.first { $0.id == item.botID }
        guard let session = item.botID.flatMap(model.botSession) ?? model.sessions.first(where: { $0.id == item.sessionID && $0.running }) else {
            return bot.map { bot in { model.showsDecisions = false; open(bot) } }
        }
        // It may be the terminal already on screen, behind the list.
        return { model.showsDecisions = false; if model.selected != session.id { opened = session } }
    }
    /// Above everything else, from every profile: someone is waiting.
    @ViewBuilder private var decisionSection: some View {
        if !model.decisions.isEmpty {
            Section {
                ForEach(model.decisions) { item in
                    DecisionCard(decision: item, answer: { model.answer(item.id, $0) }, dismiss: { model.answer(item.id, nil) }, open: opener(item))
                        .padding(.vertical, 6)
                }
            } header: { Text(L10n.text("Claude te necesita")) }
        }
    }
    private var profileEmpty: Bool {
        model.visibleSessions.isEmpty && groups.isEmpty && model.profileBots.isEmpty
            && !model.hiddenSessions.contains { model.currentProfile == nil || ($0.profile ?? "personal") == model.currentProfile?.id }
    }
    @ViewBuilder private var terminalSection: some View {
        if profileEmpty || activeSessions.contains(where: { $0.group == nil }) {
            Section {
                if model.sessions.isEmpty {
                    Text(model.hostAvailable ? L10n.text("Comparte una sesión desde Dispositivos en tu Mac.") : L10n.text("Las sesiones aparecerán cuando tu Mac se conecte."))
                        .foregroundStyle(.secondary).padding(.vertical, 8)
                } else if profileEmpty {
                    Text(L10n.text("No hay terminales en este perfil.")).foregroundStyle(.secondary).padding(.vertical, 8)
                }
                ForEach(activeSessions.filter { $0.group == nil }) { session in sessionRow(session) }
            } header: { Text(look.name("terminals", "Terminales")) }
        }
    }
    private func groupSection(_ group: SessionGroup) -> some View {
        Section {
            DisclosureGroup(isExpanded: Binding(
                get: { !collapsedGroupIDs.contains(group.id) },
                set: { if $0 { collapsedGroupIDs.remove(group.id) } else { collapsedGroupIDs.insert(group.id) } }
            )) {
                let members = activeSessions.filter { $0.group?.id == group.id }
                ForEach(members) { session in sessionRow(session) }
                // Hidden sessions still live in the group on the Mac, so it is not empty.
                if !(model.visibleSessions + model.hiddenSessions).contains(where: { $0.running && $0.group?.id == group.id }) {
                    if model.canCreate {
                        Button(L10n.text("Nueva terminal"), systemImage: "plus") { model.create(profile: model.currentProfile?.id, groupID: group.id) }
                            .disabled(!model.hostAvailable)
                    } else { Text(L10n.text("Sin terminales")).foregroundStyle(.secondary) }
                }
            } label: {
                HStack {
                    Label { Text(group.name) } icon: { SessionGroupMark(group: group) }.foregroundStyle(AFKStyle.groupColor(group.color))
                    Spacer()
                    Text(String(activeSessions.filter { $0.group?.id == group.id }.count)).foregroundStyle(.secondary)
                    if model.canCreate && !model.profiles.isEmpty {
                        Button(L10n.text("Nueva terminal en este grupo"), systemImage: "plus") {
                            model.create(profile: model.currentProfile?.id, groupID: group.id)
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!model.hostAvailable)
                    }
                }
                .contextMenu {
                    if model.canCreate && !model.profiles.isEmpty {
                        Button(L10n.text("Nueva terminal en este grupo"), systemImage: "plus") {
                            model.create(profile: model.currentProfile?.id, groupID: group.id)
                        }.disabled(!model.hostAvailable)
                        if model.canManageAgents {
                            Button(L10n.text("Nueva sesión principal"), systemImage: "crown") { model.createMain(groupID: group.id) }.disabled(!model.hostAvailable)
                        }
                    }
                }
            }
        }
    }
    private var workspaceList: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(model.hostName, systemImage: "desktopcomputer").font(.headline).lineLimit(1)
                        Spacer(minLength: 8)
                        ConnectionIndicator(title: model.hostAvailable ? L10n.text("Mac disponible") : L10n.text("Mac sin conexión"), connected: model.hostAvailable)
                    }
                    if !model.hostAvailable {
                        Text(L10n.text("Mantén AFK abierto en tu Mac para acceder a sus sesiones."))
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button(L10n.text("Volver a conectar"), systemImage: "arrow.clockwise") { model.reconnect() }
                            .frame(minHeight: 44)
                    }
                }.padding(.vertical, 2)
            }
            decisionSection
            if model.profiles.count > 1 {
                Section { profilePicker }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            }
            if let id = model.lastHiddenSessionID, let hidden = model.hiddenSessions.first(where: { $0.id == id }) {
                Section {
                    Text(L10n.format("Ocultaste %@ en este dispositivo", hidden.name)).font(.subheadline)
                    Button(L10n.text("Deshacer")) { model.showSession(id) }
                }
            }
            ForEach(look.sections, id: \.self) { section in
                switch section {
                case .bots: botSection
                case .terminals:
                    terminalSection
                case .groups:
                    ForEach(groups) { group in groupSection(group) }
                }
            }
            if model.visibleSessions.contains(where: { !$0.running }) {
                Section(L10n.text("Terminadas")) {
                    ForEach(model.visibleSessions.filter { !$0.running }) { session in sessionRow(session) }
                }
            }
            if !model.hiddenSessions.isEmpty {
                Section {
                    DisclosureGroup(L10n.format("Ocultas (%lld)", model.hiddenSessions.count)) {
                        ForEach(model.hiddenSessions) { session in sessionRow(session, hidden: true) }
                    }
                } footer: { Text(L10n.text(model.canManageAgents ? "Ocultar no detiene la terminal." : "Ocultar no detiene la terminal. Los grupos se organizan en el Mac.")) }
            }
        }
    }
    private var optionsMenu: some View {
        Menu {
            if model.canManageAgents {
                Button(L10n.text("Nuevo bot…"), systemImage: "sparkles") { choosingBot = true }.disabled(!model.hostAvailable)
                Button(L10n.text("Agentes"), systemImage: "clock.arrow.circlepath") { showAgents = true }
                Button(L10n.text("Personalizar AFK…"), systemImage: "paintbrush") { customizing = true }.disabled(!model.hostAvailable)
                if !look.actions.isEmpty {
                    Menu(L10n.text("Acciones"), systemImage: "bolt") {
                        ForEach(look.actions) { action in Button(action.title, systemImage: action.symbol) { model.runAction(action.id) } }
                    }.disabled(!model.hostAvailable)
                }
            }
            Button(L10n.text("Reconectar"), systemImage: "arrow.clockwise") { model.reconnect() }
            Button(L10n.text("Vincular otro Mac…"), systemImage: "plus") { showPair = true }
        } label: { Label(L10n.text("Opciones"), systemImage: "ellipsis.circle") }
    }
    var body: some View {
        NavigationStack {
            Group {
                if !model.linked {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 28) {
                            Image(systemName: "terminal").font(.system(size: 42, weight: .light)).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 12) {
                                Text(L10n.text("Tu Mac se queda.\nTu terminal va contigo.")).font(.largeTitle.weight(.semibold))
                                Text(L10n.text("Mira lo que está pasando y continúa desde aquí, en la misma sesión."))
                                    .font(.body).foregroundStyle(.secondary)
                            }
                            VStack(alignment: .leading, spacing: 20) {
                                InstructionRow(number: "1", title: L10n.text("Abre AFK en tu Mac"), detail: L10n.text("Elige «Vincular iPhone»."))
                                InstructionRow(number: "2", title: L10n.text("Escanea el QR"), detail: L10n.text("Escanea el QR que aparece en tu Mac."))
                            }
                            Button { showPair = true } label: {
                                Text(L10n.text("Vincular mi Mac")).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44)
                            }.buttonStyle(.borderedProminent)
                        }.padding(24).frame(maxWidth: 540, alignment: .leading).frame(maxWidth: .infinity)
                    }
                } else {
                    workspaceList
                }
            }
            .navigationTitle("AFK")
            .toolbar {
                if model.linked {
                    ToolbarItem(placement: .topBarLeading) { PhoneDecisionButton(model: model) }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(L10n.text("Nueva sesión"), systemImage: "plus") { newTerminal() }
                            .disabled(!model.hostAvailable || !model.canCreate)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        optionsMenu
                        .accessibilityLabel(L10n.text("Opciones de conexión"))
                    }
                }
            }
            .confirmationDialog(L10n.text(closeTarget?.canRemove == true ? "¿Cerrar y quitar esta sesión?" : "¿Terminar esta sesión?"), isPresented: Binding(get: { closeTarget != nil }, set: { if !$0 { closeTarget = nil } }), titleVisibility: .visible) {
                Button(L10n.text(closeTarget?.canRemove == true ? "Cerrar y quitar" : "Terminar sesión"), role: .destructive) {
                    if let target = closeTarget { model.closeSession(target.id) }; closeTarget = nil
                }
            } message: {
                Text([closeTarget?.group?.name, closeTarget?.name].compactMap { $0 }.joined(separator: " / ") + "\n" + L10n.text("Se detendrá la terminal. Su historial guardado se conservará."))
            }
            .sheet(isPresented: $model.showsDecisions) { PhoneDecisions(model: model, open: opener) }
            .sheet(isPresented: $showPair) { PairForm(model: model) }
            .sheet(isPresented: $choosingNewTerminal) { NewTerminalForm(model: model) }
            .sheet(isPresented: $showAgents) { PhoneAgents(model: model) }
            .sheet(isPresented: $choosingBot) { PhoneBotGallery(model: model) }
            .sheet(isPresented: $customizing) { PhoneCustomize(model: model) }
            .sheet(item: $editingBot) { PhoneBotEditor(model: model, bot: $0) }
            .navigationDestination(item: $opened) { PhoneTerminal(model: model, session: $0, title: $0.name).id($0.id) }
            .onChange(of: model.sessions) { _, _ in
                guard let id = openingBot, let session = model.botSession(id) else { return }
                openingBot = nil; opened = session
            }
            .onChange(of: model.error) { _, error in if error != nil { openingBot = nil } }
            .task(id: openingBot) {
                // Never jump to a terminal long after the tap.
                guard openingBot != nil, (try? await Task.sleep(for: .seconds(20))) != nil else { return }
                openingBot = nil
            }
            .onChange(of: model.hostAvailable) { _, available in if !available { openingBot = nil } }
            .alert(L10n.text("No se pudo completar la acción"), isPresented: Binding(
                get: { model.error != nil && !showPair },
                set: { if !$0 { model.error = nil } }
            )) { Button(L10n.text("Aceptar")) { model.error = nil } } message: { Text(model.error ?? "") }
        }
        .environment(\.look, look).tint(look.accent.flatMap(Color.init(hex:)))
    }
}

/// Moves a running session to another group, or out of one, as dragging it does on the Mac.
struct SessionMoveMenu: View {
    @ObservedObject var model: RemoteModel
    let session: SessionInfo
    var body: some View {
        Menu {
            if model.profiles.count > 1 {
                ForEach(model.profiles) { profile in
                    Section(model.profileName(profile)) { choices(profile.groups, profile: profile.id) }
                }
            } else { choices(model.allGroups, profile: session.profile) }
        } label: { Label(L10n.text("Mover a grupo"), systemImage: "folder") }
    }
    @ViewBuilder private func choices(_ groups: [SessionGroup], profile: String?) -> some View {
        let here = session.group == nil && (profile == nil || session.profile == profile)
        Button { model.move(session.id, groupID: nil, profile: profile) } label: {
            Label(L10n.text("Sin grupo"), systemImage: here ? "checkmark" : "tray")
        }.disabled(here)
        ForEach(groups) { group in
            Button { model.move(session.id, groupID: group.id) } label: {
                Label(group.name, systemImage: session.group?.id == group.id ? "checkmark" : group.symbol)
            }.disabled(session.group?.id == group.id)
        }
    }
}

/// The Mac's scheduled agents, for devices it trusts with everything.
struct PhoneAgents: View {
    @ObservedObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var editing: ScheduledAgent?
    @State private var drafting = false
    @State private var deleting: ScheduledAgent?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button(L10n.text("Crear con Claude"), systemImage: "sparkles") { drafting = true }
                    Button(L10n.text("Nuevo agente"), systemImage: "plus") {
                        editing = ScheduledAgent(name: "", groupID: model.allGroups.first?.id ?? "", prompt: "", time: 7 * 60)
                    }.disabled(model.allGroups.isEmpty)
                } footer: {
                    if model.allGroups.isEmpty { Text(L10n.text("Crea primero un grupo: el agente corre en su carpeta.")) }
                }
                Section {
                    if model.agents.isEmpty { Text(L10n.text("Todavía no hay agentes.")).foregroundStyle(.secondary) }
                    ForEach(model.agents) { agent in
                        Button { editing = agent } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(agent.name).foregroundStyle(agent.enabled ? .primary : .secondary)
                                Text(agent.summary(group: model.allGroups.first { $0.id == agent.groupID })).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button(L10n.text("Eliminar"), systemImage: "trash", role: .destructive) { deleting = agent }
                            Button(L10n.text("Ejecutar ahora"), systemImage: "play") { model.runAgent(agent.id) }.tint(.accentColor)
                        }
                        .contextMenu {
                            Button(L10n.text("Ejecutar ahora"), systemImage: "play") { model.runAgent(agent.id) }
                            Button(L10n.text(agent.enabled ? "Pausar" : "Activar"), systemImage: agent.enabled ? "pause" : "play.circle") {
                                var changed = agent; changed.enabled.toggle(); model.saveAgent(changed)
                            }
                            Button(L10n.text("Eliminar"), systemImage: "trash", role: .destructive) { deleting = agent }
                        }
                    }
                } footer: {
                    Text(L10n.text("Abren una terminal en su grupo a la hora indicada y le dan a Claude Code tu instrucción. Míralas o toma el control desde el Mac o el iPhone. Solo corren con el Mac despierto y AFK abierto; lo que se pierda corre una vez al volver, hasta 6 horas después."))
                }
            }
            .disabled(!model.hostAvailable)
            .navigationTitle(L10n.text("Agentes")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Listo")) { dismiss() } } }
            .sheet(item: $editing) { PhoneAgentEditor(model: model, agent: $0) }
            .sheet(isPresented: $drafting) { PhoneAgentDraft(model: model) { dismiss() } }
            .confirmationDialog(L10n.text("¿Eliminar este agente?"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
                Button(L10n.text("Eliminar"), role: .destructive) { if let deleting { model.deleteAgent(deleting.id) }; deleting = nil }
            } message: { Text(deleting?.name ?? "") }
        }
    }
}

struct PhoneAgentEditor: View {
    @ObservedObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var agent: ScheduledAgent
    @State private var time: Date
    @State private var precheck: String
    private let isNew: Bool
    init(model: RemoteModel, agent: ScheduledAgent) {
        self.model = model; isNew = !model.agents.contains { $0.id == agent.id }
        _agent = State(initialValue: agent); _precheck = State(initialValue: agent.precheck ?? "")
        _time = State(initialValue: Calendar.current.date(byAdding: .minute, value: agent.time, to: Calendar.current.startOfDay(for: Date())) ?? Date())
    }
    var body: some View {
        NavigationStack {
            Form {
                TextField(L10n.text("Nombre"), text: $agent.name)
                Picker(L10n.text("Grupo"), selection: $agent.groupID) {
                    ForEach(model.allGroups) { group in Text(group.name).tag(group.id) }
                }
                Section(L10n.text("Instrucción para Claude")) {
                    TextField(L10n.text("Sigue agentes/revision-k8s.md del vault"), text: $agent.prompt, axis: .vertical).lineLimit(3...8)
                }
                Section {
                    DatePicker(L10n.text("Hora"), selection: $time, displayedComponents: .hourAndMinute)
                    HStack(spacing: 4) {
                        ForEach(Array(Calendar.current.veryShortWeekdaySymbols.enumerated()), id: \.offset) { index, symbol in
                            let on = agent.weekdays.contains(index + 1)
                            Button(symbol) { if on { agent.weekdays.remove(index + 1) } else { agent.weekdays.insert(index + 1) } }
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .background(on ? Color.accentColor.opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                .buttonStyle(.borderless)
                        }
                    }
                }
                Section {
                    TextField(L10n.text("Comprobación previa (opcional)"), text: $precheck, prompt: Text("kubectl get --raw /readyz"))
                        .font(.body.monospaced()).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Toggle(L10n.text("Activo"), isOn: $agent.enabled)
                } footer: {
                    Text(L10n.text("La comprobación corre en la carpeta del grupo; Claude solo arranca si termina bien, así un día sin nada que hacer no gasta. Claude usa los permisos de tu configuración de Claude Code."))
                }
            }
            .navigationTitle(L10n.text(isNew ? "Nuevo agente" : "Editar agente")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancelar")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Guardar")) { model.saveAgent(edited); dismiss() }.disabled(edited.cleaned == nil || !model.hostAvailable)
                }
            }
        }
    }
    private var edited: ScheduledAgent {
        var value = agent
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        value.time = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        // The phone's field wraps; the Mac types the prompt as one line.
        value.prompt = agent.prompt.split(whereSeparator: \.isNewline).joined(separator: " ")
        value.precheck = precheck
        return value
    }
}

/// Opens Claude Code on the Mac to write the agent with you, in a new session you can open from the list.
struct PhoneAgentDraft: View {
    @ObservedObject var model: RemoteModel
    let opened: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var wish = ""
    @State private var groupID: String?
    init(model: RemoteModel, opened: @escaping () -> Void) {
        self.model = model; self.opened = opened; _groupID = State(initialValue: model.allGroups.first?.id)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.text("Revisa el cluster k8s cada mañana y resume lo que falle"), text: $wish, axis: .vertical).lineLimit(3...8)
                } header: { Text(L10n.text("Qué debe hacer")) }
                Picker(L10n.text("Grupo"), selection: $groupID) {
                    Text(L10n.text("Sin grupo")).tag(String?.none)
                    ForEach(model.allGroups) { group in Text(group.name).tag(Optional(group.id)) }
                }
                Section {} footer: {
                    Text(L10n.text("Abre una terminal con Claude Code en la carpeta del grupo. Te preguntará lo que falte y guardará el agente; aparece aquí cuando AFK lo acepta."))
                }
            }
            .navigationTitle(L10n.text("Crear agente con Claude")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancelar")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Abrir Claude")) { model.draftAgent(groupID: groupID, description: wish); dismiss(); opened() }
                        .disabled(!model.hostAvailable)
                }
            }
        }
    }
}

/// Where a terminal created from the phone goes. Starts on the current profile and its last-used group.
struct NewTerminalForm: View {
    @ObservedObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var profile: String
    @State private var groupID: String?
    init(model: RemoteModel) {
        self.model = model
        let profile = model.currentProfile?.id ?? ""
        _profile = State(initialValue: profile)
        _groupID = State(initialValue: model.lastGroupID(profile: profile))
    }
    private var groups: [SessionGroup] { model.profiles.first { $0.id == profile }?.groups ?? model.groups }
    var body: some View {
        NavigationStack {
            Form {
                if model.profiles.count > 1 {
                    Picker(L10n.text("Perfil"), selection: $profile) {
                        ForEach(model.profiles) { Text(model.profileName($0)).tag($0.id) }
                    }
                }
                Picker(L10n.text("Grupo"), selection: $groupID) {
                    Label { Text(L10n.text("Sin grupo")) } icon: { SessionGroupMark(group: nil) }.tag(String?.none)
                    ForEach(groups) { group in
                        Label { Text(group.name) } icon: { SessionGroupMark(group: group) }.tag(Optional(group.id))
                    }
                }.pickerStyle(.inline)
            }
            .onChange(of: profile) { _, next in groupID = model.lastGroupID(profile: next) }
            .navigationTitle(L10n.text("Nueva terminal")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancelar")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("Crear")) {
                        model.create(profile: profile.isEmpty ? nil : profile, groupID: groupID); dismiss()
                    }.disabled(!model.hostAvailable || !model.canCreate).accessibilityIdentifier("create-terminal")
                }
            }
        }.presentationDetents([.medium, .large])
    }
}

struct PairForm: View {
    @ObservedObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var invitation = ""
    @State private var busy = false
    @State private var scanning = false
    @State private var origin: String?
    @State private var confirmOrigin = false
    @State private var completed = false
    var body: some View {
        NavigationStack {
            Form {
                if completed {
                    Text(L10n.text("Vinculado. Comparte sesiones desde tu Mac"))
                } else if busy {
                    if let code = model.comparisonCode {
                        Text(code).font(.system(size: 36, weight: .semibold, design: .monospaced))
                        Text(L10n.text("Confirma en tu Mac"))
                    } else { ProgressView(L10n.text("Conectando…")) }
                } else {
                    Section {
                        Label(L10n.text("En tu Mac, abre AFK y pulsa «Vincular iPhone»."), systemImage: "desktopcomputer")
                        if model.linked { Text(L10n.text("Este vínculo reemplazará en el iPhone al Mac que tienes guardado.")) }
                        Button(L10n.text("Escanear QR"), systemImage: "qrcode.viewfinder") {
                            Task {
                                let allowed = await AVCaptureDevice.requestAccess(for: .video)
                                guard phase == .active else { return }
                                if allowed && DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
                                    invitation = ""; origin = nil; scanning = true
                                }
                                else { model.error = L10n.text("Cámara no disponible. Puedes pegar la invitación o habilitar la cámara en Ajustes.") }
                            }
                        }
                    }
                    Section(L10n.text("Pegar invitación")) {
                        SecureField(L10n.text("Invitación segura"), text: $invitation)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button(L10n.text("Continuar")) { validate() }.disabled(invitation.isEmpty)
                    }
                }
                if let error = model.error { InlineNotice(text: error) }
            }
            .navigationTitle(L10n.text("Vincular Mac"))
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(L10n.text(completed ? "Cerrar" : "Cancelar")) { model.cancelPairing(); invitation = ""; dismiss() }
            } }
            .onAppear { model.error = nil }
            .onDisappear { model.cancelPairing(); invitation = "" }
            .onChange(of: phase) { _, next in
                if next == .background { scanning = false; invitation = ""; origin = nil; confirmOrigin = false; model.cancelPairing() }
            }
            .interactiveDismissDisabled(busy)
            .sheet(isPresented: $scanning, onDismiss: { if !invitation.isEmpty { validate() } }) {
                NavigationStack {
                    PairingScanner(accept: { value in scanning = false; invitation = value }, unavailable: {
                        scanning = false
                        model.error = L10n.text("Cámara no disponible. Puedes pegar la invitación o habilitar la cámara en Ajustes.")
                    })
                        .navigationTitle(L10n.text("Escanear QR"))
                        .toolbar { Button(L10n.text("Cancelar")) { scanning = false } }
                }
            }
            .confirmationDialog(L10n.text("Conectar con este servidor"), isPresented: $confirmOrigin, titleVisibility: .visible) {
                Button(L10n.text("Continuar")) {
                    guard !busy else { return }
                    busy = true; model.error = nil
                    let value = invitation; invitation = ""
                    Task { await model.pair(invitation: value); busy = false; completed = model.error == nil }
                }
                Button(L10n.text("Cancelar"), role: .cancel) { invitation = ""; origin = nil }
            } message: { Text(origin ?? "") }
        }
    }
    private func validate() {
        do { origin = try SecureInvitation.decode(invitation).server; confirmOrigin = true }
        catch { model.error = error.localizedDescription; invitation = "" }
    }
}

struct PhoneTerminal: View {
    @ObservedObject var model: RemoteModel
    let session: SessionInfo
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var confirmEnd = false
    @State private var draft = ""
    @State private var mirroredDraft = ""
    @State private var dictationPrefix = ""
    @State private var sent: (text: String, at: Date)?
    @StateObject private var dictation = PhoneDictation()
    @FocusState private var typing: Bool
    @State private var composing = false
    @Environment(\.look) private var look
    private var currentSession: SessionInfo { model.sessions.first(where: { $0.id == session.id }) ?? session }
    private var terminalTitle: String {
        let duplicate = model.sessions.filter { $0.name == currentSession.name && $0.context == currentSession.context }.count > 1
        return currentSession.name + (duplicate ? " · " + String(session.id.prefix(8)) : "")
    }
    private var running: Bool { model.sessions.first(where: { $0.id == session.id })?.running ?? false }
    private var writing: Bool { model.canWrite && running }
    /// While typing or dictating, only the terminal and the input bar stay on screen.
    private var immersive: Bool { writing && (typing || dictation.listening) }
    var body: some View {
        VStack(spacing: 0) {
            TerminalCanvas(feed: model.feed, editable: writing, input: { releaseDraft(); model.input($0) }, resize: model.resize,
                           keyboardRequested: openKeyboard)
                .overlay(alignment: .top) { notices }
            if writing { inputBar } else { statusBar }
        }
        .toolbarBackground(look.terminalBackground, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(look.terminalIsDark ? .dark : .light, for: .navigationBar)
        .toolbar(immersive ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(immersive)
        .animation(.easeOut(duration: 0.2), value: immersive)
        .onChange(of: typing) { _, focused in if !focused { composing = false } }
        .onChange(of: running) { _, _ in releaseDraft() }
        .onChange(of: writing) { _, next in if !next { releaseDraft(); typing = false } }
        .confirmationDialog(L10n.text(currentSession.canRemove == true ? "¿Cerrar y quitar esta sesión?" : "¿Terminar esta sesión?"), isPresented: $confirmEnd, titleVisibility: .visible) {
            Button(L10n.text(currentSession.canRemove == true ? "Cerrar y quitar" : "Terminar sesión"), role: .destructive) { model.closeSession(session.id) }
        } message: { Text([currentSession.group?.name, currentSession.name].compactMap { $0 }.joined(separator: " / ") + "\n" + L10n.text("Se detendrá la terminal. Su historial guardado se conservará.")) }
        .navigationTitle(terminalTitle).navigationBarTitleDisplayMode(.inline)
        .onAppear { model.attach(session.id) }.onDisappear {
            dictation.cancel()
            // Another terminal may have opened over this one and be attached already.
            if model.selected == session.id { model.leave() }
        }
        .onChange(of: model.selected) { _, selection in if selection == nil { dismiss() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    let place = [currentSession.group?.name, currentSession.context].compactMap { $0 }
                    if !place.isEmpty { Text(place.joined(separator: " · ")) }
                    if writing {
                        if let expiry = model.selectedInfo?.controlExpiresAt {
                            Text(L10n.text("Control autorizado hasta") + " " + expiry.formatted(date: .omitted, time: .shortened))
                        }
                        Button(L10n.text("Pasar a solo lectura"), systemImage: "eye") { model.release() }
                    }
                    if model.canMoveSessions && running { SessionMoveMenu(model: model, session: currentSession) }
                    Button(L10n.text("Reconectar"), systemImage: "arrow.clockwise") { model.reconnect() }
                    Button(L10n.text("Ocultar en este dispositivo"), systemImage: "eye.slash") { model.hideSession(session.id); dismiss() }
                    Button(model.closeActionTitle(currentSession), role: .destructive) {
                        if running { confirmEnd = true } else { model.closeSession(session.id) }
                    }.disabled(!model.canTerminate)
                } label: { Label(L10n.text("Opciones de sesión"), systemImage: "ellipsis.circle") }
            }
        }
    }
    /// Notices float over the terminal instead of taking rows from it.
    private var notices: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let notice = model.sessionNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(notice).font(.footnote).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    if model.diagnostic != nil {
                        Button(L10n.text("Copiar diagnóstico"), systemImage: "doc.on.doc", action: copyDiagnostic).labelStyle(.iconOnly)
                    }
                    Button(L10n.text("Cerrar aviso"), systemImage: "xmark") { model.sessionNotice = nil }.labelStyle(.iconOnly)
                }
                .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
            if model.loadingHistory { ProgressView().padding(8).background(.regularMaterial, in: Circle()) }
        }.padding(8)
    }
    private var statusBar: some View {
        HStack(spacing: 12) {
            Label(statusText, systemImage: model.browsingHistory ? "clock.arrow.circlepath" : "eye")
                .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 8)
            if running && model.ready {
                if model.browsingHistory && model.ownsControl {
                    Button(L10n.text("Volver al final")) { model.returnToLive() }.buttonStyle(.borderedProminent)
                } else {
                    Button(L10n.text("Escribir desde aquí")) { model.claim() }.buttonStyle(.borderedProminent).disabled(!model.canClaim)
                }
            } else if !model.hostAvailable || running {
                Button(L10n.text("Volver a conectar"), systemImage: "arrow.clockwise") { model.reconnect() }.buttonStyle(.bordered)
            }
        }
        .frame(minHeight: 44).padding(.horizontal, 12).padding(.vertical, 4).background(.bar)
    }
    private var statusText: String {
        guard model.ready && running else { return model.terminalStatus }
        if model.browsingHistory { return L10n.text("Viendo el historial") }
        return L10n.text(model.canClaim ? "Solo lectura" : "Solo lectura. Autoriza el control desde el Mac.")
    }
    private var inputBar: some View {
        VStack(spacing: 6) {
            if composing || typing || dictation.listening || !draft.isEmpty {
                // A native field gets reliable iOS dictation; each edit reaches the terminal as it happens.
                TextField(L10n.text(dictation.listening ? "Escuchando…" : "Escribe o dicta un comando"), text: $draft)
                    .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($typing).submitLabel(.send).onSubmit(sendDraft)
                    .onChange(of: draft) { _, next in
                        // Keyboard dictation may commit the line it already sent once Enter cleared the field.
                        if let sent, mirroredDraft.isEmpty, Date().timeIntervalSince(sent.at) < 3,
                           TerminalLineEdit.isDictationEcho(next, of: sent.text) {
                            draft = ""; return
                        }
                        let plain = TerminalLineEdit.plain(next)
                        guard plain == next else { draft = plain; return }
                        let edit = TerminalLineEdit.bytes(from: mirroredDraft, to: next)
                        if edit.isEmpty || model.input(edit) { mirroredDraft = next } else { releaseDraft() }
                    }
                    .padding(.horizontal, 8)
            }
            HStack(spacing: 6) {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        barButton(L10n.text(typing ? "Ocultar teclado" : "Mostrar teclado"),
                                  symbol: typing ? "keyboard.chevron.compact.down" : "keyboard") {
                            if typing { typing = false } else { openKeyboard() }
                        }
                        barButton(L10n.text(dictation.listening ? "Dejar de dictar" : "Dictar"),
                                  symbol: dictation.listening ? "mic.fill" : "mic", action: toggleDictation)
                            .tint(dictation.listening ? .red : .accentColor)
                        ForEach([("Esc", "\u{1b}"), ("Tab", "\t"), ("^C", "\u{3}")], id: \.0) { key($0.0, $0.1) }
                        shortcuts
                        ForEach([("↑", "\u{1b}[A"), ("↓", "\u{1b}[B"), ("←", "\u{1b}[D"), ("→", "\u{1b}[C")], id: \.0) { key($0.0, $0.1) }
                    }.padding(.leading, 8)
                }.scrollIndicators(.hidden)
                Button(L10n.text("Enviar"), systemImage: "return", action: sendDraft)
                    .labelStyle(.iconOnly).buttonStyle(.borderedProminent).frame(minWidth: 44, minHeight: 40).padding(.trailing, 8)
            }
        }
        .buttonStyle(.bordered).padding(.vertical, 6).background(.bar)
        // Swiping the bar down puts the keyboard away, like a sheet.
        .gesture(DragGesture(minimumDistance: 20).onEnded { if $0.translation.height > 20 { typing = false } })
    }
    private func barButton(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(label, systemImage: symbol, action: action).labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 40)
    }
    private func key(_ title: String, _ bytes: String) -> some View {
        Button(title) { send(bytes) }
            .font(.subheadline.monospaced()).frame(minWidth: 44, minHeight: 40)
            .accessibilityLabel(keyLabel(title))
    }
    private var shortcuts: some View {
        Menu {
            Section("Ctrl") {
                ForEach(["C", "D", "Z", "L", "R", "A", "E", "U", "W", "K"], id: \.self) { letter in
                    Button("Ctrl+" + letter) { send(String(UnicodeScalar(letter.unicodeScalars.first!.value & 0x1f)!)) }
                }
            }
            Section(L10n.text("Agentes")) {
                Button(L10n.text("Cambiar modo (⇧Tab)")) { send("\u{1b}[Z") }
                ForEach(["/clear", "/compact", "/resume"], id: \.self) { command in Button(command) { send(command + "\r") } }
            }
        } label: { Text("Ctrl").font(.subheadline.monospaced()).frame(minWidth: 44, minHeight: 40) }
        .accessibilityLabel(L10n.text("Atajos de control"))
    }
    /// The field only exists while composing, so it has to appear before it can take focus.
    private func openKeyboard() {
        composing = true
        DispatchQueue.main.async { typing = true }
    }
    private func send(_ bytes: String) { releaseDraft(); model.input(Data(bytes.utf8)) }
    private func sendDraft() {
        // The text is already on the terminal line; Enter runs it and the field starts over.
        if !mirroredDraft.isEmpty { sent = (mirroredDraft, Date()) }
        releaseDraft(); model.input(Data("\r".utf8))
    }
    /// Leaves whatever is on the terminal line there and stops mirroring it.
    private func releaseDraft() { dictation.cancel(); mirroredDraft = ""; draft = "" }
    private func toggleDictation() {
        if dictation.listening { dictation.stop(); return }
        // Dictating needs no keyboard, so the terminal keeps the space.
        typing = false
        dictationPrefix = draft.isEmpty || draft.hasSuffix(" ") ? draft : draft + " "
        Task { await dictation.start(text: { draft = dictationPrefix + $0 }, failed: { model.sessionNotice = $0 }) }
    }
    private func copyDiagnostic() {
        guard let diagnostic = model.diagnostic else { return }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        UIPasteboard.general.string = diagnostic + " | iOS " + UIDevice.current.systemVersion + " | AFK " + version + " (" + build + ")"
    }
    private func keyLabel(_ key: String) -> String {
        switch key {
        case "↑": return L10n.text("Flecha arriba")
        case "↓": return L10n.text("Flecha abajo")
        case "←": return L10n.text("Flecha izquierda")
        case "→": return L10n.text("Flecha derecha")
        case "^C": return L10n.text("Control C, interrumpir comando")
        default: return key
        }
    }
}

/// Hands-free dictation for the input bar. Partial results replace the draft as they
/// arrive, so corrections reach the terminal while the user is still speaking.
@MainActor
final class PhoneDictation: ObservableObject {
    @Published private(set) var listening = false
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    func start(text: @escaping (String) -> Void, failed: @escaping (String) -> Void) async {
        guard task == nil else { return }
        guard await Self.authorize() else { failed(L10n.text("Permite el micrófono y el reconocimiento de voz en Ajustes para dictar.")); return }
        guard task == nil, let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            failed(L10n.text("El dictado no está disponible ahora.")); return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        // Audio stays on the iPhone whenever the language supports it.
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        do {
            try AVAudioSession.sharedInstance().setCategory(.record, mode: .measurement, options: .duckOthers)
            try AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0)) { buffer, _ in request.append(buffer) }
            engine.prepare()
            try engine.start()
        } catch { stopAudio(); failed(error.localizedDescription); return }
        self.request = request; listening = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let transcript = result?.bestTranscription.formattedString
            let done = error != nil || result?.isFinal == true
            Task { @MainActor in
                // A cancelled or replaced recognition must never retype text.
                guard let self, self.request === request else { return }
                if let transcript { text(transcript) }
                if done { self.finish() }
            }
        }
    }
    /// Stops listening; the recognizer may still refine the last words it heard.
    func stop() {
        guard listening else { return }
        stopAudio(); request?.endAudio()
    }
    func cancel() {
        guard let task else { return }
        task.cancel(); finish()
    }
    private func finish() {
        if listening { stopAudio() }
        request = nil; task = nil
    }
    private func stopAudio() {
        listening = false
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    private static func authorize() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard speech == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }
}

struct PairingScanner: UIViewControllerRepresentable {
    let accept: (String) -> Void
    let unavailable: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(accept: accept, unavailable: unavailable) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .accurate, recognizesMultipleItems: false, isGuidanceEnabled: true, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() } catch { DispatchQueue.main.async { context.coordinator.unavailable() } }
        return scanner
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.finished = true; controller.stopScanning()
    }
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let accept: (String) -> Void
        var finished = false
        let unavailable: () -> Void
        init(accept: @escaping (String) -> Void, unavailable: @escaping () -> Void) { self.accept = accept; self.unavailable = unavailable }
        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            guard !finished else { return }; finished = true; scanner.stopScanning(); unavailable()
        }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            consume(addedItems, scanner: scanner)
        }
        func dataScanner(_ scanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            consume(updatedItems, scanner: scanner)
        }
        private func consume(_ items: [RecognizedItem], scanner: DataScannerViewController) {
            guard !finished else { return }
            for item in items {
                guard case .barcode(let barcode) = item, let value = barcode.payloadStringValue,
                      value.utf8.count <= 2048,
                      (try? SecureInvitation.decode(value)) != nil || value.hasPrefix("AFK2:") else { continue }
                finished = true; scanner.stopScanning(); accept(value); return
            }
        }
    }
}
