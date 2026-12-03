import HerdrCore
import SwiftUI

/// The focused window's switcher, for the Go menu. Equal by window, not by closure: a
/// closure can't be compared, so SwiftUI would treat every update as a change and rebuild
/// the menus in an endless loop.
struct Navigate: Equatable {
    let window: UUID
    let run: @MainActor (Navigation) -> Void
    static func == (a: Navigate, b: Navigate) -> Bool { a.window == b.window }
}

extension FocusedValues {
    @Entry var navigate: Navigate?
}

/// Herdr's switching commands as a native Go menu, with the keys keys.json gives them.
struct NavigationCommands: Commands {
    @FocusedValue(\.navigate) private var navigate
    @FocusedValue(\.windowActions) private var actions
    let look: Look

    var body: some Commands {
        let keys = KeyMap(look.keys)
        CommandMenu("Go") {
            Section {
                item("Next Tab", .tabNext, "tab.next", keys)
                item("Previous Tab", .tabPrev, "tab.prev", keys)
            }
            Section {
                item("Next Space", .spaceNext, "space.next", keys)
                item("Previous Space", .spacePrev, "space.prev", keys)
            }
            Section {
                item("Next Agent", .agentNext, "agent.next", keys)
                item("Previous Agent", .agentPrev, "agent.prev", keys)
            }
            Menu("Tab") {
                ForEach(1...9, id: \.self) { n in item("Tab \(n)", .tabSelect(n), "tab.select", keys, "\(n)") }
            }
            Menu("Space") {
                ForEach(1...9, id: \.self) { n in item("Space \(n)", .spaceSelect(n), "space.select", keys, "\(n)") }
            }
            Divider()
            // As the Finder's Connect to Server, in its Go menu.
            Button("Connect to Machine…") { actions?.connectMachine() }
                .keyboardShortcut("k")
                .disabled(actions == nil)
        }
    }

    private func item(_ title: String, _ nav: Navigation, _ command: String, _ keys: KeyMap, _ arg: String? = nil) -> some View {
        Button(title) { navigate?.run(nav) }
            .menuKey(command, arg, in: keys)
            .disabled(navigate == nil)
    }
}
