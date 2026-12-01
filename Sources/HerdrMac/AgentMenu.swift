import AppKit
import HerdrCore
import SwiftUI

/// The agents this Mac has (Herdr's list and programs.json's), for the New Tab menus. Asked
/// of the login shell at launch and each time the app comes forward: installing one, or
/// adding it to programs.json, shows up then.
@MainActor @Observable
final class InstalledAgents {
    static let shared = InstalledAgents()
    private(set) var agents: [KnownAgent] = []
    @ObservationIgnored private var activation: NSObjectProtocol?

    private init() {
        refresh()
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { InstalledAgents.shared.refresh() }
        }
    }

    func refresh() {
        Task {
            let programs = (try? Data(contentsOf: ModHost.appHome.appendingPathComponent("programs.json"))).flatMap { try? JSON.parse($0) }
            let found = await KnownAgents.installed(KnownAgents.all(programs: programs ?? .null))
            if found != agents { agents = found }
        }
    }
}

/// The items of a New Tab menu: a shell (Terminal), then each agent this Mac has.
/// `terminalKey`: the keys, to show Terminal's (⇧⌘T, `terminal.open`) where it starts what
/// that key does (the File menu's and the toolbar's; a space's starts in that space).
struct NewTabItems: View {
    var terminalKey: KeyMap? = nil
    let start: (KnownAgent?) -> Void
    @State private var installed = InstalledAgents.shared

    var body: some View {
        Button { start(nil) } label: { Label("Terminal", systemImage: "terminal") }
            .keyboardShortcut(terminalKey?.combo(for: .command("terminal.open", nil)).flatMap(KeyboardShortcut.init))
        if !installed.agents.isEmpty { Divider() }
        ForEach(installed.agents) { agent in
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
