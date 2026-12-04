import Foundation

/// A local recording, separate from the bounded network replay. Records preserve ANSI and geometry.
public final class TerminalHistory {
    public struct Entry: Codable, Identifiable {
        public let id: String
        public let name: String
        public let created: Date
        public let directory: URL
        public var sessionID: String?
        public var context: String?
        public var group: SessionGroup?
    }
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AFK/Session History", isDirectory: true)
    }
    public private(set) var entry: Entry
    private let writer: FileHandle
    private let encoder = JSONEncoder()
    public init(root: URL, name: String) throws {
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        entry = Entry(id: directory.lastPathComponent, name: name, created: Date(), directory: directory)
        let metadata = directory.appendingPathComponent("session.json")
        try JSONEncoder().encode(entry).write(to: metadata, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata.path)
        let output = directory.appendingPathComponent("output.afk")
        guard FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        writer = try FileHandle(forWritingTo: output)
    }
    deinit { try? writer.close() }
    public func append(_ event: TerminalEvent) throws {
        guard event.isValid else { throw CocoaError(.fileWriteInvalidFileName) }
        // Bound individual records without limiting the length of the recording.
        if let data = event.data, data.count > 4 * 1024 {
            for start in stride(from: 0, to: data.count, by: 4 * 1024) {
                try append(TerminalEvent(data: data.subdata(in: start..<min(start + 4 * 1024, data.count))))
            }
            return
        }
        let data = try encoder.encode(event)
        var length = UInt32(data.count).bigEndian
        var record = withUnsafeBytes(of: &length) { Data($0) }
        record.append(data)
        try writer.write(contentsOf: record)
        unsynced = true
    }
    public func updateMetadata(name: String, context: String?, group: SessionGroup?, sessionID: String) throws {
        let name = SessionMetadata.clean(name) ?? entry.name
        let context = SessionMetadata.clean(context)
        guard name != entry.name || context != entry.context || group != entry.group || sessionID != entry.sessionID else { return }
        let updated = Entry(id: entry.id, name: name, created: entry.created, directory: entry.directory,
                            sessionID: sessionID, context: context, group: group)
        let path = entry.directory.appendingPathComponent("session.json")
        try encoder.encode(updated).write(to: path, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        entry = updated
    }
    public func synchronize() throws { try writer.synchronize() }
    private var unsynced = false
    private static let flushes = DispatchQueue(label: "afk.history-flush", qos: .utility)
    /// Flushes new output to disk off the caller's thread, so a power cut loses only what came since.
    public func synchronizeInBackground() {
        guard unsynced else { return }
        unsynced = false
        let writer = writer
        Self.flushes.async { try? writer.synchronize() }
    }
    public static func entries(root: URL) throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .compactMap { directory in
                guard let data = try? Data(contentsOf: directory.appendingPathComponent("session.json")),
                      let saved = try? JSONDecoder().decode(Entry.self, from: data) else { return nil }
                return Entry(id: directory.lastPathComponent, name: saved.name, created: saved.created, directory: directory,
                             sessionID: saved.sessionID, context: saved.context, group: saved.group)
            }.sorted { $0.created > $1.created }
    }
    public static func delete(_ entry: Entry) throws { try FileManager.default.removeItem(at: entry.directory) }

    public final class Reader {
        private let file: FileHandle
        public private(set) var length: UInt64
        public private(set) var offset: UInt64 = 0
        public convenience init(_ entry: Entry) throws { try self.init(entry.directory) }
        /// Opens the recording in a directory listed by `entries(root:)`.
        public init(_ directory: URL) throws {
            file = try FileHandle(forReadingFrom: directory.appendingPathComponent("output.afk"))
            length = try file.seekToEnd(); try file.seek(toOffset: 0)
        }
        deinit { try? file.close() }
        func refreshLength() throws {
            length = try file.seekToEnd()
            try file.seek(toOffset: offset)
        }
        /// Reads a bounded batch, ending only on a complete event boundary.
        public func next(maxBytes: Int = 64 * 1024) throws -> [TerminalEvent] {
            var events: [TerminalEvent] = [], bytes = 0
            while offset < length && bytes < max(1, maxBytes) {
                guard let header = try file.read(upToCount: 4), header.count == 4 else { throw CocoaError(.fileReadCorruptFile) }
                let count = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                guard count > 0, count <= 128 * 1024, offset + 4 + UInt64(count) <= length,
                      let data = try file.read(upToCount: Int(count)), data.count == Int(count) else { throw CocoaError(.fileReadCorruptFile) }
                let event = try JSONDecoder().decode(TerminalEvent.self, from: data)
                guard event.isValid else { throw CocoaError(.fileReadCorruptFile) }
                events.append(event); offset += 4 + UInt64(count); bytes += Int(count)
            }
            return events
        }
        /// Moves to a record boundary within the last `bytes` of the recording without walking the
        /// records before it, and returns the geometry in effect there, if it is found within 4 MiB.
        /// Base64 data never contains `{`, so `{"` only ever starts a record.
        public func seekTail(_ bytes: UInt64) throws -> TerminalSize? {
            guard length > bytes else { return nil }
            let start = length - bytes
            try file.seek(toOffset: start)
            let window = try file.read(upToCount: Int(bytes)) ?? Data()
            guard let begin = Self.firstRecord(in: window) else { throw CocoaError(.fileReadCorruptFile) }
            offset = start + UInt64(begin)
            var size: TerminalSize?
            var end = offset, scanned: UInt64 = 0
            while size == nil, end > 0, scanned < 4 * 1024 * 1024 {
                let from = end > 256 * 1024 ? end - 256 * 1024 : 0
                try file.seek(toOffset: from)
                let chunk = try file.read(upToCount: Int(end - from)) ?? Data()
                size = Self.lastSize(in: chunk)
                // Overlap by a whole size record so one split across chunks is still found.
                scanned += end - from; end = from == 0 ? 0 : from + 64
                if from == 0 { break }
            }
            try file.seek(toOffset: offset)
            return size
        }
        private static func header(_ data: Data, _ at: Int) -> Int {
            data[data.startIndex + at..<data.startIndex + at + 4].reduce(0) { ($0 << 8) | Int($1) }
        }
        /// The first offset from which whole records chain to the end of `window`, or to a torn last record.
        static func firstRecord(in window: Data) -> Int? {
            let bytes = [UInt8](window)
            var candidate = 4
            while candidate + 1 < bytes.count {
                defer { candidate += 1 }
                guard bytes[candidate] == 0x7B, bytes[candidate + 1] == 0x22 else { continue }
                var position = candidate - 4, hops = 0, clean = true
                while position + 4 <= bytes.count {
                    let count = header(window, position)
                    let valid = count > 0 && count <= 128 * 1024
                    if valid && position + 4 + count > bytes.count { break }
                    guard valid, bytes[position + 4] == 0x7B else { clean = false; break }
                    position += 4 + count; hops += 1
                }
                // A tail torn by a power cut can end in a partial record or zeros.
                if hops >= (clean ? 1 : 2) { return candidate - 4 }
            }
            return nil
        }
        static func lastSize(in chunk: Data) -> TerminalSize? {
            let marker = Data("{\"size\":".utf8)
            var upper = chunk.endIndex
            while let found = chunk.range(of: marker, options: .backwards, in: chunk.startIndex..<upper) {
                upper = found.lowerBound
                let at = found.lowerBound - chunk.startIndex
                guard at >= 4 else { continue }
                let count = header(chunk, at - 4)
                guard count <= 64, at + count <= chunk.count,
                      let event = try? JSONDecoder().decode(TerminalEvent.self, from: chunk[found.lowerBound..<found.lowerBound + count]),
                      event.isValid, let size = event.size else { continue }
                return size
            }
            return nil
        }
    }
}
