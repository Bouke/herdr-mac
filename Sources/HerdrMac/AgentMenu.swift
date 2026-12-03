import AppKit
import HerdrCore
import SwiftUI

/// The agents this Mac has (Herdr's list and programs.json's), for the New Tab menus. Asked
/// of the login shell at launch and each time the app comes forward: installing one, or
/// adding it to programs.json, shows up then.
@MainActor @Observable
final class InstalledAgents {
    static let shared = InstalledAgents()
    /// This Mac's.
    private(set) var agents: [KnownAgent] = []
    /// Every agent people can start (programs.json's `run`), installed here or not: one an
    /// agent on another machine runs is there, whatever this Mac has.
    private(set) var known: [KnownAgent] = []
    /// Other machines', by name, once asked.
    private var elsewhere: [String: [KnownAgent]] = [:]
    @ObservationIgnored private var asking: Set<String> = []
    @ObservationIgnored private var activation: NSObjectProtocol?

    private init() {
        refresh()
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InstalledAgents.shared.refresh() }
        }
    }

    func refresh() {
        let programs = (try? Data(contentsOf: ModHost.appHome.appendingPathComponent("programs.json"))).flatMap { try? JSON.parse($0) }
        let all = KnownAgents.all(programs: programs ?? .null)
        if all != known { known = all }
        Task {
            let found = await KnownAgents.installed(all)
            if found != agents { agents = found }
        }
        for machine in elsewhere.keys { ask(machine) }
    }

    /// A machine's agents (nil: this Mac's). Another machine's are asked for the first time
    /// they're wanted (a menu opening), and again when the app comes forward.
    func agents(on machine: String?) -> [KnownAgent] {
        guard let machine else { return agents }
        if elsewhere[machine] == nil { ask(machine) }
        return elsewhere[machine] ?? []
    }

    private func ask(_ machine: String) {
        guard !asking.contains(machine), let hc = HcClient.locate() else { return }
        asking.insert(machine)
        let all = known
        Task {
            let found = await KnownAgents.installed(all, on: machine, hc: hc)
            asking.remove(machine)
            if elsewhere[machine] != found { elsewhere[machine] = found }
        }
    }
}

/// The items of a New Tab menu: a shell (Terminal), then each agent this Mac has.
/// `terminalKey`: the keys, to show Terminal's (⇧⌘T, `terminal.open`) where it starts what
/// that key does (the File menu's and the toolbar's; a space's starts in that space).
struct NewTabItems: View {
    var terminalKey: KeyMap? = nil
    /// Where the tab starts (nil: this Mac): that machine's agents.
    var machine: String? = nil
    let start: (KnownAgent?) -> Void
    @State private var installed = InstalledAgents.shared

    var body: some View {
        Button { start(nil) } label: { Label("Terminal", systemImage: "terminal") }
            .keyboardShortcut(terminalKey?.combo(for: .command("terminal.open", nil)).flatMap(KeyboardShortcut.init))
        let agents = installed.agents(on: machine)
        if !agents.isEmpty { Divider() }
        ForEach(agents) { agent in
            Button { start(agent) } label: {
                if let image = ProgramIcons.menuImage(agent.id) {
                    Label { Text(agent.name) } icon: { Image(nsImage: image) }
                } else {
                    Text(agent.name)
                }
            }
        }
    }
}
