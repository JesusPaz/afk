import SwiftUI
import WebKit
import AFKCore
import AFKHost

/// What a panel may know: names and states, never terminal contents, folders or commands.
struct PanelState: Encodable, Equatable {
    struct Group: Encodable, Equatable { let id: String, name: String, color: String }
    struct Session: Encodable, Equatable { let id: String, name: String, group: String?, main: Bool, bot: String?, activity: String, workingSince: Double? }
    struct Bot: Encodable, Equatable { let id: String, name: String, activity: String, open: Bool, summary: String }
    struct Action: Encodable, Equatable { let id: String, title: String }
    struct Colors: Encodable, Equatable { let accent: String?, main: String?, ready: String?, phone: String?, background: String?, foreground: String? }
    let profile: String, selected: String?
    let groups: [Group], sessions: [Session], bots: [Bot], actions: [Action], look: Colors

    @MainActor init(host: HostController, look: Look, profile: WorkspaceProfile, selected: String?) {
        self.profile = host.profileName(profile); self.selected = selected
        groups = host.groups.filter { host.profile(forGroup: $0.id) == profile }.map { Group(id: $0.id, name: $0.name, color: $0.color) }
        sessions = host.sessions.filter { $0.profile == profile && $0.running && !host.removalRequested.contains($0.id) }.map {
            Session(id: $0.id, name: $0.name, group: $0.groupID, main: $0.isMain, bot: $0.botID, activity: $0.activity.rawValue, workingSince: $0.workingSince?.timeIntervalSince1970)
        }
        bots = host.bots.filter { $0.profile == profile.rawValue }.map {
            let session = host.botSession($0.id)
            return Bot(id: $0.id, name: $0.name, activity: (session?.activity ?? .idle).rawValue, open: session != nil, summary: $0.summary)
        }
        actions = look.actions.map { Action(id: $0.id, title: $0.title) }
        self.look = Colors(accent: look.accent, main: look.main, ready: look.ready, phone: look.phone, background: look.terminal.background, foreground: look.terminal.foreground)
    }
    var json: String { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}" }
}

/// A page of the person's own beside the terminal. It cannot reach the network, other files or
/// other pages, and can only ask AFK for the four things below.
struct PanelView: NSViewRepresentable {
    let html: String
    let state: PanelState
    let perform: (String, String) -> Void
    static let commands: Set<String> = ["open", "openBot", "runBot", "run"]
    static let policy = "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src data:; media-src data:; form-action 'none'; base-uri 'none'"
    static func page(_ html: String) -> String { "<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\">" + html }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var html: String?, state: PanelState?
        var perform: (String, String) -> Void = { _, _ in }
        private var loading = false
        func load(_ view: WKWebView, html: String, state: PanelState) {
            self.html = html; self.state = state; loading = true
            let content = view.configuration.userContentController
            content.removeAllUserScripts()
            content.addUserScript(WKUserScript(source: """
                window.afk = { state: \(state.json) };
                for (const type of \(Array(PanelView.commands).sorted())) afk[type] = id => webkit.messageHandlers.afk.postMessage({ type, id: String(id) });
                """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            view.loadHTMLString(PanelView.page(html), baseURL: nil)
        }
        func update(_ view: WKWebView, state: PanelState) {
            guard state != self.state else { return }
            self.state = state
            view.callAsyncJavaScript("afk.state = JSON.parse(state); window.dispatchEvent(new Event('afk'))", arguments: ["state": state.json], in: nil, in: .page)
        }
        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Only the page AFK itself loads; a link or script could otherwise carry the state away.
            let own = loading && action.targetFrame?.isMainFrame == true && action.request.url?.scheme == "about"
            loading = false
            decisionHandler(own ? .allow : .cancel)
        }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            // The state may have changed while the page loaded.
            guard let state else { return }
            self.state = nil; update(view, state: state)
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: String], let type = body["type"], let id = body["id"],
                  PanelView.commands.contains(type), id.count <= 200 else { return }
            perform(type, id)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(context.coordinator, name: "afk")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.underPageBackgroundColor = .clear
        context.coordinator.perform = perform
        context.coordinator.load(view, html: html, state: state)
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.perform = perform
        if context.coordinator.html != html { context.coordinator.load(view, html: html, state: state) }
        else { context.coordinator.update(view, state: state) }
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "afk")
    }
}

/// Ask Claude for a change, or open the files yourself.
struct CustomizeSheet: View {
    @ObservedObject var customizer: Customizer
    let ask: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var wish = ""
    @State private var resetting = false
    private static let ideas = ["Un tema cálido con más contraste", "Un botón que corra las pruebas de este proyecto",
                                "Un panel con lo que está trabajando y lo que ya terminó", "Traduce AFK al portugués"]
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Haz tuyo AFK")).font(.title2.weight(.semibold))
                Text(L10n.text("Pídele a Claude colores, botones, paneles, bots, grupos u otro idioma. AFK aplica los cambios al momento, sin compilar nada."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            TextField(L10n.text("¿Qué quieres cambiar?"), text: $wish, axis: .vertical).lineLimit(3...6).textFieldStyle(.roundedBorder)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Self.ideas, id: \.self) { idea in
                    Button { wish = L10n.text(idea) } label: { Label(L10n.text(idea), systemImage: "lightbulb") }.buttonStyle(.link)
                }
            }.font(.callout)
            if !customizer.problems.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label(L10n.text("AFK no pudo aplicar todo afk.json"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    ForEach(customizer.problems.prefix(6), id: \.self) { Text(verbatim: $0).font(.caption.monospaced()).foregroundStyle(.secondary) }
                }
            }
            Divider()
            Toggle(L10n.text("Enseñar a Claude Code a cambiar AFK"), isOn: Binding(get: { customizer.claudeKnowsAFK }, set: customizer.setClaudeKnowsAFK))
            Text(L10n.text("Añade una skill y permisos a tu Claude Code. Cualquier conversación podrá abrir, cerrar, renombrar y agrupar terminales, manejar bots y cambiar la apariencia sin preguntarte. Para ejecutar comandos nuevos sí te pedirá permiso."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !customizer.unchangedSettings.isEmpty {
                Text(L10n.format("AFK no pudo cambiar %@. Añade o quita tú estos permisos: %@", customizer.unchangedSettings.joined(separator: ", "), Customizer.claudeRules))
                    .font(.caption).foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if customizer.lacksPermissions {
                HStack {
                    Text(L10n.text("Claude Code aún te preguntará cada vez.")).font(.caption).foregroundStyle(.orange)
                    Button(L10n.text("Añadir permisos")) { customizer.setClaudeKnowsAFK(true) }.controlSize(.small)
                }
            }
            HStack {
                Button(L10n.text("Abrir carpeta")) { NSWorkspace.shared.open(customizer.folder) }
                Button(L10n.text("Volver al original…")) { resetting = true }.disabled(customizer.look == Look())
                Spacer()
                Button(L10n.text("Cerrar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Abrir Claude")) { dismiss(); ask(wish) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 560)
        .confirmationDialog(L10n.text("¿Volver a la apariencia original?"), isPresented: $resetting) {
            Button(L10n.text("Volver al original"), role: .destructive) { customizer.reset() }
        } message: { Text(L10n.text("Quita afk.json y guarda una copia en la misma carpeta. Tus paneles, plantillas e idiomas se quedan.")) }
    }
}
