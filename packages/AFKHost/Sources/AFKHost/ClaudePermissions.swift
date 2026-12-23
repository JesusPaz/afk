#if os(macOS)
import Foundation
import AFKCore

/// Lets Claude Code organize AFK without asking each time, through the person's own Claude Code settings.
/// Edits the text in place, so the rest of the file keeps its order and layout, and only when the result
/// means exactly the old settings with these rules added or removed.
enum ClaudePermissions {
    /// `afk run`, which can carry commands, is left out on purpose.
    static let rules = ["Skill(afk)", "Bash(afk state)", "Bash(afk help)", "Bash(afk change *)"] + asking
    /// Reaching the person and reading what they answered.
    static let asking = ["Bash(afk ask *)", "Bash(afk notify *)", "Bash(afk answer *)", "Bash(afk cancel *)"]
    /// For the Claude Code that AFK opens by itself, which nobody may be watching.
    static var askingOptions: String {
        " --allowedTools " + ScheduledAgent.quoted(asking.joined(separator: ",")) + " --append-system-prompt "
    }
    static let askingGuide = """
        When you need the user's decision or approval, do not wait with a question in the terminal: run afk ask as a background command, \
        for example afk ask '{"title":"Merge PR #42?","detail":"One sentence of context","key":"pr-42"}', and act on what it prints when it ends. \
        Add "options":[...] for a choice, "multiple":true for several, "ok":true to confirm. Only a yes is a yes. \
        One short question per real decision; use afk notify only for news worth interrupting for, never for routine results. afk help explains more.
        """

    static func granted(in file: URL) -> Bool {
        guard let text = try? String(contentsOf: file, encoding: .utf8), let settings = object(text), let allow = with(settings, { $0 })?.allow else { return false }
        return rules.allSatisfy(allow.contains)
    }
    static func set(_ on: Bool, in file: URL) -> Bool {
        // Dotfiles are often links; writing atomically over one would replace it.
        let file = file.resolvingSymlinksInPath(), manager = FileManager.default
        guard manager.fileExists(atPath: file.path) else {
            return on ? manager.createFile(atPath: file.path, contents: adding(to: "{}").map { Data(($0 + "\n").utf8) }, attributes: [.posixPermissions: 0o600]) : true
        }
        guard let text = try? String(contentsOf: file, encoding: .utf8), let changed = on ? adding(to: text) : removing(from: text) else { return false }
        guard changed != text else { return true }
        let mode = (try? manager.attributesOfItem(atPath: file.path))?[.posixPermissions]
        guard (try? Data(changed.utf8).write(to: file, options: .atomic)) != nil else { return false }
        if let mode { try? manager.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path) }
        return true
    }
    private static func object(_ text: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] }
    /// The settings with another allow list. Nil when they are not laid out as Claude Code documents.
    private static func with(_ settings: [String: Any], _ change: ([String]) -> [String]) -> (settings: NSDictionary, allow: [String], permissions: [String: Any])? {
        guard let permissions = (settings["permissions"] ?? [String: Any]()) as? [String: Any], let allow = (permissions["allow"] ?? [String]()) as? [String] else { return nil }
        var result = settings, inner = permissions
        inner["allow"] = change(allow); result["permissions"] = inner
        return (result as NSDictionary, allow, permissions)
    }
    static func adding(to text: String) -> String? {
        guard let settings = object(text), let wanted = with(settings, { allow in rules.filter { !allow.contains($0) } + allow }) else { return nil }
        let missing = rules.filter { !wanted.allow.contains($0) }.map { "\"\($0)\"" }.joined(separator: ", ")
        guard !missing.isEmpty else { return text }
        let places = [
            (#""permissions"\s*:\s*\{(?:[^{}"]|"(?:[^"\\]|\\.)*")*?"allow"\s*:\s*\["#, missing + (wanted.allow.isEmpty ? "" : ", ")),
            (#""permissions"\s*:\s*\{"#, "\"allow\": [\(missing)]" + (wanted.permissions.isEmpty ? "" : ", ")),
            (#"^\s*\{"#, "\"permissions\": {\"allow\": [\(missing)]}" + (settings.isEmpty ? "" : ", "))
        ]
        for (pattern, added) in places {
            guard let place = text.range(of: pattern, options: .regularExpression) else { continue }
            let changed = text.replacingCharacters(in: place.upperBound..<place.upperBound, with: added)
            if let result = object(changed), wanted.settings.isEqual(to: result) { return changed }
        }
        return nil
    }
    static func removing(from text: String) -> String? {
        guard let settings = object(text), let wanted = with(settings, { $0.filter { !rules.contains($0) } }) else { return nil }
        guard wanted.allow.contains(where: rules.contains) else { return text }
        var changed = text
        for rule in rules {
            let quoted = NSRegularExpression.escapedPattern(for: "\"\(rule)\"")
            for pattern in [quoted + #"\s*,\s*"#, #"\s*,\s*"# + quoted, quoted] {
                if let place = changed.range(of: pattern, options: .regularExpression) { changed.removeSubrange(place); break }
            }
        }
        return object(changed).map { wanted.settings.isEqual(to: $0) } == true ? changed : nil
    }
}
#endif
