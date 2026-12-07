import AppKit
import HerdrCore
import SwiftUI
import UniformTypeIdentifiers

/// Herdr's spaces as sections, each tab's terminals as rows, then terminals no tab shows.
struct Sidebar: View {
    @Environment(HerdrStore.self) private var store
    @Environment(Look.self) private var look
    @State private var dragWatch = TabDragWatch.shared
    /// Spaces folded away, as Mail's groups (by id, kept between launches).
    private var prefs = Prefs.shared
    /// This window's spaces, and its id (`Windows`).
    let spaces: [Space]
    let window: String
    /// Whether this window shows the terminals no tab holds.
    let showsLoose: Bool
    @Binding var selection: String?
    /// What's being renamed in place, if anything.
    @Binding var renaming: Renaming?
    /// A row's tab, closed as ⌘W closes the shown one (asking while a program runs).
    let closeTab: (String) -> Void
    let newTab: (Space, KnownAgent?) -> Void
    let closeSpace: (Space) -> Void
    /// Runs `hc` with these arguments in a new tab (a login that asks for a password).
    let inTerminal: (_ title: String, _ args: [String]) -> Void
    /// A new space on a machine (its name; nil: this Mac), a shell in its home folder.
    let newSpaceOn: (String?) -> Void
    /// A new space on this Mac, in a folder to pick.
    let newSpaceInFolder: () -> Void

    var body: some View {
        let _ = Hitches.rebuilt("Sidebar")
        // Mods placed in the sidebar sit under the list, as a sidebar block does in Herdr.
        VStack(spacing: 0) {
            // Switching tabs (keys, ⌘W, a tab that ended) brings the new one into view;
            // anchor nil scrolls only as far as needed, so a visible row stays put.
            ScrollViewReader { proxy in
                list.onChange(of: selection) { _, address in
                    guard let address else { return }
                    // Switched to (keys, a notification) inside a folded space: unfold it.
                    if let space = store.spaces.first(where: { $0.tabs.contains { $0.terminals.contains(address) } }),
                       !expanded(space).wrappedValue { expanded(space).wrappedValue = true }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(address, anchor: nil) }
                }

            }
            SidebarMods()
        }
    }

    private var list: some View {
        List(selection: $selection) {
            // This Mac's spaces, then each other machine's under its name, as in Herdr. With
            // other machines, this Mac's get a header of their own too ("This Mac"): somewhere
            // to start a space here when none is left.
            if store.machines.isEmpty {
                ForEach(spaces.filter { $0.machine == nil }) { space in spaceSection(space) }
            } else {
                machineSection(nil)
                ForEach(store.machines) { machine in machineSection(machine) }
            }
            // While a tab is dragged, under the last space: drop it there for a space of its own.
            if dragWatch.dragging {
                Section {
                    ForEach(["new"], id: \.self) { _ in
                        NewSpaceDrop().selectionDisabled()
                    }
                    .dropDestination(for: TabDrag.self) { items, _ in
                        TabDragWatch.shared.dropped = true
                        if let id = items.first?.id { moveToNewSpace(id) }
                    }
                }
            }
            let loose = showsLoose ? store.looseAddresses.compactMap(store.model) : []
            if !loose.isEmpty {
                Section("Other terminals") {
                    ForEach(loose, id: \.address) { t in
                        TerminalRow(terminal: t, tab: nil, split: false, renaming: $renaming, rename: rename).equatable().tag(t.address).id(t.address)
                    }
                }
            }
        }
        .onAppear {
            DebugHarness.dropTab = { tab, space, row in
                guard let space = store.spaces.first(where: { $0.id == space }) else { return }
                move(tab, to: space, atRow: row, rows: rows(of: space))
            }
        }
        .listStyle(.sidebar)
        .background(ListRefusesFocus())
        .font(look.uiFont)
        .overlay {
            if case .connected = store.connection, spaces.isEmpty, !showsLoose || store.looseAddresses.isEmpty {
                ContentUnavailableView("No terminals", systemImage: "terminal")
            }
        }
    }

    /// A machine (nil: this Mac) and its spaces. Folded, as a Finder sidebar section: its
    /// spaces go, its name stays. Its own chevron: a section without rows of its own gets
    /// none from the list.
    @ViewBuilder private func machineSection(_ machine: Machine?) -> some View {
        let open = expanded(machine)
        Section {} header: {
            MachineHeader(machine: machine, open: open, inTerminal: inTerminal, newSpace: { newSpaceOn(machine?.name) },
                          newSpaceInFolder: machine == nil ? newSpaceInFolder : nil)
        }
        // A machine that isn't connected has nothing to show (its terminals can't be reached).
        if open.wrappedValue, machine?.connected ?? true {
            ForEach(spaces.filter { $0.machine == machine?.name }) { space in spaceSection(space) }
        }
    }

    private func spaceSection(_ space: Space) -> some View {
        Section(isExpanded: expanded(space)) {
            let rows = rows(of: space)
            ForEach(rows, id: \.address) { row in
                TerminalRow(terminal: store.model(row.address)!, tab: row.tab, split: row.tab.terminals.count > 1,
                            renaming: $renaming, rename: rename, selected: selection == row.address)
                    .equatable()
                    .tag(row.address)
                    .id(row.address)
                    // A row drags its whole tab (a split tab's rows move together).
                    .draggable(TabDragWatch.shared.carrying(TabDrag(id: row.tab.id)))
                    // About this row: its session and its tab.
                    .contextMenu {
                        Button("Rename…") { renaming = .pane(row.address) }
                        Button("Copy Link") {
                            guard let url = Links.url(terminal: row.address) else { return }
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                        Menu("Move To") {
                            // A tab stays on its machine.
                            ForEach(store.spaces.filter { $0.id != space.id && $0.machine == space.machine }) { other in
                                Button(store.displayName(other)) { moveTab(row.tab.id, to: other) }
                            }
                            Divider()
                            Button("New Space") { moveToNewSpace(row.tab.id) }
                        }
                        // As Safari's Move Tab to New Window.
                        Button("Move to New Window") { Windows.shared.moveToNewWindow(tab: row.tab.id, store: store) }
                        Divider()
                        Button("Close Tab") { closeTab(row.address) }
                    }
            }
            // Dropped between rows, here or in another space: the tab moves there,
            // with the list's own insertion line showing where.
            .dropDestination(for: TabDrag.self) { items, index in
                TabDragWatch.shared.dropped = true
                if let id = items.first?.id { move(id, to: space, atRow: index, rows: rows) }
            }
        } header: {
            SpaceHeader(space: space, renaming: $renaming, rename: rename, newTab: newTab, closeSpace: closeSpace).equatable()
        }
    }
}

/// A machine's name over its spaces: this Mac's (nil), or another's. On hover, a + for a new
/// space there, as a space header's + for a tab; another machine's has a ⏏ to disconnect, as
/// the Finder's sidebar has for a server. Not reached: why, and what gets it back.
struct MachineHeader: View {
    @Environment(HerdrStore.self) private var store
    let machine: Machine?
    @Binding var open: Bool
    let inTerminal: (_ title: String, _ args: [String]) -> Void
    let newSpace: () -> Void
    /// This Mac's only: the folder picker.
    let newSpaceInFolder: (() -> Void)?
    @State private var hovered = false
    /// Why Connect didn't, shown as an alert: the person asked for it.
    @State private var problem: String?

    private var name: String { machine?.name ?? "This Mac" }
    /// Shown only while the pointer is on the header, as a space header's +.
    private var hoverOnly: Double { hovered || SpaceHeader.alwaysShown ? 1 : 0 }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: machine == nil ? "laptopcomputer" : "desktopcomputer")
            // The name has the room first; the state gives way, and its reason is the tooltip.
            Text(name).layoutPriority(1)
            if let state {
                // On hover, what to do about it (Connect, Log In…) takes the state's place.
                if hovered, canAct { action } else { Text(state).foregroundStyle(.tertiary).help(machine?.why ?? state) }
            }
            Spacer(minLength: 4)
            if machine?.connected ?? true {
                button("plus", help: "New space on \(machine?.name ?? "this Mac")", action: newSpace).opacity(hoverOnly)
            }
            if let machine {
                // Also for a machine that can't be reached or needs a login: one way to be rid of it.
                button("eject.fill", help: "Disconnect \(machine.name); what runs there keeps running", action: disconnect)
                    .opacity(hoverOnly)
            }
            // Where the list shows a section's chevron, and as it does: only while the pointer is on it,
            // open or folded. None for a machine that isn't connected: there's nothing to fold.
            // The system's own: these symbols at 13 pt regular (the same pixels), not one turned.
            if foldable { Button(action: fold) {
                Image(systemName: open ? "chevron.down" : "chevron.forward")
                    .font(.system(size: 13))
                    .frame(width: 16, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Hide \(name)'s spaces" : "Show \(name)'s spaces")
            .opacity(hoverOnly) }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.top, 8)
        // The chevron where a space header's is: its 16 pt ending 8 pt before the header's edge.
        .padding(.trailing, 8)
        .contentShape(Rectangle())
        // A click on the name folds too; the buttons keep their own clicks.
        .onTapGesture(perform: fold)
        .onHover { hovered = $0 }
        .alert("Couldn't connect to \(name)", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {
            Button("OK") {}
        } message: { Text(problem ?? "") }
        .contextMenu {
            if machine?.connected ?? true { Button("New Space", action: newSpace) }
            if let newSpaceInFolder { Button("New Space in Folder…", action: newSpaceInFolder) }
            if let machine {
                Divider()
                if machine.state == "needs_login" { Button("Log In…", action: logIn) }
                else if !machine.connected { Button("Connect", action: connect) }
                Button("Disconnect", action: disconnect)
            }
        }
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).frame(width: 18, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var dialing: Bool { machine.map { store.dialing.contains($0.name) } ?? false }

    private var state: String? {
        if dialing { return "Connecting…" }
        return switch machine?.state {
        case nil, "connected": nil
        case "connecting": "Connecting…"
        case "needs_login": "Needs login"
        default: "Unreachable"
        }
    }

    private var canAct: Bool { !dialing && machine.map { !["connected", "connecting"].contains($0.state) } ?? false }

    /// In the accent color: the header's secondary color would make it look like state text.
    private var action: some View {
        Group {
            if machine?.state == "needs_login" { Button("Log In…", action: logIn) } else { Button("Connect", action: connect) }
        }
        .buttonStyle(.link).foregroundStyle(.tint)
    }

    private var foldable: Bool { machine?.connected ?? true }

    private func fold() {
        guard foldable else { return }
        withAnimation(.easeOut(duration: 0.2)) { open.toggle() }
    }

    private func connect() {
        guard let machine else { return }
        Task {
            do { try await store.connect(machine) }
            catch let error as HcError { problem = error.message }
            catch { problem = "\(error)" }
        }
    }

    /// A password or code: asked in a terminal, as `hc machine login` does.
    private func logIn() {
        guard let machine else { return }
        inTerminal("Log in to \(machine.name)", ["machine", "login", machine.name])
    }

    private func disconnect() {
        guard let machine else { return }
        Task {
            do { try await store.disconnect(machine) }
            catch { NSLog("herdr-mac: disconnecting \(machine.name) failed: \(error)") }
        }
    }
}

extension Sidebar {
    struct Row { let tab: SpaceTab; let address: String }

    func expanded(_ space: Space) -> Binding<Bool> {
        Binding {
            !prefs.collapsedSpaces.split(separator: " ").contains(Substring(space.id))
        } set: { open in
            var ids = Set(prefs.collapsedSpaces.split(separator: " ").map(String.init))
            if open { ids.remove(space.id) } else { ids.insert(space.id) }
            // Only spaces that still exist: a closed one's id never comes back.
            let live = Set(store.spaces.map(\.id))
            prefs.collapsedSpaces = ids.filter(live.contains).sorted().joined(separator: " ")
        }
    }

    /// Kept by name; this Mac's as "" (no machine is called that).
    func expanded(_ machine: Machine?) -> Binding<Bool> {
        let name = machine?.name ?? ""
        return Binding {
            !prefs.collapsedMachines.contains(name)
        } set: { open in
            prefs.collapsedMachines.removeAll { $0 == name }
            if !open { prefs.collapsedMachines.append(name) }
        }
    }

    /// A space's rows: each tab's live terminals, in order.
    func rows(of space: Space) -> [Row] {
        let live = Set(store.liveAddresses)
        return space.tabs.flatMap { tab in tab.terminals.filter(live.contains).map { Row(tab: tab, address: $0) } }
    }

    /// A name typed in place (nil: cancelled). Empty: Herdr's own name again.
    func rename(_ target: Renaming, _ name: String?) {
        renaming = nil
        guard let name else { return }
        Task {
            do {
                switch target {
                case .space(let id), .tab(let id): try await store.rename(id, to: name)
                case .pane(let address): try await store.renamePane(of: address, to: name)
                }
            } catch { NSLog("herdr-mac: renaming failed: \(error)") }
        }
    }

    /// To the end of another space (the row menu's Move To).
    func moveTab(_ id: String, to space: Space) {
        Windows.shared.moving(tab: id, store: store) { try await store.moveTab(id, to: space.id, at: nil) }
    }

    /// In this window.
    func moveToNewSpace(_ id: String) {
        TabDragWatch.shared.dragging = false
        let window = window == Windows.main ? nil : window
        Windows.shared.moving(tab: id, store: store) { try await store.moveTabToNewSpace(id, window: window) }
    }

    func move(_ id: String, to space: Space, atRow index: Int, rows: [Row]) {
        let at = HerdrDocument.tabIndex(dropping: id, atRow: index, rows: rows.map(\.tab.id))
        Windows.shared.moving(tab: id, store: store) { try await store.moveTab(id, to: space.id, at: at) }
    }
}

/// A space's section header: its name and most urgent state, and while the pointer is over
/// it a + for a new tab on the right, as Mail's mailbox headers have.
struct SpaceHeader: View, Equatable {
    @Environment(HerdrStore.self) private var store
    let space: Space
    @Binding var renaming: Renaming?
    let rename: (Renaming, String?) -> Void
    let newTab: (Space, KnownAgent?) -> Void
    let closeSpace: (Space) -> Void

    /// Made again only when its space or its rename changed, as `TerminalRow`.
    static func == (a: Self, b: Self) -> Bool {
        a.space == b.space && (a.renaming == .space(a.space.id)) == (b.renaming == .space(b.space.id))
    }
    @State private var hovered = false
    /// For screenshots in tests: shown without hovering.
    static let alwaysShown = ProcessInfo.processInfo.environment["HERDR_MAC_SHOW_HOVER"] != nil

    var body: some View {
        let _ = Hitches.rebuilt("SpaceHeader")
        // The state right after the name: a header has other insets than its rows, so a
        // trailing mark never lines up.
        HStack(spacing: 5) {
            if renaming == .space(space.id) {
                RenameField(name: store.displayName(space), placeholder: store.displayName(space)) { rename(.space(space.id), $0) }
            } else {
                Text(store.displayName(space))
                SpaceStatus(addresses: space.tabs.flatMap(\.terminals))
                    .imageScale(.small)
                Spacer(minLength: 4)
                // As Mail's folder.badge.plus on a mailbox header: secondary, at the trailing edge.
                // A plain button, as Mail's: a menu here would keep the pointer from the row,
                // and the system's fold chevron wouldn't show. Agents: the header's menu.
                Button { newTab(space, nil) } label: {
                    Image(systemName: "rectangle.badge.plus")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 8)
                .help("New tab in \(store.displayName(space))")
                .opacity(hovered || Self.alwaysShown ? 1 : 0)
            }
        }
        // Room around the name, as Mail's group headers have (the list's own is tight).
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        // Shown with the system's chevron.
        .background(RowHover(hovered: $hovered))
        // No double-click to rename: waiting for a second click slowed folding down.
        .contextMenu {
            Button("New Tab") { newTab(space, nil) }
            Menu("New Tab With") { NewTabItems(machine: space.machine) { newTab(space, $0) } }
            Button("Rename Space…") { renaming = .space(space.id) }
            Button("Move to New Window") { Windows.shared.moveToNewWindow(space: space.id, store: store) }
            Divider()
            Button("Close Space…") { closeSpace(space) }
        }
    }
}

/// Whether the system shows the disclosure chevron of the list row this view sits in: the
/// header's other hover controls show with it, never one without the other. (Tracking the
/// pointer ourselves disagreed with the system near the sidebar's edge.)
struct RowHover: NSViewRepresentable {
    @Binding var hovered: Bool

    func makeNSView(context: Context) -> Tracker { Tracker() }
    func updateNSView(_ view: Tracker, context: Context) {
        view.changed = { hovered = $0 }
        view.attach()
    }

    final class Tracker: NSView {
        var changed: ((Bool) -> Void)?
        private weak var row: NSView?
        private weak var chevron: NSView?
        private var area: NSTrackingArea?
        private var watch: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.attach() }
        }

        /// Follows the row it's in now (rows are reused as the list scrolls).
        func attach() {
            var v = superview
            while let s = v, !(s is NSTableRowView) { v = s.superview }
            guard let row = v else { return }
            if row !== self.row {
                if let area, let old = self.row { old.removeTrackingArea(area) }
                // The chevron may come later than the row: look again when the pointer comes.
                let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
                row.addTrackingArea(area)
                self.row = row
                self.area = area
            }
            let chevron = row.subviews.first { $0.identifier?.rawValue == "NSOutlineViewShowHideButtonKey" }
            guard chevron !== self.chevron else { return }
            self.chevron = chevron
            watch = chevron?.observe(\.isHidden, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.set(!view.isHidden, now: true) }
            }
            set(chevron.map { !$0.isHidden } ?? false, now: false)
        }

        override func mouseEntered(with event: NSEvent) { attach() }
        override func mouseExited(with event: NSEvent) {}

        private var shown = false
        /// `now`: in the same pass as the chevron, so the + goes with it before the system
        /// widens the header into the chevron's room. Else later: attach runs during the
        /// list's own update.
        private func set(_ value: Bool, now: Bool) {
            guard value != shown else { return }
            shown = value
            if now { changed?(value) } else { DispatchQueue.main.async { [weak self] in self?.changed?(value) } }
        }

        deinit { if let area, let row { row.removeTrackingArea(area) } }
    }
}

/// Mail's rename: a click on the item that was already selected (not the click that selected
/// it) starts renaming at once.
@MainActor
enum ClickToRename {
    private static var selectedSince: [String: Date] = [:]

    /// Called with whether `address` is selected, to know since when.
    static func note(_ address: String, selected: Bool) {
        if selected { if selectedSince[address] == nil { selectedSince[address] = Date() } } else { selectedSince[address] = nil }
    }

    /// The click that selects a row ends a moment after it selected it; a later one renames.
    static func clicked(_ address: String, selected: Bool, start: () -> Void) {
        guard selected, let since = selectedSince[address], Date().timeIntervalSince(since) > 0.3 else { return }
        start()
    }
}

/// What can be renamed in place: a space or tab (by id) or the pane showing a terminal.
enum Renaming: Equatable {
    case space(String), tab(String), pane(String)
}

/// A name being edited where it shows, as in the Finder: it starts as shown, all selected;
/// Return keeps it, Esc goes back, clicking elsewhere keeps it. Kept as it was: nothing
/// changes (a program's title doesn't become a name of its own). Empty: Herdr's own name.
struct RenameField: View {
    /// The name as the row shows it.
    let name: String
    /// What emptying it gives.
    let placeholder: String
    let done: (String?) -> Void
    @State private var text: String
    @State private var finished = false
    @FocusState private var focused: Bool

    init(name: String, placeholder: String, done: @escaping (String?) -> Void) {
        self.name = name
        self.placeholder = placeholder
        self.done = done
        // There before it takes the keyboard, which selects it all.
        _text = State(initialValue: name)
    }

    var body: some View {
        // Plain, in the row's own font, so the row keeps its height (as the Finder's).
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            // Square, white, a thin edge: Mail's and the Finder's.
            .padding(.horizontal, 2)
            .background(Color(nsColor: .textBackgroundColor))
            .border(Color(nsColor: .separatorColor))
            .focused($focused)
            .onAppear { focused = true }
            .onSubmit { finish(text) }
            .onExitCommand { finish(nil) }
            .onChange(of: focused) { _, now in if !now { finish(text) } }
            // Ended from outside (another row clicked): kept, as clicking elsewhere does.
            .onDisappear { finish(text) }
    }

    private func finish(_ value: String?) {
        guard !finished else { return }
        finished = true
        done(value == name ? nil : value)
    }
}

/// The list's last row, under the last space: a place to drop a tab for a space of its own.
/// Empty until a tab is dragged over it.
struct NewSpaceDrop: View {
    var body: some View {
        Label("New Space", systemImage: "plus.rectangle.on.rectangle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1, dash: [4])))
    }
}

/// Whether a row of the sidebar is being dragged: from a press in its table until no mouse
/// button is down any more (a drag session doesn't hand out its release). Only once a drag
/// really began, which writes the drag pasteboard: a click that slips a pixel isn't one.
/// Out of every window, a window follows the dragged tab (`Windows.ghost`), as Safari's tab
/// torn off: let go, the tab goes there. Over another window, that one takes it.
@MainActor @Observable
final class TabDragWatch {
    static let shared = TabDragWatch()
    var dragging = false
    /// The tab being dragged (`.draggable` asks for it when the drag begins).
    @ObservationIgnored private var carried: String?
    /// A sidebar or a window took the dragged tab.
    @ObservationIgnored var dropped = false
    /// The window the drag started in.
    @ObservationIgnored private weak var source: NSWindow?
    /// Every window's sidebar list (a press in any of them may start a drag).
    @ObservationIgnored private let tables = NSHashTable<NSTableView>.weakObjects()
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var timer: Timer?

    private init() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            MainActor.assumeIsolated { self?.pressed(event) }
            return event
        }
    }

    func watch(_ table: NSTableView) { tables.add(table) }

    /// What a row drags, noted as its drag begins.
    func carrying(_ tab: TabDrag) -> TabDrag {
        carried = tab.id
        dropped = false
        return tab
    }

    private func pressed(_ event: NSEvent) {
        guard tables.allObjects.contains(where: { table in
            table.window === event.window && table.bounds.contains(table.convert(event.locationInWindow, from: nil))
        }) else { return }
        // Asked for anew by the drag this press may start: never an earlier row's.
        carried = nil
        dropped = false
        source = event.window
        let drags = NSPasteboard(name: .drag), count = drags.changeCount
        timer?.invalidate()
        // Each frame while pressed: the ghost keeps up with the pointer.
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return timer.invalidate() }
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    timer.invalidate()
                    if self.dragging { self.ended(at: NSEvent.mouseLocation) }
                    self.dragging = false
                } else if self.dragging {
                    self.follow()
                } else if drags.changeCount != count {
                    self.dragging = true
                }
            }
        }
    }

    /// Whether a window would take the dragged tab let go over its terminal (`GhosttySurfaceView.AppDrops`).
    func accepts(in window: NSWindow?) -> Bool { target(window) != nil }

    /// Takes the dragged tab, let go over a window's terminal: into the ghost, or into the
    /// space another window shows.
    func take(in window: NSWindow?) -> Bool {
        guard let id = target(window), let tab = carried, let store = Windows.shared.store else { return false }
        dropped = true
        if id == Windows.shared.ghost?.window { Windows.shared.keepGhost(store: store) }
        else { Windows.shared.moveTab(tab, to: id, store: store) }
        return true
    }

    /// The window a tab let go over `window` goes to: the ghost, or another window than its own.
    private func target(_ window: NSWindow?) -> String? {
        let windows = Windows.shared
        guard let tab = carried, let window, let id = windows.id(of: window), let store = windows.store else { return nil }
        if id == windows.ghost?.window { return id }
        guard window !== source, let space = store.spaces.first(where: { $0.tabs.contains { $0.id == tab } }),
              windows.home(of: space) != id else { return nil }
        return id
    }
}

extension TabDragWatch {
    /// Out of every window, the ghost opens and follows the pointer; back over a window, it goes.
    private func follow() {
        let windows = Windows.shared
        guard let tab = carried, let store = windows.store else { return }
        let ghost = windows.ghost.flatMap { windows.nsWindow($0.window) }
        if windows.ghost != nil, ghost == nil { return } // still opening
        let point = NSEvent.mouseLocation
        // The window under the pointer, under the ghost.
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: ghost?.windowNumber ?? 0)
        if NSApp.windows.contains(where: { $0.windowNumber == number && $0 !== ghost }) { return windows.dropGhost() }
        let frame = ghostFrame(at: point)
        if let ghost { ghost.setFrameOrigin(frame.origin) } else { windows.openGhost(tab: tab, store: store, frame: frame) }
    }

    /// As large as the window the tab came from, with the pointer over its terminal (which
    /// takes the drop), near its top left.
    private func ghostFrame(at point: NSPoint) -> NSRect {
        let size = source?.frame.size ?? NSSize(width: 1280, height: 800)
        let x = min(420, size.width - 40), y = min(120, size.height - 40)
        return NSRect(x: point.x - x, y: point.y - size.height + y, width: size.width, height: size.height)
    }

    /// Let go where nothing took it: the ghost, if there is one, keeps the tab (let go over its
    /// title bar or sidebar). Over another window (outside its terminal), the tab goes into
    /// the space it shows. A moment later: the drop, if any, comes in with the release.
    private func ended(at point: NSPoint) {
        guard let tab = carried else { return Windows.shared.dropGhost() }
        let source = source
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            MainActor.assumeIsolated {
                carried = nil
                let windows = Windows.shared
                guard !dropped, let store = windows.store else { return windows.dropGhost() }
                if windows.ghost != nil { return windows.keepGhost(store: store) }
                let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
                if let over = NSApp.windows.first(where: { $0.windowNumber == number }).map({ $0.sheetParent ?? $0 }),
                   over !== source, let target = windows.id(of: over) {
                    windows.moveTab(tab, to: target, store: store)
                }
            }
        }
    }
}

/// What a dragged tab carries: its id, as a type of its own, so the terminal (which takes
/// dropped text and files) and other apps don't take it for something to paste.
struct TabDrag: Codable, Transferable {
    let id: String
    static let type = UTType(importedAs: "dev.herdr-mac.tab")
    static var transferRepresentation: some TransferRepresentation { CodableRepresentation(contentType: type) }
}

/// A space's state, the most urgent of its terminals': its own view, so a status change
/// redraws the mark, not the header.
struct SpaceStatus: View {
    @Environment(HerdrStore.self) private var store
    let addresses: [String]

    var body: some View {
        let _ = Hitches.rebuilt("SpaceStatus")
        StatusMark(state: addresses.compactMap { store.model($0)?.shownState }.min())
    }
}

struct TerminalRow: View, Equatable {
    let terminal: TerminalModel
    let tab: SpaceTab?
    let split: Bool
    @Binding var renaming: Renaming?
    let rename: (Renaming, String?) -> Void
    var selected = false

    /// Made again only when what it shows changed (its terminal's facts it observes itself):
    /// the sidebar hands every row a new `rename` and binding each time it's made (a click on
    /// another session), and all rows were made again, holding the main thread 40–60 ms.
    static func == (a: Self, b: Self) -> Bool {
        a.terminal === b.terminal && a.tab == b.tab && a.split == b.split && a.selected == b.selected
            && a.renamingHere == b.renamingHere
    }

    /// The rename this row shows (its pane's, or its tab's on the tab's first row).
    private var renamingHere: Renaming? {
        switch renaming {
        case .pane(terminal.address): renaming
        case .tab(let id) where id == tab?.id && tab?.terminals.first == terminal.address: renaming
        default: nil
        }
    }

    /// The pane's name when someone gave it one (Herdr's `pane.rename`), else the program's title.
    private var paneName: String? { tab?.paneNames[terminal.address] }

    var body: some View {
        let _ = Hitches.rebuilt("TerminalRow")
        HStack(spacing: 8) {
            ProgramIcon(terminal: terminal)
            VStack(alignment: .leading, spacing: 1) {
                if renaming == .pane(terminal.address) {
                    RenameField(name: paneName ?? terminal.displayName, placeholder: terminal.displayName) { rename(.pane(terminal.address), $0) }
                } else {
                    Text(paneName ?? terminal.displayName).lineLimit(1)
                        // Done and seen, idle, or a shell at its prompt: nothing to look at, lighter.
                        .foregroundStyle(quiet ? .secondary : .primary)
                        // Double-click a name to rename it, as in the Finder: this one, the session.
                        .simultaneousGesture(TapGesture(count: 2).onEnded { renaming = .pane(terminal.address) })
                        // Or click it when it's already the selected one, as in Mail.
                        .simultaneousGesture(TapGesture().onEnded { ClickToRename.clicked(terminal.address, selected: selected) { renaming = .pane(terminal.address) } })
                }
                // A tab is renamed on its first row, where its name shows.
                if let tab, renaming == .tab(tab.id), tab.terminals.first == terminal.address {
                    RenameField(name: tab.displayName, placeholder: "Tab \(tab.index + 1)") { rename(.tab(tab.id), $0) }
                        .font(.caption)
                } else {
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        // The line below names the tab.
                        .simultaneousGesture(TapGesture(count: 2).onEnded { if let tab { renaming = .tab(tab.id) } })
                }
            }
            Spacer(minLength: 4)
            StatusMark(state: terminal.shownState)
        }
        .padding(.vertical, 2)
        .help("\(terminal.address) · \(terminal.cwd ?? "")")
        .onChange(of: selected, initial: true) { _, now in ClickToRename.note(terminal.address, selected: now) }
    }

    private var quiet: Bool {
        switch terminal.shownState {
        case .idle: true
        case nil: terminal.isShell
        default: false
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let tab { parts.append(split ? "Tab \(tab.displayName) · split" : "Tab \(tab.displayName)") }
        // What the agent says it's doing, else where it is.
        if let message = terminal.agentMessage { parts.append(message) }
        else if let cwd = terminal.cwd { parts.append((cwd as NSString).lastPathComponent) }
        return parts.joined(separator: " · ")
    }
}

struct ProgramIcon: View {
    let terminal: TerminalModel

    var body: some View {
        let _ = Hitches.rebuilt("ProgramIcon")
        Group {
            if let icon = ProgramIcons.icon(app: terminal.agentApp, program: terminal.isShell ? nil : terminal.program) {
                Image(nsImage: icon.image)
                    .renderingMode(icon.tinted ? .template : .original)
                    .resizable().scaledToFit()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(.primary)
            } else {
                Image(systemName: terminal.agentApp != nil ? "cpu" : "terminal")
                    .font(.system(size: 12, weight: .medium))
            }
        }
        .frame(width: 22, height: 22)
        .modifier(Tile())
    }
}

/// The glass tile behind a row's icon. Regular glass is loud in an active window in dark
/// mode: there it's darkened; in light mode it's clear glass.
private struct Tile: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content.glassEffect(scheme == .dark ? .regular.tint(.black.opacity(0.25)) : .clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// Program icons from Herdr's own set (`~/.config/herdr-app/icons/<program>.svg`, the ones
/// herdr-app shows), and any the person gives a program in programs.json. Logos with their
/// own colors are drawn as they are; one-color glyphs take the text color.
enum ProgramIcons {
    struct Icon { let image: NSImage; let tinted: Bool }

    @MainActor private static var cache: [String: Icon?] = [:]

    /// `program`: what runs, unless it's a shell.
    @MainActor static func icon(app: String?, program: String?) -> Icon? {
        // An agent's own name first (claude-code → claude-code.svg, claude.svg), then what runs.
        var names: [String] = []
        if let app { names += [app, String(app.split(separator: "-").first ?? "")] }
        if let program { names.append(program) }
        for name in names where !name.isEmpty {
            if let hit = cache[name] { if let hit { return hit }; continue }
            let icon = load(name)
            cache[name] = icon
            if let icon { return icon }
        }
        return nil
    }

    private static func load(_ name: String) -> Icon? {
        let home = ModHost.appHome
        let configured = (try? Data(contentsOf: home.appendingPathComponent("programs.json")))
            .flatMap { try? JSON.parse($0) }?["programs"][name]["icon"].string
        let url = configured.map { home.appendingPathComponent($0) } ?? home.appendingPathComponent("icons/\(name).svg")
        guard let image = NSImage(contentsOf: url) else { return nil }
        // Its own colors (a fill or gradient other than black/white/currentColor): a logo.
        let svg = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let colors = svg.matches(of: #/fill="(#[0-9a-fA-F]{3,8}|url\([^)]*\))"/#).map { String($0.output.1).lowercased() }
        let ownColors = colors.contains { !["#fff", "#ffffff", "#000", "#000000"].contains($0) }
        return Icon(image: image, tinted: !ownColors)
    }

    /// A menu's 16-point image of a program's icon (`claude`); a one-color glyph as a
    /// template, so the menu colors it.
    /// Made once: menus are built again on every redraw of the window.
    @MainActor static func menuImage(_ program: String) -> NSImage? {
        if let made = menuImages[program] { return made }
        let icon: Icon?
        if let hit = cache[program] { icon = hit } else { icon = load(program); cache[program] = icon }
        let copy = icon.flatMap { $0.image.copy() as? NSImage }
        if let copy, let icon {
            copy.size = NSSize(width: 16, height: 16)
            copy.isTemplate = icon.tinted
        }
        menuImages[program] = .some(copy)
        return copy
    }
    @MainActor private static var menuImages: [String: NSImage?] = [:]
}

/// blocked > done > working > idle, as in Herdr.
struct StatusMark: View {
    let state: AgentState?

    var body: some View {
        let _ = Hitches.rebuilt("StatusMark")
        switch state {
        case .blocked:
            // Still, as Mac badges are: the notification and the Dock call for attention.
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).help("Needs you")
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Done")
        case .working:
            Spinner().help("Working")
        case .idle, nil:
            // Nothing to say: idle agents and plain shells stay quiet, as in Herdr.
            EmptyView()
        }
    }
}

/// The Mac's own spinner. Not an animated SF Symbol: SwiftUI drew those again on the main
/// thread every frame while an agent worked, and a busy main thread shows a terminal's new
/// frame late, which tore it (libghostty draws on into the one still on screen).
/// NSProgressIndicator animates on its own thread.
private struct Spinner: NSViewRepresentable {
    func makeNSView(context: Context) -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.usesThreadedAnimation = true
        spinner.startAnimation(nil)
        return spinner
    }
    func updateNSView(_ spinner: NSProgressIndicator, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSProgressIndicator, context: Context) -> CGSize? {
        CGSize(width: 14, height: 14)
    }
}

/// A click on a row selects it but leaves the keyboard where it was: the terminal takes it
/// right after. Otherwise the list would take focus for a moment and its selection would
/// flash in the accent colour, then turn grey once the terminal has focus (a sidebar shows
/// the accent only while it has the keyboard). Switching keys (⌃⇥, ⌘1…9) are the window's.
private struct ListRefusesFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Finder() }
    func updateNSView(_ view: NSView, context: Context) { (view as? Finder)?.apply() }

    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        /// The list's table: the nearest one around this view.
        func apply() {
            var ancestor = superview
            for _ in 0..<6 {
                guard let a = ancestor else { return }
                if let table = Self.table(in: a) {
                    table.refusesFirstResponder = true
                    TabDragWatch.shared.watch(table)
                    keepSelectionVisible(table)
                    if window?.firstResponder === table { window?.makeFirstResponder(nil) }
                    return
                }
                ancestor = a.superview
            }
        }

        private var resized: NSObjectProtocol?

        /// The list got shorter or taller (a sidebar mod appeared under it, the window was
        /// resized): the selected row stays in view, scrolled only as far as needed.
        private func keepSelectionVisible(_ table: NSTableView) {
            guard resized == nil, let scroll = table.enclosingScrollView else { return }
            scroll.postsFrameChangedNotifications = true
            resized = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll, queue: .main) { [weak table] _ in
                MainActor.assumeIsolated {
                    guard let table, table.selectedRow >= 0 else { return }
                    table.scrollRowToVisible(table.selectedRow)
                }
            }
        }

        private static func table(in view: NSView) -> NSTableView? {
            if let t = view as? NSTableView { return t }
            for sub in view.subviews { if let t = table(in: sub) { return t } }
            return nil
        }
    }
}
