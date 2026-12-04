import AppKit
import HerdrCore
import TerminalKit
import SwiftUI

/// The window's keys, handled before the terminal and the menus see them (independent of
/// SwiftUI focus: a disabled menu item would pass ⌘1 on to the program), as `KeyMap` says:
/// the person's keys.json, then herdr-mac's defaults. Keys match as Herdr matches them, by the
/// layout's character for the key. The menus show the same keys and run the same commands.
struct WindowKeys: NSViewRepresentable {
    let selection: String?
    let navigate: (Navigation) -> Void
    /// ⌘W: close the current tab (as Herdr's own ⌘W), not the window.
    let closeTab: () -> Void
    let newTab: () -> Void
    let newTerminal: () -> Void
    let newSpace: () -> Void
    /// tab.rename, space.rename, pane.rename: name it in the sidebar.
    let rename: (String) -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.navigate = navigate
        view.closeTab = closeTab
        view.newTab = newTab
        view.newTerminal = newTerminal
        view.newSpace = newSpace
        view.rename = rename
        view.selection = selection
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stop() }

    final class MonitorView: NSView {
        var navigate: ((Navigation) -> Void)?
        var closeTab: (() -> Void)?
        var newTab: (() -> Void)?
        var newTerminal: (() -> Void)?
        var newSpace: (() -> Void)?
        var rename: ((String) -> Void)?
        var selection: String? { didSet { publish() } }
        private var monitor: Any?
        private var dockNewSpace: NSObjectProtocol?
        /// Keys whose press we took: their release is ours too, so the terminal (by then
        /// another one) never gets a release without its press.
        private var swallowed: Set<UInt16> = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            publish()
            // The Dock menu's New Space…, asked of the window in front.
            dockNewSpace = NotificationCenter.default.addObserver(forName: Alerts.newSpace, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.newSpace?() }
            }
            DebugHarness.trace("monitor installed for window \(window!.windowNumber)")
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                // A release belongs to its press, wherever focus went in between (⌘` to
                // another window): no window got the press, so none should get the release.
                if event.type == .keyUp {
                    return self.swallowed.remove(event.keyCode) != nil ? nil : event
                }
                guard let window = self.window, event.window === window, window.attachedSheet == nil else { return event }
                let combo = Self.combo(event)
                let action = Self.keyMap.action(for: combo)
                DebugHarness.trace("keyDown \(combo) → \(action.map { "\($0)" } ?? "not ours")")
                guard let action, self.perform(action, event, in: window) else { return event }
                self.swallowed.insert(event.keyCode)
                return nil
            }
        }

        /// Carries out a key's action; false leaves the key to the menus and the terminal.
        private func perform(_ action: KeyAction, _ event: NSEvent, in window: NSWindow) -> Bool {
            let surface = window.firstResponder as? GhosttySurfaceView
            switch action {
            case .send:
                return false // a Ghostty keybinding (GhosttyRuntime) types it
            case .terminal:
                guard let surface else { return false }
                surface.keyDown(with: event)
                return true
            case .command(let name, _):
                if let nav = action.navigation { navigate?(nav); return true }
                switch name {
                case "tab.new": newTab?()
                case "terminal.open": newTerminal?()
                case "space.new": newSpace?()
                case "tab.close": closeTab?()
                case "fullscreen.toggle": window.toggleFullScreen(nil)
                case "tab.rename", "space.rename", "pane.rename": rename?(name)
                case "app.quit": NSApp.terminate(nil)
                case "app.hide": NSApp.hide(nil)
                case "app.hide_others": NSApp.hideOtherApplications(nil)
                case "window.minimize": window.miniaturize(nil)
                // The terminal's own: only while a terminal has the keyboard (⌘C in a mod's
                // text field copies there).
                case "terminal.copy": guard let surface else { return false }; surface.copy(nil)
                case "terminal.paste": guard let surface else { return false }; surface.pasteClipboard(event)
                case "terminal.select_all": guard let surface else { return false }; surface.selectAll(nil)
                case "terminal.paste_image": guard let surface else { return false }; surface.sendControlV(event)
                default: return false
                }
                return true
            }
        }

        /// keys.json as it is now (Look keeps GhosttyRuntime's copy live).
        @MainActor static var keyMap: KeyMap {
            let keys = GhosttyRuntime.shared.keys
            if keys != cachedKeys { cachedKeys = keys; cachedMap = KeyMap(keys) }
            return cachedMap
        }
        @MainActor private static var cachedKeys = HerdrKeys()
        @MainActor private static var cachedMap = KeyMap()

        /// The key as keys.json names it: named keys by key code, others by the layout's
        /// character for them without modifiers. Arrows and F-keys carry fn by themselves.
        static func combo(_ event: NSEvent) -> KeyCombo {
            let f = event.modifierFlags
            var m: KeyCombo.Modifiers = []
            if f.contains(.command) { m.insert(.command) }
            if f.contains(.control) { m.insert(.control) }
            if f.contains(.option) { m.insert(.option) }
            if f.contains(.shift) { m.insert(.shift) }
            let named = Self.named[event.keyCode]
            if f.contains(.function), named == nil { m.insert(.function) }
            return KeyCombo(pressed: m, named ?? (event.characters(byApplyingModifiers: []) ?? "").lowercased())
        }

        static let named: [UInt16: String] = [
            36: "enter", 76: "enter", 48: "tab", 49: "space", 53: "escape", 51: "backspace", 117: "delete",
            123: "left", 124: "right", 125: "down", 126: "up", 115: "home", 119: "end", 116: "pageup", 121: "pagedown",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10",
            103: "f11", 111: "f12",
        ]

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if let dockNewSpace { NotificationCenter.default.removeObserver(dockNewSpace) }
            dockNewSpace = nil
            swallowed.removeAll()
            // A later window may get this number: it mustn't inherit what this one showed.
            if let published { Shown.byWindow[published] = nil }
            published = nil
        }

        private var published: Int?

        /// For the test harness: what this window shows.
        private func publish() {
            guard let window else { return }
            if let published, published != window.windowNumber { Shown.byWindow[published] = nil }
            published = window.windowNumber
            Shown.byWindow[window.windowNumber] = selection
            // Looking at an agent: its notification is old news.
            Alerts.shared.tidy()
        }

    }
}
