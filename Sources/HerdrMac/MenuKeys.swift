import HerdrCore
import SwiftUI

/// A menu item's key, from the same KeyMap the window's keys use: what keys.json binds to the
/// command, else herdr-mac's default; none when the person gave the key to something else.
extension View {
    func menuKey(_ command: String, _ arg: String? = nil, in keys: KeyMap) -> some View {
        let shortcut = keys.combo(for: .command(command, arg)).flatMap(KeyboardShortcut.init)
        return keyboardShortcut(shortcut)
    }
}

extension KeyboardShortcut {
    init?(_ combo: KeyCombo) {
        let named: [String: KeyEquivalent] = [
            "tab": .tab, "enter": .return, "space": .space, "escape": .escape, "backspace": .delete,
            "delete": .deleteForward, "left": .leftArrow, "right": .rightArrow, "up": .upArrow, "down": .downArrow,
            "home": .home, "end": .end, "pageup": .pageUp, "pagedown": .pageDown,
        ]
        guard let key = named[combo.key] ?? (combo.key.count == 1 ? KeyEquivalent(Character(combo.key)) : nil) else { return nil }
        var m: EventModifiers = []
        if combo.modifiers.contains(.command) { m.insert(.command) }
        if combo.modifiers.contains(.control) { m.insert(.control) }
        if combo.modifiers.contains(.option) { m.insert(.option) }
        if combo.modifiers.contains(.shift) { m.insert(.shift) }
        if combo.modifiers.contains(.function) { return nil } // fn keys show oddly in menus
        self.init(key, modifiers: m)
    }
}
