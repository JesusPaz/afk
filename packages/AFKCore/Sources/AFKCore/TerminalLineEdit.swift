import Foundation

/// Mirrors edits of a native text field into the terminal line as they happen.
public enum TerminalLineEdit {
    /// Backspaces for what changed after the common prefix, then the new tail.
    /// Line editors such as zle and readline erase one code point per DEL.
    public static func bytes(from old: String, to new: String) -> Data {
        let kept = zip(old, new).prefix { $0 == $1 }.count
        var data = Data(repeating: 0x7f, count: old.dropFirst(kept).unicodeScalars.count)
        data.append(Data(String(new.dropFirst(kept)).utf8))
        return data
    }
    /// iOS smart punctuation would turn `--` and quotes into characters a shell rejects.
    public static func plain(_ text: String) -> String {
        var text = text
        for (smart, ascii) in [("“", "\""), ("”", "\""), ("„", "\""), ("‘", "'"), ("’", "'"), ("—", "--"), ("–", "-")] {
            text = text.replacingOccurrences(of: smart, with: ascii)
        }
        return text
    }
    /// iOS dictation can commit its final text into the field after Enter already sent and
    /// cleared it. That late commit is the sent line again, give or take case, spacing and
    /// punctuation; typing it once more would run the command twice.
    public static func isDictationEcho(_ text: String, of sent: String) -> Bool {
        func letters(_ value: String) -> String { String(value.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(Character.init)) }
        let text = letters(text), sent = letters(sent)
        return !text.isEmpty && (sent.hasPrefix(text) || text.hasPrefix(sent))
    }
}
