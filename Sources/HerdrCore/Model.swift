import Foundation

/// What an agent says it's doing (OSC 7501), most urgent first.
public enum AgentState: String, Sendable, Comparable, CaseIterable {
    case blocked, done, working, idle

    var urgency: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (a: Self, b: Self) -> Bool { a.urgency < b.urgency }
}

public struct CoreTerminal: Identifiable, Sendable, Equatable {
    public var raw: JSON
    public init(_ raw: JSON) { self.raw = raw }

    public var id: String { address }
    public var address: String { raw["address"].string ?? "?" }
    public var isLive: Bool { raw["state"].string == "live" }
    public var title: String? { raw["title"].string.flatMap { $0.isEmpty ? nil : $0 } }
    public var cwd: String? { raw["foreground"]["cwd"].string ?? raw["cwd"].string }
    public var program: String? { raw["foreground"]["name"].string ?? raw["argv"].array?.first?.string.map { ($0 as NSString).lastPathComponent } }
    public var agentApp: String? { raw["status"]["app"].string }
    public var agentState: AgentState? { raw["status"]["state"].string.flatMap(AgentState.init(rawValue:)) }
    /// What it says it's doing, in its own words (OSC 7501 `msg`): the step it's on, or what
    /// still runs once its turn is over ("2 shells still running").
    public var agentMessage: String? { raw["status"]["msg"].string.flatMap { $0.isEmpty ? nil : $0 } }
    public var parent: String? { raw["parent"].string }
    public var turn: Int? { raw["turn"].int }
    /// The turn someone last looked at, on any Herdr client (`herdr.seen`).
    public var seenTurn: Int? { label("herdr.seen").flatMap(Int.init) }

    /// The state as Herdr shows it: "done" means finished while nobody was looking, so a
    /// done turn that was seen is idle again.
    public var shownState: AgentState? {
        guard agentState == .done, let turn, let seen = seenTurn, seen >= turn else { return agentState }
        return .idle
    }

    /// Looking at it now would clear its "done" (Herdr records the seen turn).
    public var needsSeen: Bool { agentState == .done && shownState == .done }
    public func label(_ key: String) -> String? { raw["labels"][key].string }

    static let shells: Set<String> = ["zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "pwsh",
                                      "powershell", "xonsh", "elvish", "login"]

    /// Only a shell runs in it (at its prompt): closing it loses nothing. As Herdr's
    /// `program.shell`; an agent that reported a status is never "just a shell".
    public var isShell: Bool {
        guard agentApp == nil, let p = program else { return agentApp == nil }
        return Self.shells.contains(p.hasPrefix("-") ? String(p.dropFirst()) : p)
    }

    /// A short name for a list row: the title a program set, else what runs in it.
    public var displayName: String { title ?? program ?? address }
}

public struct SpaceTab: Identifiable, Sendable, Equatable {
    public let id: String
    public var name: String
    public var index: Int
    /// Terminal addresses in the tab's split tree, left-to-right / top-to-bottom.
    public var terminals: [String]
    /// Names people gave a pane (Herdr's `pane.rename`), by its terminal.
    public var paneNames: [String: String] = [:]
    public var displayName: String { name.isEmpty ? "\(index + 1)" : name }
}

public struct Space: Identifiable, Sendable, Equatable {
    public let id: String
    public var name: String
    public var folder: String?
    /// The machine it is on (nil: this Mac). Its ids and terminals then start with `<machine>/`.
    public var machine: String?
    public var tabs: [SpaceTab]
    /// The herdr-mac window it shows in (Herdr's document, `"window"`); nil: the main window.
    public var window: String? = nil
}

/// Another machine herdr-core reaches (over ssh), as `machine.list` reports it.
public struct Machine: Identifiable, Sendable, Equatable {
    public var id: String { name }
    /// What this core calls it: `rohan` in `rohan/t7`.
    public let name: String
    /// connecting, connected, needs_login or unreachable.
    public let state: String
    /// How it's reached: an ssh target (`can@10.0.0.7`), or with `via` a command.
    public var target = ""
    public var via = false
    /// Why it isn't connected, in the core's words ("cannot reach …: no answer within 20 s").
    public var why: String?
    public var connected: Bool { state == "connected" }

    /// One machine as the core reports it (`machine.list`'s entries, `machine.connect`'s answer).
    public init?(_ m: JSON) {
        guard let name = m["name"].string else { return nil }
        self.init(name: name, state: m["state"].string ?? "unreachable", target: m["target"].string ?? "",
                  via: m["via"].bool ?? false, why: m["why"].string)
    }

    public init(name: String, state: String, target: String = "", via: Bool = false, why: String? = nil) {
        self.name = name; self.state = state; self.target = target; self.via = via; self.why = why
    }

    /// The machines that stay, by name (as Herdr orders them); short-lived ones (`--temp`, an
    /// agent's sandbox) are left out, as Herdr leaves them out.
    public static func list(from result: JSON) -> [Machine] {
        (result["machines"].array ?? []).compactMap { m -> Machine? in
            m["temporary"].bool == true ? nil : Machine(m)
        }.sorted { $0.name < $1.name }
    }
}

/// A space that closed (its last tab closed or moved away), as Herdr keeps them in `recent`:
/// its name (empty: nobody named it) and folder, to open again there.
public struct RecentSpace: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let folder: String
    public init(name: String, folder: String) { self.name = name; self.folder = folder }

    /// As a menu shows it: its name, else its folder's (`~` at home).
    public var title: String {
        if !name.isEmpty { return name }
        if folder == NSHomeDirectory() { return "~" }
        return (folder as NSString).lastPathComponent
    }

    static let defaultsKey = "HerdrMac Recent Spaces"

    static func load() -> [RecentSpace] {
        UserDefaults.standard.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([RecentSpace].self, from: $0) } ?? []
    }

    static func save(_ list: [RecentSpace]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: defaultsKey)
    }

    /// The list with these spaces first (newest first), each once, at most `limit`.
    public static func recording(_ closed: [RecentSpace], in list: [RecentSpace], limit: Int = 10) -> [RecentSpace] {
        var out = closed
        for r in list where !out.contains(r) { out.append(r) }
        return Array(out.prefix(limit))
    }
}

/// A machine that was disconnected here (⏏), to connect again from Connect to Machine, as
/// the Finder keeps its recent servers.
public struct RecentMachine: Codable, Equatable, Hashable, Sendable {
    public let name: String
    /// The ssh target it was reached by.
    public let target: String
    public init(name: String, target: String) { self.name = name; self.target = target }

    static let defaultsKey = "HerdrMac Recent Machines"

    static func load() -> [RecentMachine] {
        UserDefaults.standard.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([RecentMachine].self, from: $0) } ?? []
    }

    static func save(_ list: [RecentMachine]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: defaultsKey)
    }
}

/// A tab this app started, not yet in Herdr's document.
public struct PendingTab: Equatable, Sendable {
    public let space: String
    public let folder: String?
    public let tab: SpaceTab
    /// For a new space: the window it shows in (nil: the main window).
    public let window: String?
    public init(space: String, folder: String?, tab: SpaceTab, window: String? = nil) {
        self.space = space; self.folder = folder; self.tab = tab; self.window = window
    }
}

/// Herdr's spaces and tabs, from the `herdr-app` core document.
public enum HerdrDocument {
    public static let name = "herdr-app"

    /// `machine`: whose document it is (nil: this Mac's). Each machine's core keeps its own,
    /// with ids and terminals of its own; here they get `<machine>/` in front, as herdr-app
    /// shows them, so they never meet this Mac's.
    public static func spaces(from value: JSON, machine: String? = nil) -> [Space] {
        let on = { (id: String) in machine.map { "\($0)/\(id)" } ?? id }
        return (value["spaces"].array ?? []).compactMap { s in
            guard let id = s["id"].string else { return nil }
            let tabs = (s["tabs"].array ?? []).enumerated().compactMap { i, t -> SpaceTab? in
                guard let tid = t["id"].string else { return nil }
                var addresses: [String] = []
                collect(t["root"], into: &addresses)
                var names: [String: String] = [:]
                collectTitles(t["root"], into: &names)
                return SpaceTab(id: on(tid), name: t["name"].string ?? "", index: i, terminals: addresses.map(on),
                                paneNames: Dictionary(uniqueKeysWithValues: names.map { (on($0.key), $0.value) }))
            }
            return Space(id: on(id), name: s["name"].string ?? "", folder: s["folder"].string,
                         machine: machine ?? s["machine"].string, tabs: tabs, window: s["window"].string.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// An id or terminal address as shown here (`rohan/t7`): its machine (nil: this Mac) and
    /// what that machine's own document calls it (`t7`).
    public static func split(_ id: String) -> (machine: String?, id: String) {
        guard let slash = id.firstIndex(of: "/") else { return (nil, id) }
        return (String(id[..<slash]), String(id[id.index(after: slash)...]))
    }

    static func collect(_ node: JSON, into out: inout [String]) {
        if let t = node["content"]["terminal"].string { out.append(t) }
        for child in node["children"].array ?? [] { collect(child, into: &out) }
    }

    static func collectTitles(_ node: JSON, into out: inout [String: String]) {
        if let t = node["content"]["terminal"].string, let title = node["title"].string, !title.isEmpty { out[t] = title }
        for child in node["children"].array ?? [] { collectTitles(child, into: &out) }
    }

    /// The document's spaces with tabs this app started that Herdr hasn't written yet:
    /// appended to their space (numbered after its tabs), or as a new space at the end.
    public static func merge(_ spaces: [Space], pending: [PendingTab]) -> [Space] {
        var out = spaces
        for p in pending where !out.contains(where: { $0.tabs.contains { $0.id == p.tab.id } }) {
            if let i = out.firstIndex(where: { $0.id == p.space }) {
                var tab = p.tab
                tab.index = out[i].tabs.count
                out[i].tabs.append(tab)
            } else {
                out.append(Space(id: p.space, name: "", folder: p.folder, machine: split(p.space).machine, tabs: [p.tab], window: p.window))
            }
        }
        return out
    }

    /// Tabs for live terminals that carry Herdr's `herdr.space`/`herdr.tab` labels but that
    /// no tab of the document holds: Herdr shows such a terminal there ("a terminal with
    /// those labels shows up there"), so they keep their space after a restart even while
    /// herdr-app isn't running to write them into its document. Oldest terminal first.
    public static func labelledTabs(_ terminals: [CoreTerminal], placed: Set<String>) -> [PendingTab] {
        var tabs: [PendingTab] = []
        // Another machine's terminals carry the ids of that machine's document, not this one's.
        for t in terminals.filter(\.isLive).sorted(by: { ($0.raw["created_ms"].double ?? 0) < ($1.raw["created_ms"].double ?? 0) })
        where !placed.contains(t.address) && split(t.address).machine == nil {
            guard let space = t.label("herdr.space"), let tab = t.label("herdr.tab") else { continue }
            if let i = tabs.firstIndex(where: { $0.tab.id == tab }) {
                var p = tabs[i].tab
                p.terminals.append(t.address)
                tabs[i] = PendingTab(space: tabs[i].space, folder: tabs[i].folder, tab: p)
            } else {
                tabs.append(PendingTab(space: space, folder: t.cwd, tab: SpaceTab(id: tab, name: "", index: 0, terminals: [t.address])))
            }
        }
        return tabs
    }

    /// The document with a tab moved to `space`, at `index` among that space's tabs after the
    /// move (nil: last). A space its last tab left is dropped, as Herdr closes a space with
    /// its last tab. Everything else is kept as it was. Nil when the tab or space isn't there.
    public static func moving(tab id: String, to space: String, at index: Int?, in value: JSON) -> JSON? {
        guard var spaces = value["spaces"].array,
              let from = spaces.firstIndex(where: { ($0["tabs"].array ?? []).contains { $0["id"].string == id } }),
              spaces.contains(where: { $0["id"].string == space }) else { return nil }
        var tabs = spaces[from]["tabs"].array ?? []
        let tab = tabs.remove(at: tabs.firstIndex { $0["id"].string == id }!)
        spaces[from]["tabs"] = .array(tabs)
        let to = spaces.firstIndex { $0["id"].string == space }!
        var target = spaces[to]["tabs"].array ?? []
        target.insert(tab, at: min(max(index ?? target.count, 0), target.count))
        spaces[to]["tabs"] = .array(target)
        if tabs.isEmpty, from != to { spaces.remove(at: from) }
        var out = value
        out["spaces"] = .array(spaces)
        return out
    }

    // MARK: Changing it, as herdr-app's model does (src/model.rs, src/layout.rs)

    /// A tab holding one terminal, in Herdr's shape: a row (with the tab's id) around its block.
    static func tab(_ id: String, pane: String, terminal: String) -> JSON {
        ["id": .string(id), "name": "", "root": ["id": .string(id), "type": "row", "children": [block(pane, terminal)]]]
    }

    static func block(_ id: String, _ terminal: String) -> JSON {
        ["id": .string(id), "type": "block", "content": ["terminal": .string(terminal)]]
    }

    /// Every terminal the document shows.
    public static func terminals(in value: JSON) -> Set<String> {
        var out: [String] = []
        for s in value["spaces"].array ?? [] { for t in s["tabs"].array ?? [] { collect(t["root"], into: &out) } }
        return Set(out)
    }

    /// Herdr's adoption of a terminal labelled with a space and tab: beside the last pane of
    /// its tab (split right), else as a new last tab of its space, else as a new space in
    /// `folder`. Nil when the document already shows it.
    public static func adding(terminal: String, tab: String, space: String, folder: String, name: String = "",
                              window: String? = nil, in value: JSON) -> JSON? {
        guard !terminals(in: value).contains(terminal) else { return nil }
        var spaces = value["spaces"].array ?? []
        let pane = newId("p")
        if let si = spaces.firstIndex(where: { $0["id"].string == space }) {
            var tabs = spaces[si]["tabs"].array ?? []
            if let ti = tabs.firstIndex(where: { $0["id"].string == tab }), var root = Optional(tabs[ti]["root"]),
               let last = lastBlock(root) {
                split(&root, after: last, with: block(pane, terminal))
                tabs[ti]["root"] = root
            } else {
                tabs.append(Self.tab(tab, pane: pane, terminal: terminal))
            }
            spaces[si]["tabs"] = .array(tabs)
        } else {
            var new: JSON = ["id": .string(space), "name": .string(name), "folder": .string(folder), "tabs": [Self.tab(tab, pane: pane, terminal: terminal)]]
            if let window { new["window"] = .string(window) }
            spaces.append(new)
        }
        var out = value
        out["spaces"] = .array(spaces)
        return out
    }

    /// A tab moved into a new space of its own, last, in `folder` (Herdr names it after that),
    /// shown in `window` (nil: the main window). Its old space closes when it was its last tab.
    public static func moving(tab id: String, toNewSpace space: String, folder: String, window: String? = nil, in value: JSON) -> JSON? {
        guard var spaces = value["spaces"].array,
              let from = spaces.firstIndex(where: { ($0["tabs"].array ?? []).contains { $0["id"].string == id } }) else { return nil }
        var tabs = spaces[from]["tabs"].array ?? []
        let tab = tabs.remove(at: tabs.firstIndex { $0["id"].string == id }!)
        if tabs.isEmpty { spaces.remove(at: from) } else { spaces[from]["tabs"] = .array(tabs) }
        var new: JSON = ["id": .string(space), "name": "", "folder": .string(folder), "tabs": [tab]]
        if let window { new["window"] = .string(window) }
        spaces.append(new)
        var out = value
        out["spaces"] = .array(spaces)
        return out
    }

    /// Spaces shown in `window` (nil: the main window, as a space without one). herdr-app keeps
    /// fields it doesn't know on a space, so this survives its writes. Nil when nothing changes.
    public static func placing(spaces ids: Set<String>, in window: String?, in value: JSON) -> JSON? {
        guard var spaces = value["spaces"].array else { return nil }
        var changed = false
        for i in spaces.indices where ids.contains(spaces[i]["id"].string ?? "") && spaces[i]["window"].string != window {
            guard case .object(var fields) = spaces[i] else { continue }
            fields["window"] = window.map(JSON.string)
            spaces[i] = .object(fields)
            changed = true
        }
        guard changed else { return nil }
        var out = value
        out["spaces"] = .array(spaces)
        return out
    }

    /// Names a space or a tab, as `space.rename` / `tab.rename`: trimmed, and an empty name
    /// is unnamed again (Herdr's own name: its folder or repo, the tab's number).
    public static func renaming(_ id: String, to name: String, in value: JSON) -> JSON? {
        guard var spaces = value["spaces"].array else { return nil }
        let name = JSON.string(name.trimmingCharacters(in: .whitespacesAndNewlines))
        for si in spaces.indices {
            if spaces[si]["id"].string == id { spaces[si]["name"] = name; return with(spaces, in: value) }
            var tabs = spaces[si]["tabs"].array ?? []
            if let ti = tabs.firstIndex(where: { $0["id"].string == id }) {
                tabs[ti]["name"] = name
                spaces[si]["tabs"] = .array(tabs)
                return with(spaces, in: value)
            }
        }
        return nil
    }

    /// Names the pane showing a terminal, as `pane.rename` (its `title`); empty: unnamed again.
    public static func renaming(pane terminal: String, to name: String, in value: JSON) -> JSON? {
        guard var spaces = value["spaces"].array else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        func retitle(_ node: inout JSON) -> Bool {
            if node["content"]["terminal"].string == terminal {
                if name.isEmpty, case .object(var o) = node { o.removeValue(forKey: "title"); node = .object(o) } else { node["title"] = .string(name) }
                return true
            }
            guard var c = node["children"].array else { return false }
            for i in c.indices where retitle(&c[i]) { node["children"] = .array(c); return true }
            return false
        }
        for si in spaces.indices {
            var tabs = spaces[si]["tabs"].array ?? []
            for ti in tabs.indices {
                var root = tabs[ti]["root"]
                if retitle(&root) {
                    tabs[ti]["root"] = root
                    spaces[si]["tabs"] = .array(tabs)
                    return with(spaces, in: value)
                }
            }
        }
        return nil
    }

    private static func with(_ spaces: [JSON], in value: JSON) -> JSON {
        var out = value
        out["spaces"] = .array(spaces)
        return out
    }

    /// Closes a space with all its tabs (`space.close`). Nil when it isn't there.
    public static func removing(space id: String, in value: JSON) -> JSON? {
        guard let spaces = value["spaces"].array, spaces.contains(where: { $0["id"].string == id }) else { return nil }
        return with(spaces.filter { $0["id"].string != id }, in: value)
    }

    /// Closes a tab; its space closes with its last tab. Nil when it isn't there.
    public static func removing(tab id: String, in value: JSON) -> JSON? {
        guard var spaces = value["spaces"].array,
              let si = spaces.firstIndex(where: { ($0["tabs"].array ?? []).contains { $0["id"].string == id } }) else { return nil }
        let tabs = (spaces[si]["tabs"].array ?? []).filter { $0["id"].string != id }
        if tabs.isEmpty { spaces.remove(at: si) } else { spaces[si]["tabs"] = .array(tabs) }
        var out = value
        out["spaces"] = .array(spaces)
        return out
    }

    /// Drops the panes of terminals that ended, as herdr-app does when a program exits: the
    /// pane's share goes to the neighbor before it, an emptied row or column goes, one left
    /// with a single child gives way to it, a tab without panes closes, and a space without
    /// tabs. Nil when none of them is shown.
    public static func removing(terminals gone: Set<String>, in value: JSON) -> JSON? {
        guard !terminals(in: value).isDisjoint(with: gone), let spaces = value["spaces"].array else { return nil }
        let kept: [JSON] = spaces.compactMap { space in
            let tabs: [JSON] = (space["tabs"].array ?? []).compactMap { tab in
                var root = tab["root"]
                removeBlocks(&root, gone)
                collapse(&root)
                guard hasPane(root) else { return nil }
                var t = tab
                t["root"] = root
                return t
            }
            guard !tabs.isEmpty else { return nil }
            var s = space
            s["tabs"] = .array(tabs)
            return s
        }
        var out = value
        out["spaces"] = .array(kept)
        return out
    }

    private static func lastBlock(_ node: JSON) -> String? {
        if node["type"].string == "block" { return node["id"].string }
        return (node["children"].array ?? []).reversed().lazy.compactMap(lastBlock).first
    }

    private static func hasPane(_ node: JSON) -> Bool {
        node["type"].string == "block" || (node["children"].array ?? []).contains(where: hasPane)
    }

    /// A share as a weight (none is 1); nil for a fixed size in px.
    private static func weight(_ size: JSON) -> Double? {
        if size.isNull { return 1 }
        return size["weight"].double
    }

    /// Puts `new` after `target` in a row: in its parent when that's a row (each taking half
    /// of the target's share), else a new row in the target's place.
    private static func split(_ node: inout JSON, after target: String, with new: JSON) {
        guard var c = node["children"].array else { return }
        if let i = c.firstIndex(where: { $0["id"].string == target }) {
            if node["type"].string == "row" {
                let share = weight(c[i]["size"]) ?? 1
                var new = new
                if c[i]["size"]["px"].isNull { c[i]["size"] = ["weight": .number(share / 2)] }
                new["size"] = ["weight": .number(share / 2)]
                c.insert(new, at: i + 1)
            } else {
                var old = c[i]
                let size = old["size"]
                old["size"] = .null
                var row: JSON = ["id": .string(newId("s")), "type": "row", "children": [old, new]]
                if !size.isNull { row["size"] = size }
                c[i] = row
            }
        } else {
            for i in c.indices { split(&c[i], after: target, with: new) }
        }
        node["children"] = .array(c)
    }

    private static func removeBlocks(_ node: inout JSON, _ gone: Set<String>) {
        guard var c = node["children"].array else { return }
        var i = 0
        while i < c.count {
            guard let t = c[i]["content"]["terminal"].string, gone.contains(t) else {
                removeBlocks(&c[i], gone)
                i += 1
                continue
            }
            let removed = c.remove(at: i)
            // Its share goes back to the neighbor it was split from (the one before it, else the next).
            if ["row", "column"].contains(node["type"].string ?? ""), let w = weight(removed["size"]),
               c.indices.contains(max(i - 1, 0)), let n = weight(c[max(i - 1, 0)]["size"]) {
                c[max(i - 1, 0)]["size"] = ["weight": .number(n + w)]
            }
            if node["type"].string == "stack", node["active"].string == removed["id"].string {
                node["active"] = (c.indices.contains(i) ? c[i] : c.last)?["id"] ?? .null
            }
        }
        node["children"] = .array(c)
    }

    private static func collapse(_ node: inout JSON) {
        guard var c = node["children"].array else { return }
        for i in c.indices { collapse(&c[i]) }
        if node["type"].string != "stack" {
            let container = { (n: JSON) in ["row", "column"].contains(n["type"].string ?? "") }
            c.removeAll { container($0) && ($0["children"].array ?? []).isEmpty }
            for i in c.indices where container(c[i]) && c[i]["children"].array?.count == 1 {
                var only = c[i]["children"].array![0]
                only["size"] = c[i]["size"]
                if only["size"].isNull, case .object(var o) = only { o.removeValue(forKey: "size"); only = .object(o) }
                c[i] = only
            }
        }
        node["children"] = .array(c)
    }

    /// Where among a space's tabs (not counting the dragged one) a drop between rows puts a
    /// tab: after every tab with a row above the line, so between two rows of a split tab
    /// it goes after that tab. `rows`: each row's tab id, top to bottom.
    public static func tabIndex(dropping id: String, atRow row: Int, rows: [String]) -> Int {
        var before: [String] = []
        for tab in rows.prefix(row) where tab != id && !before.contains(tab) { before.append(tab) }
        return before.count
    }

    /// New ids in Herdr's shape (`sp…` / `tb…` + 32 hex), so herdr-app adopts them.
    public static func newId(_ prefix: String) -> String {
        prefix + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

/// Why an agent wants the person, by Herdr's rule (herdr-app's `model.rs`): needing you
/// (blocked, error) always; finishing (busy, then not) only if the person wasn't looking.
public enum Attention: Sendable {
    case blocked, done

    /// From a terminal's previous and new OSC 7501 word.
    public static func of(prev: String?, new: String?, looking: Bool) -> Attention? {
        let blocked = { (w: String?) in w == "blocked" || w == "error" }
        let busy = { (w: String?) in w == "working" || blocked(w) }
        if blocked(new) && !blocked(prev) { return .blocked }
        if busy(prev), new != nil, !busy(new), !looking { return .done }
        return nil
    }
}
