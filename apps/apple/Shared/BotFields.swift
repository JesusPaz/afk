import SwiftUI
import AFKCore

/// Everything a bot can be, for the editors on the Mac and the iPhone.
struct BotFields: View {
    private enum Schedule: Hashable { case never, daily, every }
    @Binding var bot: Bot
    private static let symbols = ["sparkles", "checklist", "arrow.triangle.merge", "server.rack", "bell.badge", "eye", "dollarsign.circle", "shield",
                                  "ladybug", "doc.text", "chart.bar", "envelope", "book", "globe", "hammer", "brain"]
    private static let colors = [("blue", "Azul"), ("purple", "Morado"), ("teal", "Verde azulado"), ("orange", "Naranja"), ("pink", "Rosa"), ("gray", "Gris")]
    private var schedule: Binding<Schedule> {
        Binding(get: { bot.every != nil ? .every : bot.time != nil ? .daily : .never }, set: {
            bot.time = $0 == .never ? nil : bot.time ?? 8 * 60
            bot.every = $0 == .every ? bot.every ?? 60 : nil
            bot.until = $0 == .every ? bot.until ?? 18 * 60 : nil
        })
    }
    var body: some View {
        Section {
            TextField(L10n.text("Nombre"), text: $bot.name)
            LabeledContent(L10n.text("Símbolo")) {
                HStack(spacing: 8) {
                    SessionGroupMark(group: bot.mark)
                    Picker(L10n.text("Símbolo"), selection: $bot.symbol) {
                        ForEach(Self.symbols + (Self.symbols.contains(bot.symbol) ? [] : [bot.symbol]), id: \.self) { Image(systemName: $0).tag($0) }
                    }.pickerStyle(.menu).labelsHidden().fixedSize()
                        .onChange(of: bot.symbol) { _, _ in bot.emoji = nil }
                    Picker(L10n.text("Color"), selection: $bot.color) {
                        ForEach(Self.colors, id: \.0) { Text(L10n.text($0.1)).tag($0.0) }
                        if !SessionGroup.colors.contains(bot.color) { Text(verbatim: bot.color).tag(bot.color) }
                    }.pickerStyle(.menu).labelsHidden().fixedSize()
                }
            }
        }
        Section(L10n.text("Instrucciones")) {
            TextField(L10n.text("Instrucciones"), text: $bot.instructions, prompt: Text(L10n.text("Qué hace siempre y qué nunca debe hacer sin preguntarte")), axis: .vertical)
                .lineLimit(4...9).labelsHidden().multilineTextAlignment(.leading)
        }
        Section {
            TextField(L10n.text("Mensaje de cada ejecución (opcional)"), text: text(\.task), prompt: Text(L10n.text("Haz tu revisión habitual")), axis: .vertical)
                .lineLimit(1...4)
            code(L10n.text("Carpeta (por defecto ~)"), text(\.directory), "~/work")
        }
        Section {
            Picker(L10n.text("Corre solo"), selection: schedule) {
                Text(L10n.text("Nunca")).tag(Schedule.never)
                Text(L10n.text("Una vez al día")).tag(Schedule.daily)
                Text(L10n.text("Varias veces al día")).tag(Schedule.every)
            }
            if let every = bot.every {
                Picker(L10n.text("Cada"), selection: Binding(get: { every }, set: { bot.every = $0 })) {
                    ForEach(Array(Set([5, 15, 30, 60, 120, 240, every])).sorted(), id: \.self) { Text(L10n.format("%d min", $0)).tag($0) }
                }
            }
            if bot.isScheduled {
                DatePicker(L10n.text(bot.every == nil ? "Hora" : "Desde"), selection: clock(\.time, 8 * 60), displayedComponents: .hourAndMinute)
                if bot.every != nil { DatePicker(L10n.text("Hasta"), selection: clock(\.until, 18 * 60), displayedComponents: .hourAndMinute) }
                HStack(spacing: 4) {
                    ForEach(Array(Calendar.current.veryShortWeekdaySymbols.enumerated()), id: \.offset) { index, symbol in
                        let on = bot.weekdays.contains(index + 1)
                        Button { if on { bot.weekdays.remove(index + 1) } else { bot.weekdays.insert(index + 1) } } label: {
                            Text(symbol).frame(maxWidth: .infinity, minHeight: 28)
                                .background(on ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7)).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel(Calendar.current.weekdaySymbols[index]).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                Toggle(L10n.text("Activo"), isOn: $bot.enabled)
            }
            code(L10n.text("Comprobación previa (opcional)"), text(\.precheck), "gh auth status")
        } footer: {
            Text(L10n.text("La comprobación corre en la carpeta del bot; Claude solo arranca si termina bien, así un día sin nada que hacer no gasta. Si cambias las instrucciones o la carpeta, el bot empieza una conversación nueva. Solo corre con el Mac despierto y AFK abierto."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func code(_ title: String, _ value: Binding<String>, _ prompt: String) -> some View {
        TextField(title, text: value, prompt: Text(verbatim: prompt)).font(.body.monospaced()).autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
    }
    private func text(_ key: WritableKeyPath<Bot, String?>) -> Binding<String> {
        Binding(get: { bot[keyPath: key] ?? "" }, set: { bot[keyPath: key] = $0 })
    }
    private func clock(_ key: WritableKeyPath<Bot, Int?>, _ standard: Int) -> Binding<Date> {
        Binding(get: { Calendar.current.date(byAdding: .minute, value: bot[keyPath: key] ?? standard, to: Calendar.current.startOfDay(for: Date())) ?? Date() },
                set: { let parts = Calendar.current.dateComponents([.hour, .minute], from: $0)
                       bot[keyPath: key] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0) })
    }
}

extension Bot {
    /// Has a name and something to do.
    var isReady: Bool { cleaned.map { !$0.instructions.isEmpty } ?? false }
}
