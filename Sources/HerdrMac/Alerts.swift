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

/// As herdr-app does: when an agent needs the person (blocked), or finishes while they
/// aren't looking at it (done), a macOS notification that shows the terminal when clicked,
/// and Herdr's sound when settings.json has `sounds` on. Quiet while herdr-app runs: it
/// alerts for the same agents.
@MainActor
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Alerts()
    /// Posted when a notification is clicked; `object` is the terminal's address.
    static let showTerminal = Notification.Name("HerdrMac.showTerminal")

    /// Each terminal's last status word (OSC 7501: working, blocked, error, done, idle).
    private var last: [String: String] = [:]
    private var baseline = false
    private var store: HerdrStore?
    private var look: Look?

    func start(store: HerdrStore, look: Look) {
        guard self.store == nil else { return }
        self.store = store
        self.look = look
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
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
        guard let store, !store.terminals.isEmpty else { return }
        let live = store.terminals.values.filter(\.isLive)
        // Only terminals in a space ring; a sub-agent reports to its parent.
        let inSpaces = Set(store.spaces.flatMap { $0.tabs.flatMap(\.terminals) })
        defer { baseline = true }
        for t in live {
            let word = t.raw["status"]["state"].string, prev = last[t.address]
            last[t.address] = word
            // The states at launch are what the person left; only changes after that alert.
            guard baseline, word != prev, inSpaces.contains(t.address),
                  let kind = Attention.of(prev: prev, new: word, looking: Shown.isLookedAt(t.address)) else { continue }
            alert(t, kind)
        }
        // A terminal that ended takes its notification along: there's nothing left to show.
        let alive = Set(live.map(\.address)), gone = last.keys.filter { !alive.contains($0) }
        if !gone.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: gone) }
        last = last.filter { alive.contains($0.key) }
    }

    private var herdrAppRuns: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: "dev.herdr.app").isEmpty }

    /// A sound always (when sounds are on); the notification unless the person looks at it.
    private func alert(_ t: CoreTerminal, _ kind: Attention) {
        guard !herdrAppRuns, let store else { return }
        playSound(kind)
        guard !Shown.isLookedAt(t.address) else { return }
        let space = store.spaces.first { $0.tabs.contains { $0.terminals.contains(t.address) } }
        let tab = space?.tabs.first { $0.terminals.contains(t.address) }
        let content = UNMutableNotificationContent()
        content.title = kind == .blocked ? "\(name(t)) needs you" : "\(name(t)) finished"
        content.body = [space.map { store.displayName($0) }, tab.map(\.displayName)].compactMap { $0 }.joined(separator: " · ")
        content.userInfo = ["terminal": t.address]
        // One notification per terminal: a newer one replaces the older.
        let request = UNNotificationRequest(identifier: t.address, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// The agent's name as Herdr gives it ("Claude finished"): programs.json's `name`, else
    /// the reported app's first word (claude-code → Claude), else what runs.
    private func name(_ t: CoreTerminal) -> String {
        guard let app = t.agentApp else { return t.displayName }
        let programs = (try? Data(contentsOf: ModHost.appHome.appendingPathComponent("programs.json")))
            .flatMap { try? JSON.parse($0) }?["programs"]
        let first = String(app.split(separator: "-").first ?? Substring(app))
        return programs?[app]["name"].string ?? programs?[first]["name"].string ?? first.capitalized
    }

    /// Herdr's `sounds`: off unless enabled; its own file for done/blocked, else a system sound.
    private func playSound(_ kind: Attention) {
        let sounds = look?.settings.raw["sounds"]
        guard sounds?["enabled"].bool == true else { return }
        if let path = sounds?[kind == .blocked ? "blocked" : "done"].string {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : ModHost.appHome.appendingPathComponent(path)
            if let sound = NSSound(contentsOf: url, byReference: true) { sound.play(); return }
        }
        NSSound(named: kind == .blocked ? "Funk" : "Glass")?.play()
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
