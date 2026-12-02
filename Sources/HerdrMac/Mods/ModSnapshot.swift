import Foundation
import HerdrCore

/// What mods read (`spaces()`, `panes()`, `agents()`, `terminals()`, `focused()`, `theme()`,
/// `settings()`, `layout()`), made from the store's facts at one moment. Taken on the main
/// thread (`ModHost.snapshot`, copies of values) and turned into JSON off it.
struct ModSnapshot: Sendable {
    let spaces: [Space]
    let terminals: [String: CoreTerminal]
    /// Each space's name as the window shows it (`HerdrStore.displayName`).
    let names: [String: String]
    /// The git branch of each folder, as far as known.
    let branches: [String: String]
    let selection: String?
    let dark: Bool
    let theme: JSON
    /// The Herdr layout herdr-app shows (Herdr's shared state), to read from disk.
    let layout: String?

    func values() -> [String: JSON] {
        [
            "spaces": spacesJSON(), "panes": .array(panesJSON()), "agents": .array(agentsJSON()),
            "terminals": .array(HerdrStore.live(terminals).map(\.raw)), "focused": focusedJSON(),
            "theme": theme, "settings": settingsJSON(), "layout": layoutJSON(),
        ]
    }

    static func where_(_ address: String, in spaces: [Space]) -> (Space, SpaceTab)? {
        for s in spaces { for t in s.tabs where t.terminals.contains(address) { return (s, t) } }
        return nil
    }

    private func state(of addresses: [String]) -> AgentState? {
        addresses.compactMap { terminals[$0]?.shownState }.min()
    }

    private func spacesJSON() -> JSON {
        let active = selection.flatMap { Self.where_($0, in: spaces) }
        return .array(spaces.enumerated().map { i, s in
            let live = s.tabs.flatMap(\.terminals).filter { terminals[$0]?.isLive == true }
            let cwd = live.first.flatMap { terminals[$0]?.cwd } ?? s.folder
            return [
                "id": .string(s.id), "index": .number(Double(i)), "name": .string(names[s.id] ?? s.name), "named": .bool(!s.name.isEmpty),
                "folder": .string(s.folder ?? cwd ?? ""), "machine": s.machine.map(JSON.string) ?? .null,
                "branch": cwd.flatMap { branches[$0] }.map(JSON.string) ?? .null,
                "active": .bool(s.id == (active?.0.id ?? spaces.first?.id)),
                "status": state(of: s.tabs.flatMap(\.terminals)).map { .string($0.rawValue) } ?? .null,
                "tabs": .array(s.tabs.map { t in
                    let liveTab = t.terminals.filter { terminals[$0]?.isLive == true }
                    return [
                        "id": .string(t.id), "index": .number(Double(t.index)), "name": .string(t.displayName), "named": .bool(!t.name.isEmpty),
                        "active": .bool(t.id == active?.1.id), "status": state(of: liveTab).map { .string($0.rawValue) } ?? .null,
                        "panes": .number(Double(liveTab.count)), "zoomed": false, "settled": false,
                        "settled_at": .null, "changed_at": .null, "working_since": .null,
                    ]
                }),
            ]
        })
    }

    private func program(_ t: CoreTerminal) -> JSON {
        ["name": .string(t.agentApp ?? t.program ?? "program"), "shell": .bool(t.isShell)]
    }

    private func panesJSON() -> [JSON] {
        spaces.flatMap { s in
            s.tabs.flatMap { tab in
                tab.terminals.compactMap { address -> JSON? in
                    guard let t = terminals[address], t.isLive else { return nil }
                    return [
                        "pane": .string("pane:\(address)"), "terminal": .string(address), "tab": .string(tab.id), "space": .string(s.id),
                        "title": .string(t.displayName), "name": .null, "cwd": t.cwd.map(JSON.string) ?? .null,
                        "branch": t.cwd.flatMap { branches[$0] }.map(JSON.string) ?? .null,
                        "status": t.shownState.map { .string($0.rawValue) } ?? .null, "app": t.agentApp.map(JSON.string) ?? .null,
                        "program": program(t), "focused": .bool(address == selection), "zoomed": false, "movable": false,
                    ]
                }
            }
        }
    }

    private func agentsJSON() -> [JSON] {
        spaces.flatMap { s in
            s.tabs.flatMap { tab in
                tab.terminals.compactMap { address -> JSON? in
                    guard let t = terminals[address], t.isLive, let state = t.shownState else { return nil }
                    return [
                        "address": .string(address), "pane": .string("pane:\(address)"), "space": .string(s.id),
                        "space_name": .string(names[s.id] ?? s.name), "tab": .string(tab.id), "tab_index": .number(Double(tab.index)),
                        "tab_name": .string(tab.displayName), "status": .string(state.rawValue), "app": t.agentApp.map(JSON.string) ?? .null,
                        "program": program(t), "title": .string(t.displayName), "pane_name": .null, "seq": .number(Double(t.turn ?? 0)),
                        "pinned": .bool(t.label("herdr.pinned") != nil), "focused": .bool(address == selection),
                    ]
                }
            }
        }
    }

    private func focusedJSON() -> JSON {
        guard let selection, let t = terminals[selection] else { return .null }
        let w = Self.where_(selection, in: spaces)
        return [
            "space": w.map { .string($0.0.id) } ?? .null, "tab": w.map { .string($0.1.id) } ?? .null,
            "pane": .string("pane:\(selection)"), "terminal": .string(selection), "cwd": t.cwd.map(JSON.string) ?? .null,
            "agent": t.agentApp != nil ? .string(selection) : .null, "shown": .string(selection),
        ]
    }

    private func settingsJSON() -> JSON {
        var s = HerdrSettings.load().raw
        s["dark"] = .bool(dark)
        s["zoom"] = s["zoom"].isNull ? 1 : s["zoom"]
        return s
    }

    /// The person's Herdr layout (the one herdr-app shows); each mod gets it with itself shown
    /// (`ModData.json`).
    private func layoutJSON() -> JSON {
        let url = ModHost.appHome.appendingPathComponent("layouts/\(layout ?? "main").json")
        return (try? Data(contentsOf: url)).flatMap { try? JSON.parse($0) } ?? .null
    }
}
