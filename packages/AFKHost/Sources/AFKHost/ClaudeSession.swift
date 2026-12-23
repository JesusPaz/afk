#if os(macOS)
import Foundation
import AFKCore

/// A Claude Code conversation running in a terminal, found through the file Claude Code keeps for
/// each live process (`~/.claude/sessions/<pid>.json`). That file is Claude Code's own and may change:
/// anything unreadable means no conversation, and the terminal reopens as before.
public struct ClaudeSession: Codable, Equatable {
    public var id: String
    public var directory: String
    /// The Claude Code folder of the account it belongs to, unless it is the usual one.
    public var account: String? = nil

    /// The conversation of the Claude Code process `pid`, if it is one.
    static func running(pid: pid_t) -> ClaudeSession? {
        roots.lazy.compactMap { root in
            var found = read(pid: pid, root: root)
            let folder = root.deletingLastPathComponent().path
            if folder != usualFolder.path { found?.account = folder }
            return found?.valid
        }.first
    }
    private static var usualFolder: URL {
        ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
    }

    /// People with several accounts keep one Claude Code folder per account, such as `~/.claude-work`.
    static var roots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let standard = home.appendingPathComponent(".claude")
        var folders = [usualFolder]
        if standard.path != usualFolder.path { folders.append(standard) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        folders += names.filter { $0.hasPrefix(".claude-") }.sorted().prefix(16).map(home.appendingPathComponent)
        return folders.map { $0.appendingPathComponent("sessions") }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func read(pid: pid_t, root: URL) -> ClaudeSession? {
        guard let object = file(pid: pid, root: root), let id = object["sessionId"] as? String,
              let directory = object["cwd"] as? String else { return nil }
        return ClaudeSession(id: id, directory: directory).valid
    }
    /// Whether the Claude Code process `pid` is still working on a reply.
    static func isBusy(pid: pid_t) -> Bool { roots.contains { isBusy(pid: pid, root: $0) } }
    static func isBusy(pid: pid_t, root: URL) -> Bool { file(pid: pid, root: root)?["status"] as? String == "busy" }

    /// Whether any live Claude Code process on this Mac, in AFK or not, is working on a reply.
    public static func anyBusy() -> Bool { roots.contains(where: anyBusy) }
    static func anyBusy(root: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.prefix(256).contains { name in
            guard name.hasSuffix(".json"), let pid = pid_t(name.dropLast(5)), pid > 0, kill(pid, 0) == 0 || errno == EPERM else { return false }
            return isBusy(pid: pid, root: root)
        }
    }

    private static func file(pid: pid_t, root: URL) -> [String: Any]? {
        let file = root.appendingPathComponent("\(pid).json")
        guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size <= 64 * 1024,
              let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["pid"] as? Int).map({ $0 == Int(pid) }) ?? true else { return nil }
        return object
    }

    /// Only values that are safe to type into a shell: a UUID and an absolute path.
    var valid: ClaudeSession? {
        guard UUID(uuidString: id) != nil, directory.hasPrefix("/"), !directory.contains(where: \.isNewline) else { return nil }
        if let account, !account.hasPrefix("/") || account.contains(where: \.isNewline) { return nil }
        return ClaudeSession(id: id.lowercased(), directory: directory, account: account)
    }

    /// Typed into the reopened shell, in the conversation's own folder.
    var resumeCommand: String {
        guard let account else { return "claude --resume " + id }
        return "CLAUDE_CONFIG_DIR=\(ScheduledAgent.quoted(account)) claude --resume \(id)"
    }
}
#endif
