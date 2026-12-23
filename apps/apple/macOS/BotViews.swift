import SwiftUI
import AFKCore
import AFKHost

/// A bot is always listed, open or not.
struct BotRow: View {
    let bot: Bot
    let session: HostSession?
    @Environment(\.look) private var look
    var body: some View {
        HStack(spacing: 8) {
            SessionGroupMark(group: bot.mark)
            Text(bot.name).lineLimit(1).foregroundStyle(bot.enabled || !bot.isScheduled ? .primary : .secondary)
            Spacer(minLength: 4)
            if let session { SessionTrailing(session: session) }
            else if bot.isScheduled {
                Image(systemName: bot.enabled ? "clock" : "pause.circle").font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, look.rowPadding)
        .help(bot.name + " · " + bot.summary)
        .accessibilityElement(children: .combine)
    }
}

/// What a bot is for, while its terminal is closed. Opening is explicit, so walking the
/// sidebar with the keyboard never starts Claude Code by accident.
struct BotPage: View {
    let bot: Bot
    let open: () -> Void, run: () -> Void, edit: () -> Void
    var body: some View {
        VStack(spacing: 18) {
            SessionGroupMark(group: bot.mark).font(.system(size: 34)).frame(width: 72, height: 72)
                .background(AFKStyle.groupColor(bot.color).opacity(0.14), in: RoundedRectangle(cornerRadius: 20))
            VStack(spacing: 6) {
                Text(bot.name).font(.title2.weight(.semibold))
                Text(bot.summary).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            ScrollView {
                Text(bot.instructions).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxWidth: 520, maxHeight: 180).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(L10n.text("Editar bot…"), action: edit)
                Button(L10n.text("Ejecutar ahora"), action: run)
                Button(L10n.text(bot.started ? "Continuar conversación" : "Abrir bot"), action: open)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Templates first: most people want a job done, not an empty form.
struct BotGallery: View {
    let templates: [Bot]
    let choose: (Bot) -> Void
    let draft: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var wish = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("Nuevo bot")).font(.title2.weight(.semibold))
                Text(L10n.text("Un Claude con nombre que siempre está en la barra lateral y siempre hace lo mismo. Puede correr solo a la hora que digas."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                TextField(L10n.text("Describe el trabajo y Claude lo configura contigo"), text: $wish).textFieldStyle(.roundedBorder).onSubmit(create)
                Button(L10n.text("Crear con Claude"), systemImage: "sparkles", action: create)
                    .disabled(wish.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(templates) { bot in
                        card(bot.mark, bot.name, bot.instructions) { choose(bot); dismiss() }
                    }
                    card(SessionGroup(name: "", symbol: "plus", color: "gray"), L10n.text("En blanco"), L10n.text("Escribe tú sus instrucciones.")) {
                        choose(Bot(name: "", instructions: "")); dismiss()
                    }
                }.padding(1)
            }.frame(height: 330)
            HStack { Spacer(); Button(L10n.text("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(24).frame(width: 620)
    }
    private func create() {
        guard !wish.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        dismiss(); draft(wish)
    }
    private func card(_ mark: SessionGroup, _ name: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                SessionGroupMark(group: mark).font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).fontWeight(.medium)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .combine)
    }
}

struct BotEditor: View {
    @State var bot: Bot
    let isNew: Bool
    let save: (Bot) -> Bool
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text(isNew ? "Nuevo bot" : "Editar bot")).font(.title2.weight(.semibold)).padding([.horizontal, .top], 24)
            Form { BotFields(bot: $bot) }.formStyle(.grouped).scrollContentBackground(.hidden)
            HStack {
                Spacer()
                Button(L10n.text("Cancelar")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L10n.text("Guardar")) { if save(bot) { dismiss() } }.keyboardShortcut(.defaultAction).disabled(!bot.isReady)
            }.padding([.horizontal, .bottom], 24)
        }.frame(width: 600, height: 640)
    }
}
