import AppKit
import HerdrCore
import Observation

/// What mods read, made on the main thread whenever it changes (`ModHost.publish`) and read
/// from each mod's own queue, so reading never waits for the main thread.
final class ModData: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: JSON] = [:]
    private var herdrShared: [String: JSON] = [:]
    private var localShared: [String: JSON] = [:]

    var isEmpty: Bool { lock.withLock { values.isEmpty } }
    func publish(_ values: [String: JSON]) { lock.withLock { self.values = values } }

    func json(_ name: String, mod: String) -> JSON {
        switch name {
        case "props": return [:]
        case "layout":
            // The person's Herdr layout, with the stack and panel that hold this mod shown: a
            // mod that checks whether it's visible finds itself visible.
            guard var root = lock.withLock({ values["layout"] }), !root.isNull else {
                return ["id": "herdr-mac", "type": "block", "content": ["mod": .string(mod)]]
            }
            _ = ModHost.show(&root, mod: mod)
            return root
        default: return lock.withLock { values[name] } ?? .null
        }
    }

    // Herdr's shared state is read live but never written: herdr-app owns shared.json.
    // A mod's `setShared` stays in this app, and is read back at once.
    func shared(_ key: String) -> JSON { lock.withLock { localShared[key] ?? herdrShared[key] ?? .null } }
    func setShared(_ key: String, _ value: JSON) { lock.withLock { localShared[key] = value } }
    func setHerdrShared(_ o: [String: JSON]) { lock.withLock { herdrShared = o } }
    var herdrLayout: String? { lock.withLock { herdrShared["layout"]?.string } }
}

/// What mods see of herdr-mac, in the shapes of Herdr's `herdr.d.ts`: spaces, tabs, panes,
/// agents, the focused terminal, Herdr's shared state and layout. One per app.
@MainActor @Observable
final class ModHost {
    nonisolated static let appHome = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/herdr-app")

    @ObservationIgnored let data = ModData()
    @ObservationIgnored private var runtimes: [ObjectIdentifier: ModRuntime] = [:]
    @ObservationIgnored private var publishQueued = false

    @ObservationIgnored var store: HerdrStore? {
        didSet { if store !== oldValue { observeStore() } }
    }
    @ObservationIgnored var dark = true {
        didSet { if dark != oldValue { changed() } }
    }
    /// The terminal the window shows.
    @ObservationIgnored var selection: String? {
        didSet { if selection != oldValue { changed() } }
    }
    /// Shows a terminal (selects it in the window).
    @ObservationIgnored var select: ((String) -> Void)?

    @ObservationIgnored private var sharedWatcher: FileWatcher?
    @ObservationIgnored private var branches: [String: (branch: String?, at: Date)] = [:]
    @ObservationIgnored private var branchPending: Set<String> = []

    init() {
        loadShared()
        sharedWatcher = FileWatcher(Self.appHome.appendingPathComponent("shared.json")) { [weak self] in
            MainActor.assumeIsolated { self?.loadShared(); self?.changed() }
        }
    }

    /// A mod's title from its mod.json, else its folder name.
    static func title(_ mod: String) -> String {
        let url = appHome.appendingPathComponent("mods/\(mod)/mod.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSON.parse($0) }?["title"].string ?? mod
    }

    /// Mods in `mods/` that have a view.
    static func mods() -> [String] {
        let dir = appHome.appendingPathComponent("mods")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { FileManager.default.fileExists(atPath: dir.appendingPathComponent("\($0)/main.js").path) }.sorted()
    }

    /// The store's terminals and spaces, watched here (not by the mods' views, which would
    /// then be made again with every agent's status).
    private func observeStore() {
        guard let store else { return }
        withObservationTracking { _ = store.terminals; _ = store.spaces } onChange: { [weak self, weak store] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let store, self.store === store else { return }
                    self.changed()
                    self.observeStore()
                }
            }
        }
    }

    // MARK: Running mods

    func register(_ runtime: ModRuntime) {
        runtimes[ObjectIdentifier(runtime)] = runtime
    }

    func unregister(_ runtime: ModRuntime) {
        runtimes[ObjectIdentifier(runtime)] = nil
    }

    /// Something mods read changed (the store, the shown terminal, the appearance, shared
    /// state, a branch): the data is made again once, then every mod renders.
    func changed() {
        guard !publishQueued else { return }
        publishQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.publishQueued = false
                guard !self.runtimes.isEmpty else { return }
                self.publish()
                self.runtimes.values.forEach { $0.queueRender() }
            }
        }
    }

    /// Made now when no mod kept it current (none ran): a mod starting reads it straight away.
    func publishIfStale() {
        if runtimes.isEmpty || data.isEmpty { publish() }
    }

    /// A mod set shared state: every mod renders again, as in Herdr.
    func sharedChanged() { changed() }

    // MARK: Shared state

    private func loadShared() {
        let url = Self.appHome.appendingPathComponent("shared.json")
        guard let bytes = try? Data(contentsOf: url), let json = try? JSON.parse(bytes), let o = json.object else { return }
        data.setHerdrShared(o)
    }

    // MARK: Data

    private func publish() {
        data.publish([
            "spaces": spacesJSON(), "panes": .array(panesJSON()), "agents": .array(agentsJSON()),
            "terminals": .array((store?.liveTerminals ?? []).map(\.raw)), "focused": focusedJSON(),
            "theme": ModTheme.current(dark: dark).json, "settings": settingsJSON(), "layout": layoutJSON(),
        ])
    }

    private func where_(_ address: String) -> (Space, SpaceTab)? {
        for s in store?.spaces ?? [] { for t in s.tabs where t.terminals.contains(address) { return (s, t) } }
        return nil
    }

    private var activeSpace: Space? {
        selection.flatMap(where_)?.0 ?? store?.spaces.first
    }

    private func spacesJSON() -> JSON {
        guard let store else { return [] }
        let active = selection.flatMap(where_)
        return .array(store.spaces.enumerated().map { i, s in
            let live = s.tabs.flatMap(\.terminals).filter { store.terminals[$0]?.isLive == true }
            let cwd = live.first.flatMap { store.terminals[$0]?.cwd } ?? s.folder
            return [
                "id": .string(s.id), "index": .number(Double(i)), "name": .string(store.displayName(s)), "named": .bool(!s.name.isEmpty),
                "folder": .string(s.folder ?? cwd ?? ""), "machine": s.machine.map(JSON.string) ?? .null,
                "branch": cwd.flatMap(branch).map(JSON.string) ?? .null,
                "active": .bool(s.id == (active?.0.id ?? store.spaces.first?.id)),
                "status": store.state(of: s.tabs.flatMap(\.terminals)).map { .string($0.rawValue) } ?? .null,
                "tabs": .array(s.tabs.map { t in
                    let liveTab = t.terminals.filter { store.terminals[$0]?.isLive == true }
                    return [
                        "id": .string(t.id), "index": .number(Double(t.index)), "name": .string(t.displayName), "named": .bool(!t.name.isEmpty),
                        "active": .bool(t.id == active?.1.id), "status": store.state(of: liveTab).map { .string($0.rawValue) } ?? .null,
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
        guard let store else { return [] }
        return store.spaces.flatMap { s in
            s.tabs.flatMap { tab in
                tab.terminals.compactMap { address -> JSON? in
                    guard let t = store.terminals[address], t.isLive else { return nil }
                    return [
                        "pane": .string("pane:\(address)"), "terminal": .string(address), "tab": .string(tab.id), "space": .string(s.id),
                        "title": .string(t.displayName), "name": .null, "cwd": t.cwd.map(JSON.string) ?? .null,
                        "branch": t.cwd.flatMap(branch).map(JSON.string) ?? .null,
                        "status": t.shownState.map { .string($0.rawValue) } ?? .null, "app": t.agentApp.map(JSON.string) ?? .null,
                        "program": program(t), "focused": .bool(address == selection), "zoomed": false, "movable": false,
                    ]
                }
            }
        }
    }

    private func agentsJSON() -> [JSON] {
        guard let store else { return [] }
        return store.spaces.flatMap { s in
            s.tabs.flatMap { tab in
                tab.terminals.compactMap { address -> JSON? in
                    guard let t = store.terminals[address], t.isLive, let state = t.shownState else { return nil }
                    return [
                        "address": .string(address), "pane": .string("pane:\(address)"), "space": .string(s.id),
                        "space_name": .string(store.displayName(s)), "tab": .string(tab.id), "tab_index": .number(Double(tab.index)),
                        "tab_name": .string(tab.displayName), "status": .string(state.rawValue), "app": t.agentApp.map(JSON.string) ?? .null,
                        "program": program(t), "title": .string(t.displayName), "pane_name": .null, "seq": .number(Double(t.turn ?? 0)),
                        "pinned": .bool(t.label("herdr.pinned") != nil), "focused": .bool(address == selection),
                    ]
                }
            }
        }
    }

    private func focusedJSON() -> JSON {
        guard let selection, let t = store?.terminals[selection] else { return .null }
        let w = where_(selection)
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
        let url = Self.appHome.appendingPathComponent("layouts/\(data.herdrLayout ?? "main").json")
        return (try? Data(contentsOf: url)).flatMap { try? JSON.parse($0) } ?? .null
    }

    nonisolated static func show(_ node: inout JSON, mod: String) -> Bool {
        if node["content"]["mod"].string == mod { node["hidden"] = false; return true }
        guard var kids = node["children"].array else { return false }
        for i in kids.indices where show(&kids[i], mod: mod) {
            node["children"] = .array(kids)
            node["hidden"] = false
            if node["type"].string == "stack", let id = kids[i]["id"].string { node["active"] = .string(id) }
            return true
        }
        return false
    }

    // MARK: Git branches (Herdr gives panes theirs)

    private func branch(_ cwd: String) -> String? {
        let cached = branches[cwd]
        if cached == nil || Date().timeIntervalSince(cached!.at) > 15, !branchPending.contains(cwd) {
            branchPending.insert(cwd)
            Task.detached {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                p.arguments = ["-C", cwd, "branch", "--show-current"]
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
                let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let branch = p.terminationStatus == 0 && !text.isEmpty ? text : nil
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let changed = self.branches[cwd]?.branch != branch || self.branches[cwd] == nil
                    self.branches[cwd] = (branch, Date())
                    self.branchPending.remove(cwd)
                    if changed { self.changed() }
                }
            }
        }
        return cached?.branch
    }

    // MARK: Commands

    /// Herdr's command names; the ones herdr-mac can do so far.
    func run(_ name: String, _ args: JSON, log: (String) -> Void) {
        guard let store else { return }
        switch name {
        case "tab.select":
            let space = activeSpace
            let tab = args["id"].string.flatMap { id in store.spaces.flatMap(\.tabs).first { $0.id == id } }
                ?? args["index"].int.flatMap { i in space?.tabs.indices.contains(i - 1) == true ? space?.tabs[i - 1] : nil }
            if let t = tab?.terminals.first(where: { store.terminals[$0]?.isLive == true }) { select?(t) }
        case "agent.focus", "terminal.show", "pane.focus":
            if let t = args["terminal"].string ?? args["pane"].string?.replacingOccurrences(of: "pane:", with: "") { select?(t) }
        case "space.select":
            let space = args["id"].string.flatMap { id in store.spaces.first { $0.id == id } }
                ?? args["index"].int.flatMap { i in store.spaces.indices.contains(i - 1) ? store.spaces[i - 1] : nil }
            if let t = space?.tabs.flatMap(\.terminals).first(where: { store.terminals[$0]?.isLive == true }) { select?(t) }
        case "layout.resize", "layout.select", "layout.show", "layout.hide", "layout.toggle":
            break // Herdr's layout: no meaning in herdr-mac's window
        default:
            log("herdr-mac can't do \(name) yet")
        }
    }
}
