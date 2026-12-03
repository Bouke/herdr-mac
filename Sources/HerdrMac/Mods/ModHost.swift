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
    /// The mods shown, for reloading them when saved.
    @ObservationIgnored private let instances = NSHashTable<ModInstance>.weakObjects()
    @ObservationIgnored private var sourceWatch: ModSourceWatch?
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
        // Saving a mod's file starts it again in place, as in herdr-app.
        sourceWatch = ModSourceWatch(Self.appHome.appendingPathComponent("mods")) { [weak self] names in
            MainActor.assumeIsolated {
                guard let self else { return }
                for instance in self.instances.allObjects where names.contains(instance.name) { instance.reload() }
            }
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

    func register(_ instance: ModInstance) { instances.add(instance) }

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
                // The facts are taken here; the JSON is made on a queue of its own (for every
                // terminal, with the person's settings and layout read from disk: 5-10 ms a
                // change, many a second while agents work, on the main thread it held up the
                // terminal's frames). Then every mod renders, on its own queue.
                let snapshot = self.snapshot(), data = self.data, runtimes = Array(self.runtimes.values)
                Self.publishQueue.async {
                    data.publish(snapshot.values())
                    runtimes.forEach { $0.queueRender() }
                }
            }
        }
    }

    private static let publishQueue = DispatchQueue(label: "herdr.mods.publish", qos: .userInitiated)

    /// Made now when no mod kept it current (none ran): a mod starting reads it straight away.
    func publishIfStale() {
        guard runtimes.isEmpty || data.isEmpty else { return }
        // On the publish queue, after any publish still on it (which would undo this one).
        let snapshot = snapshot(), data = data
        Self.publishQueue.sync { data.publish(snapshot.values()) }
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

    private func where_(_ address: String) -> (Space, SpaceTab)? {
        ModSnapshot.where_(address, in: store?.spaces ?? [])
    }

    private var activeSpace: Space? {
        selection.flatMap(where_)?.0 ?? store?.spaces.first
    }

    /// What mods read, as the store has it now: copies of its values, the space names and the
    /// branches known so far (asking for the ones that aren't).
    private func snapshot() -> ModSnapshot {
        let spaces = store?.spaces ?? [], terminals = store?.terminals ?? [:]
        // Where the spaces' and panes' terminals are (as Herdr gives them their branches).
        let placed = spaces.flatMap { $0.tabs.flatMap(\.terminals) }.compactMap { terminals[$0] }.filter(\.isLive)
        let cwds = Set(placed.compactMap(\.cwd) + spaces.compactMap(\.folder))
        return ModSnapshot(spaces: spaces, terminals: terminals,
                           names: Dictionary(uniqueKeysWithValues: spaces.map { ($0.id, store?.displayName($0) ?? $0.name) }),
                           branches: Dictionary(uniqueKeysWithValues: cwds.compactMap { cwd in branch(cwd).map { (cwd, $0) } }),
                           selection: selection, dark: dark, theme: ModTheme.current(dark: dark).json, layout: data.herdrLayout)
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
