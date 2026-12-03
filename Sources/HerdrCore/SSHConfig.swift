import Foundation

/// The hosts named in an ssh config, to pick a machine from: its `Host` lines (not patterns
/// such as `*` or `!x`), in order, with the files it `Include`s, as ssh reads them.
public enum SSHConfig {
    /// `~/.ssh/config` and what it includes.
    public static func hosts(home: String = NSHomeDirectory()) -> [String] {
        hosts(in: "\(home)/.ssh/config", home: home)
    }

    static func hosts(in file: String, home: String, depth: Int = 0) -> [String] {
        // ssh stops 16 deep.
        guard depth < 16, let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
        var out: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard let key = words.first?.lowercased(), !key.hasPrefix("#") else { continue }
            let values = words.dropFirst().prefix { !$0.hasPrefix("#") }
            switch key {
            case "host":
                out += values.filter { !$0.contains("*") && !$0.contains("?") && !$0.hasPrefix("!") }
            case "include":
                for pattern in values {
                    for included in files(matching: includePath(pattern, home: home)) {
                        out += hosts(in: included, home: home, depth: depth + 1)
                    }
                }
            default: break
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    /// An Include's path as ssh finds it: `~` is home, a relative path is under `~/.ssh`.
    static func includePath(_ pattern: String, home: String) -> String {
        if pattern.hasPrefix("~/") { return home + pattern.dropFirst() }
        if pattern.hasPrefix("/") { return pattern }
        return "\(home)/.ssh/\(pattern)"
    }

    /// The files a pattern (`config.d/*`) matches, sorted, as ssh's glob gives them.
    static func files(matching pattern: String) -> [String] {
        var g = glob_t()
        defer { globfree(&g) }
        guard glob(pattern, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_pathc)).compactMap { g.gl_pathv[$0].map { String(cString: $0) } }.sorted()
    }
}
