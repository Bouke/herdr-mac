import HerdrCore
import SwiftUI
import TerminalKit

/// Edit → Find for the shown terminal, with the Mac's keys (Safari's, Terminal.app's); ⌘F
/// as keys.json gives `terminal.search`. In place of the text-editing items, which only
/// text views do.
struct FindCommands: Commands {
    @FocusedValue(\.terminalFind) private var find
    let look: Look

    var body: some Commands {
        CommandGroup(replacing: .textEditing) {
            Menu("Find") {
                Button("Find…") { find?.open() }
                    .menuKey("terminal.search", in: KeyMap(look.keys))
                Button("Find Next") { find?.next() }
                    .keyboardShortcut("g")
                Button("Find Previous") { find?.previous() }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                Button("Use Selection for Find") { find?.useSelection() }
                    .keyboardShortcut("e")
            }
            .disabled(find == nil)
        }
    }
}
