import AppKit
import HerdrCore
import Observation

/// herdr-mac's windows, each showing its own spaces. A window other than the main one has an
/// id, kept in Herdr's document on the spaces it shows (`"window"`), so a space shows in one
/// window only: moved to another, it leaves this one. The main window shows the spaces
/// without one, and those whose window isn't open here (closed, or made on another Mac).
/// Which windows are open is this Mac's own, as their places on its screens are.
@MainActor @Observable
final class Windows {
    static let shared = Windows()
    /// The main window's id.
    static let main = ""

    /// The open windows, in the order they opened.
    private(set) var open: [String] = []
    @ObservationIgnored private var windows: [String: Weak] = [:]
    /// SwiftUI's openWindow, from the first window: opens a window by id (or brings it forward).
    @ObservationIgnored var openWindow: ((String) -> Void)?
    /// Where a window about to open goes (dragged off a sidebar), once.
    @ObservationIgnored var frames: [String: NSRect] = [:]
    /// The windows to open again at launch, read before the first window saves its own list.
    @ObservationIgnored private var toReopen = UserDefaults.standard.stringArray(forKey: savedKey) ?? []
    /// The app is quitting: SwiftUI closes the windows then, and they open again next launch.
    @ObservationIgnored var quitting = false
    /// The app's store, for what moves spaces outside a window's views (a tab dragged off).
    @ObservationIgnored weak var store: HerdrStore?
    /// The window following a tab dragged off a sidebar, outside the other windows: let go,
    /// the tab goes into it; back over a window, it goes. It shows the tab's terminal.
    private(set) var ghost: Ghost?
    /// Ghosts that went before their window opened: closed when it does.
    @ObservationIgnored private var gone: Set<String> = []

    struct Ghost: Equatable { let window: String; let tab: String; let terminal: String }

    private struct Weak { weak var window: NSWindow? }

    /// The windows other than the main one that were open when the app quit.
    private static let savedKey = "HerdrMac Windows"

    /// The window `space` shows in: its own when that's open here, else the main window (or,
    /// with that closed, the first one open).
    func home(of space: Space) -> String {
        if let own = space.window, open.contains(own) { return own }
        return fallback
    }

    /// The window showing a terminal: its space's; a terminal no tab holds, the main one's.
    func home(ofTerminal address: String, in spaces: [Space]) -> String {
        spaces.first { $0.tabs.contains { $0.terminals.contains(address) } }.map(home) ?? fallback
    }

    /// The window for what has no window of its own (open here).
    var fallback: String { open.contains(Self.main) || open.isEmpty ? Self.main : open[0] }

    func nsWindow(_ id: String) -> NSWindow? { windows[id]?.window }

    /// The id of one of these windows.
    func id(of window: NSWindow) -> String? { windows.first { $0.value.window === window }?.key }

    func opened(_ id: String, _ window: NSWindow) {
        if gone.remove(id) != nil { return window.close() }
        windows[id] = Weak(window: window)
        if !open.contains(id) { open.append(id) }
        save()
    }

    /// Closed by the person: its spaces go to the main window. Quitting, it opens again.
    func closed(_ id: String, store: HerdrStore) {
        windows[id] = nil
        guard !quitting else { return }
        open.removeAll { $0 == id }
        save()
        guard id != Self.main else { return }
        let spaces = store.spaces.filter { $0.window == id }.map(\.id)
        guard !spaces.isEmpty else { return }
        Task { try? await store.place(spaces: spaces, in: nil) }
    }

    private func save() {
        UserDefaults.standard.set(open.filter { $0 != Self.main && $0 != ghost?.window }, forKey: Self.savedKey)
    }

    /// The windows open when the app quit, opened again (once, at launch).
    func reopenSaved() {
        guard let openWindow else { return }
        for id in toReopen where !open.contains(id) { openWindow(id) }
        toReopen = []
    }

    /// A new, empty window; its id, for the spaces to show there. `frame`: where it goes; else
    /// as large as the front window, a step down and right of it, as Safari's.
    func newWindow(frame: NSRect? = nil, id: String = UUID().uuidString) -> String {
        let ours = windows.values.compactMap(\.window)
        frames[id] = frame ?? NSApp.orderedWindows.first { w in ours.contains { $0 === w } }?.frame.offsetBy(dx: 24, dy: -24)
        openWindow?(id)
        return id
    }

    /// A tab to a window of its own: in a new space there, or with its space when it's that
    /// space's only tab (a space's name stays where its work is). `frame`: where it goes.
    func moveToNewWindow(tab id: String, store: HerdrStore, frame: NSRect? = nil) {
        move(tab: id, into: nil, store: store, frame: frame)
    }

    /// The same, into `window` when it's open already (a ghost), else into a new one.
    private func move(tab id: String, into window: String?, store: HerdrStore, frame: NSRect? = nil) {
        let space = store.spaces.first { $0.tabs.contains { $0.id == id } }
        if let space, space.tabs.count == 1 { return moveToNewWindow(space: space.id, store: store, into: window, frame: frame) }
        let window = window ?? newWindow(frame: frame)
        moving(tab: id, store: store) { try await store.moveTabToNewSpace(id, window: window) }
    }

    /// A space with its tabs to a window of its own.
    func moveToNewWindow(space id: String, store: HerdrStore, into window: String? = nil, frame: NSRect? = nil) {
        let window = window ?? newWindow(frame: frame)
        let shown = Set(Shown.byWindow.values)
        let follow = store.spaces.first { $0.id == id }?.tabs.flatMap(\.terminals).first(where: shown.contains)
        Task {
            do {
                try await store.place(spaces: [id], in: window)
                if let follow { reveal(follow, store: store) }
            } catch { NSLog("herdr-mac: moving space \(id) to a new window failed: \(error)") }
        }
    }

    /// A tab to another open window (let go over it): into the space it shows, else one of
    /// its spaces on the tab's machine (a tab stays on its machine), else a new space there.
    func moveTab(_ id: String, to target: String, store: HerdrStore) {
        let machine = HerdrDocument.split(id).machine
        let spaces = store.spaces.filter { home(of: $0) == target && $0.machine == machine && !$0.tabs.contains { $0.id == id } }
        let showing = nsWindow(target).flatMap { Shown.byWindow[$0.windowNumber] }
        let space = spaces.first { $0.tabs.contains { $0.terminals.contains(showing ?? "") } } ?? spaces.last
        moving(tab: id, store: store) {
            if let space { try await store.moveTab(id, to: space.id, at: nil) }
            else { try await store.moveTabToNewSpace(id, window: target == Self.main ? nil : target) }
        }
    }

    /// Moves a tab; when a window showed it, the window it went to shows it, brought forward.
    func moving(tab id: String, store: HerdrStore, _ move: @escaping @MainActor () async throws -> Void) {
        let shown = Set(Shown.byWindow.values)
        let follow = store.spaces.flatMap(\.tabs).first { $0.id == id }?.terminals.first(where: shown.contains)
        Task {
            do {
                try await move()
                if let follow { reveal(follow, store: store) }
            } catch { NSLog("herdr-mac: moving tab \(id) failed: \(error)") }
        }
    }

    /// A window following a dragged tab, with its title bar under the pointer.
    func openGhost(tab id: String, store: HerdrStore, frame: NSRect) {
        guard ghost == nil, let tab = store.spaces.flatMap(\.tabs).first(where: { $0.id == id }) else { return }
        let shown = Set(Shown.byWindow.values)
        guard let terminal = tab.terminals.first(where: shown.contains) ?? tab.terminals.first else { return }
        let window = UUID().uuidString
        ghost = Ghost(window: window, tab: id, terminal: terminal)
        _ = newWindow(frame: frame, id: window)
    }

    /// The ghost goes (the tab came back over a window, or the drag ended without it).
    func dropGhost() {
        guard let ghost else { return }
        self.ghost = nil
        if let window = nsWindow(ghost.window) { window.close() } else { gone.insert(ghost.window) }
    }

    /// The ghost becomes the tab's window: let go over it.
    func keepGhost(store: HerdrStore) {
        guard let ghost else { return }
        self.ghost = nil
        save()
        move(tab: ghost.tab, into: ghost.window, store: store)
    }

    /// Shows a terminal in the window it belongs to, brought forward.
    static let select = Notification.Name("HerdrMac Windows Select")

    func reveal(_ address: String, store: HerdrStore) {
        let id = home(ofTerminal: address, in: store.spaces)
        NotificationCenter.default.post(name: Self.select, object: Selection(window: id, address: address))
        nsWindow(id)?.makeKeyAndOrderFront(nil)
    }

    struct Selection { let window: String; let address: String }
}
