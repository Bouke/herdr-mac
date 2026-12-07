import HerdrCore
import SwiftUI
import TerminalKit

struct ContentView: View {
    /// This window's id (`Windows`).
    let window: String
    @Environment(HerdrStore.self) private var store
    @Environment(Look.self) private var look
    @Environment(ModHost.self) private var mods
    @Bindable private var prefs = Prefs.shared
    /// The spaces folded in the sidebar (Sidebar keeps them); next and previous pass them over.
    private var folded: Set<String> { Set(prefs.collapsedSpaces.split(separator: " ").map(String.init)) }
    @SceneStorage("selection") private var selection: String?
    @State private var detached: Set<String> = []
    @State private var attachGeneration = 0
    @State private var error: String?
    @State private var didApplyLaunchSelection = false
    @State private var memory = NavMemory()
    @State private var windowID = UUID()
    @State private var closing: CloseRequest?
    @State private var pickingFolder = false
    @State private var connectingMachine = false
    /// A space, tab or session being renamed in the sidebar (the terminal leaves the keyboard to it).
    @State private var renaming: Renaming?
    @State private var confirmingUpdate = false
    @State private var showingUpdateMessage = false
    private let updater = Updater.shared
    private var windows = Windows.shared

    init(window: String) { self.window = window }

    /// The spaces this window shows (`Windows.home`).
    private var spaces: [Space] { store.spaces.filter { windows.home(of: $0) == window } }
    /// Whether it shows what has no window: terminals no tab holds.
    private var showsLoose: Bool { windows.fallback == window }
    /// Its window id for a new space (nil: the main window, as Herdr writes it).
    private var newSpaceWindow: String? { window == Windows.main ? nil : window }

    private func isMine(_ address: String) -> Bool { windows.home(ofTerminal: address, in: store.spaces) == window }

    /// Herdr's order of tabs to go through, for this window's spaces.
    private var navGroups: [NavGroup] {
        let ids = Set(spaces.map(\.id))
        return store.navGroups.filter { ids.contains($0.id) || ($0.id == "loose" && showsLoose) }
    }

    struct CloseRequest {
        /// A whole space (its name), else a tab.
        var space: (id: String, name: String, tabs: Int)? = nil
        let tabID: String?
        let terminals: [String]
        let busy: String
        let after: String?
    }

    var body: some View {
        let _ = Hitches.rebuilt("ContentView")
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 400)
        } detail: {
            detail
        }
        .modifier(WindowTitle(terminal: selectedTerminal))
        .inspector(isPresented: $prefs.showMods) {
            // Kept while closed (as SwiftUI keeps it, and Herdr keeps a hidden mod running),
            // so it opens at once; its mod's trees wait while it's closed (`ModSlot`).
            ModPanel()
                .inspectorColumnWidth(min: 280, ideal: 380, max: 640)
        }
        .onChange(of: selection, initial: true) { _, address in
            mods.selection = address
            mods.select = { selection = $0 }
        }
        .onChange(of: look.dark, initial: true) { _, dark in mods.dark = dark }
        .alert("Update HerdrMac to \(updater.available?.version ?? "")?", isPresented: $confirmingUpdate, presenting: updater.available) { _ in
            Button("Restart Now") { updater.install() }.keyboardShortcut(.defaultAction)
            Button("Later", role: .cancel) {}
        } message: { release in
            Text(release.notes.isEmpty ? "HerdrMac restarts with the new version; your terminals keep running." : release.notes)
        }
        .alert("HerdrMac", isPresented: $showingUpdateMessage) {
            Button("OK") { updater.message = nil }
        } message: { Text(updater.message ?? "") }
        // Read here, in the view's update, so SwiftUI notices (a read only inside a Binding's
        // getter isn't observed: the alert never came up).
        .onChange(of: updater.message) { _, m in showingUpdateMessage = m != nil }
        .onChange(of: updater.askToInstall) { _, ask in
            if ask { confirmingUpdate = true; updater.askToInstall = false }
        }
        .modifier(WindowToolbar(confirmingUpdate: $confirmingUpdate))
        .alert("Something went wrong", isPresented: .constant(error != nil), presenting: error) { _ in
            Button("OK") { error = nil }
        } message: { Text($0) }
        .onChange(of: store.spaces) { selectFirstIfNeeded() }
        .onChange(of: windows.open) { selectFirstIfNeeded() }
        // Its last space moved to another window or closed: as Safari's window with its last tab.
        .onChange(of: spaces.isEmpty) { was, now in
            if !was, now, window != Windows.main { windows.nsWindow(window)?.close() }
        }
        .onChange(of: store.documentLoaded) { selectFirstIfNeeded() }
        // The shown terminal ended (ctrl+D, exit, killed): on, as ⌘W does.
        .onChange(of: store.liveAddresses) { selectFirstIfNeeded() }
        // Looking at a finished agent marks it seen, as in Herdr: on selecting it, when it
        // finishes while shown, and when the app comes forward with it shown.
        .onChange(of: selectedTerminal?.needsSeen) { markSelectedSeen() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            markSelectedSeen()
            // Other machines come and go without a word: looked at again when the app comes forward.
            store.refreshMachines()
        }
        .onChange(of: selection, initial: true) { _, address in
            // Another row picked while renaming: the name typed so far is kept (RenameField).
            if renaming != nil { renaming = nil }
            if let address { UserDefaults.standard.set(address, forKey: shownKey) }
            markSelectedSeen()
            if let address { memory.note(address, in: navGroups) }
        }
        // A clicked notification shows its terminal.
        // A session link shows its terminal, in this window rather than a new one.
        .onOpenURL { url in
            guard let address = SessionLink.terminal(in: url, scheme: Links.scheme) else { return }
            if store.terminals[address]?.isLive == true { show(address) } else { Links.wanted = address }
        }
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onReceive(NotificationCenter.default.publisher(for: Alerts.showTerminal)) { note in
            // In the window it belongs to only.
            if let address = note.object as? String, store.terminals[address]?.isLive == true, isMine(address) {
                selection = address
                windows.nsWindow(window)?.makeKeyAndOrderFront(nil)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Windows.select)) { note in
            if let wanted = note.object as? Windows.Selection, wanted.window == window { show(wanted.address) }
        }
        .focusedSceneValue(\.navigate, Navigate(window: windowID, run: navigate))
        .focusedSceneValue(\.windowActions, WindowActions(window: windowID, newTabAgent: shownAgent, machine: selectedSpace?.machine,
                                                           newTab: newTabLikeShown, newTerminal: newTerminal,
                                                           newTabWith: { newShell(in: selectedSpace, agent: $0) },
                                                           newSpace: { pickingFolder = true }, closeTab: { requestCloseTab() },
                                                           openRecent: openRecent, rename: startRename,
                                                           connectMachine: { connectingMachine = true }))
        .sheet(isPresented: $connectingMachine) { ConnectMachineSheet(inTerminal: runHc) }
        // New Space…: the native folder picker, starting next to the folder you're in.
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { newSpace(url.path) }
        }
        .fileDialogDefaultDirectory(selectedTerminal?.cwd.map { URL(fileURLWithPath: $0).deletingLastPathComponent() })
        .onAppear { DebugHarness.navigate = navigate; DebugHarness.store = store; _ = InstalledAgents.shared; selectFirstIfNeeded() }
        .background(WindowKeys(selection: selection, navigate: navigate, closeTab: { requestCloseTab() },
                               newTab: newTabLikeShown, newTerminal: newTerminal, newSpace: { pickingFolder = true },
                               rename: startRename))
        .alert(closing?.space.map { "Close “\($0.name)”?" } ?? "Close this tab?",
               isPresented: Binding(get: { closing != nil }, set: { if !$0 { closing = nil } }),
               presenting: closing) { request in
            Button(request.space == nil ? "Close Tab" : "Close Space", role: .destructive) { close(request) }.keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(closeMessage(request))
        }
    }

    private func closeMessage(_ r: CloseRequest) -> String {
        guard let space = r.space else { return "\(r.busy) is still running here and will be stopped." }
        let tabs = space.tabs == 1 ? "Its tab closes" : "Its \(space.tabs) tabs close"
        let running = r.busy.isEmpty ? "" : "; \(r.busy) will be stopped"
        return "\(tabs)\(running). It stays under File → Open Recent."
    }

    private func markSelectedSeen() {
        guard NSApp.isActive, let selection else { return }
        store.markSeen(selection)
    }

    /// ⌘W closes the tab, carefully: a tab where only shells run
    /// closes at once; one running a program (claude, vim...) asks first.
    /// `address`: the tab showing it (a row's menu); nil: the one shown.
    private func requestCloseTab(_ address: String? = nil) {
        guard let target = address ?? selection else { return }
        let tab = store.spaces.flatMap(\.tabs).first { $0.terminals.contains(target) }
        let terminals = (tab?.terminals ?? [target]).filter { store.terminals[$0]?.isLive == true }
        let busy = terminals.compactMap { store.terminals[$0] }.filter { !$0.isShell }
        let names = Array(Set(busy.map { $0.agentApp ?? $0.program ?? $0.address })).sorted().joined(separator: ", ")
        // Back to the terminal shown before this one; never having left it, the next tab in
        // the sidebar, else the previous.
        let inTab = Set(terminals)
        // Another tab than the one shown: the shown one stays.
        let after = selection.map(inTab.contains) == false ? nil : memory.previous(excluding: inTab) { store.terminals[$0]?.isLive == true && isMine($0) }
            ?? [Navigation.tabNext, .tabPrev].lazy.compactMap {
                Navigator.target($0, from: target, groups: navGroups, agents: [], memory: memory, folded: folded)
            }.first { !inTab.contains($0) }
        let request = CloseRequest(tabID: tab?.id, terminals: terminals, busy: names, after: after)
        if busy.isEmpty { close(request) } else { closing = request }
    }

    private func close(_ request: CloseRequest) {
        closing = nil
        if let after = request.after { selection = after }
        Task {
            do {
                if let space = request.space { try await store.closeSpace(id: space.id, terminals: request.terminals) }
                else { try await store.closeTab(id: request.tabID, terminals: request.terminals) }
            } catch { self.error = "Couldn't close it: \(error)" }
        }
    }

    /// Closes a space with its tabs (Herdr's `space.close`); always asks, as Herdr does.
    private func requestCloseSpace(_ space: Space) {
        let terminals = space.tabs.flatMap(\.terminals).filter { store.terminals[$0]?.isLive == true }
        let busy = terminals.compactMap { store.terminals[$0] }.filter { !$0.isShell }
        let names = Array(Set(busy.map { $0.agentApp ?? $0.program ?? $0.address })).sorted().joined(separator: ", ")
        let inSpace = Set(terminals)
        let after = selection.map(inSpace.contains) == true
            ? memory.previous(excluding: inSpace) { store.terminals[$0]?.isLive == true && isMine($0) }
                ?? spaces.flatMap { $0.tabs.flatMap(\.terminals) }.first { !inSpace.contains($0) && store.terminals[$0]?.isLive == true }
            : nil
        closing = CloseRequest(space: (space.id, store.displayName(space), space.tabs.count), tabID: nil,
                               terminals: terminals, busy: names, after: after)
    }

    /// Runs a switching command (tab/space/agent next, previous, N) from the Go menu. An
    /// agent in another window shows there.
    private func navigate(_ nav: Navigation) {
        if let target = Navigator.target(nav, from: selection, groups: navGroups,
                                         agents: store.agentAddresses, memory: memory, folded: folded) {
            show(target)
        }
    }

    @ViewBuilder private var detail: some View {
        switch store.connection {
        case .failed(let message):
            ContentUnavailableView {
                Label("herdr-core is not reachable", systemImage: "bolt.horizontal.circle")
            } description: { Text(message) } actions: {
                Button("Try Again") { store.start() }
            }
        case .connecting:
            ProgressView("Connecting to herdr-core…")
        case .connected:
            if let address = selection, store.liveAddresses.contains(address), let terminal = store.model(address), let hc = store.hcPath {
                if detached.contains(address) {
                    ContentUnavailableView {
                        Label("Detached from \(terminal.displayName)", systemImage: "rectangle.portrait.and.arrow.right")
                    } description: {
                        Text("The terminal keeps running in herdr-core.")
                    } actions: {
                        Button("Reattach") { detached.remove(address); attachGeneration += 1 }
                            .buttonStyle(.glassProminent)
                    }
                } else {
                    // Every tab's terminals stay attached, hidden: switching shows them at once,
                    // with no new process, connection or history to replay.
                    ZStack {
                        ForEach(kept(address), id: \.self) { kept in
                            TerminalView(address: kept, hcPath: hc, observe: Self.watchOnly(kept), active: kept == address,
                                         keyboard: renaming == nil, cwd: { store.terminals[kept]?.cwd }) {
                                detached.insert(kept)
                            }
                            .id("\(kept)#\(attachGeneration)")
                            .opacity(kept == address ? 1 : 0)
                            .allowsHitTesting(kept == address)
                        }
                    }
                    .ignoresSafeArea(.container, edges: .bottom)
                }
            } else {
                ContentUnavailableView("No terminal selected", systemImage: "terminal",
                                       description: Text("Pick one in the sidebar, or press ⌘T for a new shell."))
            }
        }
    }

    /// `HERDR_MAC_ONLY_TYPE_IN=t56,t57`: every other terminal is shown watch-only, so
    /// automated tests can never type into (or resize) the person's own sessions.
    static func watchOnly(_ address: String) -> Bool {
        #if DEBUG
        guard let only = ProcessInfo.processInfo.environment["HERDR_MAC_ONLY_TYPE_IN"] else { return false }
        return !only.split(separator: ",").contains(Substring(address))
        #else
        return false
        #endif
    }

    /// The shown terminal, as views read it (its own facts, not every terminal's).
    private var selectedTerminal: TerminalModel? { selection.flatMap(store.model) }

    private var selectedSpace: Space? {
        let spaces = spaces
        guard let selection else { return spaces.first }
        return spaces.first { $0.tabs.contains { $0.terminals.contains(selection) } } ?? spaces.first
    }

    /// The terminal shown last, to show again after a restart. A test copy (with the
    /// harness's HERDR_MAC_ONLY_TYPE_IN) keeps its own, so it never moves the person's.
    static let shownKey = ProcessInfo.processInfo.environment["HERDR_MAC_ONLY_TYPE_IN"] == nil
        ? "HerdrMac Shown Terminal" : "HerdrMac Shown Terminal (test)"
    /// This window's: each shows its own again.
    private var shownKey: String { window == Windows.main ? Self.shownKey : "\(Self.shownKey) \(window)" }

    private func selectFirstIfNeeded() {
        // Following a dragged tab: it shows that tab's terminal.
        if let ghost = windows.ghost, ghost.window == window {
            if selection != ghost.terminal { selection = ghost.terminal }
            return
        }
        // A link asked for it before it was here (launching, or just started by another app).
        if let wanted = Links.wanted, store.terminals[wanted]?.isLive == true {
            Links.wanted = nil
            selection = wanted
            return
        }
        #if DEBUG
        // `--select <address>` on launch picks a terminal (for testing).
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--select"), i + 1 < args.count, store.terminals[args[i + 1]] != nil, selection != args[i + 1],
           !didApplyLaunchSelection {
            didApplyLaunchSelection = true
            selection = args[i + 1]
            return
        }
        #endif
        // Keep a live selection, and one just started here (its created event may not have
        // arrived when Herdr's document changes): ⌘T used to jump back to the first terminal.
        // Moved to another window: no longer this one's to show.
        if let selection, store.terminals[selection]?.isLive == true || store.isPending(selection), isMine(selection) { return }
        // Gone (it ended, closed elsewhere, or moved to another window): back to the terminal
        // shown before it, as ⌘W does; else the first one.
        let gone = selection
        // Starting up: terminals come before Herdr's document; pick once it's read, or the
        // list reorders under the selection and keeps its place, not its row.
        if gone == nil && !store.documentLoaded { return }
        if let gone { detached.remove(gone) }
        // Launching: the terminal shown when the app quit, as Herdr keeps it in view.json.
        if gone == nil, let last = UserDefaults.standard.string(forKey: shownKey), store.terminals[last]?.isLive == true, isMine(last) {
            selection = last
            return
        }
        let live = { (address: String) in store.terminals[address]?.isLive == true }
        selection = memory.previous(excluding: Set([gone].compactMap { $0 })) { live($0) && isMine($0) }
            ?? spaces.lazy.flatMap { $0.tabs.flatMap(\.terminals) }.first(where: live)
            ?? (showsLoose ? store.looseAddresses.first : nil)
    }

    /// As Herdr: every tab's terminals stay attached (only the shown one draws), so switching
    /// is instant and a program's images survive; plus the shown one, wherever it is.
    private func kept(_ shown: String) -> [String] {
        let live = Set(store.liveAddresses)
        let inTabs = spaces.flatMap { $0.tabs.flatMap(\.terminals) }.filter { live.contains($0) && !detached.contains($0) }
        return Set(inTabs + [shown]).sorted() // stable order: views keep their place in the stack
    }

    private func newSpace(_ folder: String) {
        Task {
            do { _ = try await store.newSpace(folder: folder, window: newSpaceWindow) { show($0) } }
            catch { self.error = "Couldn't start the space: \(error)" }
        }
    }

    /// Herdr's tab.rename, space.rename, pane.rename for what's shown: named in the sidebar.
    private func startRename(_ command: String) {
        guard let selection else { return }
        let space = store.spaces.first { $0.tabs.contains { $0.terminals.contains(selection) } }
        let tab = space?.tabs.first { $0.terminals.contains(selection) }
        switch command {
        case "tab.rename": renaming = tab.map { .tab($0.id) }
        case "space.rename": renaming = space.map { .space($0.id) }
        default: renaming = .pane(selection)
        }
    }

    private func openRecent(_ space: RecentSpace) {
        Task {
            do { _ = try await store.reopen(space, window: newSpaceWindow) { show($0) } }
            catch { self.error = "Couldn't open the space: \(error)" }
        }
    }

    private var sidebar: Sidebar {
        Sidebar(spaces: spaces, window: window, showsLoose: showsLoose,
                selection: $selection, renaming: $renaming, closeTab: { address in requestCloseTab(address) },
                newTab: { space, agent in newShell(in: space, agent: agent) }, closeSpace: { space in requestCloseSpace(space) },
                inTerminal: runHc, newSpaceOn: { machine in
                    // This Mac's: in a folder picked, as New Space… (⌘N); another's: in its home.
                    if let machine { newShell(in: nil, on: machine) } else { pickingFolder = true }
                })
    }

    /// The agent in the shown tab, if one runs there.
    private var shownAgent: KnownAgent? {
        // On another machine it runs there, so it's installed there, whatever this Mac has.
        let elsewhere = selectedTerminal.map { HerdrDocument.split($0.address).machine != nil } ?? false
        return KnownAgents.running(app: selectedTerminal?.agentApp, among: elsewhere ? installedAgents.known : installedAgents.agents)
    }
    @State private var installedAgents = InstalledAgents.shared

    /// ⌘T: a tab like the one shown. Its agent again, where the space is (a fresh session of
    /// the same work); else a terminal where the shown one is now.
    private func newTabLikeShown() {
        if let agent = shownAgent { newShell(in: selectedSpace, agent: agent) }
        else { newTerminal() }
    }

    /// ⇧⌘T (Herdr's terminal.open): a terminal where the shown one is now.
    private func newTerminal() {
        newShell(in: selectedSpace, folder: selectedTerminal?.cwd)
    }

    /// Shows a terminal, into the way back at once: ⌘T pressed quickly can select two before
    /// the window redraws, and onChange(of: selection) sees the last only (closing them one
    /// by one then skipped one). One of another window's shows there.
    private func show(_ address: String) {
        // Just started (pending) in this window's space, or a new space made here.
        guard isMine(address) || !store.spaces.contains(where: { $0.tabs.contains { $0.terminals.contains(address) } }) else {
            return windows.reveal(address, store: store)
        }
        selection = address
        memory.note(address, in: navGroups)
    }

    /// `hc` with these arguments in a new tab of this Mac, in the person's shell, for what asks
    /// them something (a password, a new host key). The tab closes when it's done; when it
    /// fails, the shell stays to show why.
    private func runHc(_ title: String, _ args: [String]) {
        guard let hc = store.hcPath else { return }
        let space = selectedSpace.flatMap { $0.machine == nil ? $0 : nil } ?? spaces.first { $0.machine == nil }
        Task {
            do {
                _ = try await store.newShell(in: space, name: title, argv: KnownAgents.argv(running: [hc] + args), window: newSpaceWindow) { show($0) }
            } catch { self.error = "\(error)" }
        }
    }

    /// `agent`: started in it (in the person's shell, named after it); nil: a shell.
    /// `machine`: for a new space, the machine it goes on (nil: this Mac).
    private func newShell(in space: Space?, on machine: String? = nil, folder: String? = nil, agent: KnownAgent? = nil) {
        // On another machine, its own shell runs the agent: this Mac's shell isn't there.
        let elsewhere = (space?.machine ?? machine) != nil
        Task {
            do {
                _ = try await store.newShell(in: space, on: machine, folder: folder, name: agent?.name ?? "",
                                             argv: elsewhere ? nil : agent.map { KnownAgents.argv($0) },
                                             line: elsewhere ? agent.map { KnownAgents.line(running: $0.run) } : nil,
                                             window: newSpaceWindow) {
                    show($0)
                }
            }
            catch { self.error = "\(error)" }
        }
    }
}

/// The window's title and subtitle (the shown terminal's name, program and folder), apart from
/// ContentView: read there, every title change (Claude Code animates its title while it works)
/// made the whole window again, holding the main thread 20-30 ms each time, long enough for
/// libghostty to draw into the frame still on screen (a tear; see docs/design.md, Terminals).
struct WindowTitle: ViewModifier {
    let terminal: TerminalModel?

    func body(content: Content) -> some View {
        let _ = Hitches.rebuilt("WindowTitle")
        content
            .navigationTitle(terminal?.displayName ?? "Herdr")
            .navigationSubtitle(subtitle)
    }

    private var subtitle: String {
        guard let t = terminal else { return "" }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let cwd = t.cwd.map { $0.hasPrefix(home) ? "~" + $0.dropFirst(home.count) : $0 } ?? ""
        return [t.agentApp ?? t.program, cwd].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The window's toolbar, apart from ContentView: as its `.toolbar` there, it was made again
/// (menus and all) every time ContentView was, on each change in any terminal (an agent
/// starting to work), holding the main thread for 100 ms and more. Here it depends on
/// nothing but the updater.
struct WindowToolbar: ViewModifier {
    @Binding var confirmingUpdate: Bool
    private let updater = Updater.shared

    func body(content: Content) -> some View {
        let _ = Hitches.rebuilt("WindowToolbar")
        content.toolbar {
            if updater.available != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button("Update", systemImage: updater.installing ? "hourglass" : "arrow.down.circle.fill") { confirmingUpdate = true }
                        .help("HerdrMac \(updater.available?.version ?? "") is available")
                        .disabled(updater.installing)
                        // In the person's accent colour (System Settings → Appearance), as
                        // macOS marks the one action that wants attention.
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.glassProminent)
                }
            }
            // One glass pill, as Safari's buttons share one.
            ToolbarItem(placement: .primaryAction) {
                ControlGroup {
                    NewTabButton()
                    ModsButton()
                }
            }
        }
    }
}

/// The toolbar's +, for the window's own New Tab (as the File menu's). ⌘T is the File menu's.
/// Held or right-clicked (ToolbarMenus), as Safari's Back: a menu to start an agent in it instead.
struct NewTabButton: View {
    @FocusedValue(\.windowActions) private var actions
    @Environment(Look.self) private var look

    var body: some View {
        Menu {
            // Its Terminal is ⇧⌘T's: where the shown terminal is.
            NewTabItems(terminalKey: KeyMap(look.keys), machine: actions?.machine) { agent in
                if let agent { actions?.newTabWith(agent) } else { actions?.newTerminal() }
            }
        } label: {
            Label("New Tab", systemImage: "plus")
        } primaryAction: {
            actions?.newTab()
        }
        .menuIndicator(.hidden)
        .help("New tab in this space (⌘T); hold for an agent")
    }
}

/// At the trailing edge, next to the panel it shows (as Xcode's inspector button).
struct ModsButton: View {
    private var prefs = Prefs.shared

    var body: some View {
        Button("Mods", systemImage: "sidebar.right") { prefs.showMods.toggle() }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .help("Show or hide the mod panel (your Herdr mods)")
    }
}
