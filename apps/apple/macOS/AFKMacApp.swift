import Combine
import SwiftUI
import CoreImage.CIFilterBuiltins
import AFKCore
import AFKHost
import UniformTypeIdentifiers
import ServiceManagement

private struct SessionDrag: Codable, Transferable {
    let id: String
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.jesuspaz.afk.session", conformingTo: .data))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor var host: HostController? {
        didSet {
            // A terminal asked for while the window is closed needs one; reopening the app makes it.
            guard let host, host !== oldValue else { return }
            shown = host.$shown.map { $0 != nil }.merge(with: host.$showsDecisions).sink { wanted in
                guard wanted, !NSApp.windows.contains(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) else { return }
                NSWorkspace.shared.open(Bundle.main.bundleURL)
            }
            let notifier = Notifier(host: host)
            self.notifier = notifier
            // Published before the change is stored, so look right after.
            changes = host.objectWillChange.receive(on: RunLoop.main).sink { _ in notifier.refresh() }
            notifier.refresh()
        }
    }
    private var shown: AnyCancellable?
    private var changes: AnyCancellable?
    private var notifier: Notifier?
    private var waitingForTermination = false
    // Set by macOS on the quit request when logging out, restarting or shutting down.
    private var systemQuit: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent, event.eventClass == kCoreEventClass,
              event.eventID == kAEQuitApplication,
              let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown].map { OSType($0) }.contains(reason)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if waitingForTermination { return .terminateLater }
        guard let host, host.sessions.contains(where: \.running) else { host?.prepareToQuit(); return .terminateNow }
        // Logging out, restarting or shutting down: the terminals reopen next launch, so don't hold that up.
        if !systemQuit || !host.reopensAtLaunch {
            let alert = NSAlert(); alert.messageText = L10n.text("¿Detener AFK y sus sesiones?"); alert.informativeText = L10n.text("Se cerrarán los procesos de estas sesiones. Cerrar solo la ventana los mantiene activos.")
            alert.addButton(withTitle: L10n.text("Detener AFK")); alert.addButton(withTitle: L10n.text("Cancelar"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        waitingForTermination = true
        host.prepareToQuit()
        host.disconnect()
        host.sessions.forEach { $0.terminate() }
        Task { @MainActor in
            if !(await waitForExit(host, seconds: 2)) {
                for session in host.sessions where session.running { host.forceClose(id: session.id) }
            }
            let stopped = await waitForExit(host, seconds: 3)
            if stopped { host.shutdown() }
            waitingForTermination = false
            sender.reply(toApplicationShouldTerminate: stopped)
            if !stopped {
                host.quitCancelled()
                let failure = NSAlert()
                failure.messageText = L10n.text("No se pudo confirmar el cierre de todas las terminales")
                failure.informativeText = L10n.text("AFK seguirá abierto para que puedas revisar las sesiones que aún se están cerrando. El acceso remoto quedó desconectado.")
                failure.addButton(withTitle: L10n.text("Aceptar"))
                failure.runModal()
            }
        }
        return .terminateLater
    }
    @MainActor private func waitForExit(_ host: HostController, seconds: Int) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while host.sessions.contains(where: \.running) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}

@main
struct AFKMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var keepAwake = KeepAwake(folder: HostController.defaultAgentFolder)
    @AppStorage("keepAwakeMenuBar") private var keepAwakeMenuBar = true
    @StateObject private var host = HostController(historyDirectory: TerminalHistory.defaultDirectory, restoreFile: HostController.defaultRestoreFile, agentFolder: HostController.defaultAgentFolder, customizeFolder: Customizer.defaultFolder)
    var body: some Scene {
        WindowGroup("AFK") { CustomizedWorkspace(host: host).onAppear { delegate.host = host } }
            .defaultSize(width: 1040, height: 720)
            .commands { SessionWorkspaceCommands() }
        Settings {
            TabView {
                MacSettings().tabItem { Label(L10n.text("General"), systemImage: "gearshape") }
                ScheduledAgentsSettings(host: host).tabItem { Label(L10n.text("Agentes"), systemImage: "clock.arrow.circlepath") }
                if let customizer = host.customizer {
                    NotificationSettings(host: host, customizer: customizer).tabItem { Label(L10n.text("Avisos"), systemImage: "bell") }
                }
                KeepAwakeSettings(keepAwake: keepAwake).tabItem { Label(L10n.text("Despierto"), systemImage: "cup.and.saucer") }
            }
        }
        MenuBarExtra(isInserted: $keepAwakeMenuBar) { KeepAwakeMenu(keepAwake: keepAwake) } label: {
            Image(systemName: keepAwake.awake ? "cup.and.saucer.fill" : "cup.and.saucer")
        }
    }
}

private struct MacSettings: View {
    @AppStorage(HostController.sessionLimitKey) private var sessionLimit = HostController.defaultSessionLimit
    @AppStorage(HostController.reopenAtLaunchKey) private var reopenAtLaunch = true
    @State private var opensAtLogin = [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    @State private var loginError: String? = SMAppService.mainApp.status == .requiresApproval ? MacSettings.approvalHint : nil
    private static var approvalHint: String { L10n.text("Permite AFK en Ajustes del Sistema › General › Ítems de inicio.") }
    var body: some View {
        Form {
            Stepper(value: $sessionLimit, in: HostController.sessionLimitRange) {
                LabeledContent(L10n.text("Sesiones abiertas a la vez"), value: "\(sessionLimit)")
            }
            Text(L10n.text("Cada sesión mantiene su shell, su pantalla y su grabación en memoria. Las sesiones terminadas no cuentan."))
                .font(.caption).foregroundStyle(.secondary)
            Toggle(L10n.text("Reabrir las terminales al abrir AFK"), isOn: $reopenAtLaunch)
            Text(L10n.text("También tras un apagón. Vuelven en su última carpeta con el final de su salida; sus procesos no. Una conversación de Claude Code se retoma con claude --resume; si no, se repite el comando de inicio de su grupo."))
                .font(.caption).foregroundStyle(.secondary)
            Toggle(L10n.text("Abrir AFK al iniciar sesión"), isOn: Binding(get: { opensAtLogin }, set: setOpensAtLogin))
            if let loginError { Text(loginError).font(.caption).foregroundStyle(.secondary) }
        }.padding(20).frame(width: 420)
    }
    private func setOpensAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = SMAppService.mainApp.status == .requiresApproval ? Self.approvalHint : nil
        } catch { loginError = error.localizedDescription }
        // Waiting for approval in System Settings still counts as on.
        opensAtLogin = [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    }
}

/// Keeps the Mac from sleeping, always or during working hours, so remote sessions and agents stay reachable.
private struct KeepAwakeSettings: View {
    @ObservedObject var keepAwake: KeepAwake
    @AppStorage("keepAwakeMenuBar") private var menuBar = true
    var body: some View {
        Form {
            Picker(L10n.text("Mantener el Mac despierto"), selection: $keepAwake.schedule.mode) {
                Text(L10n.text("Nunca")).tag(KeepAwakeSchedule.Mode.off)
                Text(L10n.text("Siempre")).tag(KeepAwakeSchedule.Mode.always)
                Text(L10n.text("Horario laboral")).tag(KeepAwakeSchedule.Mode.workHours)
            }.pickerStyle(.segmented)
            if keepAwake.schedule.mode == .workHours {
                DatePicker(L10n.text("Desde"), selection: minutes(\.start), displayedComponents: .hourAndMinute)
                DatePicker(L10n.text("Hasta"), selection: minutes(\.end), displayedComponents: .hourAndMinute)
                LabeledContent(L10n.text("Días")) {
                    HStack(spacing: 4) {
                        ForEach(Array(Calendar.current.veryShortWeekdaySymbols.enumerated()), id: \.offset) { index, symbol in
                            Toggle(symbol, isOn: Binding(get: { keepAwake.schedule.weekdays.contains(index + 1) },
                                                         set: { on in if on { keepAwake.schedule.weekdays.insert(index + 1) } else { keepAwake.schedule.weekdays.remove(index + 1) } }))
                                .toggleStyle(.button)
                        }
                    }
                }
            }
            Toggle(L10n.text("También mientras Claude Code trabaja"), isOn: $keepAwake.schedule.whileClaudeWorks)
            Text(L10n.text("Cualquier Claude Code de este Mac, en AFK o no: el Mac sigue despierto mientras responde y vuelve a dormir cuando termina, aunque estés fuera del horario."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(L10n.text("Mantener también la pantalla encendida"), isOn: $keepAwake.schedule.display)
            Toggle(L10n.text("Mostrar en la barra de menús"), isOn: $menuBar)
            Text(KeepAwakeMenu.status(keepAwake)).font(.callout)
            Text(L10n.text("Fuera de este horario el Mac duerme como siempre. Con la tapa cerrada solo sigue despierto si está conectado a corriente y a una pantalla externa. Si usas Amphetamine, ya no hace falta. Claude también puede cambiar estos ajustes: lo explica el README de la carpeta de agentes."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(20).frame(width: 460)
    }
    private func minutes(_ key: WritableKeyPath<KeepAwakeSchedule, Int>) -> Binding<Date> {
        Binding(get: { Calendar.current.date(byAdding: .minute, value: keepAwake.schedule[keyPath: key], to: Calendar.current.startOfDay(for: Date())) ?? Date() },
                set: { let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
                       keepAwake.schedule[keyPath: key] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) })
    }
}

private struct KeepAwakeMenu: View {
    @ObservedObject var keepAwake: KeepAwake
    static func status(_ keepAwake: KeepAwake) -> String {
        if keepAwake.forClaude { return L10n.text("Despierto mientras Claude Code trabaja.") }
        guard keepAwake.awake else {
            return L10n.text(keepAwake.schedule.mode == .off ? "El Mac duerme como siempre." : "Fuera del horario: el Mac duerme como siempre.")
        }
        guard let until = keepAwake.until else { return L10n.text("El Mac se mantiene despierto.") }
        return L10n.format("Despierto hasta las %@.", until.formatted(date: .omitted, time: .shortened))
    }
    var body: some View {
        Text(Self.status(keepAwake))
        Picker(L10n.text("Mantener el Mac despierto"), selection: $keepAwake.schedule.mode) {
            Text(L10n.text("Nunca")).tag(KeepAwakeSchedule.Mode.off)
            Text(L10n.text("Siempre")).tag(KeepAwakeSchedule.Mode.always)
            Text(L10n.text("Horario laboral")).tag(KeepAwakeSchedule.Mode.workHours)
        }.pickerStyle(.inline)
        Toggle(L10n.text("También mientras Claude Code trabaja"), isOn: $keepAwake.schedule.whileClaudeWorks)
        Toggle(L10n.text("Mantener también la pantalla encendida"), isOn: $keepAwake.schedule.display)
        Divider()
        SettingsLink { Text(L10n.text("Ajustes…")) }
    }
}

/// Claude Code prompts that open as terminals in a group at set times.
private struct ScheduledAgentsSettings: View {
    @ObservedObject var host: HostController
    @State private var editing: ScheduledAgent?
    @State private var drafting = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("Abren una terminal en su grupo a la hora indicada y le dan a Claude Code tu instrucción. Míralas o toma el control desde el Mac o el iPhone. Solo corren con el Mac despierto y AFK abierto; lo que se pierda corre una vez al volver, hasta 6 horas después."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if host.agents.isEmpty {
                Text(L10n.text("Todavía no hay agentes.")).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 80)
            } else {
                List(host.agents) { agent in
                    ScheduledAgentRow(agent: agent, group: host.groups.first { $0.id == agent.groupID },
                                      open: host.agentSession(agent.id) != nil,
                                      run: { host.runAgent(id: agent.id) }, edit: { editing = agent }, delete: { host.deleteAgent(id: agent.id) })
                }.frame(minHeight: 180)
            }
            HStack {
                Spacer()
                Button(L10n.text("Crear con Claude…")) { drafting = true }
                Button(L10n.text("Nuevo agente…")) {
                    editing = ScheduledAgent(name: "", groupID: host.groups.first?.id ?? "", prompt: "", time: 7 * 60)
                }.disabled(host.groups.isEmpty)
            }
            if host.groups.isEmpty { Text(L10n.text("Crea primero un grupo: el agente corre en su carpeta.")).font(.caption).foregroundStyle(.secondary) }
        }.padding(20).frame(width: 520)
            .sheet(item: $editing) { agent in ScheduledAgentEditor(agent: agent, groups: host.groups, save: host.saveAgent) }
            .sheet(isPresented: $drafting) { AgentDraftForm(groups: host.groups) { host.draftAgent(groupID: $0, description: $1) != nil } }
    }
}

/// Opens Claude Code in a group to write the agent with you; it lands in the list once Claude saves it.
private struct AgentDraftForm: View {
    @Environment(\.dismiss) private var dismiss
    let groups: [SessionGroup]
    let open: (String?, String) -> Bool
    @State private var groupID: String?
    @State private var wish = ""
    init(groups: [SessionGroup], open: @escaping (String?, String) -> Bool) {
        self.groups = groups; self.open = open; _groupID = State(initialValue: groups.first?.id)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("Crear agente con Claude")).font(.title2.weight(.semibold))
            Form {
                TextField(L10n.text("Qué debe hacer"), text: $wish, prompt: Text(L10n.text("Revisa el cluster k8s cada mañana y resume lo que falle")), axis: .vertical)
                    .lineLimit(3...6)
                Picker(L10n.text("Grupo"), selection: $groupID) {
                    Text(L10n.text("Sin grupo")).tag(String?.none)
                    ForEach(groups) { group in Text(group.name).tag(Optional(group.id)) }
                }
            }
            Text(L10n.text("Abre una terminal con Claude Code en la carpeta del grupo. Te preguntará lo que falte y guardará el agente; aparece aquí cuando AFK lo acepta."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L10n.text("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Abrir Claude")) { if open(groupID, wish) { dismiss() } }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 500)
    }
}

private struct ScheduledAgentRow: View {
    let agent: ScheduledAgent
    let group: SessionGroup?
    let open: Bool
    let run: () -> Void, edit: () -> Void, delete: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            SessionGroupMark(group: group)
            VStack(alignment: .leading, spacing: 3) {
                Text(agent.name).fontWeight(.medium).foregroundStyle(agent.enabled ? .primary : .secondary)
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button(L10n.text("Ejecutar ahora"), action: run)
            Menu {
                Button(L10n.text("Editar…"), action: edit)
                Button(L10n.text("Eliminar"), role: .destructive, action: delete)
            } label: { Image(systemName: "ellipsis") }.menuStyle(.borderlessButton).fixedSize()
        }.padding(.vertical, 2)
    }
    private var summary: String { agent.summary(group: group, open: open) }
}

private struct ScheduledAgentEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var agent: ScheduledAgent
    @State private var time: Date
    @State private var precheck: String
    let groups: [SessionGroup]
    let save: (ScheduledAgent) -> Bool
    init(agent: ScheduledAgent, groups: [SessionGroup], save: @escaping (ScheduledAgent) -> Bool) {
        _agent = State(initialValue: agent); self.groups = groups; self.save = save
        _precheck = State(initialValue: agent.precheck ?? "")
        _time = State(initialValue: Calendar.current.date(byAdding: .minute, value: agent.time, to: Calendar.current.startOfDay(for: Date())) ?? Date())
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(agent.name.isEmpty ? L10n.text("Nuevo agente") : L10n.text("Editar agente")).font(.title2.weight(.semibold))
            Form {
                TextField(L10n.text("Nombre"), text: $agent.name)
                Picker(L10n.text("Grupo"), selection: $agent.groupID) {
                    ForEach(groups) { group in Text(group.name).tag(group.id) }
                }
                TextField(L10n.text("Instrucción para Claude"), text: $agent.prompt, prompt: Text(L10n.text("Sigue agentes/revision-k8s.md del vault")))
                DatePicker(L10n.text("Hora"), selection: $time, displayedComponents: .hourAndMinute)
                LabeledContent(L10n.text("Días")) {
                    HStack(spacing: 4) {
                        ForEach(Array(Calendar.current.veryShortWeekdaySymbols.enumerated()), id: \.offset) { index, symbol in
                            Toggle(symbol, isOn: Binding(get: { agent.weekdays.contains(index + 1) },
                                                         set: { on in if on { agent.weekdays.insert(index + 1) } else { agent.weekdays.remove(index + 1) } }))
                                .toggleStyle(.button)
                        }
                    }
                }
                TextField(L10n.text("Comprobación previa (opcional)"), text: $precheck, prompt: Text("kubectl get --raw /readyz")).font(.body.monospaced())
                Toggle(L10n.text("Activo"), isOn: $agent.enabled)
            }
            Text(L10n.text("La comprobación corre en la carpeta del grupo; Claude solo arranca si termina bien, así un día sin nada que hacer no gasta. Claude usa los permisos de tu configuración de Claude Code."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(L10n.text("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Guardar")) { if save(edited) { dismiss() } }.keyboardShortcut(.defaultAction).disabled(edited.cleaned == nil)
            }
        }.padding(24).frame(width: 500)
    }
    private var edited: ScheduledAgent {
        var value = agent
        let parts = Calendar.current.dateComponents([.hour, .minute], from: time)
        value.time = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        value.precheck = precheck
        return value
    }
}

private struct WorkspaceNavigation {
    let createSession: () -> Void
    let closeSession: (() -> Void)?
    let step: (Int) -> Void
    let jump: (Int) -> Void
    let profiles: [String]
    let selectProfile: (Int) -> Void
    let stepProfile: (Int) -> Void
    let quickOpen: () -> Void
    let hasSession: Bool
    let hasGroup: Bool
    let sessionHidden: Bool
    let perform: (WorkspaceCommand) -> Void
}
// Everything the mouse can do in the workspace also has a menu item and a shortcut.
private enum WorkspaceCommand {
    case rename, move, hide, newGroup, newProfile, editGroup, permissions, history, devices, connection, shortcuts
    case newTerminal, newBot, main, overview, panel, customize, decisions
}
private struct WorkspaceNavigationKey: FocusedValueKey {
    typealias Value = WorkspaceNavigation
}
private extension FocusedValues {
    var workspace: WorkspaceNavigation? {
        get { self[WorkspaceNavigationKey.self] }
        set { self[WorkspaceNavigationKey.self] = newValue }
    }
}
private struct SessionWorkspaceCommands: Commands {
    @FocusedValue(\.workspace) private var workspace
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L10n.text("Nueva sesión")) { workspace?.createSession() }.keyboardShortcut("n")
                .disabled(workspace == nil)
            Button(L10n.text("Nueva terminal")) { workspace?.perform(.newTerminal) }.keyboardShortcut("t")
                .disabled(workspace == nil)
            Button(L10n.text("Nuevo bot…")) { workspace?.perform(.newBot) }.keyboardShortcut("b", modifiers: [.command, .shift])
                .disabled(workspace == nil)
        }
        // ⌘W closes the terminal, like a tab in Terminal; the window moves to ⇧⌘W.
        CommandGroup(replacing: .saveItem) {
            // Without a selected session (Settings, empty profile) ⌘W still closes the window.
            Button(L10n.text("Cerrar sesión…")) {
                if let close = workspace?.closeSession { close() } else { NSApp.keyWindow?.performClose(nil) }
            }.keyboardShortcut("w")
            Button(L10n.text("Cerrar ventana")) { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w", modifiers: [.command, .shift])
        }
        CommandMenu(L10n.text("Sesión")) {
            Group {
                Button(L10n.text("Renombrar…")) { workspace?.perform(.rename) }.keyboardShortcut("r")
                Button(L10n.text("Mover a…")) { workspace?.perform(.move) }.keyboardShortcut("m", modifiers: [.command, .shift])
                Button(workspace?.sessionHidden == true ? L10n.text("Mostrar en la barra lateral") : L10n.text("Ocultar en este Mac")) { workspace?.perform(.hide) }.keyboardShortcut("h", modifiers: [.command, .shift])
                Button(L10n.text("Permisos de la sesión…")) { workspace?.perform(.permissions) }.keyboardShortcut("p", modifiers: [.command, .shift])
                Button(L10n.text("Hacer sesión principal")) { workspace?.perform(.main) }.disabled(workspace?.hasGroup != true)
            }.disabled(workspace?.hasSession != true)
            Divider()
            Button(L10n.text("Nuevo grupo…")) { workspace?.perform(.newGroup) }.keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(workspace == nil)
            Button(L10n.text("Editar grupo…")) { workspace?.perform(.editGroup) }.keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(workspace?.hasGroup != true)
            Button(L10n.text("Nuevo perfil…")) { workspace?.perform(.newProfile) }.keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(workspace == nil)
            Divider()
            Group {
                Button(L10n.text("Historial guardado")) { workspace?.perform(.history) }.keyboardShortcut("y")
                Button(L10n.text("Dispositivos")) { workspace?.perform(.devices) }.keyboardShortcut("d", modifiers: [.command, .shift])
                Button(L10n.text("Conexión")) { workspace?.perform(.connection) }.keyboardShortcut("c", modifiers: [.command, .shift])
            }.disabled(workspace == nil)
        }
        CommandGroup(after: .appSettings) {
            Button(L10n.text("Personalizar AFK…")) { workspace?.perform(.customize) }.keyboardShortcut(",", modifiers: [.command, .shift])
                .disabled(workspace == nil)
        }
        CommandGroup(after: .sidebar) {
            Button(L10n.text("Mostrar u ocultar panel")) { workspace?.perform(.panel) }.keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(workspace == nil)
        }
        CommandGroup(replacing: .help) {
            Button(L10n.text("Atajos de teclado")) { workspace?.perform(.shortcuts) }.keyboardShortcut("/")
                .disabled(workspace == nil)
        }
        CommandMenu(L10n.text("Ir")) {
            Button(L10n.text("Ir a terminal…")) { workspace?.quickOpen() }.keyboardShortcut("k")
            Button(L10n.text("Vista general")) { workspace?.perform(.overview) }.keyboardShortcut("o", modifiers: [.command, .shift])
            Button(L10n.text("Avisos")) { workspace?.perform(.decisions) }.keyboardShortcut("a", modifiers: [.command, .shift])
            Divider()
            Button(L10n.text("Terminal anterior")) { workspace?.step(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button(L10n.text("Terminal siguiente")) { workspace?.step(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            Divider()
            ForEach(1...9, id: \.self) { number in
                Button(L10n.format("Terminal %lld", number)) { workspace?.jump(number - 1) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
            }
            Divider()
            Button(L10n.text("Perfil anterior")) { workspace?.stepProfile(-1) }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button(L10n.text("Perfil siguiente")) { workspace?.stepProfile(1) }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            ForEach(Array((workspace?.profiles ?? []).prefix(9).enumerated()), id: \.offset) { index, name in
                Button(name) { workspace?.selectProfile(index) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .control])
            }
        }
    }
}

private enum WorkspaceSheet: String, Identifiable {
    case pair, devices, server, permissions
    var id: String { rawValue }
    var title: String {
        switch self {
        case .pair: return L10n.text("Vincular iPhone")
        case .devices: return L10n.text("Dispositivos")
        case .server: return L10n.text("Conexión")
        case .permissions: return L10n.text("Permisos de la sesión")
        }
    }
}

// A stop in the sidebar: a terminal, or an empty group to land on before ⌘N.
@MainActor enum WorkspaceItem {
    case session(HostSession), group(String), bot(String)
    static let overview = "overview"
    var tag: String {
        switch self {
        // A bot keeps its place in the sidebar while its terminals come and go.
        case .session(let session): session.running ? session.botID.map { Self.bot($0).tag } ?? session.id : session.id
        case .group(let id): "group:" + id
        case .bot(let id): "bot:" + id
        }
    }
}

/// Draws the workspace with the person's own look, and again when a translation changes.
private struct CustomizedWorkspace: View {
    @ObservedObject var host: HostController
    var body: some View {
        if let customizer = host.customizer { Customized(host: host, customizer: customizer) } else { MacWorkspace(host: host) }
    }
    private struct Customized: View {
        let host: HostController
        @ObservedObject var customizer: Customizer
        var body: some View {
            MacWorkspace(host: host).id(customizer.languageRevision)
                .environment(\.look, customizer.look).tint(customizer.look.accent.flatMap(Color.init(hex:)))
        }
    }
}

struct MacWorkspace: View {
    @ObservedObject var host: HostController
    @AppStorage("workspaceProfile") private var profile: WorkspaceProfile = .personal
    @State private var selected: String?
    @AppStorage("relayURL") private var server = ""
    @State private var sheet: WorkspaceSheet?
    @State private var showingHistory = false
    @State private var permissionSession: HostSession?
    @State private var renaming: HostSession?
    @State private var editingGroup: SessionGroup?
    @State private var showingGroupEditor = false
    @State private var showingProfileEditor = false
    @State private var newProfileName = ""
    @State private var targetedGroup: String?
    @State private var closingSession: HostSession?
    @State private var switcherClose: HostSession?
    @State private var moving: HostSession?
    @State private var showingShortcuts = false
    @State private var forceClosing = false
    @AppStorage("collapsedSessionGroups") private var collapsedGroupIDs = ""
    private var collapsedGroups: Set<String> { Set(collapsedGroupIDs.split(separator: ",").map(String.init)) }
    @State private var showingHidden = false
    @State private var showingEnded = false
    @State private var lastHidden: HostSession?
    @State private var removedGroup: SessionGroup?
    @State private var removedGroupSessions: [String] = []
    @State private var removedGroupProfile: WorkspaceProfile = .personal
    @State private var emptyTitle: String?
    @State private var showingSwitcher = false
    @State private var pendingSelection: String?
    @State private var lastSelection: [WorkspaceProfile: String] = [:]
    // Direction of the last ⌘⌥↑/↓, so closing a terminal lands on the next one that way.
    @State private var movingDown = true

    @State private var choosingBot = false
    @State private var editingBot: Bot?
    @State private var restartingBot: Bot?
    @State private var deletingBot: Bot?
    @State private var customizing = false
    @State private var showingDecisions = false
    @AppStorage("openPanel") private var openPanel = ""
    @AppStorage("collapsedSections") private var collapsedSectionNames = ""
    @Environment(\.look) private var look
    @Environment(\.controlActiveState) private var controlActiveState

    private var profileBots: [Bot] { host.bots.filter { $0.profile == profile.rawValue } }
    private var selectedBot: Bot? { profileBots.first { WorkspaceItem.bot($0.id).tag == selected } }
    private func isSelected(_ session: HostSession) -> Bool { WorkspaceItem.session(session).tag == selected }
    // Sidebar order, for ⌘⌥↑ / ⌘⌥↓: terminals and bots, plus every group that has no terminals.
    private var navigationStops: [WorkspaceItem] {
        look.sections.flatMap { section -> [WorkspaceItem] in
            switch section {
            case .bots: return profileBots.map { .bot($0.id) }
            case .terminals: return visible(groupID: nil).map(WorkspaceItem.session)
            case .groups: return shownGroups.flatMap { group in
                let sessions = visible(groupID: group.id)
                return sessions.isEmpty ? [.group(group.id)] : sessions.map(WorkspaceItem.session)
            }
            }
        }
    }
    private var navigationOrder: [HostSession] {
        navigationStops.compactMap { item in
            switch item {
            case .session(let session): return session
            case .bot(let id): return host.botSession(id)
            case .group: return nil
            }
        }
    }
    private var selectedGroupID: String? {
        guard let selected else { return nil }
        if let session = selectedSession { return session.groupID }
        return profileGroups.first { WorkspaceItem.group($0.id).tag == selected }?.id
    }
    private func open(_ item: WorkspaceItem) {
        switch item {
        case .session(let session): open(session)
        case .group(let id): expand(id); selected = item.tag
        case .bot: selected = item.tag
        }
    }
    private func open(_ session: HostSession) {
        expand(session.groupID)
        // Switching profile clears the selection, so select once that has happened.
        let tag = WorkspaceItem.session(session).tag
        if session.profile != profile { pendingSelection = tag; profile = session.profile }
        else { selected = tag }
    }
    private func expand(_ groupID: String?) {
        guard let groupID, collapsedGroups.contains(groupID) else { return }
        collapsedGroupIDs = collapsedGroups.subtracting([groupID]).sorted().joined(separator: ",")
    }
    private func step(_ offset: Int) {
        let order = navigationStops
        guard !order.isEmpty else { return }
        let current = order.firstIndex { $0.tag == selected } ?? (offset > 0 ? -1 : order.count)
        movingDown = offset > 0
        open(order[(current + offset + order.count) % order.count])
    }
    private var navigation: WorkspaceNavigation {
        WorkspaceNavigation(
            createSession: { createSession(groupID: selectedGroupID) },
            closeSession: selectedSession.map { session in { requestClose(session) } },
            step: step,
            jump: { index in if navigationOrder.indices.contains(index) { open(navigationOrder[index]) } },
            profiles: host.profiles.map(profileName),
            selectProfile: { index in if host.profiles.indices.contains(index) { profile = host.profiles[index] } },
            stepProfile: { offset in
                guard let current = host.profiles.firstIndex(of: profile) else { return }
                profile = host.profiles[(current + offset + host.profiles.count) % host.profiles.count]
            },
            quickOpen: { showingSwitcher = true },
            hasSession: selectedSession != nil,
            hasGroup: selectedGroupID != nil,
            sessionHidden: selectedSession?.isHidden == true,
            perform: perform)
    }
    private var selectedSession: HostSession? { profileSessions.first(where: isSelected) }
    private func perform(_ command: WorkspaceCommand) {
        let session = selectedSession
        switch command {
        case .newTerminal: createSession()
        case .newBot: choosingBot = true
        case .main: if let session { host.setMain(id: session.id, main: !session.isMain) }
        case .overview: selected = WorkspaceItem.overview
        case .panel:
            let panels = host.customizer?.panels ?? []
            if panels.isEmpty { customizing = true } else { openPanel = panels.contains { $0.id == openPanel } ? "" : panels[0].id }
        case .customize: customizing = true
        case .decisions: showingDecisions.toggle()
        // A bot's name and place belong to the bot.
        case .rename: if let bot = selectedBot { editingBot = bot } else { renaming = session }
        case .move: if session?.botID == nil { moving = session }
        case .hide:
            guard let session, session.botID == nil else { break }
            if session.isHidden { host.setHidden(id: session.id, hidden: false) } else { hide(session) }
        case .permissions: if let session { permissionSession = session; sheet = .permissions }
        case .newGroup: editingGroup = nil; showingGroupEditor = true
        case .editGroup:
            if let group = host.groups.first(where: { $0.id == selectedGroupID }) { editingGroup = group; showingGroupEditor = true }
        case .newProfile: newProfileName = ""; showingProfileEditor = true
        case .history: showingHistory = true
        case .devices: sheet = .devices
        case .connection: sheet = .server
        case .shortcuts: showingShortcuts = true
        }
    }

    private func createSession(groupID: String? = nil) {
        guard let session = host.create(profile: profile, groupID: groupID) else { return }
        selected = session.id
    }
    private func group(for session: HostSession) -> SessionGroup? {
        host.groups.first { $0.id == session.groupID }
    }
    private func openBot(_ bot: Bot) { selected = WorkspaceItem.bot(bot.id).tag; host.openBot(id: bot.id) }
    private func customize(_ wish: String) {
        if let session = host.customize(wish: wish, profile: profile) { selected = session.id }
    }
    private func selectNeighbor(of session: HostSession) {
        guard isSelected(session), session.botID == nil else { return }
        selected = SessionNeighbor.pick(after: session.id, in: navigationOrder.map { WorkspaceItem.session($0).tag }, forward: movingDown)
        if selected == nil { emptyTitle = session.name }
    }
    private func hide(_ session: HostSession) {
        selectNeighbor(of: session)
        host.setHidden(id: session.id, hidden: true)
        lastHidden = session
    }
    private func remove(_ session: HostSession) {
        selectNeighbor(of: session)
        if forceClosing { host.forceClose(id: session.id) }
        else if session.running { host.closeAndRemove(id: session.id) }
        else { host.removeEnded(id: session.id) }
    }
    private func profileName(_ profile: WorkspaceProfile) -> String { host.profileName(profile) }
    private func readyCount(_ profile: WorkspaceProfile) -> Int {
        host.sessions.filter { $0.profile == profile && $0.running && $0.activity == .ready && !host.removalRequested.contains($0.id) }.count
    }
    /// Profiles switch the whole workspace, so they sit above everything else in the sidebar.
    @ViewBuilder private var profileSwitcher: some View {
        if host.profiles.count <= 3 {
            HStack(spacing: 2) {
                ForEach(host.profiles, id: \.self) { item in
                    Button { profile = item } label: {
                        HStack(spacing: 5) {
                            Text(profileName(item)).lineLimit(1)
                            if item != profile, readyCount(item) > 0 { ReadyBadge(count: readyCount(item)) }
                        }
                        .font(.callout.weight(item == profile ? .semibold : .regular)).foregroundStyle(item == profile ? .primary : .secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 5)
                        .background(item == profile ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(item == profile ? .isSelected : [])
                }
            }.padding(2).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityElement(children: .contain).accessibilityIdentifier("workspace-profile")
        } else {
            HStack {
                profilePicker.pickerStyle(.menu).labelsHidden()
                let others = host.profiles.filter { $0 != profile }.reduce(0) { $0 + readyCount($1) }
                if others > 0 { ReadyBadge(count: others) }
            }
        }
    }
    private var profilePicker: some View {
        Picker(L10n.text("Perfil"), selection: $profile) {
            ForEach(host.profiles, id: \.self) { profile in
                Text(profileName(profile)).tag(profile)
            }
        }.accessibilityIdentifier("workspace-profile")
    }
    private func dropHighlight(_ targeted: Bool) -> some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color.accentColor.opacity(targeted ? 0.18 : 0))
            .strokeBorder(Color.accentColor.opacity(targeted ? 0.7 : 0), lineWidth: 1.5)
            .animation(.easeOut(duration: 0.12), value: targeted)
    }
    private var profileSessions: [HostSession] {
        host.sessions.filter { $0.profile == profile && !host.removalRequested.contains($0.id) }
    }
    private var profileGroups: [SessionGroup] { host.groups.filter { host.profile(forGroup: $0.id) == profile } }
    private var shownGroups: [SessionGroup] {
        look.sidebar.emptyGroups == false ? profileGroups.filter { !visible(groupID: $0.id).isEmpty } : profileGroups
    }
    private var hidden: [HostSession] { profileSessions.filter(\.isHidden) }
    private var ended: [HostSession] { profileSessions.filter { !$0.running && !$0.isHidden } }
    private func visible(groupID: String?) -> [HostSession] {
        let found = profileSessions.filter { $0.running && !$0.isHidden && $0.botID == nil && $0.groupID == groupID }
        return found.filter(\.isMain) + found.filter { !$0.isMain }
    }
    var body: some View {
        workspaceWithEditors
        .frame(minWidth: 860, minHeight: 520)
        .onAppear {
            if !host.profiles.contains(profile) { profile = .personal }
            if host.sessions.isEmpty { host.restoreSessions() }
            if host.sessions.isEmpty { createSession() }
            else if selected == nil { selected = navigationOrder.first.map { WorkspaceItem.session($0).tag } }
        }
        .task { await host.restoreConnection(server: server) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            host.checkConnection(force: true)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            host.checkConnection(force: true)
        }
        .onChange(of: host.sessions.map(\.id)) { _, next in
            // An empty group stays selected while it has no terminals of its own.
            if let selected, selected != WorkspaceItem.overview, selectedBot == nil, !next.contains(selected), selectedGroupID == nil || !visible(groupID: selectedGroupID).isEmpty { self.selected = nil }
        }
        .onChange(of: selectionLeft) { _, left in
            // Hidden or closed by Claude Code or an iPhone: move on, as when it is done here.
            guard left, let id = selected else { return }
            let groupID = host.sessions.first { $0.id == id }?.groupID
            selected = (navigationOrder.first { $0.groupID == groupID } ?? navigationOrder.first).map { WorkspaceItem.session($0).tag }
        }
        .onChange(of: host.shown, initial: true) { _, id in
            guard let id else { return }
            if let session = host.sessions.first(where: { $0.id == id && $0.running }) { open(session) }
            host.shown = nil
        }
        .onChange(of: host.showsDecisions, initial: true) { _, wanted in
            guard wanted else { return }
            showingDecisions = true; host.showsDecisions = false
        }
        .onChange(of: selected) { _, next in
            if let next { lastSelection[profile] = next }
        }
        .onChange(of: profile) { _, _ in
            // Come back to the terminal last used in this profile, or its first one.
            let remembered = lastSelection[profile].flatMap { tag in tag == WorkspaceItem.overview || navigationStops.contains { $0.tag == tag } ? tag : nil }
            selected = pendingSelection ?? remembered ?? navigationOrder.first.map { WorkspaceItem.session($0).tag }
            pendingSelection = nil; emptyTitle = nil; lastHidden = nil; removedGroup = nil
        }
    }
    // In parts, because the compiler checks each one on its own and the whole takes too long.
    private var workspace: some View {
        NavigationSplitView { sidebar } detail: { detail }
        .focusedSceneValue(\.workspace, navigation)
        .toolbar { toolbarItems }
    }
    private var workspaceWithSheets: some View {
        workspace
        .sheet(isPresented: $showingHistory) {
            SavedTerminalHistory(active: Set(host.sessions.filter(\.running).compactMap { $0.feed.history?.entry.id }))
        }
        .sheet(item: $sheet) { destination in
            MacConnectionSheet(host: host, server: $server, destination: destination,
                               session: destination == .permissions ? permissionSession : nil)
        }
        .sheet(isPresented: $showingSwitcher, onDismiss: {
            // A second sheet can only appear once the switcher is gone.
            if let session = switcherClose { switcherClose = nil; requestClose(session) }
        }) {
            SessionSwitcher(host: host, currentProfile: profile, open: open, close: { switcherClose = $0 })
        }
        .sheet(item: $closingSession) { session in
            CloseSessionPrompt(name: session.name, force: forceClosing) { remove(session) }
        }
        .sheet(item: $moving) { session in
            MoveSessionPicker(host: host, session: session) { destination in
                switch destination {
                case .group(let id): host.moveSession(id: session.id, groupID: id)
                case .profile(let target):
                    if isSelected(session) { selected = nil }
                    host.moveSession(id: session.id, profile: target)
                }
            }
        }
    }
    private var workspaceWithEditors: some View {
        workspaceWithSheets
        .sheet(isPresented: $showingShortcuts) { KeyboardShortcutsSheet() }
        .modifier(BotSheets(host: host, profile: profile, choosing: $choosingBot, editing: $editingBot, restarting: $restartingBot, deleting: $deletingBot,
                            saved: { selected = WorkspaceItem.bot($0).tag }, draft: { customize("a new AFK bot in the \(host.profileName(profile)) profile. " + $0) }))
        .sheet(isPresented: $customizing) { if let customizer = host.customizer { CustomizeSheet(customizer: customizer, ask: customize) } }
        .onChange(of: viewed, initial: true) { _, next in host.viewing = next }
        .sheet(item: $renaming) { session in
            SessionNameEditor(session: session) { host.renameSession(id: session.id, label: $0) }
        }
        .alert(L10n.text("Nuevo perfil…"), isPresented: $showingProfileEditor) {
            TextField(L10n.text("Nombre"), text: $newProfileName)
            Button(L10n.text("Crear")) {
                if let created = host.createProfile(name: newProfileName) { profile = created }
            }.disabled(SessionMetadata.clean(newProfileName) == nil ||
                host.profiles.contains { profileName($0).localizedCaseInsensitiveCompare(SessionMetadata.clean(newProfileName) ?? "") == .orderedSame })
            Button(L10n.text("Cancelar"), role: .cancel) {}
        }
        .sheet(isPresented: $showingGroupEditor) {
            SessionGroupEditor(group: editingGroup, start: editingGroup.map { host.groupStarts[$0.id] ?? GroupStart() } ?? host.lastGroupStart) { name, symbol, color, emoji, start in
                if let group = editingGroup {
                    host.updateGroup(SessionGroup(id: group.id, name: name, symbol: symbol, color: color, emoji: emoji))
                    host.setGroupStart(id: group.id, start: start)
                } else if let group = host.createGroup(name: name, symbol: symbol, color: color, emoji: emoji, profile: profile, start: start) {
                    // Land on the new group so ⌘N opens its first terminal there.
                    expand(group.id); selected = WorkspaceItem.group(group.id).tag
                }
            }
        }
        .alert(L10n.text("No se pudo completar la acción"), isPresented: Binding(
            get: { host.error != nil && sheet == nil }, set: { if !$0 { host.error = nil } }
        )) { Button(L10n.text("Aceptar")) { host.error = nil } } message: { Text(host.error ?? "") }
    }
    private var sidebar: some View {
        // Stacked, not inset: rows scrolling under the tabs or the footer would show through them.
        VStack(spacing: 0) {
            profileSwitcher.padding(.horizontal, 12).padding(.bottom, 6)
            List(selection: $selected) {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.grid.2x2").foregroundStyle(.secondary).frame(width: 20)
                        Text(look.name("overview", "Vista general"))
                        Spacer(minLength: 4)
                        if readyCount(profile) > 0 { ReadyBadge(count: readyCount(profile)) }
                    }.padding(.vertical, look.rowPadding).tag(WorkspaceItem.overview)
                }
                ForEach(look.sections, id: \.self) { section in
                    switch section {
                    case .bots: botSection
                    case .terminals: terminalSection
                    case .groups: ForEach(shownGroups) { group in groupSection(group) }
                    }
                }
                hiddenAndEndedSection
            }
            .listStyle(.sidebar).environment(\.defaultMinListRowHeight, look.rowHeight)
            .scrollContentBackground(.hidden)
            // Dropping on empty sidebar space takes a session out of its group.
            .dropDestination(for: SessionDrag.self) { items, _ in
                drop(items, into: nil)
            } isTargeted: { targetedGroup = $0 ? "ungrouped" : nil }
            .overlay { dropHighlight(targetedGroup == "ungrouped").padding(4).allowsHitTesting(false) }
            sidebarFooter
        }
        .background { look.tint(currentGroup).ignoresSafeArea().animation(.easeInOut(duration: 0.25), value: currentGroup?.color) }
        .navigationSplitViewColumnWidth(min: 230, ideal: 270, max: 360)
    }
    private var hiddenAndEndedSection: some View {
        // Its own section, or these would read as part of the last group.
        Section {
            if !hidden.isEmpty {
                DisclosureGroup(isExpanded: $showingHidden) {
                    ForEach(hidden) { session in
                        HStack {
                            sessionRow(session)
                            Button(L10n.text("Mostrar")) {
                                host.setHidden(id: session.id, hidden: false)
                                selected = session.id
                            }.buttonStyle(.borderless)
                        }.selectionDisabled()
                    }
                } label: { Label(L10n.text("Ocultas") + " · " + hidden.count.formatted(), systemImage: "eye.slash") }
            }
            if !ended.isEmpty {
                DisclosureGroup(isExpanded: $showingEnded) {
                    ForEach(ended) { session in sessionRow(session) }
                } label: { Label(L10n.text("Terminadas") + " · " + ended.count.formatted(), systemImage: "stop.circle") }
            }
        }
    }
    private var sidebarFooter: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let lastHidden {
                HStack {
                    Text(L10n.text("Sesión oculta")).font(.caption)
                    Spacer()
                    Button(L10n.text("Deshacer")) {
                        host.setHidden(id: lastHidden.id, hidden: false)
                        self.lastHidden = nil
                    }
                }
            }
            if let removedGroup {
                HStack {
                    Text(L10n.text("Grupo eliminado")).font(.caption)
                    Spacer()
                    Button(L10n.text("Deshacer")) {
                        host.restoreGroup(removedGroup, sessionIDs: removedGroupSessions, profile: removedGroupProfile)
                        self.removedGroup = nil
                    }
                }
            }
            HStack(spacing: 12) {
                Button { sheet = .server } label: { RemoteAccessStatus(host: host, relay: host.relay) }.help(L10n.text("Conexión"))
                Spacer(minLength: 0)
                Group {
                    Button { showingHistory = true } label: { Label(L10n.text("Historial guardado"), systemImage: "clock") }.help(L10n.text("Historial guardado"))
                    Button { sheet = .devices } label: { Label(L10n.text("Dispositivos"), systemImage: "iphone") }.help(L10n.text("Dispositivos"))
                    Button { customizing = true } label: { Label(L10n.text("Personalizar AFK…"), systemImage: "paintbrush") }.help(L10n.text("Personalizar AFK…"))
                }.labelStyle(.iconOnly).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain).padding(.horizontal, 14).padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading)
    }
    private var detail: some View {
        terminals
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { look.tint(currentGroup).ignoresSafeArea().animation(.easeInOut(duration: 0.25), value: currentGroup?.color) }
        .toolbarBackground(.hidden, for: .windowToolbar)
        .navigationTitle(windowTitle)
        .navigationSubtitle(windowSubtitle)
        .inspector(isPresented: Binding(get: { currentPanel != nil }, set: { if !$0 { openPanel = "" } })) {
            if let panel = currentPanel {
                PanelView(html: panel.html, state: PanelState(host: host, look: look, profile: profile, selected: selectedSession?.id), perform: performFromPanel)
                    .id(panel.id).inspectorColumnWidth(min: 240, ideal: 320, max: 560)
            }
        }
    }
    private var terminals: some View {
        ZStack {
            // Keep every live renderer attached, including hidden sessions.
            ForEach(host.sessions) { session in
                LocalTerminalPane(session: session, active: isSelected(session) && session.profile == profile && !session.isHidden && !session.closing && !presenting)
                    .opacity(session.profile == profile && isSelected(session) ? 1 : 0)
                    .allowsHitTesting(session.profile == profile && isSelected(session))
                    .accessibilityHidden(session.profile != profile || !isSelected(session))
            }
            if selected == WorkspaceItem.overview {
                OverviewView(host: host, sessions: navigationOrder, open: open)
            } else if let bot = selectedBot, selectedSession == nil {
                BotPage(bot: bot, open: { openBot(bot) }, run: { host.runBot(id: bot.id) }, edit: { editingBot = bot })
            } else if selectedSession == nil {
                ContentUnavailableView {
                    Label(L10n.text("Elige una terminal"), systemImage: "terminal")
                } description: {
                    if let group = profileGroups.first(where: { $0.id == selectedGroupID }) { Text(group.name).fontWeight(.medium) }
                    else if let emptyTitle { Text(emptyTitle).fontWeight(.medium) }
                    Text(L10n.text("Selecciona una sesión en la barra lateral o abre una nueva."))
                } actions: {
                    Button(L10n.text("Nueva sesión")) { createSession(groupID: selectedGroupID) }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
    private var windowTitle: String {
        selectedSession?.name ?? selectedBot?.name ?? (selected == WorkspaceItem.overview ? look.name("overview", "Vista general") : "AFK")
    }
    private var windowSubtitle: String {
        guard let session = selectedSession else { return "" }
        let place = session.context == session.name ? nil : session.context
        return [group(for: session)?.name, place].compactMap { $0 }.joined(separator: " · ")
    }
    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) { DecisionButton(host: host, showing: $showingDecisions) }
        ToolbarItemGroup(placement: .primaryAction) {
            if let session = selectedSession {
                ControlPill(session: session, enabled: !presenting)
            }
            if !look.actions.isEmpty {
                Menu {
                    ForEach(look.actions) { action in
                        Button(action.title, systemImage: action.symbol) { run(action.id) }
                    }
                } label: { Label(L10n.text("Acciones"), systemImage: "bolt") }.help(L10n.text("Acciones"))
            }
            if let panels = host.customizer?.panels, !panels.isEmpty {
                Menu {
                    ForEach(panels) { panel in
                        Toggle(panel.title, isOn: Binding(get: { currentPanel?.id == panel.id }, set: { openPanel = $0 ? panel.id : "" }))
                    }
                } label: { Label(L10n.text("Paneles"), systemImage: "sidebar.right") }.help(L10n.text("Paneles"))
            }
            if let session = selectedSession {
                Menu { sessionActions(session) } label: { Label(L10n.text("Sesión"), systemImage: "ellipsis") }.help(L10n.text("Sesión"))
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button(L10n.text("Nueva sesión"), systemImage: "plus.rectangle") { navigation.createSession() }
                Button(L10n.text("Nueva terminal"), systemImage: "terminal") { createSession() }
                Button(L10n.text("Nuevo bot…"), systemImage: "sparkles") { choosingBot = true }
                Divider()
                Button(L10n.text("Nuevo grupo…")) { editingGroup = nil; showingGroupEditor = true }
                Button(L10n.text("Nuevo perfil…")) { newProfileName = ""; showingProfileEditor = true }
                    .disabled(host.profiles.count >= 64)
            } label: { Label(L10n.text("Nueva sesión"), systemImage: "plus") } primaryAction: { navigation.createSession() }
                .help(L10n.text("Nueva sesión junto a la actual (⌘N). Mantén pulsado para crear un grupo o perfil."))
                .accessibilityIdentifier("new-session")
        }
    }

    private var selectionLeft: Bool {
        host.sessions.contains { $0.id == selected && ($0.isHidden || host.removalRequested.contains($0.id)) }
    }
    /// The group whose color the window takes.
    private var currentGroup: SessionGroup? {
        selectedBot?.mark ?? host.groups.first { $0.id == selectedGroupID }
    }
    /// Anything in front of the terminal takes the keyboard from it.
    private var presenting: Bool {
        sheet != nil || showingHistory || renaming != nil || showingGroupEditor || showingProfileEditor || showingSwitcher || closingSession != nil
            || moving != nil || showingShortcuts || choosingBot || editingBot != nil || customizing
    }
    private var viewed: String? { controlActiveState == .inactive ? nil : selectedSession?.id }
    private var currentPanel: Customizer.Panel? { host.customizer?.panels.first { $0.id == openPanel } }
    private func run(_ action: String) {
        if let session = host.runAction(id: action, in: selectedSession, profile: profile, groupID: selectedGroupID) { selected = WorkspaceItem.session(session).tag }
    }
    private func performFromPanel(_ type: String, _ id: String) {
        switch type {
        case "open": if let session = host.sessions.first(where: { $0.id == id && $0.running }) { open(session) }
        case "openBot": if let bot = host.bots.first(where: { $0.id == id }), bot.profile == profile.rawValue { openBot(bot) }
        case "runBot": host.runBot(id: id)
        case "run": run(id)
        default: break
        }
    }
    private func expanded(_ section: Look.Section) -> Binding<Bool> {
        let names = Set(collapsedSectionNames.split(separator: ",").map(String.init))
        return Binding(get: { !names.contains(section.rawValue) }, set: {
            collapsedSectionNames = ($0 ? names.subtracting([section.rawValue]) : names.union([section.rawValue])).sorted().joined(separator: ",")
        })
    }
    private func addButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "plus").font(.caption.weight(.semibold)).frame(width: 18, height: 18).contentShape(Rectangle()) }
            .buttonStyle(.plain).foregroundStyle(.secondary).help(L10n.text(title)).accessibilityLabel(L10n.text(title))
    }
    private var botSection: some View {
        Section(isExpanded: expanded(.bots)) {
            ForEach(profileBots) { bot in
                BotRow(bot: bot, session: host.botSession(bot.id)).tag(WorkspaceItem.bot(bot.id).tag).contextMenu { botActions(bot) }
            }
        } header: {
            HStack { Text(look.name("bots", "Bots")); Spacer(); addButton("Nuevo bot…") { choosingBot = true } }
        }
    }
    private var terminalSection: some View {
        Section(isExpanded: expanded(.terminals)) {
            ForEach(visible(groupID: nil)) { session in sessionRow(session) }
        } header: {
            HStack { Text(look.name("terminals", "Terminales")); Spacer(); addButton("Nueva terminal") { createSession() } }
        }
    }
    @ViewBuilder private func groupSection(_ group: SessionGroup) -> some View {
        let sessions = visible(groupID: group.id)
        if sessions.isEmpty {
            // Nothing to unfold: one line, ready for its first terminal.
            groupHeader(group, count: nil).tag(WorkspaceItem.group(group.id).tag)
        } else {
            // Not a DisclosureGroup: its outline leaves rows painted under each other when they change.
            Section(isExpanded: Binding(
                get: { !collapsedGroups.contains(group.id) },
                set: { expanded in
                    var ids = collapsedGroups
                    if expanded { ids.remove(group.id) } else { ids.insert(group.id) }
                    collapsedGroupIDs = ids.sorted().joined(separator: ",")
                }
            )) {
                ForEach(sessions) { session in sessionRow(session) }
            } header: { groupHeader(group, count: collapsedGroups.contains(group.id) ? sessions.count : nil) }
        }
    }
    private func groupHeader(_ group: SessionGroup, count: Int?) -> some View {
        HStack(spacing: 7) {
            SessionGroupMark(group: group)
            Text(group.name).lineLimit(1)
            Spacer(minLength: 2)
            if let count { Text(count.formatted()).foregroundStyle(.secondary).font(.caption.monospacedDigit()) }
            addButton("Nueva sesión en este grupo") { createSession(groupID: group.id) }
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
        .background(dropHighlight(targetedGroup == group.id))
        .dropDestination(for: SessionDrag.self) { items, _ in
            drop(items, into: group.id)
        } isTargeted: { targetedGroup = $0 ? group.id : nil }
        .contextMenu { groupActions(group) }
    }
    @ViewBuilder private func botActions(_ bot: Bot) -> some View {
        Button(L10n.text(host.botSession(bot.id) == nil ? "Abrir bot" : "Ir al bot")) { openBot(bot) }
        Button(L10n.text("Ejecutar ahora")) { host.runBot(id: bot.id) }
        if bot.isScheduled {
            Button(L10n.text(bot.enabled ? "Pausar" : "Activar")) { var changed = bot; changed.enabled.toggle(); host.saveBot(changed) }
        }
        Divider()
        Button(L10n.text("Editar bot…")) { editingBot = bot }
        Button(L10n.text("Empezar de cero…")) { restartingBot = bot }
        Menu(L10n.text("Mover a perfil")) {
            ForEach(host.profiles.filter { $0.rawValue != bot.profile }, id: \.self) { destination in
                Button(profileName(destination)) { var changed = bot; changed.profile = destination.rawValue; host.saveBot(changed) }
            }
        }
        Button(L10n.text("Subir")) { host.moveBot(id: bot.id, offset: -1) }
        Button(L10n.text("Bajar")) { host.moveBot(id: bot.id, offset: 1) }
        Divider()
        if let session = host.botSession(bot.id) { Button(L10n.text("Cerrar sesión…")) { requestClose(session) } }
        Button(L10n.text("Eliminar bot…"), role: .destructive) { deletingBot = bot }
    }

    private func sessionRow(_ session: HostSession) -> some View {
        MacSessionRow(session: session,
                      disambiguate: host.sessions.filter { $0.name == session.name && !host.removalRequested.contains($0.id) }.count > 1)
            .tag(session.id).contextMenu { sessionActions(session) }
            .draggable(SessionDrag(id: session.id)) { SessionDragPreview(session: session, group: group(for: session)) }
            .dropDestination(for: SessionDrag.self) { items, _ in
                drop(items, into: session.groupID)
            } isTargeted: { targetedGroup = $0 ? session.groupID ?? "ungrouped" : nil }
    }
    private func drop(_ items: [SessionDrag], into groupID: String?) -> Bool {
        targetedGroup = nil
        expand(groupID)
        return withAnimation(.snappy(duration: 0.25)) {
            host.dropSessions(items.map(\.id), groupID: groupID, profile: profile)
        }
    }
    @ViewBuilder private func sessionActions(_ session: HostSession) -> some View {
        if let bot = host.bots.first(where: { $0.id == session.botID }), session.running {
            botActions(bot)
            Divider()
            Button(L10n.text("Permisos de la sesión…")) { permissionSession = session; sheet = .permissions }
        } else { ordinarySessionActions(session) }
    }
    @ViewBuilder private func ordinarySessionActions(_ session: HostSession) -> some View {
        if session.groupID != nil && session.running {
            Button(L10n.text(session.isMain ? "Dejar de ser principal" : "Hacer sesión principal")) { host.setMain(id: session.id, main: !session.isMain) }
        }
        Button(L10n.text("Renombrar…")) { renaming = session }
        if session.userLabel != nil {
            Button(L10n.text("Usar título automático")) { host.renameSession(id: session.id, label: nil) }
        }
        Menu(L10n.text("Mover a grupo")) {
            Button(L10n.text("Sin grupo")) { host.moveSession(id: session.id, groupID: nil) }
            ForEach(profileGroups) { group in
                Button { host.moveSession(id: session.id, groupID: group.id) } label: {
                    Label { Text(group.name) } icon: { SessionGroupMark(group: group) }
                }
            }
        }
        Menu(L10n.text("Mover a perfil")) {
            ForEach(host.profiles.filter { $0 != session.profile }, id: \.self) { destination in
                Button(profileName(destination)) {
                    if isSelected(session) { selected = nil }
                    host.moveSession(id: session.id, profile: destination)
                }
            }
        }
        Menu(L10n.text("Ordenar sesión")) {
            Button(L10n.text("Subir")) { host.reorderSession(id: session.id, offset: -1) }
            Button(L10n.text("Bajar")) { host.reorderSession(id: session.id, offset: 1) }
        }
        if session.isHidden {
            Button(L10n.text("Mostrar en la barra lateral")) { host.setHidden(id: session.id, hidden: false) }
        } else {
            Button(L10n.text("Ocultar en este Mac")) { hide(session) }
        }
        Divider()
        Button(L10n.text("Permisos de la sesión…")) { permissionSession = session; sheet = .permissions }
            .accessibilityIdentifier("session-permissions")
        Divider()
        Button(session.closing ? L10n.text("Forzar cierre…") : session.running ? L10n.text("Cerrar sesión…") : L10n.text("Quitar de la lista"),
               role: session.closing || session.running ? .destructive : nil) { requestClose(session) }
    }
    private func requestClose(_ session: HostSession) {
        forceClosing = session.closing
        if session.closing || session.running { closingSession = session } else { remove(session) }
    }
    @ViewBuilder private func groupActions(_ group: SessionGroup) -> some View {
        Button(L10n.text("Nueva sesión en este grupo")) { createSession(groupID: group.id) }
        Button(L10n.text("Nueva sesión principal")) { if let session = host.createMain(groupID: group.id) { expand(group.id); selected = session.id } }
        Button(L10n.text("Editar grupo…")) { editingGroup = group; showingGroupEditor = true }
        Menu(L10n.text("Mover a perfil")) {
            ForEach(host.profiles.filter { $0 != host.profile(forGroup: group.id) }, id: \.self) { destination in
                Button(profileName(destination)) {
                    if host.sessions.contains(where: { $0.id == selected && $0.groupID == group.id }) { selected = nil }
                    host.moveGroup(id: group.id, profile: destination)
                }
            }
        }
        Button(L10n.text("Subir")) { host.reorderGroup(id: group.id, offset: -1) }
        Button(L10n.text("Bajar")) { host.reorderGroup(id: group.id, offset: 1) }
        Divider()
        Button(L10n.text("Eliminar grupo y conservar sesiones")) {
            removedGroup = group
            removedGroupProfile = host.profile(forGroup: group.id)
            removedGroupSessions = host.sessions.filter { $0.groupID == group.id }.map(\.id)
            host.deleteGroup(id: group.id)
        }
    }
}

private struct SessionDragPreview: View {
    @ObservedObject var session: HostSession
    let group: SessionGroup?
    var body: some View {
        HStack(spacing: 10) {
            SessionGroupMark(group: group)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name).fontWeight(.medium).lineLimit(1)
                if let context = session.context, !context.isEmpty {
                    Text(context).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(width: 240, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    }
}

private struct SessionSwitcher: View {
    @ObservedObject var host: HostController
    let currentProfile: WorkspaceProfile
    let open: (HostSession) -> Void
    let close: (HostSession) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool
    private var matches: [HostSession] {
        let running = host.sessions.filter { $0.running && !$0.closing }
        let live = running.filter { $0.profile == currentProfile } + running.filter { $0.profile != currentProfile }
        let terms = query.split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return live }
        return live.filter { session in
            let text = [session.name, session.context, host.groups.first { $0.id == session.groupID }?.name, host.profileName(session.profile)]
                .compactMap { $0 }.joined(separator: " ")
            return terms.allSatisfy { text.localizedCaseInsensitiveContains($0) }
        }
    }
    private func choose(_ index: Int) {
        let results = matches
        guard results.indices.contains(index) else { return }
        dismiss(); open(results[index])
    }
    var body: some View {
        VStack(spacing: 0) {
            TextField(L10n.text("Busca por nombre, carpeta, grupo o perfil"), text: $query)
                .textFieldStyle(.plain).font(.title3).padding(14).focused($focused)
                .onSubmit { choose(highlighted) }
                .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(matches.count - 1, 0)); return .handled }
                .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                .onChange(of: query) { _, _ in highlighted = 0 }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, session in
                            Button { choose(index) } label: {
                                HStack(spacing: 10) {
                                    SessionGroupMark(group: host.groups.first { $0.id == session.groupID })
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(session.name).lineLimit(1)
                                        Text([host.profileName(session.profile), host.groups.first { $0.id == session.groupID }?.name, session.context]
                                            .compactMap { $0 }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(index == highlighted ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(index)
                        }
                        if matches.isEmpty {
                            Text(L10n.text("Ninguna terminal coincide")).foregroundStyle(.secondary).padding(20)
                        }
                    }.padding(6)
                }
                .onChange(of: highlighted) { _, index in proxy.scrollTo(index) }
            }
            .frame(height: 320)
            Divider()
            HStack(spacing: 14) {
                Text(L10n.text("↩ abrir")); Text(L10n.text("⇧⌘⌫ cerrar")); Text(L10n.text("esc salir"))
                Spacer()
                // ⇧⌘⌫ closes the highlighted terminal; plain ⌘⌫ still clears the search field.
                Button(L10n.text("Cerrar sesión…")) {
                    guard matches.indices.contains(highlighted) else { return }
                    close(matches[highlighted]); dismiss()
                }.keyboardShortcut(.delete, modifiers: [.command, .shift]).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14).padding(.vertical, 8)
        }
        .frame(width: 520)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
    }
}

// Short confirmation that answers to the keyboard: ↩ or typing «yes» (or «sí») closes, Esc cancels.
// Only the exact word typed since the prompt opened counts, so text meant for the terminal
// («basic», «ssh host») never confirms; letters are swallowed so none reach the terminal.
private struct CloseSessionPrompt: View {
    let name: String
    let force: Bool
    let confirm: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var typed = ""
    private func accept() { dismiss(); confirm() }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.format(force ? "¿Forzar cierre de «%@»?" : "¿Cerrar «%@»?", name)).font(.headline).lineLimit(2)
            HStack {
                Text(L10n.text("↩ o escribe yes para cerrar · esc para cancelar")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L10n.text("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(force ? L10n.text("Forzar cierre") : L10n.text("Cerrar"), role: .destructive) { accept() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 420)
        .focusable().focusEffectDisabled().focused($focused)
        .onKeyPress(characters: .letters) { press in
            typed = String((typed + press.characters.lowercased()).prefix(4))
            if ["yes", "si", "sí"].contains(typed) { accept() }
            return .handled
        }
        .onAppear { focused = true }
    }
}

private enum MoveDestination: Hashable {
    case group(String?)
    case profile(WorkspaceProfile)
}

// ⇧⌘M: type to filter groups and profiles, ↑↓ to choose, ↩ to move.
private struct MoveSessionPicker: View {
    @ObservedObject var host: HostController
    let session: HostSession
    let move: (MoveDestination) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool
    private var destinations: [(MoveDestination, String)] {
        let groups = host.groups.filter { host.profile(forGroup: $0.id) == session.profile && $0.id != session.groupID }
        var all: [(MoveDestination, String)] = session.groupID == nil ? [] : [(.group(nil), L10n.text("Sin grupo"))]
        all += groups.map { (.group($0.id), $0.name) }
        all += host.profiles.filter { $0 != session.profile }.map { (.profile($0), L10n.text("Perfil") + " · " + host.profileName($0)) }
        let terms = query.split(separator: " ").map(String.init)
        return all.filter { item in terms.allSatisfy { item.1.localizedCaseInsensitiveContains($0) } }
    }
    private func choose(_ index: Int) {
        let results = destinations
        guard results.indices.contains(index) else { return }
        dismiss(); move(results[index].0)
    }
    var body: some View {
        VStack(spacing: 0) {
            TextField(L10n.format("Mover «%@» a…", session.name), text: $query)
                .textFieldStyle(.plain).font(.title3).padding(14).focused($focused)
                .onSubmit { choose(highlighted) }
                .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(destinations.count - 1, 0)); return .handled }
                .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                .onChange(of: query) { _, _ in highlighted = 0 }
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(destinations.enumerated()), id: \.element.0) { index, item in
                        Button { choose(index) } label: {
                            Text(item.1).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(index == highlighted ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).id(index)
                    }
                    if destinations.isEmpty {
                        Text(L10n.text("No hay grupos ni perfiles que coincidan")).foregroundStyle(.secondary).padding(20)
                    }
                }.padding(6)
            }
            .onChange(of: highlighted) { _, index in proxy.scrollTo(index) }
            }
            .frame(height: 220)
        }
        .frame(width: 420)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
    }
}

// ⌘/ lists every shortcut, grouped the way the menus are.
private struct KeyboardShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let sections: [(String, [(String, String)])] = [
        ("Terminales", [("⌘N", "Nueva sesión"), ("⌘T", "Nueva terminal"), ("⇧⌘B", "Nuevo bot…"), ("⇧⌘O", "Vista general"), ("⌘W", "Cerrar sesión…"), ("⌘K", "Ir a terminal…"),
                        ("⌘⌥↑ ⌘⌥↓", "Terminal anterior / siguiente"), ("⌘1…9", "Ir a la terminal 1…9"),
                        ("⇧⌘L", "Escribir aquí / solo lectura")]),
        ("Sesión", [("⌘R", "Renombrar…"), ("⇧⌘M", "Mover a…"), ("⇧⌘H", "Ocultar / mostrar en este Mac"),
                    ("⇧⌘P", "Permisos de la sesión…")]),
        ("Grupos y perfiles", [("⇧⌘N", "Nuevo grupo…"), ("⇧⌘G", "Editar grupo…"), ("⌥⌘N", "Nuevo perfil…"),
                               ("⌘⌥← ⌘⌥→", "Perfil anterior / siguiente"), ("⌃⌘1…9", "Ir al perfil 1…9")]),
        ("Ventanas", [("⇧⌘A", "Avisos"), ("⌘Y", "Historial guardado"), ("⇧⌘D", "Dispositivos"), ("⇧⌘C", "Conexión"), ("⌥⌘P", "Mostrar u ocultar panel"), ("⇧⌘,", "Personalizar AFK…"), ("⌘,", "Ajustes")]),
        ("En ⌘K", [("↩", "Abrir"), ("⇧⌘⌫", "Cerrar sesión…"), ("esc", "Salir")]),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L10n.text("Atajos de teclado")).font(.title3.bold())
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                ForEach(sections, id: \.0) { title, rows in
                    GridRow { Text(L10n.text(title)).font(.headline).gridCellColumns(2).padding(.top, 6) }
                    ForEach(rows, id: \.1) { keys, action in
                        GridRow {
                            Text(keys).font(.body.monospaced()).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                            Text(L10n.text(action))
                        }
                    }
                }
            }
            HStack { Spacer(); Button(L10n.text("Cerrar")) { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(24).frame(width: 440)
        .onExitCommand { dismiss() }
    }
}

/// One line that says only what changes: working, ready to look at, or being typed in elsewhere.
private struct MacSessionRow: View {
    @ObservedObject var session: HostSession
    let disambiguate: Bool
    @Environment(\.look) private var look
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: session.isMain ? "crown.fill" : session.hasAgent ? "sparkle" : "terminal").font(.caption)
                .foregroundStyle(session.isMain ? AnyShapeStyle(look.mainColor) : AnyShapeStyle(.tertiary)).frame(width: 20)
            Text(session.name).lineLimit(1).truncationMode(session.hasAgent ? .tail : .head)
                .font(session.hasAgent || session.userLabel != nil ? .body : .callout.monospaced())
                .fontWeight(session.isMain ? .semibold : .regular)
                .foregroundStyle(session.isMain ? AnyShapeStyle(look.mainColor) : AnyShapeStyle(.primary))
            if disambiguate && session.activity == .idle { Text(String(session.id.prefix(4))).font(.caption2.monospaced()).foregroundStyle(.tertiary) }
            Spacer(minLength: 4)
            SessionTrailing(session: session)
        }
        .padding(.vertical, look.rowPadding)
        .help([session.name, session.context, session.userLabel == nil ? nil : session.reportedTitle].compactMap { $0 }.joined(separator: " · "))
        .accessibilityElement(children: .combine)
        .accessibilityLabel([session.isMain ? look.name("main", "Principal") : nil, session.name].compactMap { $0 }.joined(separator: " · "))
    }
}

struct SessionTrailing: View {
    @ObservedObject var session: HostSession
    @Environment(\.look) private var look
    var body: some View {
        if session.closing { Text(L10n.text("Cerrando…")).font(.caption).foregroundStyle(.secondary) }
        else if !session.running { Text(L10n.text("Terminada")).font(.caption).foregroundStyle(.secondary) }
        else if session.phoneControls { Label("iPhone", systemImage: "iphone").font(.caption.weight(.medium)).foregroundStyle(look.phoneColor).labelStyle(.titleAndIcon).fixedSize() }
        else if session.activity != .idle { ActivityStatus(activity: session.activity, since: session.workingSince) }
        else if session.lease.owner.isEmpty { Image(systemName: "eye").font(.caption).foregroundStyle(.secondary).help(L10n.text("Solo lectura")).accessibilityLabel(L10n.text("Solo lectura")) }
        else if !session.hasAgent, let job = session.job { Text(verbatim: job).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1) }
    }
}

private struct ReadyBadge: View {
    let count: Int
    @Environment(\.look) private var look
    var body: some View {
        Text(count.formatted()).font(.caption2.weight(.semibold).monospacedDigit()).foregroundStyle(look.readyColor)
            .padding(.horizontal, 6).padding(.vertical, 1).background(look.readyColor.opacity(0.18), in: Capsule())
            .accessibilityLabel(L10n.format("%d por revisar", count))
    }
}

/// Who types in this terminal, and the way to change it. Local and phone input share one lease.
private struct ControlPill: View {
    @ObservedObject var session: HostSession
    let enabled: Bool
    @Environment(\.look) private var look
    private var local: Bool { session.lease.owner == "local" }
    var body: some View {
        if session.closing || !session.running || session.isHidden {
            Text(L10n.text(session.closing ? "Cerrando…" : !session.running ? "Sesión terminada" : "Sesión oculta · vista previa"))
                .font(.callout).foregroundStyle(.secondary).padding(.horizontal, 8)
        } else {
            Button { if local { session.release("local") } else { session.claim("local") } } label: {
                HStack(spacing: 6) {
                    Image(systemName: local ? "keyboard" : session.phoneControls ? "iphone" : "eye")
                    Text(L10n.text(local ? "Escribes aquí" : session.phoneControls ? "El iPhone está escribiendo · Recuperar" : "Solo lectura · Escribir"))
                }
                .font(.callout.weight(.medium)).padding(.horizontal, 6)
                .foregroundStyle(local ? AnyShapeStyle(.secondary) : AnyShapeStyle(session.phoneControls ? look.phoneColor : look.accentColor))
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .help(L10n.text(local ? "Pasar a solo lectura" : "Escribir aquí") + " (⇧⌘L)")
            .disabled(!enabled)
        }
    }
}

private struct BotSheets: ViewModifier {
    @ObservedObject var host: HostController
    let profile: WorkspaceProfile
    @Binding var choosing: Bool
    @Binding var editing: Bot?
    @Binding var restarting: Bot?
    @Binding var deleting: Bot?
    let saved: (String) -> Void
    let draft: (String) -> Void
    @State private var chosen: Bot?
    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $choosing, onDismiss: {
                // A second sheet can only appear once the gallery is gone.
                if let bot = chosen { chosen = nil; editing = bot.instantiated(profile: profile.rawValue) }
            }) { BotGallery(templates: (host.customizer?.templates ?? []) + Bot.templates, choose: { chosen = $0 }, draft: draft) }
            .sheet(item: $editing) { bot in
                BotEditor(bot: bot, isNew: !host.bots.contains { $0.id == bot.id }) { edited in
                    guard host.saveBot(edited) else { return false }
                    saved(edited.id); return true
                }
            }
            .confirmationDialog(L10n.format("¿Empezar de cero con «%@»?", restarting?.name ?? ""), isPresented: Binding(get: { restarting != nil }, set: { if !$0 { restarting = nil } })) {
                Button(L10n.text("Empezar de cero"), role: .destructive) { if let restarting { host.restartBot(id: restarting.id) } }
            } message: { Text(L10n.text("Abre una conversación nueva. La anterior queda guardada en Claude Code; el bot conserva su nombre, instrucciones y horario.")) }
            .confirmationDialog(L10n.format("¿Eliminar el bot «%@»?", deleting?.name ?? ""), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button(L10n.text("Eliminar"), role: .destructive) { if let deleting { host.deleteBot(id: deleting.id) } }
            } message: { Text(L10n.text("Se cierra su terminal y se borra su horario. Su conversación queda guardada en Claude Code.")) }
    }
}

private struct RemoteAccessStatus: View {
    @ObservedObject var host: HostController
    @ObservedObject var relay: SecureHostRelay
    private var title: String {
        if host.remoteAccessPaused { return L10n.text("Acceso remoto pausado") }
        if host.connecting || relay.status == L10n.text("Conectando…") { return L10n.text("Conectando…") }
        return relay.connected ? L10n.text("Acceso remoto conectado") : L10n.text("Acceso remoto desconectado")
    }
    var body: some View {
        ConnectionIndicator(title: title, connected: relay.connected)
    }
}

private struct MacConnectionSheet: View {
    @ObservedObject var host: HostController
    @Binding var server: String
    @State var destination: WorkspaceSheet
    var session: HostSession? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var revokeID: String?
    @State private var revokeAll = false
    @State private var upgradeIdentity = false
    @State private var copied = false
    @State private var candidate: PairingCandidate?
    @State private var approving = false
    @State private var completed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(destination.title).font(.title2.weight(.semibold))
                    Text(destination == .permissions ? (session?.name ?? "") : destination == .pair ? L10n.text("Tu misma terminal, también en el teléfono.") : destination == .devices ? L10n.text("Decide quién puede acceder a tus sesiones.") : L10n.text("El punto de encuentro entre tu Mac y tu iPhone."))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                Button(L10n.text("Cerrar")) { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if destination == .pair { pairingContent }
                    else if destination == .devices { devicesContent }
                    else if destination == .permissions { sessionPermissionsContent }
                    else { serverContent }
                    if let error = host.error { InlineNotice(text: error) }
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: destination == .pair ? 570 : 420)
        }
        .frame(width: 540)
        .task(id: destination) { await prepare() }
        .onReceive(host.relay.$candidate) { candidate = $0 }
        .onDisappear { host.cancelPairing() }
        .onChange(of: destination) { old, next in
            if old == .pair && next != .pair { host.cancelPairing() }
        }
        .confirmationDialog(L10n.text("¿Proteger la identidad de este Mac?"), isPresented: $upgradeIdentity) {
            Button(L10n.text("Proteger y volver a vincular")) { Task { await host.upgradeIdentity(server: server) } }
        } message: { Text(L10n.text("Se retirarán los vínculos anteriores. Vuelve a vincular tus iPhones con un QR nuevo. Las terminales locales seguirán abiertas.")) }
        .confirmationDialog(L10n.text("¿Revocar todos los dispositivos?"), isPresented: $revokeAll) {
            Button(L10n.text("Revocar todos los dispositivos"), role: .destructive) { host.revokeAllDevices() }
        } message: { Text(L10n.text("Todos necesitarán una nueva invitación. Las terminales locales seguirán abiertas.")) }
        .confirmationDialog(L10n.text("¿Revocar el acceso de este iPhone?"), isPresented: Binding(get: { revokeID != nil }, set: { if !$0 { revokeID = nil } })) {
            Button(L10n.text("Revocar acceso"), role: .destructive) {
                if let id = revokeID { Task { await host.revoke(id) } }
                revokeID = nil
            }
        } message: { Text(L10n.text("Se desconectará. Para volver a entrar necesitará una nueva invitación segura.")) }
    }

    @ViewBuilder private var pairingContent: some View {
        InstructionRow(number: "1", title: L10n.text("Abre AFK en tu iPhone"), detail: L10n.text("Pulsa «Vincular Mac» en la pantalla de inicio."))
        VStack(alignment: .leading, spacing: 16) {
            InstructionRow(number: "2", title: L10n.text("Escanea el QR"), detail: L10n.text("Escanéalo con AFK o copia la invitación y pégala en el iPhone."))
            if let candidate {
                Text(L10n.text("Un iPhone quiere vincularse")).font(.headline)
                Text(candidate.code).font(.system(size: 36, weight: .semibold, design: .monospaced))
                Text(L10n.text("Comprueba que este código aparece en tu iPhone"))
                Button(L10n.text("Los códigos coinciden: vincular")) {
                    approving = true
                    Task {
                        await host.approvePairing(candidate.id)
                        approving = false; completed = host.error == nil
                    }
                }.buttonStyle(.borderedProminent).disabled(approving)
                Button(L10n.text("Rechazar"), role: .destructive) { host.cancelPairing() }
            } else if completed {
                Text(L10n.text("Vinculado. Comparte sesiones desde tu Mac"))
                Button(L10n.text("Sesiones y permisos")) { destination = session == nil ? .devices : .permissions }
            } else if busy {
                HStack(spacing: 12) { ProgressView().controlSize(.small); Text(L10n.text("Preparando invitación segura…")).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, minHeight: 128)
            } else if host.host != nil, let pairing = host.pairing, host.error == nil {
                VStack(alignment: .leading, spacing: 16) {
                    if let qr = pairingQR(pairing.secret) {
                        Image(nsImage: qr).interpolation(.none).resizable().scaledToFit()
                            .frame(width: 360, height: 360).padding(20).background(.white)
                            .accessibilityLabel(L10n.text("Escanea este QR con AFK en tu iPhone"))
                    } else { Text(L10n.text("Usa Pegar invitación en el iPhone.")) }
                    Button(L10n.text(copied ? "Copiado" : "Copiar invitación")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(pairing.secret, forType: .string)
                        NSPasteboard.general.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
                        NSPasteboard.general.setData(Data(), forType: .init("org.nspasteboard.TransientType"))
                        copied = true
                        let change = NSPasteboard.general.changeCount
                        Task {
                            try? await Task.sleep(for: .seconds(300))
                            if NSPasteboard.general.changeCount == change { NSPasteboard.general.clearContents() }
                        }
                    }
                }
                .padding(20).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = remaining(pairing.expiresAt, now: context.date)
                    HStack {
                        Label(seconds > 0 ? L10n.format("Válida durante %@ · un solo uso", String(format: "%d:%02d", seconds / 60, seconds % 60)) : L10n.text("Invitación vencida"), systemImage: "clock")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.text("Generar otra")) { Task { await prepare() } }.disabled(busy)
                    }
                }
            } else {
                Button(L10n.text("Volver a intentar")) { Task { await prepare() } }.buttonStyle(.borderedProminent)
            }
        }
        InstructionRow(number: "3", title: L10n.text("Comparte sesiones desde Dispositivos"), detail: L10n.text("Vincular no da acceso a las terminales. Elige qué compartir y durante cuánto tiempo permitir el control."))
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent(L10n.text("Servidor")) { Text(server).textSelection(.enabled).font(.caption.monospaced()) }
            Text(L10n.text("La invitación incluye este servidor. Para un iPhone físico necesitas HTTPS accesible."))
                .font(.caption).foregroundStyle(.secondary)
            Text(L10n.text("El Mac verifica tu dispositivo. La terminal viaja cifrada de extremo a extremo."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var sessionPermissionsContent: some View {
        Text(L10n.text("Elige qué dispositivos pueden ver o controlar esta sesión."))
            .foregroundStyle(.secondary)
        if busy { ProgressView(L10n.text("Buscando dispositivos…")) }
        else if let session {
            if host.clients.isEmpty {
                Text(L10n.text("Vincula un iPhone para compartir esta sesión."))
                Button(L10n.text("Vincular iPhone")) { destination = .pair }
                    .buttonStyle(.borderedProminent)
            } else {
                ForEach(host.clients) { client in
                    VStack(alignment: .leading, spacing: 8) {
                        Label(client.name, systemImage: "iphone").font(.headline)
                        Text(host.connectedClients.contains(client.id) ? L10n.text("Conectado") : L10n.text("Sin conexión"))
                            .font(.caption).foregroundStyle(.secondary)
                        TrustedDeviceAccess(host: host, client: client.id)
                        if !host.access.isTrusted(client.id) {
                            SessionPermissions(host: host, client: client.id, session: session)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var devicesContent: some View {
        if host.hardwareIdentity {
            Label(L10n.text("Identidad del Mac protegida por Secure Enclave"), systemImage: "lock.shield")
        } else {
            Text(L10n.text("Protege la identidad del Mac antes de autorizar dispositivos de confianza."))
            Button(L10n.text("Proteger identidad del Mac…")) { upgradeIdentity = true }
        }
        if busy { ProgressView(L10n.text("Buscando dispositivos…")) }
        else if host.clients.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "iphone").font(.largeTitle).foregroundStyle(.secondary)
                Text(L10n.text("Tu primer iPhone empieza aquí.")).font(.headline)
                Text(L10n.text("Vincúlalo con una invitación segura para ver y controlar las sesiones de este Mac.")).foregroundStyle(.secondary)
                Button(L10n.text("Vincular iPhone")) { destination = .pair }.buttonStyle(.borderedProminent)
            }.padding(.vertical, 8)
        } else {
            VStack(spacing: 16) {
                ForEach(host.clients) { client in deviceRow(client) }
            }
            Button(L10n.text("Vincular otro iPhone"), systemImage: "plus") { destination = .pair }
                .labelStyle(.titleAndIcon)
        }
        Divider()
        Text(L10n.text("Las sesiones nuevas son privadas salvo para dispositivos de confianza. Sus permisos persisten hasta retirarlos o cortar todo acceso remoto.")).font(.caption).foregroundStyle(.secondary)
        Button(L10n.text("Cortar todo acceso remoto"), role: .destructive) { host.stopRemoteAccess() }
        Button(L10n.text("Revocar todos los dispositivos"), role: .destructive) { revokeAll = true }.disabled(host.clients.isEmpty)
        accessHistory
        AccessToggle(host: host, server: server)
    }

    private func deviceRow(_ client: PairedClient) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "iphone").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(client.name).fontWeight(.medium)
                    Text(host.connectedClients.contains(client.id) ? L10n.text("Conectado") : L10n.text("Sin conexión")).font(.caption).foregroundStyle(.secondary)
                    Text(String(client.id.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.text("Revocar acceso"), role: .destructive) { revokeID = client.id }
            }
            TrustedDeviceAccess(host: host, client: client.id)
            if !host.access.isTrusted(client.id) { DevicePermissions(host: host, client: client.id) }
        }
    }
    private var accessHistory: some View {
        DisclosureGroup(L10n.text("Historial de accesos")) {
            ForEach(Array(host.accessEvents.suffix(30).reversed())) { event in
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text(event.kind.label)).font(.callout)
                    Text(eventDetails(event)).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
            }
        }
    }
    private func eventDetails(_ event: AccessEvent) -> String {
        var parts = [event.date.formatted(), event.client.map { String($0.prefix(8)) } ?? "Mac"]
        if let session = event.session { parts.append(String(session.prefix(8))) }
        return parts.joined(separator: " · ")
    }

    private var serverContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Toggle(isOn: Binding(
                get: { !host.remoteAccessPaused },
                set: { on in
                    if on { Task { busy = true; host.error = nil; await host.resume(server: server); busy = false } }
                    else { host.pause() }
                }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.text("Acceso remoto")).font(.headline)
                    Text(L10n.text("Apagado, AFK se desconecta del servidor y corta a todos los dispositivos. Tus terminales siguen abiertas. Solo se vuelve a activar desde este Mac."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.toggleStyle(.switch).disabled(busy)
            Divider()
            Text(L10n.text("Servidor de AFK")).font(.headline)
            TextField(L10n.text("URL del servidor"), text: $server, prompt: Text(verbatim: "https://afk.example.com")).textFieldStyle(.roundedBorder)
                .accessibilityLabel(L10n.text("URL del servidor de AFK"))
            Text(L10n.text("AFK no trae servidor. Monta el tuyo: reenvía el tráfico cifrado entre el Mac y el iPhone y no puede leer tus terminales."))
                .font(.callout).foregroundStyle(.secondary)
            Link(L10n.text("Cómo montar tu servidor"), destination: URL(string: "https://github.com/JesusPaz/afk/blob/main/docs/self-hosting.md")!)
            Text(L10n.text("En este Mac y su simulador puedes usar http://127.0.0.1:8787. Para un iPhone físico usa HTTPS."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(busy ? L10n.text("Conectando…") : L10n.text("Conectar al servidor")) { Task { busy = true; host.error = nil; await host.connect(server: server); busy = false } }
                    .buttonStyle(.borderedProminent).disabled(busy || host.remoteAccessPaused)
                if busy { ProgressView().controlSize(.small) }
            }
            RemoteAccessStatus(host: host, relay: host.relay)
            Divider()
            Text(L10n.text("Versión de pruebas")).font(.headline)
            Text(L10n.text("La terminal viaja cifrada de extremo a extremo. Las sesiones se ejecutan en tu Mac y terminan al salir de AFK."))
                .foregroundStyle(.secondary)
        }
    }

    private func prepare() async {
        guard !busy else { return }
        if destination == .server { return }
        busy = true; copied = false; host.error = nil
        defer { busy = false }
        if destination == .devices || destination == .permissions { await host.refreshClients(server: server); return }
        if destination == .pair {
            completed = false
            await host.beginPairing(server: server)
        }
        else { await host.refreshClients() }
    }

    private func pairingQR(_ value: String) -> NSImage? {
        guard value.utf8.count <= 2048 else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8); filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private func remaining(_ date: String, now: Date) -> Int {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fractional = formatter.date(from: date)
        formatter.formatOptions = [.withInternetDateTime]
        return max(0, Int((fractional ?? formatter.date(from: date) ?? now).timeIntervalSince(now)))
    }
}

private struct AccessToggle: View {
    @ObservedObject var host: HostController
    @ObservedObject var relay: SecureHostRelay
    let server: String
    @State private var busy = false
    init(host: HostController, server: String) {
        self.host = host; self.relay = host.relay; self.server = server
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RemoteAccessStatus(host: host, relay: relay)
            Text(L10n.text("Pausar el acceso no cierra tus terminales ni elimina los dispositivos vinculados."))
                .font(.caption).foregroundStyle(.secondary)
            Button(host.remoteAccessPaused ? L10n.text("Reanudar acceso remoto") : L10n.text("Pausar acceso remoto")) {
                if !host.remoteAccessPaused { host.pause() }
                else { Task { busy = true; await host.resume(server: server); busy = false } }
            }.disabled(busy)
        }
    }
}

struct LocalTerminalPane: View {
    @ObservedObject var session: HostSession
    let active: Bool
    @Environment(\.look) private var look
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: look.terminal.cornerRadius ?? 12) }
    var body: some View {
        VStack(spacing: 0) {
            HistoryRecordingStatus(feed: session.feed)
            if let error = session.inputError { InlineNotice(text: error).padding(8) }
            TerminalCanvas(feed: session.feed, editable: session.running && !session.closing && session.lease.owner == "local", input: session.localInput, resize: session.localResize, active: active)
                .id(session.id)
                .clipShape(shape)
                .overlay { shape.strokeBorder(session.phoneControls ? look.phoneColor : Color.primary.opacity(0.1), lineWidth: session.phoneControls ? 2 : 1).allowsHitTesting(false) }
        }
        .padding(.horizontal, look.terminal.margin ?? 10).padding(.bottom, look.terminal.margin ?? 10)
    }
}

private extension AccessEvent.Kind {
    var label: String {
        switch self {
        case .connected: return "Dispositivo conectado"
        case .disconnected: return "Dispositivo desconectado"
        case .shared: return "Permisos de sesión modificados"
        case .creationGranted: return "Creación de sesiones autorizada"
        case .permissionsRemoved: return "Permisos retirados"
        case .viewed: return "Sesión consultada"
        case .controlTaken: return "Control solicitado"
        case .denied: return "Operación rechazada"
        case .expired: return "Permiso vencido"
        case .revoked: return "Dispositivo revocado"
        case .stopped: return "Acceso remoto detenido"
        }
    }
}

private struct AccessDuration: View {
    @Binding var seconds: Double
    var body: some View {
        Picker(L10n.text("Duración"), selection: $seconds) {
            Text(L10n.text("15 minutos")).tag(900.0)
            Text(L10n.text("1 hora")).tag(3600.0)
            Text(L10n.text("8 horas")).tag(28800.0)
        }
    }
}

private struct TrustedDeviceAccess: View {
    @ObservedObject var host: HostController
    let client: String
    @State private var confirming = false
    @State private var busy = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if host.access.isTrusted(client) {
                Label(L10n.text("Dispositivo de confianza · acceso completo"), systemImage: "checkmark.shield")
                Text(L10n.text("Puede leer, controlar, crear y cerrar todas las sesiones, incluidas las nuevas. Requiere Face ID o Touch ID al conectar."))
                    .font(.caption).foregroundStyle(.secondary)
                Button(L10n.text("Retirar confianza"), role: .destructive) {
                    Task { busy = true; defer { busy = false }; await host.setTrustedAccess(client, enabled: false) }
                }
            } else if host.supportsTrustedAccess(client) {
                Button(L10n.text("Confiar en este dispositivo…"), systemImage: "checkmark.shield") { confirming = true }
            } else {
                Text(L10n.text("Para dar acceso completo, protege la identidad del Mac y vuelve a vincular el iPhone con la app actualizada y Face ID activado."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(busy)
        .confirmationDialog(L10n.text("¿Dar acceso completo a este dispositivo?"), isPresented: $confirming) {
            Button(L10n.text("Confiar y dar acceso completo")) {
                Task { busy = true; defer { busy = false }; await host.setTrustedAccess(client, enabled: true) }
            }
        } message: {
            Text(L10n.text("Podrá leer, controlar, crear y cerrar todas las sesiones, también las futuras y después de reiniciar AFK. Esto permite ejecutar comandos con tu usuario del Mac. Puedes retirar la confianza en cualquier momento."))
        }
    }
}

private struct DevicePermissions: View {
    @ObservedObject var host: HostController
    let client: String
    @State private var duration = 3600.0
    @State private var busy = false
    var body: some View {
        DisclosureGroup(L10n.text("Sesiones y permisos")) {
            VStack(alignment: .leading, spacing: 16) {
                if let last = host.accessEvents.last(where: { $0.client == client && [.connected, .viewed, .controlTaken].contains($0.kind) }) {
                    Text(L10n.text("Último acceso") + " " + last.date.formatted()).font(.caption)
                }
                ForEach(host.sessions) { session in
                    SessionPermissions(host: host, client: client, session: session)
                }
                Divider()
                Text(L10n.text("Crear terminales desde este dispositivo")).font(.headline)
                if let expiry = host.access.createUntil(client: client) {
                    Text(L10n.text("Autorizado hasta") + " " + expiry.formatted()).font(.caption)
                    Button(L10n.text("Retirar permiso")) { host.setCreation(client: client, duration: nil) }
                } else { Text(L10n.text("No autorizado")).font(.caption) }
                AccessDuration(seconds: $duration)
                Text(L10n.text("Las terminales creadas tendrán control hasta ese mismo vencimiento. Cerrar sesiones requiere otro permiso.")).font(.caption).foregroundStyle(.secondary)
                Button(L10n.text("Autorizar creación")) {
                    let requestedDuration = duration, revision = host.accessRevision
                    Task { busy = true; defer { busy = false }
                        do {
                            try await LocalDeviceUnlock().require()
                            guard host.accessRevision == revision else { return }
                            host.setCreation(client: client, duration: requestedDuration)
                        }
                        catch { host.error = error.localizedDescription }
                    }
                }.disabled(busy)
            }.padding(.vertical, 8)
        }
    }
}

private struct SessionPermissions: View {
    @ObservedObject var host: HostController
    let client: String
    let session: HostSession
    @State private var level = SessionAccess.none
    @State private var duration = 3600.0
    @State private var allowClose = false
    @State private var busy = false
    private var current: SessionAccess { host.access.level(client: client, session: session.id) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(session.name).font(.headline)
            Text(current == .none ? L10n.text("Privada para este dispositivo") : current == .readOnly ? L10n.text("Solo lectura") : L10n.text("Control autorizado")).font(.caption)
            if let expiry = host.access.controlUntil(client: client, session: session.id) {
                Text(L10n.text("Control autorizado hasta") + " " + expiry.formatted()).font(.caption)
            }
            if host.access.canClose(client: client, session: session.id) { Text(L10n.text("Puede cerrar esta sesión")).font(.caption) }
            Picker(L10n.text("Acceso"), selection: $level) {
                Text(L10n.text("Sin acceso")).tag(SessionAccess.none)
                Text(L10n.text("Solo lectura")).tag(SessionAccess.readOnly)
                Text(L10n.text("Control temporal")).tag(SessionAccess.control)
            }
            if level != .none {
                Toggle(L10n.text("Permitir cerrar esta sesión"), isOn: $allowClose)
                if level == .control || allowClose { AccessDuration(seconds: $duration) }
                Text(L10n.text("El control vuelve a solo lectura tras 5 minutos sin entrada. Leer sigue permitido hasta retirar el acceso o cerrar AFK.")).font(.caption).foregroundStyle(.secondary)
            }
            Button(L10n.text("Aplicar permisos")) {
                let requestedLevel = level, requestedDuration = duration, requestedClose = allowClose, revision = host.accessRevision
                Task { busy = true; defer { busy = false }
                    do {
                        if requestedLevel != .none { try await LocalDeviceUnlock().require() }
                        guard host.accessRevision == revision else { return }
                        host.setAccess(client: client, session: session.id, level: requestedLevel, duration: requestedDuration, allowClose: requestedClose)
                    } catch { host.error = error.localizedDescription }
                }
            }.disabled(busy)
        }.padding(12).background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .onAppear { level = current; allowClose = host.access.canClose(client: client, session: session.id) }
    }
}


struct SessionNameEditor: View {
    @ObservedObject var session: HostSession
    let save: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var label: String
    @FocusState private var focused: Bool

    init(session: HostSession, save: @escaping (String?) -> Void) {
        self.session = session
        self.save = save
        _label = State(initialValue: session.userLabel ?? session.name)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L10n.text("Renombrar sesión")).font(.title2.weight(.semibold))
            Text(L10n.text("Un nombre estable para reconocer esta tarea. Tiene prioridad sobre el título del programa."))
                .foregroundStyle(.secondary)
            TextField(L10n.text("Nombre de la sesión"), text: $label)
                .textFieldStyle(.roundedBorder).focused($focused)
                .onSubmit { submit() }
            if let title = session.reportedTitle {
                Text(L10n.text("Título del programa") + ": " + title).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(L10n.text("Usar título automático")) { save(nil); dismiss() }
                Spacer()
                Button(L10n.text("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Guardar")) { submit() }.keyboardShortcut(.defaultAction)
                    .disabled(label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 480)
            .onAppear { focused = true }
    }
    private func submit() {
        let value = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        save(value); dismiss()
    }
}

struct SessionGroupEditor: View {
    let group: SessionGroup?
    let save: (String, String, String, String?, GroupStart) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var symbol: String
    @State private var color: String
    @State private var emoji: String
    @State private var directory: String
    @State private var command: String
    @FocusState private var emojiFocused: Bool
    @FocusState private var focused: Bool
    private let symbols = [("diamond", "Diamante"), ("square", "Cuadrado"), ("hexagon", "Hexágono"), ("circle", "Círculo"), ("triangle", "Triángulo"), ("folder", "Carpeta"), ("terminal", "Terminal"), ("chevron.left.forwardslash.chevron.right", "Código"), ("server.rack", "Servidor"), ("cloud", "Nube"), ("wrench.and.screwdriver", "Herramientas"), ("star", "Estrella")]
    private let colors = [("blue", "Azul"), ("purple", "Morado"), ("teal", "Verde azulado"), ("orange", "Naranja"), ("pink", "Rosa"), ("gray", "Gris")]

    private let commands = ["claude", "codex", "opencode"]

    init(group: SessionGroup?, start: GroupStart, save: @escaping (String, String, String, String?, GroupStart) -> Void) {
        self.group = group; self.save = save
        _directory = State(initialValue: start.directory ?? "")
        _command = State(initialValue: start.command ?? "")
        _name = State(initialValue: group?.name ?? "")
        _symbol = State(initialValue: group?.symbol ?? "diamond")
        _color = State(initialValue: group?.color ?? "blue")
        _emoji = State(initialValue: group?.emoji ?? "")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(group == nil ? L10n.text("Nuevo grupo") : L10n.text("Editar grupo")).font(.title2.weight(.semibold))
            TextField(L10n.text("Nombre del grupo"), text: $name).textFieldStyle(.roundedBorder).focused($focused)
                .onSubmit { submit() }
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("Símbolo")).font(.headline)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 10), count: 6), alignment: .leading, spacing: 10) {
                    ForEach(symbols, id: \.0) { item in
                        Button { symbol = item.0; emoji = "" } label: {
                            Image(systemName: item.0).font(.title3).frame(width: 36, height: 32)
                                .foregroundStyle(AFKStyle.groupColor(color))
                                .background(emoji.isEmpty && symbol == item.0 ? Color.primary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(emoji.isEmpty && symbol == item.0 ? Color.primary : .clear))
                        }.buttonStyle(.plain).accessibilityLabel(L10n.text(item.1))
                            .accessibilityAddTraits(emoji.isEmpty && symbol == item.0 ? .isSelected : [])
                    }
                }
            }
            HStack(spacing: 10) {
                TextField(L10n.text("Emoji"), text: $emoji)
                    .textFieldStyle(.roundedBorder).frame(width: 64).focused($emojiFocused)
                    .onChange(of: emoji) { _, value in emoji = String(value.prefix(1)) }
                Button(L10n.text("Elegir emoji…")) {
                    emojiFocused = true
                    DispatchQueue.main.async {
                        NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                        NSApp.orderFrontCharacterPalette(nil)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("Color")).font(.headline)
                Picker(L10n.text("Color"), selection: $color) {
                    ForEach(colors, id: \.0) { item in Text(L10n.text(item.1)).tag(item.0) }
                }.pickerStyle(.segmented).labelsHidden()
            }
            HStack(spacing: 10) {
                SessionGroupMark(group: SessionGroup(name: name, symbol: symbol, color: color, emoji: emoji))
                Text(name.isEmpty ? L10n.text("Nombre del grupo") : name).fontWeight(.medium).lineLimit(1)
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
            Text(L10n.text("El nombre y el símbolo identifican el grupo incluso sin distinguir los colores."))
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("Al abrir una terminal")).font(.headline)
                HStack(spacing: 10) {
                    TextField(L10n.text("Carpeta (por defecto ~)"), text: $directory).textFieldStyle(.roundedBorder)
                    Button(L10n.text("Elegir…")) { chooseDirectory() }
                }
                HStack(spacing: 10) {
                    TextField(L10n.text("Comando (opcional)"), text: $command).textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                    Menu(L10n.text("Sugerencias")) {
                        ForEach(commands, id: \.self) { item in Button(item) { command = item } }
                        Divider()
                        Button(L10n.text("Ninguno")) { command = "" }
                    }.fixedSize()
                }
                Text(L10n.text("Vacío: la terminal abre en tu carpeta personal con la shell lista para escribir."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(L10n.text("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Guardar")) { submit() }.keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (!emoji.isEmpty && SessionGroup.cleanEmoji(emoji) == nil))
            }
        }.padding(24).frame(width: 480).onAppear { focused = true }
    }
    private func submit() {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        guard emoji.isEmpty || SessionGroup.cleanEmoji(emoji) != nil else { return }
        save(value, symbol, color, SessionGroup.cleanEmoji(emoji), GroupStart(directory: directory, command: command)); dismiss()
    }
    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        let current = (directory as NSString).expandingTildeInPath
        if !directory.isEmpty { panel.directoryURL = URL(fileURLWithPath: current) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        directory = url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }
}
