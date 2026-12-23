import SwiftUI
import AFKCore

struct PhoneBotRow: View {
    @ObservedObject var model: RemoteModel
    let bot: Bot
    let opening: Bool
    let open: () -> Void, edit: () -> Void
    @State private var deleting = false
    @State private var restarting = false
    private var session: SessionInfo? { model.botSession(bot.id) }
    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                SessionGroupMark(group: bot.mark)
                VStack(alignment: .leading, spacing: 3) {
                    Text(bot.name).lineLimit(1).foregroundStyle(.primary)
                    Text(bot.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if opening { ProgressView() }
                else if let session { ActivityStatus(activity: session.activity ?? .idle, since: session.workingSince) }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
            }.frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!model.hostAvailable)
        .swipeActions {
            Button(L10n.text("Editar bot…"), systemImage: "pencil", action: edit)
            Button(L10n.text("Ejecutar ahora"), systemImage: "play") { model.runBot(bot.id) }.tint(.accentColor)
        }
        .contextMenu {
            Button(L10n.text("Ejecutar ahora"), systemImage: "play") { model.runBot(bot.id) }
            if bot.isScheduled {
                Button(L10n.text(bot.enabled ? "Pausar" : "Activar"), systemImage: bot.enabled ? "pause" : "play.circle") {
                    var changed = bot; changed.enabled.toggle(); model.saveBot(changed)
                }
            }
            Button(L10n.text("Editar bot…"), systemImage: "pencil", action: edit)
            Button(L10n.text("Empezar de cero…"), systemImage: "arrow.counterclockwise") { restarting = true }
            Button(L10n.text("Eliminar bot…"), systemImage: "trash", role: .destructive) { deleting = true }
        }
        .confirmationDialog(L10n.format("¿Empezar de cero con «%@»?", bot.name), isPresented: $restarting, titleVisibility: .visible) {
            Button(L10n.text("Empezar de cero"), role: .destructive) { model.restartBot(bot.id) }
        } message: { Text(L10n.text("Abre una conversación nueva. La anterior queda guardada en Claude Code; el bot conserva su nombre, instrucciones y horario.")) }
        .confirmationDialog(L10n.format("¿Eliminar el bot «%@»?", bot.name), isPresented: $deleting, titleVisibility: .visible) {
            Button(L10n.text("Eliminar"), role: .destructive) { model.deleteBot(bot.id) }
        } message: { Text(L10n.text("Se cierra su terminal y se borra su horario. Su conversación queda guardada en Claude Code.")) }
    }
}

struct PhoneBotEditor: View {
    @ObservedObject var model: RemoteModel
    @State var bot: Bot
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form { BotFields(bot: $bot) }
                .navigationTitle(L10n.text(model.bots.contains { $0.id == bot.id } ? "Editar bot" : "Nuevo bot")).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancelar")) { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("Guardar")) { model.saveBot(bot); dismiss() }.disabled(!bot.isReady || !model.hostAvailable)
                    }
                }
        }
    }
}

/// Templates first, or say what you need and let Claude set it up on the Mac.
struct PhoneBotGallery: View {
    @ObservedObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var wish = ""
    @State private var editing: Bot?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField(L10n.text("Describe el trabajo y Claude lo configura contigo"), text: $wish, axis: .vertical).lineLimit(2...6)
                    Button(L10n.text("Crear con Claude"), systemImage: "sparkles") {
                        model.customize("a new AFK bot in the \(model.currentProfile.map(model.profileName) ?? "Personal") profile. " + wish); dismiss()
                    }.disabled(wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.hostAvailable)
                } footer: {
                    Text(L10n.text("Un Claude con nombre que siempre está en la barra lateral y siempre hace lo mismo. Puede correr solo a la hora que digas."))
                }
                Section(L10n.text("Plantillas")) {
                    ForEach(Bot.templates) { bot in
                        Button { edit(bot) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                SessionGroupMark(group: bot.mark)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(bot.name).foregroundStyle(.primary)
                                    Text(bot.instructions).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                        }
                    }
                    Button(L10n.text("En blanco"), systemImage: "plus") { edit(Bot(name: "", instructions: "")) }
                }
            }
            .navigationTitle(L10n.text("Nuevo bot")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancelar")) { dismiss() } } }
            .sheet(item: $editing, onDismiss: { dismiss() }) { PhoneBotEditor(model: model, bot: $0) }
        }
    }
    private func edit(_ bot: Bot) { editing = bot.instantiated(profile: model.currentProfile?.id ?? "personal") }
}

/// Asks Claude Code on the Mac to change AFK. The look reaches the phone as soon as it applies.
struct PhoneCustomize: View {
    @ObservedObject var model: RemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var wish = ""
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.text("¿Qué quieres cambiar?"), text: $wish, axis: .vertical).lineLimit(3...8)
                } footer: { Text(L10n.text("Pídele a Claude colores, botones, paneles, bots, grupos u otro idioma. AFK aplica los cambios al momento, sin compilar nada.")) }
            }
            .navigationTitle(L10n.text("Haz tuyo AFK")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancelar")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(L10n.text("Abrir Claude")) { model.customize(wish); dismiss() }.disabled(!model.hostAvailable) }
            }
        }
    }
}
