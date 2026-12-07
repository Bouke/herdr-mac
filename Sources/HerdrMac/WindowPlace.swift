import AppKit
import HerdrCore
import SwiftUI

/// Puts a window back where it was when the app quit, and tells `Windows` it's open. SwiftUI's
/// frame autosave keys the place by window number and view type, and didn't reliably bring
/// the window back after ⌘Q; this keeps one place per window id. The main window's place
/// goes to the first main window only; another (from the Dock, with the main one closed)
/// opens where macOS puts it.
struct WindowPlace: NSViewRepresentable {
    static let key = "HerdrMac Window Frame"
    /// The window's id (`Windows.main` for the main one).
    let id: String
    let store: HerdrStore

    static func key(_ id: String) -> String { id == Windows.main ? key : "\(key) \(id)" }

    func makeNSView(context: Context) -> PlaceView { PlaceView(id: id, store: store) }
    func updateNSView(_ view: PlaceView, context: Context) {}

    final class PlaceView: NSView {
        private static var restored: Set<String> = []
        private let id: String
        private let store: HerdrStore
        private var observers: [NSObjectProtocol] = []

        init(id: String, store: HerdrStore) {
            self.id = id
            self.store = store
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            DebugHarness.trace("place: moved to window \(window?.windowNumber ?? -1)")
            guard let window else { return }
            let id = self.id, key = WindowPlace.key(id)
            MainActor.assumeIsolated { Windows.shared.opened(id, window) }
            // Where it was dropped (a tab dragged off the sidebar), else where it was.
            let saved = Self.restored.contains(id) ? nil
                : MainActor.assumeIsolated { Windows.shared.frames.removeValue(forKey: id) }.map(NSStringFromRect)
                    ?? UserDefaults.standard.string(forKey: key)
            Self.restored.insert(id)
            // After SwiftUI has placed the window; saving starts only then, so SwiftUI's
            // own placement never overwrites the place we're about to restore.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window === window else { return }
                DebugHarness.trace("place: restoring \(saved ?? "nothing")")
                // The plain frame, not NSWindow's descriptor: that one finds its screen by size,
                // and with two screens of the same size it puts the window on the wrong one.
                if let saved {
                    let frame = NSRectFromString(saved)
                    if frame.width > 0, NSScreen.screens.contains(where: { $0.visibleFrame.intersection(frame).width >= 100 }) {
                        window.setFrame(frame, display: true)
                    }
                }
                let save = {
                    MainActor.assumeIsolated {
                        // Not while it follows a dragged tab: every frame would be written.
                        guard !window.styleMask.contains(.fullScreen), Windows.shared.ghost?.window != id else { return }
                        DebugHarness.trace("place: saving \(window.frame)")
                        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: key)
                    }
                }
                let center = NotificationCenter.default
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                    self.observers.append(center.addObserver(forName: name, object: window, queue: .main) { _ in save() })
                }
                // Closed by the person: another window keeps no place, and its spaces go to the
                // main window. Quitting closes them too; they keep theirs then.
                let store = self.store
                self.observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated {
                        if id == Windows.main || Windows.shared.quitting { save() } else { UserDefaults.standard.removeObject(forKey: key) }
                        Windows.shared.closed(id, store: store)
                    }
                })
                // ⌘Q: the windows don't close first.
                self.observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in save() })
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }
}
