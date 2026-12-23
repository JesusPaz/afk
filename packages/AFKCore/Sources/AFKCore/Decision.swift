import Foundation

/// Something Claude Code needs the person to decide, or a short notice that needs no answer.
public struct Decision: Codable, Identifiable, Equatable {
    public enum Kind: String, Codable { case yesNo, choice, multiple, ok, notice }
    public enum Outcome: String, Codable { case answered, dismissed, expired, withdrawn, told }
    public static let titleLimit = 90
    public static let detailLimit = 300
    public static let optionLimit = 60
    public static let optionCount = 2...6

    public var id: String
    public var kind: Kind
    public var title: String
    /// What the person needs to know to decide, in a sentence or two.
    public var detail: String?
    /// The possible answers. `yes` and `no`, or `ok`, for the kinds that have no text of their own.
    public var options: [String]
    public var recommended: String?
    public var link: String?
    public var urgent: Bool
    /// The same question asked again replaces the one that is waiting.
    public var key: String?
    public var sessionID: String?
    public var botID: String?
    /// The bot or terminal that asks.
    public var source: String
    public var created: Date
    public var expires: Date
    /// Waiting for quiet hours to end before it is shown.
    public var held: Bool?
    public var outcome: Outcome?
    public var answer: [String]?
    public var resolved: Date?

    public init(id: String = UUID().uuidString, kind: Kind, title: String, detail: String? = nil, options: [String] = [], source: String, created: Date = Date(), expires: Date = .distantFuture) {
        self.id = id; self.kind = kind; self.title = title; self.detail = detail; self.source = source
        self.options = switch kind { case .yesNo: ["yes", "no"]; case .ok: ["ok"]; case .notice: []; default: options }
        urgent = false; self.created = created; self.expires = expires
    }

    public var isPending: Bool { outcome == nil }
    /// Choosing none of several is an answer too.
    public func accepts(_ answer: [String]) -> Bool {
        guard Set(answer).count == answer.count, answer.allSatisfy(options.contains) else { return false }
        return kind == .multiple || answer.count == 1
    }
    public func label(_ option: String) -> String {
        switch kind {
        case .yesNo: L10n.text(option == "yes" ? "Sí" : "No")
        case .ok: L10n.text("De acuerdo")
        default: option
        }
    }
    /// How it ended, for the list of earlier ones.
    public var result: String {
        switch outcome {
        case nil, .told: ""
        case .answered: (answer ?? []).isEmpty ? L10n.text("Ninguna") : (answer ?? []).map(label).joined(separator: ", ")
        case .dismissed: L10n.text("Descartada")
        case .expired: L10n.text("Venció")
        case .withdrawn: L10n.text("Retirada")
        }
    }
    /// Web pages only, and shown with its host so the person sees where it goes.
    public var url: URL? { link.flatMap(Self.webPage) }
    public static func webPage(_ text: String) -> URL? {
        guard text.count <= 500, let url = URL(string: text), url.scheme?.lowercased() == "https", url.host?.isEmpty == false, url.user == nil else { return nil }
        return url
    }
}
