import SwiftUI
import AFKCore

// Hallmark · native workbench · design-system: design.md · P5 H4 E4 S5 R5 V4
// Native semantic colors retain system contrast and appearance behavior.
enum AFKStyle {
    static let accent = Color.accentColor
    static let connected = Color.green
    static let observing = Color.orange
    static let danger = Color.red
    static let terminalBackground = Color(red: 21 / 255, green: 23 / 255, blue: 25 / 255)
    static let terminalForeground = Color(red: 236 / 255, green: 239 / 255, blue: 241 / 255)
    static let terminalFontSize: CGFloat = 14
    static func groupColor(_ token: String) -> Color {
        switch token {
        case "purple": return .purple
        case "teal": return .teal
        case "orange": return .orange
        case "pink": return .pink
        case "gray": return .secondary
        default: return Color(hex: token) ?? .blue
        }
    }
    #if os(macOS)
    static var terminalFont: NSFont { terminalFont(Look.Terminal()) }
    static func terminalFont(_ look: Look.Terminal) -> NSFont {
        let size = look.fontSize.map { CGFloat($0) } ?? terminalFontSize
        return look.font.flatMap { NSFont(name: $0, size: size) } ?? NSFont(name: "MesloLGSNFM-Regular", size: size)
            ?? .monospacedSystemFont(ofSize: size, weight: .regular)
    }
    #endif
}

struct ConnectionIndicator: View {
    let title: String
    let connected: Bool
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: connected ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(connected ? AFKStyle.connected : .secondary)
            Text(title)
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

struct InstructionRow: View {
    let number: String
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number).font(.subheadline.monospaced().weight(.medium))
                .foregroundStyle(.secondary).frame(width: 24, height: 24)
                .background(.quaternary, in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct InlineNotice: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.circle")
            .font(.callout).foregroundStyle(AFKStyle.danger)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(L10n.format("Error: %@", text))
    }
}

struct TerminalCanvas: View {
    @ObservedObject var feed: AFKCore.TerminalFeed
    let editable: Bool
    let input: (Data) -> Void
    let resize: (TerminalSize) -> Void
    var active = true
    /// Phone only: a tap on the terminal asks for the input bar.
    var keyboardRequested: (() -> Void)?
    @Environment(\.look) private var look
    var body: some View {
        surface
            .padding(Self.inset)
            .background(look.terminalBackground)
            .overlay {
                if feed.isRestoringHistory {
                    ProgressView(L10n.text("Recuperando historial…")).padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
            }
    }
    #if os(iOS)
    private static let inset: CGFloat = 4
    private var surface: TerminalSurface {
        TerminalSurface(feed: feed, editable: editable, input: input, resize: resize, look: look.terminal, active: active, keyboardRequested: keyboardRequested)
    }
    #else
    private static let inset: CGFloat = 8
    private var surface: TerminalSurface { TerminalSurface(feed: feed, editable: editable, input: input, resize: resize, look: look.terminal, active: active) }
    #endif
}

struct SessionGroupMark: View {
    let group: SessionGroup?
    var body: some View {
        Group {
            if let emoji = SessionGroup.cleanEmoji(group?.emoji) { Text(emoji) }
            else { Image(systemName: group?.symbol ?? "terminal") }
        }
            .foregroundStyle(group.map { AFKStyle.groupColor($0.color) } ?? .secondary)
            .frame(width: 20)
            .accessibilityHidden(true)
    }
}
