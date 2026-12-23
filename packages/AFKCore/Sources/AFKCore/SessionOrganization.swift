import Foundation

public struct SessionGroup: Codable, Identifiable, Hashable {
    public static let colors = ["blue", "purple", "teal", "orange", "pink", "gray"]
    public static let symbols = ["diamond", "square", "hexagon", "circle", "triangle", "folder", "terminal", "chevron.left.forwardslash.chevron.right", "server.rack", "cloud", "wrench.and.screwdriver", "star"]
    public var id: String
    public var name: String
    public var symbol: String
    public var color: String
    public var emoji: String?
    public init(id: String = UUID().uuidString, name: String, symbol: String = "folder", color: String = "blue", emoji: String? = nil) {
        self.id = id; self.name = name; self.symbol = symbol; self.color = color; self.emoji = Self.cleanEmoji(emoji)
    }
    /// One of `colors`, or any "#RRGGBB".
    public static func isColor(_ value: String) -> Bool { colors.contains(value) || rgb(value) != nil }
    /// The shape of an SF Symbol name; an unknown one draws nothing.
    public static func isSymbol(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 80 && value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "." }
    }
    public static func rgb(_ value: String) -> UInt32? {
        guard value.count == 7, value.hasPrefix("#"), value.dropFirst().allSatisfy(\.isHexDigit) else { return nil }
        return UInt32(value.dropFirst(), radix: 16)
    }
    public static func cleanEmoji(_ value: String?) -> String? {
        guard let value, value.count == 1, value.unicodeScalars.count <= 32,
              value.unicodeScalars.contains(where: { $0.properties.isEmoji && ($0.value > 127 || value.unicodeScalars.contains("\u{20E3}")) }),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0.value != 0x200D }) else { return nil }
        return value
    }
}

/// A Mac profile as a phone sees it. Group start folders and commands never leave the Mac.
public struct ProfileInfo: Codable, Identifiable, Equatable {
    public var id: String
    public var name: String
    public var groups: [SessionGroup]
    public init(id: String, name: String, groups: [SessionGroup] = []) { self.id = id; self.name = name; self.groups = groups }
}

public enum SessionMetadata {
    public static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let scalars = value.unicodeScalars.prefix(2048).filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
                && !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)
                && $0.value != 0x200E && $0.value != 0x200F && $0.value != 0x061C
        }
        let text = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(text.prefix(120))
        return bounded.isEmpty ? nil : bounded
    }
}

public enum SessionNeighbor {
    /// What to select once `removed` leaves the sidebar `order`: the next terminal in the
    /// direction the user last moved, or the one on the other side at either end.
    public static func pick(after removed: String, in order: [String], forward: Bool) -> String? {
        guard let index = order.firstIndex(of: removed) else { return nil }
        let below = order.indices.contains(index + 1) ? order[index + 1] : nil
        let above = order.indices.contains(index - 1) ? order[index - 1] : nil
        return forward ? below ?? above : above ?? below
    }
}
