import Foundation
import os

/// Shared by SwiftUI, AppKit and model errors. Each device resolves its own language.
public enum L10n {
    public static func language(for preferences: [String]) -> String {
        Bundle.preferredLocalizations(from: ["en", "es"], forPreferences: preferences).first ?? "en"
    }
    /// Translations added without building AFK, by the same keys as the packaged catalogs.
    public static var added: [String: String] {
        get { addedTable.withLock { $0 } }
        set { addedTable.withLock { $0 = newValue } }
    }
    private static let addedTable = OSAllocatedUnfairLock(initialState: [String: String]())
    /// Reads `<language>.json` for the person's first language, with or without its region.
    public static func loadAdded(from folder: URL, preferences: [String] = Locale.preferredLanguages) {
        guard let first = preferences.first else { return }
        for name in [first, String(first.prefix { $0 != "-" })] {
            let file = folder.appendingPathComponent(name + ".json")
            guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size <= 512 * 1024,
                  let data = try? Data(contentsOf: file), let table = try? JSONDecoder().decode([String: String].self, from: data) else { continue }
            // A translation with different placeholders would crash or garble formatted text.
            added = table.filter { key, value in 
                let expected = placeholders(text(key, language: "en"))
                // Text without placeholders is never formatted, so a plain % is safe there.
                return !value.isEmpty && (expected.isEmpty || placeholders(value) == expected)
            }
            return
        }
        added = [:]
    }
    static func placeholders(_ text: String) -> [String] {
        let pattern = try! NSRegularExpression(pattern: #"%%|%(\d+\$)?[-+ #0']*(\*|\d+)?(\.(\*|\d+)?)?(hh|h|ll|l|q|L|z|t|j)?[@a-zA-Z]"#)
        return pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .map { (text as NSString).substring(with: $0.range) }.filter { $0 != "%%" }
    }
    /// Every English string, for whoever translates AFK.
    public static var english: [String: String] {
        guard let path = Bundle.module.path(forResource: "en", ofType: "lproj") else { return [:] }
        return (NSDictionary(contentsOfFile: path + "/Localizable.strings") as? [String: String]) ?? [:]
    }
    public static func text(_ key: String) -> String { added[key] ?? text(key, language: language(for: Locale.preferredLanguages)) }
    public static func text(_ key: String, language: String) -> String {
        let supported = self.language(for: [language])
        guard let path = Bundle.module.path(forResource: supported, ofType: "lproj"), let bundle = Bundle(path: path) else { return key }
        return bundle.localizedString(forKey: key, value: nil, table: nil)
    }
    public static func serverError(_ code: String) -> String {
        let key = "server." + code
        let translated = text(key)
        return translated == key ? text("No se pudo conectar al servidor.") : translated
    }
    public static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }
}
