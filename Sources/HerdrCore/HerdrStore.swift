import Foundation
import Observation

/// The live world from herdr-core: every terminal, and Herdr's spaces and tabs.
/// Mutated on the main actor only; the client's reader thread hops here.
@MainActor @Observable
public final class HerdrStore {
    public enum Connection: Equatable { case connecting, connected(version: String), failed(String) }

    public private(set) var connection: Connection = .connecting
    /// Every terminal as herdr-core reports it. Views read `model(_:)` and `liveAddresses`
    /// instead: this changes with anything in any terminal.
    public private(set) var terminals: [String: CoreTerminal] = [:] { didSet { syncModels(); mergeSpaces() } }
    @ObservationIgnored private var models: [String: TerminalModel] = [:]
    /// The live terminals' addresses, oldest first. Changes when one starts or ends only.
    public private(set) var liveAddresses: [String] = []

    /// A terminal for views (`TerminalModel`), there for every terminal in `terminals`.
    public func model(_ address: String) -> TerminalModel? { models[address] }

    private func syncModels() {
        for (address, t) in terminals {
            if let model = models[address] { model.update(t) } else { models[address] = TerminalModel(t) }
        }
        for address in models.keys where terminals[address] == nil { models[address] = nil }
        let live = liveTerminals.map(\.address)
        if live != liveAddresses {
            liveAddresses = live
            // A machine's terminals came or went: it connected or dropped.
            let reached = Set(live.compactMap { HerdrDocument.split($0).machine })
            if reached != reachedMachines { reachedMachines = reached; refreshMachines() }
        }
    }
    @ObservationIgnored private var reachedMachines: Set<String> = []
    /// Herdr's spaces and tabs: its document, plus tabs this app started that aren't in the
    /// document yet (shown at once, not after the round trip), plus labelled terminals no tab
    /// holds until they're adopted. Kept, not worked out on each read: every sidebar row
    /// reads it on every redraw.
    public private(set) var spaces: [Space] = []
    private var documentSpaces: [Space] = [] { didSet { mergeSpaces() } }
    private var pendingTabs: [PendingTab] = [] { didSet { mergeSpaces() } }
    /// Windows spaces are being put in (nil: the main one), shown at once, until it's written:
    /// another client may write the document in between, adopting a new space in no window.
    private var placements: [String: String?] = [:] { didSet { mergeSpaces() } }

    /// Other machines herdr-core reaches, by name. Their spaces follow this Mac's in `spaces`.
    public private(set) var machines: [Machine] = [] { didSet { mergeSpaces() } }
    /// Each machine's spaces, from its own core's document: the last one read, kept while
    /// the machine can't be reached.
    private var machineSpaces: [String: [Space]] = [:] { didSet { mergeSpaces() } }
    @ObservationIgnored private var machineVersions: [String: Int] = [:]

    private func mergeSpaces() {
        let placed = Set((documentSpaces + machineSpaces.values.joined()).flatMap { $0.tabs.flatMap(\.terminals) })
        // Not the tabs newShell is starting: it adds them itself, with their window.
        let labelled = HerdrDocument.labelledTabs(Array(terminals.values), placed: placed).filter { !starting.contains($0.tab.id) }
        let pending = pendingTabs + labelled
        // Each machine's tabs started here go with that machine's spaces.
        let on = { (machine: String?) in pending.filter { HerdrDocument.split($0.space).machine == machine } }
        var merged = HerdrDocument.merge(documentSpaces, pending: on(nil))
            + machines.flatMap { HerdrDocument.merge(machineSpaces[$0.name] ?? [], pending: on($0.name)) }
        for i in merged.indices { if let window = placements[merged[i].id] { merged[i].window = window } }
        if merged != spaces { spaces = merged; Hitches.changed("store.spaces") }
    }
    public private(set) var documentVersion: Int = 0
    /// Herdr's document has been read (since connecting): spaces and tabs are in their order.
    public private(set) var documentLoaded = false
    /// Spaces that closed, newest first (File → Open Recent), kept between launches.
    public private(set) var recent: [RecentSpace] = RecentSpace.load()
    /// Tabs being started here: their terminal is in the core before it's in the document,
    /// and it's newShell's to write there, not reconcile's to adopt.
    @ObservationIgnored private var starting: Set<String> = []
    /// Who to tell a started tab's terminal, by tab: as soon as herdr-core's event for it
    /// arrives (with its row), not after the reply, which waits for that redraw.
    @ObservationIgnored private var onStarted: [String: (String) -> Void] = [:]
    /// The last new tab's write into Herdr's document: the next waits for it.
    @ObservationIgnored private var tabWrites: Task<Void, Never>?
    @ObservationIgnored private var reconciling = false
    @ObservationIgnored private var reconcileAgain = false

    @ObservationIgnored public private(set) var client: HcClient?
    @ObservationIgnored private var events = TerminalEvents()

    public init() {}

    public var hcPath: String? { client?.hcPath ?? HcClient.locate() }

    /// Connects (again) and keeps the store in step with the core. A previous connection
    /// is shut down; anything it still reports is ignored.
    public func start() {
        client?.shutdown()
        client = nil
        connection = .connecting
        attempt += 1
        let attempt = attempt
        Task.detached { [weak self] in
            do {
                let client = try HcClient()
                guard let self else { client.shutdown(); return }
                await self.attach(client, attempt: attempt)
            } catch {
                await self?.failAttempt(attempt, "\(error)")
            }
        }
    }

    /// Bumped by every `start()`: a connection that finishes its hello after a newer
    /// `start()` is shut down instead of replacing the newer one.
    @ObservationIgnored private var attempt = 0

    private func failAttempt(_ attempt: Int, _ message: String) {
        if attempt == self.attempt { fail(message) }
    }

    private func fail(_ message: String) { connection = .failed(message) }

    /// Runs `body` on the main actor if `client` is still the current one. Frames are
    /// delivered through the main queue, which keeps their order (a Task per frame wouldn't).
    nonisolated private func onMain(_ client: HcClient, _ body: @escaping @MainActor (HerdrStore) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.client === client else { return }
                body(self)
            }
        }
    }

    private func attach(_ client: HcClient, attempt: Int) async {
        guard attempt == self.attempt else { client.shutdown(); return }
        self.client?.shutdown()
        self.client = client
        events = TerminalEvents()
        documentVersion = 0
        documentLoaded = false
        client.onLost { [weak self] in self?.onMain(client) { $0.fail("lost the connection to herdr-core") } }
        do {
            let sub = try await client.call("events.subscribe", [:])
            guard self.client === client else { return }
            guard let channel = sub["channel"].int.map(UInt32.init) else { throw HcError("subscribe returned no channel") }
            events.reset(snapshot: sub)
            terminals = events.byAddress; Hitches.changed("store.terminals")
            connection = .connected(version: client.version)
            client.route(channel: channel) { [weak self] item in
                self?.onMain(client) { $0.receive(item, from: client, channel: channel) }
            }
            client.credit(channel: channel, bytes: 1 << 20)
            await reloadDocument(from: client)
            await reloadMachines(from: client)
        } catch {
            if self.client === client { fail("\(error)") }
        }
    }

    private func receive(_ item: HcClient.StreamItem, from client: HcClient, channel: UInt32) {
        switch item {
        case .data(let bytes):
            client.credit(channel: channel, bytes: bytes.count)
            let pushed = events.push(bytes)
            if pushed.terminals {
                terminals = events.byAddress; Hitches.changed("store.terminals")
                if !onStarted.isEmpty {
                    for t in terminals.values where t.isLive {
                        if let tab = t.label("herdr.tab"), let tell = onStarted.removeValue(forKey: tab) { tell(t.address) }
                    }
                }
                reconcile()
            }
            // The stream brings other machines' document changes too, without saying whose.
            if pushed.docs {
                Task { await reloadDocument(from: client) }
                for m in machines where m.connected { Task { await reloadDocument(on: m.name, from: client) } }
            }
        case .closed, .lost:
            fail("the event stream ended")
        }
    }

    /// Reloads may overlap and answer out of order: only a reply at least as new as what
    /// we have, from the current connection, is applied.
    private func reloadDocument(from client: HcClient) async {
        guard let doc = try? await client.call("doc.get", ["name": .string(HerdrDocument.name)]),
              self.client === client else { return }
        let version = doc["version"].int ?? 0
        guard version >= documentVersion else { return }
        documentVersion = version
        let before = documentSpaces
        documentSpaces = HerdrDocument.spaces(from: doc["value"])
        // Spaces gone from the document closed (here or in herdr-app): to Open Recent.
        if documentLoaded {
            let open = Set(documentSpaces.map(\.id))
            let closed = before.filter { !open.contains($0.id) && $0.machine == nil }
                .compactMap { s in s.folder.map { RecentSpace(name: s.name, folder: $0) } }
            if !closed.isEmpty { setRecent(RecentSpace.recording(closed, in: recent)) }
        }
        // Herdr has written (or dropped) them: the document is the truth again.
        let known = Set(documentSpaces.flatMap { $0.tabs.map(\.id) })
        pendingTabs.removeAll { known.contains($0.tab.id) || terminals[$0.tab.terminals[0]]?.isLive == false }
        if !documentLoaded { documentLoaded = true; reconcile() }
    }

    /// Reads which machines there are and how they're reached, and the documents of those
    /// that came: when their terminals come or go, a document changed, or the app comes
    /// forward. Not on a timer: a machine that changes without either waits until then.
    public func refreshMachines() {
        guard let client else { return }
        Task { await reloadMachines(from: client) }
    }

    private func reloadMachines(from client: HcClient) async {
        guard let result = try? await client.call("machine.list", [:]), self.client === client else { return }
        let list = Machine.list(from: result)
        let came = list.filter { m in m.connected && machines.first { $0.name == m.name }?.connected != true }
        if list != machines { machines = list }
        let names = Set(list.map(\.name))
        if machineSpaces.keys.contains(where: { !names.contains($0) }) { machineSpaces = machineSpaces.filter { names.contains($0.key) } }
        for m in came { Task { await reloadDocument(on: m.name, from: client) } }
    }

    /// Machines disconnected here (⏏), newest first: Connect to Machine offers them again.
    public private(set) var recentMachines: [RecentMachine] = RecentMachine.load()

    /// Machines being dialed from here (Connect), to show so until the core answers.
    public private(set) var dialing: Set<String> = []

    /// Dials a machine now instead of at its next retry; throws with the core's reason when it
    /// still isn't connected.
    public func connect(_ machine: Machine) async throws {
        guard let client else { throw HcError("not connected") }
        dialing.insert(machine.name)
        defer { dialing.remove(machine.name) }
        // The core waits up to 20 s for an answer from there.
        let answer = Machine(try await client.call("machine.connect", ["machine": .string(machine.name)], timeout: 40))
        await reloadMachines(from: client)
        if let answer, !answer.connected { throw HcError(answer.why ?? "\(machine.name) is \(answer.state)", kind: answer.state) }
    }

    /// ⏏: the core forgets the machine (herdr-core has no disconnect that keeps it); its
    /// terminals keep running there. Kept among the recent machines, to connect again.
    public func disconnect(_ machine: Machine) async throws {
        guard let client else { throw HcError("not connected") }
        _ = try await client.call("machine.rm", ["machine": .string(machine.name)])
        if !machine.via {
            setRecentMachines([RecentMachine(name: machine.name, target: machine.target)] + recentMachines.filter { $0.target != machine.target })
        }
        await reloadMachines(from: client)
    }

    /// Adds a machine ssh reaches by `target`, under `name` (nil: the core names it after
    /// the host). Throws the core's refusal; one that needs a person there (a password, a
    /// new host key, installing herdr-core) has to go through `hc machine add` in a terminal.
    public func addMachine(_ target: String, name: String? = nil) async throws {
        guard let client else { throw HcError("not connected") }
        var params: JSON = ["target": .string(target)]
        if let name { params["name"] = .string(name) }
        _ = try await client.call("machine.add", params)
        setRecentMachines(recentMachines.filter { $0.target != target })
        await reloadMachines(from: client)
    }

    public func forgetRecent(_ machine: RecentMachine) { setRecentMachines(recentMachines.filter { $0 != machine }) }

    private func setRecentMachines(_ list: [RecentMachine]) {
        recentMachines = Array(list.prefix(10))
        RecentMachine.save(recentMachines)
    }

    /// A machine's own document, as `reloadDocument` reads this Mac's.
    private func reloadDocument(on machine: String, from client: HcClient) async {
        guard let doc = try? await client.call("doc.get", ["name": .string(HerdrDocument.name), "on": .string(machine)]),
              self.client === client else { return }
        let version = doc["version"].int ?? 0
        guard version >= machineVersions[machine] ?? 0 else { return }
        machineVersions[machine] = version
        let spaces = HerdrDocument.spaces(from: doc["value"], machine: machine)
        if machineSpaces[machine] != spaces { machineSpaces[machine] = spaces }
        // Tabs started here that its document has now (or that ended) aren't pending any more.
        let known = Set(spaces.flatMap { $0.tabs.map(\.id) })
        pendingTabs.removeAll { known.contains($0.tab.id) || terminals[$0.tab.terminals[0]]?.isLive == false }
    }

    // MARK: Reading

    public var liveTerminals: [CoreTerminal] { Self.live(terminals) }

    /// The live ones of these terminals, oldest first.
    public nonisolated static func live(_ terminals: [String: CoreTerminal]) -> [CoreTerminal] {
        terminals.values.filter(\.isLive).sorted { ($0.raw["created_ms"].double ?? 0) < ($1.raw["created_ms"].double ?? 0) }
    }

    /// Live terminals of this Mac no Herdr tab shows (sub-agents, terminals started
    /// elsewhere), oldest first. Another machine's show only in its tabs, as in Herdr: its
    /// agents' helpers would fill the list.
    public var looseAddresses: [String] {
        let placed = Set(spaces.flatMap { $0.tabs.flatMap(\.terminals) })
        return liveAddresses.filter { !placed.contains($0) && HerdrDocument.split($0).machine == nil }
    }

    public var looseTerminals: [CoreTerminal] {
        let placed = Set(spaces.flatMap { $0.tabs.flatMap(\.terminals) })
        return liveTerminals.filter { !placed.contains($0.address) && HerdrDocument.split($0.address).machine == nil }
    }

    /// The sidebar's order for navigation: spaces → tabs → live terminals, then loose ones.
    public var navGroups: [NavGroup] {
        var groups = spaces.map { space in
            // Every tab, as Herdr numbers them; one without a live terminal stays empty.
            NavGroup(id: space.id, tabs: space.tabs.map { tab in
                NavTab(id: tab.id, terminals: tab.terminals.filter { terminals[$0]?.isLive == true })
            })
        }
        let loose = looseTerminals
        if !loose.isEmpty { groups.append(NavGroup(id: "loose", tabs: loose.map { NavTab(id: "loose:\($0.address)", terminals: [$0.address]) })) }
        return groups
    }

    public var agentAddresses: Set<String> { Set(terminals.values.filter { $0.isLive && $0.agentState != nil }.map(\.address)) }

    /// A space nobody named is called after where it is, as Herdr does; herdr-app writes
    /// that as each terminal's `where` label ("myrepo / 2").
    public func displayName(_ space: Space) -> String {
        if !space.name.isEmpty { return space.name }
        for address in space.tabs.flatMap(\.terminals) {
            if let w = terminals[address]?.label("where"), let name = w.components(separatedBy: " / ").first, !name.isEmpty {
                return name
            }
        }
        if let folder = space.folder { return (folder as NSString).lastPathComponent }
        return "Space"
    }

    /// The most urgent agent state among these terminals, as Herdr shows them:
    /// blocked > done > working > idle.
    public func state(of addresses: [String]) -> AgentState? {
        addresses.compactMap { terminals[$0]?.shownState }.min()
    }

    /// Someone is looking at this terminal: record its turn as seen (`herdr.seen`), as
    /// herdr-app does, so a finished agent stops asking for attention in every client.
    public func markSeen(_ address: String) {
        guard let t = terminals[address], t.needsSeen, let turn = t.turn, let client else { return }
        Task { _ = try? await client.call("terminal.label", ["terminal": .string(address), "labels": ["herdr.seen": .string(String(turn))]]) }
    }

    // MARK: Acting

    /// Starts a shell in a new Herdr tab of `space` (a new space when nil), labelled as Herdr
    /// labels its terminals, and writes the tab into Herdr's document.
    /// `folder`: where the shell starts (default: the space's folder, else where its last tab is).
    /// `argv`: what to run (an agent, `KnownAgents.argv`); nil: herdr-core's shell.
    /// `started`: told the terminal's address as soon as it shows (before this returns).
    /// `machine`: for a new space (space nil), the machine it goes on (nil: this Mac); a
    /// space's own machine otherwise. There, it starts in that machine's shell, in its home
    /// unless a folder is known; `line` is a command for that shell (an agent), as `argv`
    /// can only name this Mac's programs. `window`: for a new space, the window it shows in
    /// (nil: the main window).
    public func newShell(in space: Space?, on machine: String? = nil, folder: String? = nil, name: String = "",
                         argv: [String]? = nil, line: String? = nil, window: String? = nil,
                         started: ((String) -> Void)? = nil) async throws -> String {
        guard let client else { throw HcError("not connected") }
        let machine = space.map(\.machine) ?? machine
        let cwd = folder ?? space.flatMap { s in s.folder ?? s.tabs.last?.terminals.first.flatMap { terminals[$0]?.cwd } }
            ?? (machine == nil ? FileManager.default.homeDirectoryForCurrentUser.path : nil)
        // Herdr's ids as that machine's document has them; here with `<machine>/` in front.
        let spaceID = space.map { HerdrDocument.split($0.id).id } ?? HerdrDocument.newId("sp"), tabID = HerdrDocument.newId("tb")
        let here = { (id: String) in machine.map { "\($0)/\(id)" } ?? id }
        let labels: JSON = ["herdr.space": .string(spaceID), "herdr.tab": .string(tabID)]
        let env: JSON = ["TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "herdr"]
        var params: JSON = ["keep": true, "labels": labels, "env": env]
        if let cwd { params["cwd"] = .string(cwd) }
        if let machine { params["on"] = .string(machine) }
        if let argv { params["argv"] = .array(argv.map(JSON.string)) }
        if let line { params["line"] = .string(line) }
        starting.insert(tabID)
        onStarted[tabID] = started
        let result: JSON
        do { result = try await client.call("terminal.run", params) } catch {
            starting.remove(tabID); onStarted[tabID] = nil; throw error
        }
        guard let address = result["address"].string else {
            starting.remove(tabID); onStarted[tabID] = nil; throw HcError("terminal.run returned no address")
        }
        // Show it now: a provisional record until herdr-core's `created` event (the full
        // one) arrives, and a pending tab until Herdr writes it into its document.
        var record: JSON = ["address": .string(address), "state": "live", "labels": labels,
                            "created_ms": .number(Date().timeIntervalSince1970 * 1000)]
        if let cwd { record["cwd"] = .string(cwd) }
        events.provisional(record)
        terminals = events.byAddress; Hitches.changed("store.terminals")
        let window = space == nil ? window : nil
        if let window { placements[here(spaceID)] = window }
        pendingTabs.append(PendingTab(space: here(spaceID), folder: cwd, tab: SpaceTab(id: here(tabID), name: "", index: 0, terminals: [address]),
                                      window: window))
        onStarted.removeValue(forKey: tabID)?(address)
        // Shown and selectable now; Herdr's document follows (reconcile adopts it if this fails),
        // one tab after the other: ⌘T held starts many, and racing writes would put them in
        // the order they won, not the order they were made.
        let before = tabWrites
        let local = HerdrDocument.split(address).id
        tabWrites = Task {
            await before?.value
            defer { starting.remove(tabID); placements[here(spaceID)] = nil; reconcile() }
            try? await editDocument(on: machine) {
                let added = HerdrDocument.adding(terminal: local, tab: tabID, space: spaceID, folder: cwd ?? "", name: name, window: window, in: $0) ?? $0
                // Another client (herdr-app, another window's app) may have adopted it first,
                // from its labels: in no window then.
                guard let window else { return added }
                return HerdrDocument.placing(spaces: [spaceID], in: window, in: added) ?? added
            }
        }
        return address
    }

    /// Starts a shell in `folder` in a new space (Herdr's `space.new`), named as Herdr names
    /// it: after the folder or its repo.
    public func newSpace(folder: String, name: String = "", window: String? = nil, started: ((String) -> Void)? = nil) async throws -> String {
        try await newShell(in: nil, folder: folder, name: name, window: window, started: started)
    }

    /// Opens a closed space again, as Herdr does from its recent spaces: a new space in its
    /// folder, with its name, and a fresh shell.
    public func reopen(_ space: RecentSpace, window: String? = nil, started: ((String) -> Void)? = nil) async throws -> String {
        let address = try await newSpace(folder: space.folder, name: space.name, window: window, started: started)
        setRecent(recent.filter { $0 != space })
        return address
    }

    public func clearRecent() { setRecent([]) }

    private func setRecent(_ list: [RecentSpace]) {
        recent = list
        RecentSpace.save(list)
    }

    /// Closes a tab as Herdr's `tab.close` does: out of the document (its space too, when it
    /// was the last), and its terminals ended. A terminal no tab holds is only ended.
    public func closeTab(id tabID: String?, terminals addresses: [String]) async throws {
        guard let client else { throw HcError("not connected") }
        if let tabID {
            pendingTabs.removeAll { $0.tab.id == tabID }
            let (machine, id) = HerdrDocument.split(tabID)
            try await editDocument(on: machine) { HerdrDocument.removing(tab: id, in: $0) }
        }
        for address in addresses { _ = try await client.call("terminal.kill", ["terminal": .string(address)]) }
    }

    /// Closes a space as Herdr's `space.close`: out of the document (so into Open Recent), and
    /// its terminals ended.
    public func closeSpace(id: String, terminals addresses: [String]) async throws {
        guard let client else { throw HcError("not connected") }
        pendingTabs.removeAll { $0.space == id }
        let (machine, local) = HerdrDocument.split(id)
        try await editDocument(on: machine) { HerdrDocument.removing(space: local, in: $0) }
        for address in addresses { _ = try await client.call("terminal.kill", ["terminal": .string(address)]) }
    }

    /// Moves a tab, within its space or to another. Its terminals get the new space's
    /// `herdr.space` label too, so they'd stay there should the document ever lose them.
    /// Only within a machine: each keeps its own spaces, and its terminals run there.
    public func moveTab(_ id: String, to space: String, at index: Int?) async throws {
        guard let client else { throw HcError("not connected") }
        let (machine, tab) = HerdrDocument.split(id), (spaceMachine, target) = HerdrDocument.split(space)
        guard machine == spaceMachine else { throw HcError("a tab stays on its machine") }
        var moved: JSON?
        try await editDocument(on: machine) { value in
            moved = HerdrDocument.moving(tab: tab, to: target, at: index, in: value)
            return moved
        }
        let addresses = moved.map { HerdrDocument.spaces(from: $0, machine: machine).flatMap(\.tabs).first { $0.id == id }?.terminals ?? [] } ?? []
        for t in addresses {
            _ = try? await client.call("terminal.label", ["terminal": .string(t), "labels": ["herdr.space": .string(target)]])
        }
    }

    /// Moves a tab into a new space of its own, in its first terminal's folder, shown in
    /// `window` (nil: the main window).
    public func moveTabToNewSpace(_ id: String, window: String? = nil) async throws {
        guard let client else { throw HcError("not connected") }
        let tab = spaces.flatMap(\.tabs).first { $0.id == id }
        let (machine, local) = HerdrDocument.split(id)
        // Where its terminal is, else its space's folder; this Mac's home is no other machine's.
        let folder = tab?.terminals.first.flatMap { terminals[$0]?.cwd }
            ?? spaces.first { $0.tabs.contains { $0.id == id } }?.folder
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let space = HerdrDocument.newId("sp"), shown = machine.map { "\($0)/\(space)" } ?? space
        placements[shown] = window
        defer { placements[shown] = nil }
        try await editDocument(on: machine) { HerdrDocument.moving(tab: local, toNewSpace: space, folder: folder, window: window, in: $0) }
        for t in tab?.terminals ?? [] {
            _ = try? await client.call("terminal.label", ["terminal": .string(t), "labels": ["herdr.space": .string(space)]])
        }
    }

    /// Shows spaces in `window` (nil: the main window), in each one's machine's document.
    public func place(spaces ids: [String], in window: String?) async throws {
        for id in ids { placements[id] = window }
        defer { for id in ids { placements[id] = nil } }
        for (machine, local) in Dictionary(grouping: ids.map(HerdrDocument.split), by: \.machine) {
            let local = Set(local.map(\.id))
            try await editDocument(on: machine) { HerdrDocument.placing(spaces: local, in: window, in: $0) }
        }
    }

    /// Names a space or tab (empty: Herdr's own name again).
    public func rename(_ id: String, to name: String) async throws {
        let (machine, local) = HerdrDocument.split(id)
        try await editDocument(on: machine) { HerdrDocument.renaming(local, to: name, in: $0) }
    }

    /// Names the pane showing a terminal (empty: the program's title again).
    public func renamePane(of terminal: String, to name: String) async throws {
        let (machine, local) = HerdrDocument.split(terminal)
        try await editDocument(on: machine) { HerdrDocument.renaming(pane: local, to: name, in: $0) }
    }

    // MARK: Herdr's document

    /// Changes Herdr's document as herdr-app does, so herdr-mac never needs herdr-app running:
    /// read it, change it, write it with the version read. When someone else (herdr-app,
    /// another window) wrote in between, the core refuses (`conflict`) and it starts over
    /// from their version; a running herdr-app takes the new one. `change` returns nil when
    /// there's nothing to do (someone got there first). `machine`: another machine's own
    /// document (nil: this Mac's), in that machine's ids.
    func editDocument(on machine: String? = nil, _ change: (JSON) -> JSON?) async throws {
        guard let client else { throw HcError("not connected") }
        var which: JSON = ["name": .string(HerdrDocument.name)]
        if let machine { which["on"] = .string(machine) }
        for _ in 0..<5 {
            let doc = try await client.call("doc.get", which)
            guard let version = doc["version"].int else { throw HcError("Herdr's document has no version") }
            let current = doc["value"].isNull ? JSON.object(["spaces": .array([])]) : doc["value"]
            guard let changed = change(current), changed != current else { return }
            var write = which
            write["version"] = .number(Double(version))
            write["value"] = changed
            do {
                _ = try await client.call("doc.set", write)
            } catch let error as HcError where error.kind == "conflict" {
                continue
            }
            if let machine { await reloadDocument(on: machine, from: client) } else { await reloadDocument(from: client) }
            return
        }
        throw HcError("Herdr's document kept changing; try again")
    }

    /// Keeps the document true to the core, as herdr-app's `reconcile` does: panes whose
    /// program exited or was killed (or whose terminal is gone) close, and live terminals
    /// labelled with a Herdr space that no tab shows are adopted there. A lost terminal
    /// (the core restarted) keeps its pane: the core brings it back.
    func reconcile() {
        guard documentLoaded, let client else { return }
        guard !reconciling else { reconcileAgain = true; return }
        reconciling = true
        Task {
            defer {
                reconciling = false
                if reconcileAgain { reconcileAgain = false; reconcile() }
            }
            let shown = Set(documentSpaces.flatMap { $0.tabs.flatMap(\.terminals) })
            var ended: Set<String> = []
            for address in shown where !address.contains("/") && terminals[address]?.isLive != true && !isPending(address) {
                if let t = terminals[address] {
                    if ["exited", "killed"].contains(t.raw["reason"].string ?? "") { ended.insert(address) }
                } else if let error = await lookupError(address, client), error.kind == "not_found" {
                    ended.insert(address)
                }
            }
            if !ended.isEmpty {
                try? await editDocument { HerdrDocument.removing(terminals: ended, in: $0) }
            }
            for t in liveTerminals where !shown.contains(t.address) && !t.address.contains("/") {
                guard let space = t.label("herdr.space"), !space.isEmpty else { continue }
                if let started = t.label("herdr.tab"), starting.contains(started) { continue }
                let tab = t.label("herdr.tab").flatMap { $0.isEmpty ? nil : $0 } ?? HerdrDocument.newId("tb")
                if t.raw["keep"].bool != true {
                    _ = try? await client.call("terminal.keep", ["terminal": .string(t.address), "keep": true])
                }
                let folder = t.raw["foreground"]["cwd"].string ?? t.cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
                try? await editDocument { HerdrDocument.adding(terminal: t.address, tab: tab, space: space, folder: folder, in: $0) }
            }
        }
    }

    private func lookupError(_ address: String, _ client: HcClient) async -> HcError? {
        do { _ = try await client.call("terminal.get", ["terminal": .string(address)]); return nil }
        catch let error as HcError { return error }
        catch { return nil }
    }

    /// Whether `address` was just started here and Herdr hasn't placed it yet.
    public func isPending(_ address: String) -> Bool { pendingTabs.contains { $0.tab.terminals.contains(address) } }
}

/// Applies `events.subscribe` lines to a terminal list, as herdr-app's `hc::Events` does.
struct TerminalEvents {
    private(set) var byAddress: [String: CoreTerminal] = [:]
    private var seq: Double = 0
    private var lines = LineDecoder()

    struct Pushed { var terminals = false, docs = false }

    /// A terminal we started, before its `created` event: kept until that (or the
    /// snapshot after a `missed`) replaces it.
    mutating func provisional(_ record: JSON) {
        let t = CoreTerminal(record)
        if byAddress[t.address] == nil { byAddress[t.address] = t }
    }

    mutating func reset(snapshot: JSON) {
        seq = snapshot["seq"].double ?? 0
        byAddress = Dictionary((snapshot["terminals"].array ?? []).map { (CoreTerminal($0).address, CoreTerminal($0)) },
                               uniquingKeysWith: { $1 })
    }

    mutating func push(_ bytes: Data) -> Pushed {
        var pushed = Pushed()
        for line in lines.push(bytes) {
            let p = line["params"]
            switch line["method"].string {
            case "missed":
                reset(snapshot: p)
                pushed = Pushed(terminals: true, docs: true)
            case "event":
                if let s = p["seq"].double { guard s > seq else { continue }; seq = s }
                if p["type"].string == "doc" { pushed.docs = true } else { pushed.terminals = apply(p) || pushed.terminals }
            default:
                break
            }
        }
        return pushed
    }

    private mutating func apply(_ p: JSON) -> Bool {
        guard let kind = p["type"].string, let address = p["terminal"].string else { return false }
        let data = p["data"]
        let whole: JSON? = switch kind {
        case "created", "restarted": data
        case "labels": data["record"].isNull ? nil : data["record"]
        default: nil
        }
        if let whole {
            byAddress[address] = CoreTerminal(whole)
            return true
        }
        guard var t = byAddress[address]?.raw else { return false }
        func set(_ keys: [String]) { for k in keys { t[k] = data[k] } }
        switch kind {
        case "removed":
            byAddress[address] = nil
            return true
        case "finished", "lost":
            set(["reason", "exit_code", "signal", "finished_ms"])
            t["state"] = kind == "lost" ? "live" : "finished"
            if kind == "lost" { t["pid"] = .null }
            t["foreground"] = .null
        case "status": set(["status", "records", "reported"])
        case "turn": set(["turn"])
        case "title": set(["title"])
        case "labels": set(["labels"])
        case "keep": set(["keep"])
        case "size":
            // Every resize step of a window showing it: kept, but not announced as a change.
            // Nothing shows cols and rows, and announcing it re-rendered every mod per step.
            set(["cols", "rows"])
            byAddress[address] = CoreTerminal(t)
            return false
        case "foreground": t["foreground"] = data
        default: return false
        }
        byAddress[address] = CoreTerminal(t)
        return true
    }
}
