import SwiftUI
import UserNotifications
import AFKCore
import AFKHost

/// Every question that waits for the person, and what was asked or told before.
struct DecisionList: View {
    @ObservedObject var host: HostController
    let close: () -> Void
    @Environment(\.openSettings) private var openSettings
    private func terminal(_ item: Decision) -> String? {
        let id = item.botID.flatMap(host.botSession)?.id ?? item.sessionID
        return host.sessions.first { $0.id == id && $0.running && !host.removalRequested.contains($0.id) }?.id
    }
    private func open(_ item: Decision) -> (() -> Void)? { terminal(item).map { id in { close(); host.shown = id } } }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.text("Avisos")).font(.headline); Spacer()
                Button { close(); openSettings() } label: { Image(systemName: "gearshape") }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .help(L10n.text("Ajustes…")).accessibilityLabel(L10n.text("Ajustes…"))
            }.padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if host.decisions.pending.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "checkmark.circle").font(.title2).foregroundStyle(.secondary)
                            Text(L10n.text("Nada te espera")).fontWeight(.medium)
                            Text(L10n.text("Cuando Claude necesite que decidas algo, aparecerá aquí y en tu iPhone.")).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }.frame(maxWidth: .infinity).padding(.vertical, 20)
                    }
                    ForEach(host.decisions.pending) { item in
                        DecisionCard(decision: item, answer: { host.answer(decision: item.id, $0) }, dismiss: { host.dismiss(decision: item.id) }, open: open(item))
                            .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if !host.decisions.recent.isEmpty {
                        Text(L10n.text("Anteriores")).font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.top, 4)
                        ForEach(host.decisions.recent) { item in earlier(item) }
                    }
                }.padding(16)
            }.frame(maxHeight: 520).fixedSize(horizontal: false, vertical: true)
        }.frame(width: 360)
    }
    private func earlier(_ item: Decision) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: item.title).lineLimit(2)
                Spacer(minLength: 8)
                Text(verbatim: item.result).foregroundStyle(.secondary).lineLimit(1)
            }.font(.callout)
            Text(verbatim: item.source + " · " + (item.resolved ?? item.created).formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            if item.kind == .notice, let detail = item.detail { Text(verbatim: detail).font(.caption).foregroundStyle(.secondary) }
        }.fixedSize(horizontal: false, vertical: true).accessibilityElement(children: .combine)
    }
}

/// The bell in the toolbar.
struct DecisionButton: View {
    @ObservedObject var host: HostController
    @Binding var showing: Bool
    @Environment(\.look) private var look
    var body: some View {
        let count = host.decisions.pending.count
        Button { showing.toggle() } label: {
            // A plain label lets the toolbar size the button around the number.
            if count > 0 { Label(count.formatted(), systemImage: "bell.badge.fill").labelStyle(.titleAndIcon).foregroundStyle(look.readyColor) }
            else { Label(L10n.text("Avisos"), systemImage: "bell").labelStyle(.iconOnly) }
        }
        .help(L10n.text("Avisos")).accessibilityLabel(L10n.text("Avisos")).accessibilityValue(count.formatted()).accessibilityIdentifier("decisions")
        .popover(isPresented: $showing, arrowEdge: .bottom) { DecisionList(host: host, close: { showing = false }) }
    }
}

/// The same settings as `notifications` in `afk.json`, which Claude Code can also change.
struct NotificationSettings: View {
    let host: HostController
    @ObservedObject var customizer: Customizer
    @State private var denied = false
    private var settings: Look.Notifications { customizer.look.notifications ?? Look.Notifications() }
    private func set(_ changes: [String: Any]) { if let problem = customizer.change(["notifications": changes]) { host.error = problem } }
    private func toggle(_ key: String, _ value: Bool?) -> Binding<Bool> { Binding(get: { value ?? true }, set: { set([key: $0]) }) }
    var body: some View {
        Form {
            Toggle(L10n.text("Claude puede preguntarme y avisarme"), isOn: toggle("enabled", settings.enabled))
            if denied {
                HStack {
                    Text(L10n.text("macOS no deja a AFK mostrar notificaciones.")).font(.caption).foregroundStyle(.orange)
                    Button(L10n.text("Abrir Ajustes del Sistema")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(url) }
                    }.controlSize(.small)
                }
            }
            Group {
                Toggle(L10n.text("También avisos que no piden respuesta"), isOn: toggle("notices", settings.notices))
                Toggle(L10n.text("Sonido"), isOn: toggle("sound", settings.sound))
                Toggle(L10n.text("Horas de silencio"), isOn: Binding(get: { settings.quietFrom != nil }, set: { set(["quiet": $0 ? Self.quiet(22 * 60, 7 * 60) as Any : NSNull()]) }))
                if let from = settings.quietFrom, let to = settings.quietTo {
                    DatePicker(L10n.text("Desde"), selection: Self.time(from) { if $0 != to { set(["quiet": Self.quiet($0, to)]) } }, displayedComponents: .hourAndMinute)
                    DatePicker(L10n.text("Hasta"), selection: Self.time(to) { if $0 != from { set(["quiet": Self.quiet(from, $0)]) } }, displayedComponents: .hourAndMinute)
                    Text(L10n.text("Las preguntas esperan en la lista y te avisan al terminar. Solo lo urgente suena antes.")).font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(settings.enabled == false)
            if let muted = settings.muted, !muted.isEmpty { LabeledContent(L10n.text("Silenciados"), value: muted.joined(separator: ", ")) }
            if settings.command != nil { LabeledContent(L10n.text("Reenviar con un comando"), value: L10n.text("Activado")) }
            Text(L10n.text("Pídele a Claude que silencie un bot, cambie las horas o reenvíe los avisos a otra app. Todo queda en afk.json. Fuera de los bots y agentes, Claude solo pregunta por aquí si activas «Enseñar a Claude Code a cambiar AFK» en Personalizar AFK."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(20).frame(width: 460)
            .task { denied = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied }
    }
    private static func quiet(_ from: Int, _ to: Int) -> [String: String] {
        func clock(_ time: Int) -> String { String(format: "%02d:%02d", time / 60, time % 60) }
        return ["from": clock(from), "to": clock(to)]
    }
    private static func time(_ minutes: Int, _ set: @escaping (Int) -> Void) -> Binding<Date> {
        Binding(get: { Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date() }, set: {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
            set((parts.hour ?? 0) * 60 + (parts.minute ?? 0))
        })
    }
}
