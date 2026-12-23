import SwiftUI
import AFKCore

extension Color {
    init?(hex: String) {
        guard let value = SessionGroup.rgb(hex) else { return nil }
        self.init(red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}

private struct LookKey: EnvironmentKey { static let defaultValue = Look() }
extension EnvironmentValues {
    /// The person's own colors and layout, from `afk.json` on the Mac.
    var look: Look {
        get { self[LookKey.self] }
        set { self[LookKey.self] = newValue }
    }
}

extension Look {
    private func color(_ hex: String?, _ standard: Color) -> Color { hex.flatMap(Color.init(hex:)) ?? standard }
    var accentColor: Color { color(accent, .accentColor) }
    var mainColor: Color { color(main, Color(red: 0.88, green: 0.69, blue: 0.36)) }
    var readyColor: Color { color(ready, accentColor) }
    var phoneColor: Color { color(phone, .orange) }
    var terminalBackground: Color { color(terminal.background, AFKStyle.terminalBackground) }
    var terminalForeground: Color { color(terminal.foreground, AFKStyle.terminalForeground) }
    /// For text and buttons drawn over the terminal's own background.
    var terminalIsDark: Bool {
        guard let value = terminal.background.flatMap(SessionGroup.rgb) else { return true }
        let red = Double(value >> 16 & 255), green = Double(value >> 8 & 255), blue = Double(value & 255)
        let brightness: Double = 0.299 * red + 0.587 * green + 0.114 * blue
        return brightness < 140
    }
    /// The window's soft color: the person's own, or the selected group's.
    func tint(_ group: SessionGroup?) -> Color {
        if let window = window.flatMap(Color.init(hex:)) { return window.opacity(tint ?? 1) }
        guard let group else { return .clear }
        return AFKStyle.groupColor(group.color).opacity((tint ?? 0.5) * 0.24)
    }
    func name(_ key: String, _ standard: String) -> String { names[key] ?? L10n.text(standard) }
    var rowHeight: CGFloat { switch density { case .compact: 22; case .regular: 28; case .large: 38 } }
    var rowPadding: CGFloat { switch density { case .compact: 0; case .regular: 1; case .large: 6 } }
}

/// What a session is doing, shown only when there is something to say.
struct ActivityStatus: View {
    let activity: SessionActivity
    let since: Date?
    @Environment(\.look) private var look
    var body: some View {
        switch activity {
        case .idle: EmptyView()
        case .ready:
            HStack(spacing: 5) {
                Circle().fill(look.readyColor).frame(width: 7, height: 7)
                Text(L10n.text("Listo")).fontWeight(.medium)
            }.font(.caption).foregroundStyle(look.readyColor).fixedSize()
        case .working:
            HStack(spacing: 5) {
                switch look.sidebar.activity ?? .bars {
                case .bars: Image(systemName: "waveform").foregroundStyle(.primary).symbolEffect(.variableColor.iterative, isActive: true)
                case .dot: Image(systemName: "circle.fill").imageScale(.small).symbolEffect(.pulse, isActive: true)
                case .text: Text(L10n.text("Trabajando"))
                }
                if look.sidebar.elapsed != false, let since {
                    TimelineView(.periodic(from: since, by: 60)) { context in
                        if let text = Self.elapsed(context.date.timeIntervalSince(since)) { Text(text).monospacedDigit() }
                    }
                }
            }.font(.caption).foregroundStyle(.secondary).fixedSize()
                .accessibilityElement(children: .ignore).accessibilityLabel(L10n.text("Trabajando"))
        }
    }
    static func elapsed(_ seconds: TimeInterval) -> String? {
        guard seconds >= 60 else { return nil }
        return Duration.seconds(Int(seconds / 60) * 60).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2))
    }
}
