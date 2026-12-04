import AppKit
import HerdrCore
import UserNotifications

/// The terminal each window shows, by window number (WindowKeys publishes it).
@MainActor
enum Shown {
    static var byWindow: [Int: String] = [:]

    /// Shown in the window the person is using right now.
    static func isLookedAt(_ address: String) -> Bool {
        NSApp.isActive && NSApp.keyWindow.flatMap { byWindow[$0.windowNumber] } == address
    }
}

/// When an agent needs the person (blocked) or finishes while they aren't looking at it
/// (done), a macOS notification: its space as the title, the session below, what it asks
/// (from its screen) or that it finished. Clicked, it shows the terminal. As a Mac app does:
/// - one per agent, newer news replacing older (its identifier is the terminal's address);
/// - taken away once it's old news: the agent works again, was looked at (here, with the app
///   in front, or marked seen in Herdr), or ended. With persistent notifications or grouping
///   off, only what still waits stays;
/// - a sound for "needs you" only, the system's, so System Settings → Notifications decides;
/// - grouped by space (thread), for when grouping is on.
/// Quiet while herdr-app runs: it alerts for the same agents.
/// The Dock icon counts the agents waiting for the person or finished unseen (until they
/// answer or look, here or in another client), and bounces once when one starts waiting
/// while the app is behind.
@MainActor
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()
    /// Posted when a notification is clicked; `object` is the terminal's address.
    static let showTerminal = Notification.Name("HerdrMac.showTerminal")
    /// The Dock menu's New Space…; `object` is the window to ask it in.
    static let newSpace = Notification.Name("HerdrMac.newSpace")

    /// Each terminal's last status word (OSC 7501: working, blocked, error, done, idle).
    private var last: [String: String] = [:]
    /// Terminals with a notification up.
    private var up: Set<String> = []
    private var baseline = false
    private var store: HerdrStore?
    private var activation: NSObjectProtocol?

    func start(store: HerdrStore, look: Look) {
        guard self.store == nil else { return }
        self.store = store
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        // Coming to the app with an agent shown: that one has been looked at.
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Alerts.shared.tidy() }
        }
        observe()
    }

    private func observe() {
        guard let store else { return }
        withObservationTracking { _ = store.terminals } onChange: {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.check(); self.observe() } }
        }
        check()
    }

    private func check() {
        guard let store else { return }
        let live = store.terminals.values.filter(\.isLive)
        let inSpaces = Set(store.spaces.flatMap { $0.tabs.flatMap(\.terminals) })
        let count = news().count
        let badge = count > 0 ? String(count) : nil
        if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }
        guard !store.terminals.isEmpty else { return }
        // Only terminals in a space ring; a sub-agent reports to its parent.
        defer { baseline = true }
        for t in live {
            let word = t.raw["status"]["state"].string, prev = last[t.address]
            last[t.address] = word
            // The states at launch are what the person left; only changes after that alert.
            guard baseline, word != prev, inSpaces.contains(t.address),
                  let kind = Attention.of(prev: prev, new: word, looking: Shown.isLookedAt(t.address)) else { continue }
            if kind == .blocked { NSApp.requestUserAttention(.informationalRequest) }
            alert(t, kind)
        }
        last = last.filter { address, _ in live.contains { $0.address == address } }
        tidy()
    }

    /// What the Dock icon counts: the agents in a space waiting for the person or finished
    /// unseen, in the sidebar's order.
    private func news() -> [(terminal: CoreTerminal, space: Space, tab: SpaceTab)] {
        guard let store else { return [] }
        return store.spaces.flatMap { space in
            space.tabs.flatMap { tab in
                tab.terminals.compactMap { address in
                    store.terminals[address].flatMap { t in
                        t.isLive && (Self.waits(t) || t.needsSeen) ? (t, space, tab) : nil
                    }
                }
            }
        }
    }

    /// The Dock icon's menu, as Messages': New Space…, then what the badge counts, each one
    /// shown when picked.
    func dockMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(DockItem("New Space…") {
            NSApp.activate()
            guard let window = NSApp.orderedWindows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return }
            window.makeKeyAndOrderFront(nil)
            NotificationCenter.default.post(name: Alerts.newSpace, object: window)
        })
        let news = news()
        if !news.isEmpty { menu.addItem(.separator()) }
        for (t, space, tab) in news {
            let name = store.map { "\($0.displayName(space)): \(Self.session(t, tab: tab))" } ?? t.displayName
            menu.addItem(DockItem("\(name) (\(Self.waits(t) ? "waiting" : "finished"))") {
                NSApp.activate()
                NotificationCenter.default.post(name: Alerts.showTerminal, object: t.address)
            })
        }
        return menu
    }

    /// Waiting for the person: asking (blocked) or stopped on an error.
    static func waits(_ t: CoreTerminal) -> Bool {
        t.agentState == .blocked || t.raw["status"]["state"].string == "error"
    }

    /// Takes away what's old news: a terminal that ended, an agent that works again or whose
    /// "done" was seen, and the one the person is looking at now. Also when another window
    /// shows another terminal (WindowKeys calls it).
    func tidy() {
        guard let store, !up.isEmpty else { return }
        let stale = up.filter { address in
            guard let t = store.terminals[address], t.isLive else { return true }
            return !(Self.waits(t) || t.shownState == .done) || Shown.isLookedAt(address)
        }
        guard !stale.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(stale))
        up.subtract(stale)
    }

    private var herdrAppRuns: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: "dev.herdr.app").isEmpty }

    private func alert(_ t: CoreTerminal, _ kind: Attention) {
        guard !herdrAppRuns, let store, !Shown.isLookedAt(t.address) else { return }
        let space = store.spaces.first { $0.tabs.contains { $0.terminals.contains(t.address) } }
        let tab = space?.tabs.first { $0.terminals.contains(t.address) }
        let content = UNMutableNotificationContent()
        content.title = space.map { store.displayName($0) } ?? "Herdr"
        content.subtitle = Self.session(t, tab: tab)
        content.userInfo = ["terminal": t.address]
        content.threadIdentifier = space?.id ?? "herdr"
        content.interruptionLevel = .active
        let address = t.address
        Task {
            if kind == .blocked {
                // What it asks, from its screen (read now: the status may come before the prompt is drawn).
                let screen = try? await store.client?.call("terminal.read", ["terminal": .string(address)])
                let question = ScreenQuestion.from(screen?["text"].string ?? "")
                content.body = ["Waiting for your input", question].filter { !$0.isEmpty }.joined(separator: "\n")
                content.sound = .default
            } else {
                content.body = "Finished"
            }
            // One per terminal: a newer one replaces the older.
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: address, content: content, trigger: nil))
            up.insert(address)
        }
    }

    /// The session, as the sidebar names it: the pane's name, else the program's title (without
    /// a leading status mark or spinner), else the tab's.
    static func session(_ t: CoreTerminal, tab: SpaceTab?) -> String {
        if let name = tab?.paneNames[t.address] { return name }
        let title = (t.title ?? "").drop { !($0.isLetter || $0.isNumber || "([{\"'~/".contains($0)) }
        if !title.isEmpty { return String(title) }
        return tab.map { "Tab \($0.displayName)" } ?? t.displayName
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let address = response.notification.request.content.userInfo["terminal"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                NSApp.activate()
                if let address { NotificationCenter.default.post(name: Alerts.showTerminal, object: address) }
            }
        }
        completionHandler()
    }

    /// Shown while the app is in front too (another terminal is shown), as a banner.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}

/// A menu item that runs a closure.
private final class DockItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not from a nib") }

    @objc private func fire() { run() }
}
