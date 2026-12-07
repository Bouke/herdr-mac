import AppKit
import HerdrCore
import SwiftUI

/// The focused window's tab and space actions, for the File menu. Equal by window, as
/// `Navigate` (a closure can't be compared; SwiftUI would rebuild the menus endlessly).
struct WindowActions: Equatable {
    let window: UUID
    /// What New Tab (⌘T) starts now, for its title: the shown tab's agent, or nil (a terminal).
    let newTabAgent: KnownAgent?
    /// The machine new tabs start on (the shown space's; nil: this Mac).
    let machine: String?
    let newTab: @MainActor () -> Void
    let newTerminal: @MainActor () -> Void
    let newTabWith: @MainActor (KnownAgent?) -> Void
    let newSpace: @MainActor () -> Void
    let newSpaceInFolder: @MainActor () -> Void
    let closeTab: @MainActor () -> Void
    let openRecent: @MainActor (RecentSpace) -> Void
    let rename: @MainActor (String) -> Void
    let connectMachine: @MainActor () -> Void
    static func == (a: WindowActions, b: WindowActions) -> Bool { a.window == b.window && a.newTabAgent == b.newTabAgent && a.machine == b.machine }
}

extension FocusedValues {
    @Entry var windowActions: WindowActions?
}

/// File menu: New Tab ⌘T, New Space ⌘N (a shell in the home folder, as Herdr's) and Close
/// Tab ⌘W, as in Herdr's keys.json; New Space in Folder… ⇧⌘N for one in a folder picked; and
/// Open Recent with the spaces that closed (Herdr's `recent`).
/// (⌘W reaches WindowKeys first, which closes the tab the same way; the item shows the key.)
struct FileCommands: Commands {
    @FocusedValue(\.windowActions) private var actions
    let store: HerdrStore
    let look: Look

    var body: some Commands {
        let keys = KeyMap(look.keys)
        // In place of the system's New Window (⌘N, which is Herdr's new space here).
        CommandGroup(replacing: .newItem) {
            // A tab like the one shown: "New Claude Code Tab" in a Claude tab.
            Button(actions?.newTabAgent.map { "New \($0.name) Tab" } ?? "New Tab") { actions?.newTab() }
                .menuKey("tab.new", in: keys)
                .disabled(actions == nil)
            // As Terminal.app's New Tab with Profile; its Terminal is ⇧⌘T's.
            Menu("New Tab With") {
                NewTabItems(terminalKey: keys, machine: actions?.machine) { agent in
                    if let agent { actions?.newTabWith(agent) } else { actions?.newTerminal() }
                }
            }
                .disabled(actions == nil)
            Button("New Space") { actions?.newSpace() }
                .menuKey("space.new", in: keys)
                .disabled(actions == nil)
            Button("New Space in Folder…") { actions?.newSpaceInFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(actions == nil)
            Menu("Open Recent") {
                // Not one whose folder is gone: it can't open there again.
                ForEach(store.recent.filter { FileManager.default.fileExists(atPath: $0.folder) }, id: \.self) { space in
                    Button(space.title) { actions?.openRecent(space) }
                        .help(space.folder)
                }
                Divider()
                Button("Clear Menu") { store.clearRecent() }
                    .disabled(store.recent.isEmpty)
            }
            .disabled(actions == nil)
            Button("Close Tab") { actions?.closeTab() }
                .menuKey("tab.close", in: keys)
                .disabled(actions == nil)
            Divider()
            // As Safari's New Window (⌘N there) moves aside for its tabs: ⌥⌘N. A window of its
            // own, as Terminal.app's: a new space there, with a shell in the home folder.
            Button("New Window") {
                let window = Windows.shared.newWindow()
                Task { _ = try? await store.newSpace(folder: FileManager.default.homeDirectoryForCurrentUser.path, window: window) }
            }
                .keyboardShortcut("n", modifiers: [.command, .option])
        }
        // In place of the system's Close (⌘W, which closes a tab here): Safari's Close Window.
        CommandGroup(replacing: .saveItem) {
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
        }
    }
}

/// Tab menu: renaming what's shown, as Herdr's tab.rename, space.rename and pane.rename; the
/// keys are keys.json's, else herdr-mac's (⇧⌘I as Terminal.app's Edit Title).
struct TabCommands: Commands {
    @FocusedValue(\.windowActions) private var actions
    let look: Look

    var body: some Commands {
        let keys = KeyMap(look.keys)
        CommandMenu("Tab") {
            Button("Rename Tab…") { actions?.rename("tab.rename") }.menuKey("tab.rename", in: keys).disabled(actions == nil)
            Button("Rename Space…") { actions?.rename("space.rename") }.menuKey("space.rename", in: keys).disabled(actions == nil)
            Button("Rename Session…") { actions?.rename("pane.rename") }.menuKey("pane.rename", in: keys).disabled(actions == nil)
        }
    }
}
