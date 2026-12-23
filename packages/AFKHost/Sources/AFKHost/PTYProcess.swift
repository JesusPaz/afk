#if os(macOS)
import Foundation
import Darwin
import SwiftTerm

/// Nonblocking PTY I/O, serialized with the host's input authority on the main queue.
@MainActor
final class PTYProcess {
    var onData: ((Data) -> Void)?
    var onExit: ((Int32) -> Void)?
    private var fd: Int32 = -1
    private var pid: pid_t = -1
    private var reader: DispatchSourceRead?
    private var writer: DispatchSourceWrite?
    private var monitor: DispatchSourceProcess?
    private var pending = Data()
    private var closingGroups: Set<pid_t> = []
    private var exitStatus: Int32?
    private var closePoll: Task<Void, Never>?

    func start(shell: String, environment: [String], directory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        guard let child = PseudoTerminalHelpers.fork(andExec: shell, args: [shell, "-l"], env: environment,
            currentDirectory: directory, desiredWindowSize: &size) else { return false }
        fd = child.masterFd; pid = child.pid
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        readSource.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.readAvailable() } }
        let ownedFD = fd
        readSource.setCancelHandler { Darwin.close(ownedFD) }
        reader = readSource; readSource.activate()
        let exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        exitSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.readAvailable()
                var status: Int32 = 0
                _ = waitpid(self.pid, &status, 0)
                self.pid = -1; self.exitStatus = status
                self.monitor?.cancel(); self.monitor = nil
                self.finishExitIfReady()
            }
        }
        monitor = exitSource; exitSource.activate()
        return true
    }
    func resize(columns: Int, rows: Int) -> Bool {
        guard fd >= 0 else { return false }
        var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(columns), ws_xpixel: 0, ws_ypixel: 0)
        return ioctl(fd, TIOCSWINSZ, &size) == 0
    }
    func send(_ data: Data) -> Bool {
        guard fd >= 0 else { return false }
        guard pending.count + data.count <= 64 * 1024 else { terminate(); return false }
        pending.append(data); flush()
        return fd >= 0
    }
    func canAccept(_ count: Int) -> Bool { fd >= 0 && count <= 64 * 1024 - pending.count }
    /// The process group in the foreground of the terminal when it is not the shell's own, such as a running `claude`.
    var foregroundJob: pid_t? {
        guard fd >= 0, pid > 0 else { return nil }
        let group = tcgetpgrp(fd)
        return group > 0 && group != getpgid(pid) ? group : nil
    }
    /// The name of the command in front, such as `npm`.
    var foregroundName: String? {
        guard let job = foregroundJob else { return nil }
        var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        return proc_name(job, &name, UInt32(name.count)) > 0 ? String(cString: name) : nil
    }
    /// The shell's working directory, read from the kernel; shells need not announce it.
    var currentDirectory: String? {
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return path.hasPrefix("/") ? path : nil
    }
    private func flush() {
        guard fd >= 0 else { return }
        while !pending.isEmpty {
            let written = pending.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            if written > 0 { pending.removeFirst(written); continue }
            if written < 0 && errno == EINTR { continue }
            if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if writer == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .main)
                    source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.flush() } }
                    writer = source; source.activate()
                }
                return
            }
            terminate(); return
        }
        writer?.cancel(); writer = nil
    }
    private func readAvailable() {
        guard fd >= 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 16 * 1024)
        // Bound each turn so high-throughput output cannot starve control messages.
        for _ in 0..<4 {
            let count = Darwin.read(fd, &bytes, bytes.count)
            if count > 0 { onData?(Data(bytes.prefix(count))); continue }
            if count < 0 && errno == EINTR { continue }
            if count == 0 || (count < 0 && errno == EIO) { closeIO() }
            return
        }
    }
    func terminate(force: Bool = false) {
        // Interactive jobs have their own foreground process group; signaling just the
        // shell PID leaves a running tool behind. Never signal AFK's own group.
        if fd >= 0 {
            let foreground = tcgetpgrp(fd)
            if foreground > 0 && foreground != getpgrp() { closingGroups.insert(foreground) }
        }
        if pid > 0 {
            let group = getpgid(pid)
            if group > 0 && group != getpgrp() { closingGroups.insert(group) }
        }
        let signal = force ? SIGKILL : SIGHUP
        for group in closingGroups { _ = kill(-group, signal) }
        if pid > 0 { _ = kill(pid, signal) }
        pending.removeAll(); writer?.cancel(); writer = nil
        finishExitIfReady()
    }
    private func finishExitIfReady() {
        guard let status = exitStatus else { return }
        closingGroups = closingGroups.filter { kill(-$0, 0) == 0 || errno == EPERM }
        guard closingGroups.isEmpty else {
            guard closePoll == nil else { return }
            closePoll = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                self?.closePoll = nil; self?.finishExitIfReady()
            }
            return
        }
        exitStatus = nil; closePoll?.cancel(); closePoll = nil
        readAvailable(); closeIO(); onExit?(status)
    }
    private func closeIO() {
        reader?.cancel(); reader = nil; writer?.cancel(); writer = nil
        pending.removeAll()
        fd = -1
        if pid < 0 { monitor?.cancel(); monitor = nil }
    }
}
#endif
