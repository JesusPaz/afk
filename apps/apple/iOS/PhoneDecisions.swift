import SwiftUI
import UserNotifications
import AFKCore

/// The notification center: every question that waits, and what was asked or told before.
struct PhoneDecisions: View {
    @ObservedObject var model: RemoteModel
    /// Opens the terminal of whoever asked, while there is one to open.
    let open: (Decision) -> (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @State private var denied = false
    var body: some View {
        NavigationStack {
            List {
                if !model.canManageAgents {
                    Text(L10n.text(model.hostAvailable ? "Solo un iPhone de confianza recibe preguntas y avisos. Actívalo en Dispositivos, en tu Mac." : "Tus avisos aparecerán cuando tu Mac se conecte."))
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        if model.decisions.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(L10n.text("Nada te espera"), systemImage: "checkmark.circle").fontWeight(.medium)
                                Text(L10n.text("Cuando Claude necesite que decidas algo, aparecerá aquí.")).font(.subheadline).foregroundStyle(.secondary)
                            }.padding(.vertical, 4)
                        }
                        ForEach(model.decisions) { item in
                            DecisionCard(decision: item, answer: { model.answer(item.id, $0) }, dismiss: { model.answer(item.id, nil) }, open: open(item)).padding(.vertical, 6)
                        }
                    } footer: {
                        if !denied && model.pushUnavailable { Text(L10n.text("Tu servidor no envía notificaciones: con AFK cerrado no te llegará nada.")) }
                    }
                    if denied {
                        Section {
                            Text(L10n.text("Las notificaciones de AFK están desactivadas en este iPhone.")).foregroundStyle(.secondary)
                            Button(L10n.text("Abrir Ajustes")) { if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) } }
                        }
                    }
                    if !model.recentDecisions.isEmpty {
                        Section(L10n.text("Anteriores")) {
                            ForEach(model.recentDecisions) { item in
                                if let open = open(item) {
                                    Button(action: open) { EarlierDecision(decision: item) }.buttonStyle(.plain).accessibilityHint(L10n.text("Ver terminal"))
                                } else { EarlierDecision(decision: item) }
                            }
                        }
                    }
                }
            }
            .navigationTitle(L10n.text("Avisos")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Listo")) { dismiss() } } }
        }
        .modifier(PrivacyCover())
        // Again after coming back from Settings.
        .task(id: phase) { denied = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied }
    }
}

/// The bell on the first screen.
struct PhoneDecisionButton: View {
    @ObservedObject var model: RemoteModel
    var body: some View {
        let count = model.decisions.count
        Button { model.showsDecisions = true } label: {
            // Not a label: the toolbar would keep only its icon.
            HStack(spacing: 4) {
                Image(systemName: count > 0 ? "bell.badge.fill" : "bell")
                if count > 0 { Text(count.formatted()).monospacedDigit() }
            }
        }
        .accessibilityLabel(L10n.text("Avisos")).accessibilityValue(count.formatted()).accessibilityIdentifier("decisions")
    }
}

/// Hides everything while AFK is not in front, such as in the app switcher.
struct PrivacyCover: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.overlay {
            if phase != .active { Color(.systemBackground).ignoresSafeArea().overlay(Image(systemName: "lock.fill").font(.largeTitle)) }
        }
    }
}
