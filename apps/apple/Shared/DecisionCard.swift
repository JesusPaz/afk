import SwiftUI
import AFKCore

/// One question from Claude Code with its answers, the same on the Mac and the iPhone.
struct DecisionCard: View {
    let decision: Decision
    let answer: ([String]) -> Void
    let dismiss: () -> Void
    /// Opens the terminal that asks, while there is one.
    var open: (() -> Void)?
    @State private var chosen: Set<String> = []
    @Environment(\.look) private var look
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(decision.source).fontWeight(.medium).lineLimit(1)
                Text(decision.created, format: .relative(presentation: .named)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Menu {
                    if let open { Button(L10n.text("Ver terminal"), systemImage: "terminal", action: open) }
                    Button(L10n.text("Descartar sin responder"), systemImage: "xmark", role: .destructive, action: dismiss)
                } label: { Image(systemName: "ellipsis").frame(width: 28, height: 22).contentShape(Rectangle()) }
                    .menuIndicator(.hidden).buttonStyle(.plain).foregroundStyle(.secondary).fixedSize()
                    .accessibilityLabel(L10n.text("Más opciones"))
            }.font(.caption)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: decision.title).font(.headline)
                if let detail = decision.detail { Text(verbatim: detail).font(.callout).foregroundStyle(.secondary) }
                if let url = decision.url { Link(destination: url) { Label(url.host ?? "", systemImage: "arrow.up.right") }.font(.callout) }
            }.fixedSize(horizontal: false, vertical: true)
            answers
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("decision")
    }
    @ViewBuilder private var answers: some View {
        switch decision.kind {
        case .yesNo, .ok:
            HStack(spacing: 8) { ForEach(decision.options.reversed(), id: \.self) { option(for: $0) } }.fixedSize(horizontal: false, vertical: true)
        case .choice:
            VStack(spacing: 6) { ForEach(decision.options, id: \.self) { option(for: $0) } }.fixedSize(horizontal: false, vertical: true)
        case .multiple:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(decision.options, id: \.self) { item in
                    Button { chosen.formSymmetricDifference([item]) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: chosen.contains(item) ? "checkmark.square.fill" : "square")
                                .foregroundStyle(chosen.contains(item) ? AnyShapeStyle(look.accentColor) : AnyShapeStyle(.secondary))
                            Text(verbatim: item).multilineTextAlignment(.leading)
                            if item == decision.recommended { recommendation }
                            Spacer(minLength: 0)
                        }.frame(minHeight: Self.height).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(chosen.contains(item) ? .isSelected : [])
                }
                Button { answer(decision.options.filter(chosen.contains)) } label: {
                    Text(chosen.isEmpty ? L10n.text("Ninguna") : L10n.format("Enviar (%lld)", chosen.count)).frame(maxWidth: .infinity, minHeight: Self.height)
                }.buttonStyle(.borderedProminent)
            }
        case .notice: EmptyView()
        }
    }
    private var recommendation: some View {
        Text(L10n.text("Recomendada")).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
    }
    @ViewBuilder private func option(for item: String) -> some View {
        let label = VStack(spacing: 1) {
            Text(verbatim: decision.label(item)).multilineTextAlignment(.center)
            if item == decision.recommended { Text(L10n.text("Recomendada")).font(.caption2) }
        }.frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: .infinity)
        // Without a recommendation neither answer is pushed on the person.
        if item == decision.recommended || decision.kind == .ok { Button { answer([item]) } label: { label }.buttonStyle(.borderedProminent) }
        else { Button { answer([item]) } label: { label }.buttonStyle(.bordered) }
    }
    #if os(iOS)
    private static let height: CGFloat = 34
    #else
    private static let height: CGFloat = 22
    #endif
}

/// How a question ended, or a notice, in the list of earlier ones.
struct EarlierDecision: View {
    let decision: Decision
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: decision.title).lineLimit(2)
                Spacer(minLength: 8)
                Text(verbatim: decision.result).foregroundStyle(.secondary).lineLimit(1)
            }.font(.callout)
            Text(verbatim: decision.source + " · " + (decision.resolved ?? decision.created).formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            if decision.kind == .notice, let detail = decision.detail { Text(verbatim: detail).font(.caption).foregroundStyle(.secondary) }
        }.fixedSize(horizontal: false, vertical: true).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}
