import AppKit

/// A right-click on a toolbar button that has a menu for holding it (New Tab's agents) opens
/// that menu, as Safari's Back does. Other toolbar buttons keep the system's toolbar menu.
/// SwiftUI draws such a button as a one-segment NSSegmentedControl with the menu on its
/// segment (filled when it opens), and has no right-click of its own in a toolbar.
@MainActor
enum ToolbarMenus {
    private static var monitor: Any?

    static func install() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            MainActor.assumeIsolated { open(event) } ? nil : event
        }
    }

    /// AppKit shows the key of an item in a toolbar menu (Terminal's ⇧⌘T) only once SwiftUI
    /// has filled the menu bar's File menu, which has that item too. SwiftUI fills it when it
    /// opens, and makes it anew, empty, whenever the window's actions change (another kind of
    /// tab shown). So it's filled on each press of a button with a menu, before that opens.
    private static func fillFileMenu() {
        guard let file = NSApp.mainMenu?.items.dropFirst().first?.submenu else { return }
        file.delegate?.menuNeedsUpdate?(file)
    }

    /// A press on such a button: the File menu filled; for a right-click, its menu opened
    /// (a press goes on to the button, which opens it when held).
    private static func open(_ event: NSEvent) -> Bool {
        // In the title bar, where the toolbar is: outside the content view.
        guard let content = event.window?.contentView, let frame = content.superview,
              let segments = frame.hitTest(frame.convert(event.locationInWindow, from: nil)) as? NSSegmentedControl,
              !segments.isDescendant(of: content), segments.segmentCount == 1,
              let menu = segments.menu(forSegment: 0) else { return false }
        fillFileMenu()
        guard event.type == .rightMouseDown else { return false }
        // Filled now, as holding the button fills it: SwiftUI makes a new, empty one when the
        // view changes (another tab shown), and filling it while it opens drew it wrong.
        menu.delegate?.menuNeedsUpdate?(menu)
        NSMenu.popUpContextMenu(menu, with: event, for: segments)
        return true
    }
}
