import SwiftUI
import AFKCore
import AFKHost

/// Every terminal of the profile at once, live. Click one to open it.
struct OverviewView: View {
    @ObservedObject var host: HostController
    let sessions: [HostSession]
    let open: (HostSession) -> Void
    @Environment(\.look) private var look
    private var columns: [GridItem] {
        look.overviewColumns.map { Array(repeating: GridItem(.flexible(), spacing: 14), count: $0) } ?? [GridItem(.adaptive(minimum: 280), spacing: 14)]
    }
    var body: some View {
        if sessions.isEmpty {
            ContentUnavailableView(L10n.text("No hay terminales en este perfil."), systemImage: "rectangle.grid.2x2")
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(sessions) { session in
                        OverviewCard(session: session, mark: host.bots.first { $0.id == session.botID }?.mark ?? host.groups.first { $0.id == session.groupID }) { open(session) }
                    }
                }.padding(16)
            }
        }
    }
}

private struct OverviewCard: View {
    @ObservedObject var session: HostSession
    let mark: SessionGroup?
    let open: () -> Void
    @Environment(\.look) private var look
    @State private var hovering = false
    private static let rows = 13
    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    if session.isMain { Image(systemName: "crown.fill").foregroundStyle(look.mainColor) } else { SessionGroupMark(group: mark) }
                    Text(session.name).fontWeight(.medium).lineLimit(1)
                    Spacer(minLength: 4)
                    SessionTrailing(session: session)
                }.font(.callout).padding(.horizontal, 10).padding(.vertical, 8)
                // Only cards on screen exist in a lazy grid, so this is the whole cost.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    text.font(.system(size: 8, design: .monospaced)).lineLimit(Self.rows)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
                }
                .padding(10).frame(height: 152).background(look.terminalBackground)
                .accessibilityHidden(true)
            }
            .background(.background.secondary)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(border, lineWidth: hovering || session.activity == .ready ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .accessibilityLabel(session.name)
    }
    private var border: Color {
        if session.phoneControls { return look.phoneColor }
        if hovering { return look.accentColor }
        return session.activity == .ready ? look.readyColor : session.isMain ? look.mainColor.opacity(0.7) : Color.primary.opacity(0.12)
    }
    private var text: Text {
        var result = Text(verbatim: "")
        for (index, row) in session.preview(rows: Self.rows).enumerated() {
            if index > 0 { result = result + Text(verbatim: "\n") }
            for run in row {
                var part = Text(verbatim: run.text).foregroundStyle((run.color.map(look.previewColor) ?? look.terminalForeground).opacity(run.dim ? 0.6 : 1))
                if run.bold { part = part.bold() }
                result = result + part
            }
        }
        return result
    }
}

private extension Look {
    func previewColor(_ color: PreviewRun.Color) -> Color {
        switch color {
        case .rgb(let r, let g, let b): return Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
        case .ansi(let code):
            let index = Int(code)
            if index < 16 {
                if let own = terminal.ansi, own.indices.contains(index), let color = Color(hex: own[index]) { return color }
                let standard = ["#000000", "#CD3131", "#0DBC79", "#E5E510", "#2472C8", "#BC3FBC", "#11A8CD", "#E5E5E5",
                                "#666666", "#F14C4C", "#23D18B", "#F5F543", "#3B8EEA", "#D670D6", "#29B8DB", "#FFFFFF"]
                return Color(hex: standard[index]) ?? terminalForeground
            }
            // The xterm 256-color cube and gray ramp.
            if index >= 232 { return Color(white: Double(8 + (index - 232) * 10) / 255) }
            let steps = [0, 95, 135, 175, 215, 255], cube = index - 16
            return Color(red: Double(steps[cube / 36]) / 255, green: Double(steps[cube / 6 % 6]) / 255, blue: Double(steps[cube % 6]) / 255)
        }
    }
}
