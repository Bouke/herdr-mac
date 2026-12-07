import AppKit
import HerdrCore
import SwiftUI
import TerminalKit

@main
struct HerdrMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = HerdrStore()
    @State private var look = Look()
    @State private var mods = ModHost()
    @State private var places = ModPlaces()

    init() {
        // Started from inside a core terminal (`open` from a shell there), the app inherits
        // that terminal's identity. hc would then treat every attach, run and call as coming
        // from that terminal: refuse to attach to it ("attached to itself") and make new
        // shells its children, ending with it. The app is never inside a terminal.
        for name in ["HC_TERMINAL_ID", "HC_TERMINAL_SOCKET", "HC_SCOPE"] { unsetenv(name) }
        // AppKit's window restoration sometimes brings the app back with no window at all
        // (after a kill). The terminals live in herdr-core, so there's nothing to restore.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true])
        // A tab dragged from a sidebar, let go over a terminal: taken by that window.
        GhosttySurfaceView.appDrops = .init(types: [NSPasteboard.PasteboardType(TabDrag.type.identifier)],
                                            accepts: { TabDragWatch.shared.accepts(in: $0) },
                                            take: { TabDragWatch.shared.take(in: $0) })
    }

    var body: some Scene {
        // A window by its id (`Windows`): nil for the main one. Opening an id that's open
        // brings that window forward.
        WindowGroup("Herdr", id: "main", for: String.self) { $id in
            MainWindow(store: store, look: look, mods: mods, places: places, window: id ?? Windows.main)
        }
        .defaultSize(width: 1280, height: 800)
        .windowToolbarStyle(.unified)
        // A restored "no windows" state would leave the app running without a window.
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Updater.shared.check(manual: true) }
            }
            FileCommands(store: store, look: look)
            NavigationCommands(look: look)
            TabCommands(look: look)
            FindCommands(look: look)
        }
    }
}

struct MainWindow: View {
    let store: HerdrStore
    let look: Look
    let mods: ModHost
    let places: ModPlaces
    let window: String
    @Environment(\.openWindow) private var openWindow
    /// Once for the app, not per window: a second `store.start()` would connect again.
    private static var started = false

    var body: some View {
        ContentView(window: window)
            .environment(store)
            .environment(look)
            .environment(mods)
            .environment(places)
            .task {
                guard !Self.started else { return }
                Self.started = true
                look.start(); store.start(); Alerts.shared.start(store: store, look: look)
                Windows.shared.openWindow = { openWindow(id: "main", value: $0) }
                Windows.shared.store = store
                Windows.shared.reopenSaved()
            }
            .frame(minWidth: 640, minHeight: 360)
            .background(WindowPlace(id: window, store: store))
            // Light or dark as the system is, unless Herdr's settings.json forces one.
            .preferredColorScheme(look.forcedScheme)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Hitches.start()
        PoolWatch.start()
        // A bare SwiftPM executable starts as a background process.
        NSApp.setActivationPolicy(.regular)
        // No AppKit window tabs: they'd add their own ⌃⇥ items; tabs here are Herdr's.
        NSWindow.allowsAutomaticWindowTabbing = false
        MainActor.assumeIsolated { ToolbarMenus.install() }
        DebugHarness.install()
        MainActor.assumeIsolated { Updater.shared.start() }
        _ = MainActor.assumeIsolated { GhosttyRuntime.shared }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? { MainActor.assumeIsolated { Alerts.shared.dockMenu() } }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Before SwiftUI closes the windows on the way out: they aren't closed by the person.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { Windows.shared.quitting = true }
        return .terminateNow
    }
}
