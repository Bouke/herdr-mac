import AppKit
import HerdrCore
import SwiftUI

/// The focused window's tab and space actions, for the File menu. Equal by window, as
/// `Navigate` (a closure can't be compared; SwiftUI would rebuild the menus endlessly).
struct WindowActions: Equatable {
    let window: UUID
    let newTab: @MainActor () -> Void
    let newTabWith: @MainActor (KnownAgent?) -> Void
    let newSpace: @MainActor () -> Void
    let closeTab: @MainActor () -> Void
    let openRecent: @MainActor (RecentSpace) -> Void
    let rename: @MainActor (String) -> Void
    static func == (a: WindowActions, b: WindowActions) -> Bool { a.window == b.window }
}

extension FocusedValues {
    @Entry var windowActions: WindowActions?
}

/// File menu: New Tab ⌘T, New Space… ⌘N and Close Tab ⌘W, as in Herdr's keys.json, and
/// Open Recent with the spaces that closed (Herdr's `recent`).
/// (⌘W reaches WindowKeys first, which closes the tab the same way; the item shows the key.)
struct FileCommands: Commands {
    @FocusedValue(\.windowActions) private var actions
    let store: HerdrStore
    let look: Look

    var body: some Commands {
        let keys = KeyMap(look.keys)
        CommandGroup(before: .newItem) {
            Button("New Tab") { actions?.newTab() }
                .menuKey("tab.new", in: keys)
                .disabled(actions == nil)
            // As Terminal.app's New Tab with Profile.
            Menu("New Tab With") { NewTabItems { actions?.newTabWith($0) } }
                .disabled(actions == nil)
            Button("New Space…") { actions?.newSpace() }
                .menuKey("space.new", in: keys)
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
        }
    }

    /// The system's own File items on ⌘N and ⌘W (New Window, Close) move to ⌥⌘N and ⌘⇧W,
    /// as in Safari: the plain keys are Herdr's (new space, close tab).
    /// SwiftUI drops their keys when ours take ⌘N/⌘W, so they're found by action and title.
    @MainActor static func moveSystemShortcuts() {
        let file = NSApp.mainMenu?.items.dropFirst().first?.submenu?.items ?? []
        for item in file {
            if item.action == #selector(NSWindow.performClose(_:)) {
                item.keyEquivalent = "w"
                item.keyEquivalentModifierMask = [.command, .shift]
            } else if item.title.hasPrefix("New"), item.title.hasSuffix("Window") {
                item.keyEquivalent = "n"
                item.keyEquivalentModifierMask = [.command, .option]
            }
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
