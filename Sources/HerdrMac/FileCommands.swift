import AppKit
import HerdrCore
import SwiftUI

/// The focused window's tab and space actions, for the File menu. Equal by window, as
/// `Navigate` (a closure can't be compared; SwiftUI would rebuild the menus endlessly).
struct WindowActions: Equatable {
    let window: UUID
    let newTab: @MainActor () -> Void
    let newSpace: @MainActor () -> Void
    let closeTab: @MainActor () -> Void
    let openRecent: @MainActor (RecentSpace) -> Void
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
            Button("New Space…") { actions?.newSpace() }
                .menuKey("space.new", in: keys)
                .disabled(actions == nil)
            Menu("Open Recent") {
                ForEach(store.recent, id: \.self) { space in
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
