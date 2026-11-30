import Foundation

/// What an agent waiting for the person asks, from its screen: for a notification's body.
/// As the person's macos-toast mod reads it: box drawing goes, a prompt ends at its key hints
/// ("Enter to select · ↑/↓ to navigate"; Claude Code's status line below isn't part of it),
/// and a numbered list is the options, by title (not "Type something." / "Chat about this").
public enum ScreenQuestion {
    public static func from(_ screen: String, limit: Int = 300) -> String {
        let box = Set("│─╭╮╰╯┌┐└┘├┤┬┴┼═║▔▁▏▕❯›□☐☒✔")
        var lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            String(line.map { box.contains($0) ? " " : $0 })
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { $0.contains { $0.isLetter || $0.isNumber } }
        let hint = { (l: String) in l.range(of: #"esc to |enter to |tab to |to navigate|ctrl\+|shift\+tab"#, options: [.regularExpression, .caseInsensitive]) != nil }
        if let h = lines.lastIndex(where: hint) { lines = lines[..<h].filter { !hint($0) } }
        let numbered = { (l: String) in l.range(of: #"^\d+\. "#, options: .regularExpression) != nil }
        guard let first = lines.lastIndex(where: { $0.hasPrefix("1. ") }) else {
            let tail = Array(lines.suffix(12))
            let asked = tail.lastIndex { $0.hasSuffix("?") }
            return String((asked.map { Array(tail[$0...]) } ?? Array(tail.suffix(4))).joined(separator: "\n").prefix(limit))
        }
        let options = lines[first...].filter {
            numbered($0) && $0.range(of: #"^\d+\. (type something|chat about this)"#, options: [.regularExpression, .caseInsensitive]) == nil
        }
        let above = Array(lines[max(0, first - 6)..<first])
        let question = above.lastIndex { $0.hasSuffix("?") }.map { Array(above[$0...]) } ?? Array(above.suffix(2))
        return String((question + options).joined(separator: "\n").prefix(limit))
    }
}
