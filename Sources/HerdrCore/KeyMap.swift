import Foundation

/// A key as `keys.json` names it ("cmd-shift-]", "ctrl-tab", "fn-f"): its modifiers and the
/// key, which is the layout's character for it without modifiers ("]" for ⌘⇧], whichever way
/// an event spells it) or a name (tab, enter, left, f2...). As Herdr does on macOS, a shifted
/// spelling means the same key: "cmd-}" is "cmd-shift-]", "cmd-+" is "cmd-shift-=" (US layout).
public struct KeyCombo: Hashable, Sendable, CustomStringConvertible {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1), control = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4), shift = Modifiers(rawValue: 8), function = Modifiers(rawValue: 16)
    }

    public let modifiers: Modifiers
    public let key: String

    public init(_ modifiers: Modifiers, _ key: String) {
        if let (base, shifted) = Self.unshifted[key] ?? nil, shifted {
            self.modifiers = modifiers.union(.shift); self.key = base
        } else {
            self.modifiers = modifiers; self.key = Self.names[key] ?? key
        }
    }

    /// A pressed key as it is: the layout's own character, not read as a US shifted one (on a
    /// German layout the "+" key with ⌘ is ⌘+, not ⌘⇧=).
    public init(pressed modifiers: Modifiers, _ key: String) {
        self.modifiers = modifiers
        self.key = Self.names[key] ?? key
    }

    /// `keys.json`'s spelling; nil for one it can't be.
    public init?(_ name: String) {
        var parts = name.lowercased().split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        // "cmd--" is ⌘ and the minus key.
        if parts.count >= 2, parts.last == "", parts[parts.count - 2] == "" { parts.removeLast(2); parts.append("-") }
        guard let key = parts.popLast(), !key.isEmpty else { return nil }
        var m: Modifiers = []
        for p in parts {
            switch p {
            case "cmd", "super", "meta": m.insert(.command)
            case "ctrl", "control": m.insert(.control)
            case "alt", "opt", "option": m.insert(.option)
            case "shift": m.insert(.shift)
            case "fn": m.insert(.function)
            default: return nil
            }
        }
        self.init(m, key)
    }

    public var description: String {
        let names: [(Modifiers, String)] = [(.command, "cmd"), (.control, "ctrl"), (.option, "alt"), (.shift, "shift"), (.function, "fn")]
        return (names.filter { modifiers.contains($0.0) }.map(\.1) + [key]).joined(separator: "-")
    }

    static let names = ["return": "enter", "esc": "escape", "del": "delete", "pgup": "pageup", "pgdn": "pagedown", "\t": "tab", " ": "space"]
    /// US layout: a shifted character → its key.
    static let unshifted: [String: (String, Bool)?] = {
        var t: [String: (String, Bool)?] = [:]
        for (s, b) in zip("~!@#$%^&*()_+{}|:\"<>?", "`1234567890-=[]\\;',./") { t[String(s)] = (String(b), true) }
        return t
    }()
}

/// What a key does: a command (`tab.next`, `tab.select:2`), text typed into the terminal
/// (`send:`), or the program gets the key (`terminal`).
public enum KeyAction: Equatable, Sendable {
    case command(String, String?)
    case send(String)
    case terminal

    init?(_ json: JSON) {
        if let s = json.string {
            if s == "terminal" { self = .terminal; return }
            if s.hasPrefix("send:") { self = .send(String(s.dropFirst(5))); return }
            let parts = s.split(separator: ":", maxSplits: 1).map(String.init)
            guard let name = parts.first, !name.isEmpty else { return nil }
            self = .command(name, parts.count > 1 ? parts[1] : nil)
        } else if let name = json["command"].string {
            // {"command": "tab.select", "args": {"index": 2}}: the first argument's value.
            let arg = json["args"].object?.values.first.flatMap { $0.string ?? $0.int.map(String.init) }
            self = .command(name, arg)
        } else {
            return nil
        }
    }

    /// The navigation it is, for the switching commands.
    public var navigation: Navigation? {
        guard case .command(let name, let arg) = self else { return nil }
        let n = arg.flatMap(Int.init)
        switch name {
        case "tab.next": return .tabNext
        case "tab.prev": return .tabPrev
        case "space.next": return .spaceNext
        case "space.prev": return .spacePrev
        case "agent.next": return .agentNext
        case "agent.prev": return .agentPrev
        case "tab.select": return n.map(Navigation.tabSelect)
        case "space.select": return n.map(Navigation.spaceSelect)
        default: return nil
        }
    }
}

/// The keys, in three layers: the person's `keys.json` (`global`, then `terminal`, which wins,
/// as in Herdr), then herdr-mac's own Mac defaults for keys it doesn't name, then nothing: the
/// key goes on to the menus and the terminal. A `keys.json` command herdr-mac can't do (a
/// Herdr mod, splits) falls back to the default for that key, so ⌘W still closes a tab
/// where `keys.json` opens a Herdr mod for it.
public struct KeyMap: Equatable, Sendable {
    /// herdr-mac's defaults: Herdr's own keys, ⌘↩ for full screen as in iTerm, and ⇧⌘I to
    /// rename a tab as Terminal.app's Edit Title (⌥⇧⌘I its space), ⌘F to find in the terminal.
    public static let defaults: [String: String] = {
        var d = ["cmd-t": "tab.new", "cmd-shift-t": "terminal.open", "cmd-n": "space.new", "cmd-w": "tab.close",
                 "cmd-enter": "fullscreen.toggle", "cmd-ctrl-f": "fullscreen.toggle", "fn-f": "fullscreen.toggle",
                 "ctrl-tab": "tab.next", "ctrl-shift-tab": "tab.prev", "cmd-shift-]": "tab.next", "cmd-shift-[": "tab.prev",
                 "cmd-alt-]": "space.next", "cmd-alt-[": "space.prev", "cmd-]": "agent.next", "cmd-[": "agent.prev",
                 "cmd-shift-i": "tab.rename", "cmd-alt-shift-i": "space.rename",
                 "cmd-f": "terminal.search"]
        for n in 1...9 { d["cmd-\(n)"] = "tab.select:\(n)"; d["ctrl-\(n)"] = "space.select:\(n)" }
        return d
    }()

    /// The commands herdr-mac carries out.
    public static let known: Set<String> = [
        "tab.new", "terminal.open", "space.new", "tab.close", "tab.next", "tab.prev", "tab.select", "space.next", "space.prev",
        "space.select", "agent.next", "agent.prev", "fullscreen.toggle", "app.quit", "app.hide", "app.hide_others",
        "window.minimize", "terminal.copy", "terminal.paste", "terminal.select_all", "terminal.paste_image",
        "tab.rename", "space.rename", "pane.rename", "terminal.search",
    ]

    let user: [KeyCombo: KeyAction]
    let builtIn: [KeyCombo: KeyAction]
    /// Every key, the person's first, each part in a stable order: what `combo(for:)` looks
    /// through (menus ask on every redraw).
    private let ordered: [KeyCombo]

    public init(_ keys: HerdrKeys = HerdrKeys()) {
        var user: [KeyCombo: KeyAction] = [:]
        for section in ["global", "terminal"] {
            for (name, value) in keys.raw[section].object ?? [:] {
                if let combo = KeyCombo(name), let action = KeyAction(value) { user[combo] = action }
            }
        }
        self.user = user
        self.builtIn = Dictionary(uniqueKeysWithValues: Self.defaults.compactMap { k, v in
            KeyCombo(k).flatMap { c in KeyAction(.string(v)).map { (c, $0) } }
        })
        let sorted = { (keys: Dictionary<KeyCombo, KeyAction>.Keys) in keys.map { ($0.description, $0) }.sorted { $0.0 < $1.0 }.map(\.1) }
        ordered = sorted(user.keys) + sorted(builtIn.keys)
    }

    public func action(for combo: KeyCombo) -> KeyAction? {
        if let a = user[combo] {
            if case .command(let name, _) = a, !Self.known.contains(name) { return builtIn[combo] }
            return a
        }
        return builtIn[combo]
    }

    /// The key that does `action` now, for a menu to show: the person's first (in a stable
    /// order), else herdr-mac's. Nil when no key does it.
    public func combo(for action: KeyAction) -> KeyCombo? {
        ordered.first { self.action(for: $0) == action }
    }
}
