import Foundation

/// What a terminal (Ghostty, on the relay's own pty) tells about its display, in reply to the
/// relay's queries: its colors (OSC 10/11/12), its cell size (CSI 16 t) and light/dark changes
/// (mode 2031). herdr-core answers a program's own queries from these facts, as herdr-app
/// sends them (`display` on attach, FACTS after).
public enum DisplayReport: Equatable, Sendable {
    /// OSC 10 (foreground), 11 (background) or 12 (cursor), as `#rrggbb`.
    case color(Int, String)
    /// Cell size in pixels.
    case cell(width: Int, height: Int)
    /// Light/dark changed (CSI ? 997 ; 1 n dark, ; 2 n light).
    case scheme(dark: Bool)

    /// The queries for colors and cell size.
    public static let query = Data("\u{1b}]10;?\u{1b}\\\u{1b}]11;?\u{1b}\\\u{1b}]12;?\u{1b}\\\u{1b}[16t".utf8)
    /// Ask to hear of light/dark changes (and its opposite, which a program may send).
    public static let schemeOn = Data("\u{1b}[?2031h".utf8)
    public static let schemeOff = Data("\u{1b}[?2031l".utf8)

    /// Takes the reports out of what the terminal wrote, leaving the rest (keys, other replies).
    public static func extract(from data: inout Data) -> [DisplayReport] {
        let bytes = [UInt8](data)
        var kept = [UInt8](), reports: [DisplayReport] = []
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x1b, let (report, end) = parse(bytes, at: i) {
                reports.append(report)
                i = end
            } else {
                kept.append(bytes[i])
                i += 1
            }
        }
        if !reports.isEmpty { data = Data(kept) }
        return reports
    }

    /// One report starting at `start` (an ESC), and where it ends.
    private static func parse(_ b: [UInt8], at start: Int) -> (DisplayReport, Int)? {
        guard start + 1 < b.count else { return nil }
        if b[start + 1] == UInt8(ascii: "]") {
            // ESC ] Ps ; rgb:r/g/b (ESC \ | BEL)
            var end = start + 2
            while end < b.count, b[end] != 0x07, b[end] != 0x1b { end += 1 }
            guard end < b.count else { return nil }
            let after = b[end] == 0x07 ? end + 1 : (end + 1 < b.count && b[end + 1] == UInt8(ascii: "\\") ? end + 2 : -1)
            guard after > 0, let body = String(bytes: b[(start + 2)..<end], encoding: .ascii) else { return nil }
            let parts = body.split(separator: ";", maxSplits: 1)
            guard parts.count == 2, let ps = Int(parts[0]), (10...12).contains(ps), parts[1].hasPrefix("rgb:") else { return nil }
            let channels = parts[1].dropFirst(4).split(separator: "/")
            guard channels.count == 3 else { return nil }
            var hex = "#"
            for c in channels {
                // 1 to 4 hex digits per channel; the high byte is what matters.
                guard let v = Int(c, radix: 16), !c.isEmpty, c.count <= 4 else { return nil }
                let max = (1 << (4 * c.count)) - 1
                hex += String(format: "%02x", Int((Double(v) / Double(max) * 255).rounded()))
            }
            return (.color(ps, hex), after)
        }
        if b[start + 1] == UInt8(ascii: "[") {
            // CSI ? 997 ; n n  or  CSI 6 ; h ; w t
            var end = start + 2
            while end < b.count, (0x30...0x3f).contains(b[end]) { end += 1 }
            guard end < b.count, let params = String(bytes: b[(start + 2)..<end], encoding: .ascii) else { return nil }
            switch b[end] {
            case UInt8(ascii: "n") where params == "?997;1" || params == "?997;2":
                return (.scheme(dark: params == "?997;1"), end + 1)
            case UInt8(ascii: "t"):
                let n = params.split(separator: ";").compactMap { Int($0) }
                guard n.count == 3, n[0] == 6 else { return nil }
                return (.cell(width: n[2], height: n[1]), end + 1)
            default: return nil
            }
        }
        return nil
    }
}

/// The facts herdr-core is told (`display`): herdr-app's shape, `{fg, bg, cursor, cell: [w, h]}`.
public struct DisplayFacts: Equatable, Sendable {
    public var fg: String?, bg: String?, cursor: String?
    public var cell: (Int, Int)?

    public init() {}

    public static func == (a: Self, b: Self) -> Bool {
        a.fg == b.fg && a.bg == b.bg && a.cursor == b.cursor && a.cell?.0 == b.cell?.0 && a.cell?.1 == b.cell?.1
    }

    public mutating func apply(_ report: DisplayReport) {
        switch report {
        case .color(10, let hex): fg = hex
        case .color(11, let hex): bg = hex
        case .color(12, let hex): cursor = hex
        case .cell(let w, let h): cell = (w, h)
        case .color, .scheme: break
        }
    }

    /// Complete enough to tell: colors at least (the cell size is optional for the core).
    public var json: JSON? {
        guard let fg, let bg else { return nil }
        var o: JSON = ["fg": .string(fg), "bg": .string(bg), "cursor": .string(cursor ?? fg)]
        if let cell { o["cell"] = [.number(Double(cell.0)), .number(Double(cell.1))] }
        return o
    }
}
