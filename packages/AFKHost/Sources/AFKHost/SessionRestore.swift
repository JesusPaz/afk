#if os(macOS)
import Foundation
import Darwin

/// The terminals to reopen at launch: order, ids and last folders, plus the organization.
/// Synced to disk because a power cut can lose preferences not yet flushed. Never output or input.
struct RestoreState: Codable {
    struct Session: Codable, Equatable {
        var id: String
        var directory: String?
        /// The Claude Code conversation in front when AFK last saved, resumed on reopen.
        var claude: ClaudeSession?
    }
    var version = 1
    var organization: HostController.Organization
    var sessions: [Session]

    /// Nil for a missing, partial or unknown file: the caller falls back to preferences.
    @MainActor static func load(from url: URL) -> RestoreState? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size <= 1024 * 1024,
              let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(Self.self, from: data),
              state.version == 1, state.organization.version == 1, state.sessions.count <= HostController.sessionLimitRange.upperBound else { return nil }
        return state
    }
    /// Replaces the file atomically with owner-only permissions, flushed past the drive cache.
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Never follow a link put in place of AFK's own folder.
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw POSIXError(.ENOTDIR) }
        guard chmod(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var template = Array((directory.appendingPathComponent("." + url.lastPathComponent + ".XXXXXX").path).utf8CString)
        let fd = mkstemp(&template)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let temporary = String(cString: template)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var written = fchmod(fd, 0o600) == 0
        data.withUnsafeBytes { bytes in
            var offset = 0
            while written && offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if count > 0 { offset += count } else if count < 0 && errno == EINTR { continue } else { written = false }
            }
        }
        // fsync alone can leave the data in the drive's cache when the power goes.
        if written { written = fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 }
        close(fd)
        guard written, rename(temporary, url.path) == 0 else {
            unlink(temporary); throw POSIXError(.EIO)
        }
        let directoryFD = open(directory.path, O_RDONLY | O_CLOEXEC)
        if directoryFD >= 0 { _ = fsync(directoryFD); close(directoryFD) }
    }
    /// The organization changed last. On a tie the file wins: it was written after preferences.
    /// An older AFK rewrites preferences without a time, so its changes count as newer.
    static func newer(file: HostController.Organization?, preferences: HostController.Organization?) -> HostController.Organization? {
        guard let file, file.version == 1 else { return preferences }
        guard let preferences else { return file }
        return (preferences.saved ?? .distantFuture) > (file.saved ?? .distantPast) ? preferences : file
    }
    /// The folder the shell was last in, else its group's folder, else nil for home.
    /// A group with a start command always starts in its own folder, so the command never runs somewhere else.
    static func directory(saved: String?, groupFolder: String?, hasCommand: Bool = false,
                          exists: (String) -> Bool = { var folder: ObjCBool = false
                              return FileManager.default.fileExists(atPath: $0, isDirectory: &folder) && folder.boolValue }) -> String? {
        [hasCommand ? nil : saved, groupFolder.map { ($0 as NSString).expandingTildeInPath }].compactMap { $0 }.first(where: exists)
    }
}
#endif
