#if os(macOS)
import Foundation
import SwiftTerm
import AFKCore

/// Consecutive characters that look the same in a terminal's thumbnail.
public struct PreviewRun: Equatable {
    public enum Color: Equatable { case ansi(UInt8), rgb(UInt8, UInt8, UInt8) }
    public var text: String
    public let color: Color?
    public let bold: Bool, dim: Bool
}

/// The Mac parses the original stream once. Phones receive rendered state, never an arbitrary ANSI suffix.
@MainActor
final class TerminalScreen: @preconcurrency TerminalDelegate {
    private final class SilentDelegate: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }
    private(set) var terminal: Terminal!
    let archive: TerminalRowStore?
    private var boundary = 0
    private var promotedRows = 0
    private var cursorVisible = true
    private(set) var error: Error?
    private var capturedResponse: Data?
    var response: ((Data) -> Void)?
    var titleChanged: ((String) -> Void)?
    var directoryChanged: ((String?) -> Void)?
    func setTerminalTitle(source: Terminal, title: String) { titleChanged?(title) }
    func hostCurrentDirectoryUpdated(source: Terminal) { directoryChanged?(source.hostCurrentDirectory) }

    init(directory: URL) {
        do { archive = try TerminalRowStore(directory: directory) }
        catch { archive = nil; self.error = error }
        terminal = Terminal(delegate: self, options: TerminalOptions(cols: 80, rows: 24, scrollback: 1000))
    }
    func append(_ data: Data) { terminal.feed(buffer: Array(data)[...]) }
    func resize(_ size: TerminalSize) {
        let sameColumns = terminal.cols == size.columns
        if !sameColumns && !terminal.isCurrentBufferAlternate { archiveReflow(size); promotedRows = 0 }
        let previous = terminal.buffer.totalLinesTrimmed + terminal.buffer.yDisp
        terminal.resize(cols: size.columns, rows: size.rows)
        let current = terminal.buffer.totalLinesTrimmed + terminal.buffer.yDisp
        if sameColumns && !terminal.isCurrentBufferAlternate {
            if current < previous { promotedRows += previous - current }
            else { scrolled(source: terminal, yDisp: terminal.buffer.yDisp) }
        }
        boundary = current
    }
    /// Reflow only the bounded visible screen to find newly hidden text. Reflowing the
    /// entire scrollback would archive old rows again and make resize cost grow with history.
    private func archiveReflow(_ size: TerminalSize) {
        guard error == nil else { return }
        let delegate = SilentDelegate()
        let copy = Terminal(delegate: delegate, options: TerminalOptions(cols: terminal.cols, rows: terminal.rows,
            scrollback: terminal.cols * terminal.rows))
        var bytes = ""
        for row in 0..<terminal.rows {
            if let line = terminal.getLine(row: row) { bytes += Self.render(line, source: terminal, trim: true).ansi }
            if row + 1 < terminal.rows && terminal.getLine(row: row + 1)?.isWrapped != true { bytes += "\r\n" }
        }
        let cursor = terminal.getCursorLocation()
        bytes += "\u{1b}[\(cursor.y + 1);\(min(terminal.cols - 1, cursor.x) + 1)H"
        copy.feed(buffer: Array(bytes.utf8)[...])
        copy.resize(cols: size.columns, rows: size.rows)
        do {
            for row in 0..<copy.buffer.yDisp {
                if let line = copy.getScrollInvariantLine(row: row) { try archive?.append(Self.render(line, source: copy)) }
            }
        } catch { self.error = error }
    }
    func scrolled(source: Terminal, yDisp: Int) {
        guard !source.isCurrentBufferAlternate else { return }
        let end = source.buffer.totalLinesTrimmed + yDisp
        if end < boundary { boundary = 0; promotedRows = 0 }
        while boundary < end {
            if promotedRows > 0 { promotedRows -= 1; boundary += 1; continue }
            if let line = source.getScrollInvariantLine(row: boundary), error == nil {
                do { try archive?.append(Self.render(line, source: source)) } catch { self.error = error }
            }
            boundary += 1
        }
    }
    func bufferActivated(source: Terminal) {
        if !source.isCurrentBufferAlternate { boundary = source.buffer.totalLinesTrimmed + source.buffer.yDisp }
    }
    func showCursor(source: Terminal) { cursorVisible = true }
    func hideCursor(source: Terminal) { cursorVisible = false }
    func send(source: Terminal, data: ArraySlice<UInt8>) {
        if capturedResponse != nil { capturedResponse?.append(contentsOf: data) }
        else { response?(Data(data)) }
    }
    private func scrollEvent(button: Int) -> Data? {
        guard terminal.isCurrentBufferAlternate, terminal.mouseMode != .off else { return nil }
        capturedResponse = Data()
        defer { capturedResponse = nil }
        let flags = terminal.encodeButton(button: button, release: false, shift: false, meta: false, control: false)
        terminal.sendEvent(buttonFlags: flags, x: terminal.cols / 2, y: terminal.rows / 2)
        return capturedResponse
    }
    func snapshot(sequence: UInt64) -> TerminalViewport {
        let cursor = terminal.getCursorLocation()
        var viewport = TerminalViewport(size: TerminalSize(columns: terminal.cols, rows: terminal.rows),
            rows: (0..<terminal.rows).map { row in
                terminal.getLine(row: row).map { Self.render($0, source: terminal, columns: terminal.cols) } ?? TerminalRow(ansi: "", columns: terminal.cols)
            }, cursorX: min(terminal.cols - 1, cursor.x), cursorY: min(terminal.rows - 1, cursor.y), cursorVisible: cursorVisible,
            applicationCursor: terminal.applicationCursor, bracketedPaste: terminal.bracketedPasteMode,
            keyboardFlags: UInt32(terminal.keyboardEnhancementFlags.rawValue), historyCount: error == nil ? archive?.count ?? 0 : 0, sequence: sequence)
        viewport.historyUnavailable = error != nil
        viewport.scrollUp = scrollEvent(button: 4)
        viewport.scrollDown = scrollEvent(button: 5)
        return viewport
    }
    /// The last rows with text, as colored runs small enough to draw many terminals at once.
    func preview(rows limit: Int) -> [[PreviewRun]] {
        func color(_ value: Attribute.Color) -> PreviewRun.Color? {
            switch value {
            case .ansi256(let code): return .ansi(code)
            case .trueColor(let r, let g, let b): return .rgb(r, g, b)
            default: return nil
            }
        }
        var shown: [[PreviewRun]] = [], row = terminal.rows - 1
        while row >= 0 && shown.count < limit {
            defer { row -= 1 }
            guard let line = terminal.getLine(row: row) else { continue }
            let count = min(line.getTrimmedLength(), terminal.cols)
            if count == 0 && (shown.isEmpty || shown.last?.isEmpty == true) { continue }
            var runs: [PreviewRun] = [], previous: Attribute?
            for column in 0..<count {
                let cell = line[column]
                guard cell.width != 0 else { continue }
                let character = terminal.getCharacter(for: cell)
                let style = cell.attribute.style
                let text = style.contains(.invisible) || character.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) } ? " " : String(character)
                if previous == cell.attribute, !runs.isEmpty { runs[runs.count - 1].text += text; continue }
                previous = cell.attribute
                let inverse = style.contains(.inverse)
                runs.append(PreviewRun(text: text, color: color(inverse ? cell.attribute.bg : cell.attribute.fg),
                                       bold: style.contains(.bold), dim: style.contains(.dim)))
            }
            shown.append(runs)
        }
        return shown.reversed()
    }
    /// The end of an earlier recording as plain rendered rows, so a new shell can show it without
    /// inheriting the old screen mode, cursor or an escape sequence cut in half. Reads at most
    /// `maxBytes` of the recording and returns at most `maxLines` rows. Safe off the main actor.
    nonisolated static func previousOutput(_ recording: URL, maxBytes: UInt64 = 256 * 1024, maxLines: Int = 200) -> String? {
        let reader: TerminalHistory.Reader, size: TerminalSize
        do { reader = try TerminalHistory.Reader(recording); size = try reader.seekTail(maxBytes) ?? .initial } catch { return nil }
        let delegate = SilentDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: size.columns, rows: size.rows, scrollback: maxLines))
        // One record at a time: a tail torn by a power cut costs only its last record.
        while let events = try? reader.next(maxBytes: 1), !events.isEmpty {
            for event in events {
                if let data = event.data { terminal.feed(buffer: Array(data)[...]) }
                if let size = event.size { terminal.resize(cols: size.columns, rows: size.rows) }
            }
        }
        var lines: [(text: String, blank: Bool)] = []
        let buffer = terminal.buffer
        for row in buffer.totalLinesTrimmed..<(buffer.totalLinesTrimmed + buffer.yDisp + terminal.rows) {
            guard let line = terminal.getScrollInvariantLine(row: row) else { continue }
            let text = render(line, source: terminal, trim: true).ansi, blank = line.getTrimmedLength() == 0
            if line.isWrapped, let last = lines.popLast() { lines.append((last.text + text, last.blank && blank)) }
            else { lines.append((text, blank)) }
        }
        while lines.last?.blank == true { lines.removeLast() }
        // Colors can make a row long; stay well inside the network replay limit.
        var shown: [String] = [], bytes = 0
        for line in lines.suffix(maxLines).reversed() {
            bytes += line.text.utf8.count + 2
            guard bytes <= 64 * 1024 else { break }
            shown.append(line.text)
        }
        guard !shown.isEmpty else { return nil }
        return "\u{1b}[0m" + shown.reversed().joined(separator: "\r\n") + "\r\n"
    }
    nonisolated private static func render(_ line: BufferLine, source: Terminal, trim: Bool = false, columns: Int? = nil) -> TerminalRow {
        var text = "", previous: Attribute?
        // Alternate-screen lines can retain their old width after narrowing the terminal.
        let count = min(columns ?? line.count, trim ? line.getTrimmedLength() : line.count)
        for column in 0..<count {
            let cell = line[column]
            guard cell.width != 0 else { continue }
            if previous != cell.attribute { text += sgr(cell.attribute); previous = cell.attribute }
            let character = source.getCharacter(for: cell)
            text += character.unicodeScalars.contains(where: { $0.value < 32 || (127...159).contains($0.value) }) ? " " : String(character)
        }
        return TerminalRow(ansi: text + "\u{1b}[0m", columns: columns ?? line.count)
    }
    nonisolated private static func sgr(_ attribute: Attribute) -> String {
        var codes = ["0"]
        for (flag, code) in [(CharacterStyle.bold, "1"), (.dim, "2"), (.italic, "3"), (.underline, "4"),
                             (.blink, "5"), (.inverse, "7"), (.invisible, "8"), (.crossedOut, "9")] {
            if attribute.style.contains(flag) { codes.append(code) }
        }
        func color(_ color: Attribute.Color, foreground: Bool) -> String {
            let prefix = foreground ? "38" : "48"
            switch color {
            case .ansi256(let code): return "\(prefix);5;\(code)"
            case .trueColor(let r, let g, let b): return "\(prefix);2;\(r);\(g);\(b)"
            case .defaultColor: return foreground ? "39" : "49"
            case .defaultInvertedColor: return foreground ? "39" : "49"
            }
        }
        codes.append(color(attribute.fg, foreground: true)); codes.append(color(attribute.bg, foreground: false))
        return "\u{1b}[" + codes.joined(separator: ";") + "m"
    }
}
#endif
