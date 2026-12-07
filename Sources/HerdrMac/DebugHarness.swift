import AppKit
import UserNotifications
import HerdrCore
import TerminalKit

#if DEBUG
/// Test hooks for checking the real UI without a person at the keyboard.
///
/// - `kill -USR1 <pid>` writes the window to `$TMPDIR/herdr-mac-shot.png` (Metal included;
///   an app may always capture its own windows, so no Screen Recording permission).
/// - `kill -USR2 <pid>` runs `$TMPDIR/herdr-mac-keys.txt` and logs to
///   `$TMPDIR/herdr-mac-harness.log`. Key events go through `NSApp.sendEvent`, like real
///   keypresses (menus, performKeyEquivalent, keyDown), but stay inside this process:
///   they can never reach another app. Refused unless HERDR_MAC_ONLY_TYPE_IN names the test
///   terminals; key/text/pke stop unless one of those is selected. Script lines:
///     key ctrl+tab | key cmd+shift+] | key cmd+1     press a key combination
///     text echo hi                                    type text (letters, digits, space, - .)
///     require t56                                     stop unless this terminal is selected
///     pke cmd+1                                       which handler would take it (dry run)
///     nav tabNext | nav tab:2 | nav space:1           run a switching command as the Go menu does
///     menu                                            log the Go menu's items
///     activate                                        bring the app forward (takes focus!)
///     wait 300 | log label | shot name | where (the window's frame) | scheme light|dark
///     hit 1187 26                                     log the views under a point (from the top left; a list row: all its views)
///     popmenu 1187 26                                 open the menu a right-click there opens, log it
///     holdmenu 1187 26                                press and hold the button there, log the menu it opens
///     mainmenu File | mainmenu peek File              build that menu bar menu as opening it would (or not), log it
///     front                                           order the window front without taking the keyboard
///     windows | tearoff <tab> | movespace <space> | closewindow <id prefix>   herdr-mac's windows
///     movetab <tab> <id prefix | main>                let a dragged tab go over that window
///     lagwatch 15                                     for 15 s, how late the main thread runs what's queued for it
///     lagstart | mark tab 3 | lagstop                 the worst main-thread delay per marked step in between
/// Main-thread delays per marked step (lagstart … mark … lagstop).
final class LagRun: @unchecked Sendable {
    private let lock = NSLock()
    private var current = "start"
    private var worst: [(String, Double)] = [("start", 0)]
    private var _stopped = false
    var stopped: Bool { get { lock.withLock { _stopped } } set { lock.withLock { _stopped = newValue } } }
    func mark(_ label: String) { lock.withLock { current = label; worst.append((label, 0)) } }
    func add(_ ms: Double) { lock.withLock { if ms > worst[worst.count - 1].1 { worst[worst.count - 1].1 = ms } } }
    var worstPerMark: [(String, Double)] { lock.withLock { worst } }
}

/// Main-thread delays, collected from another thread.
final class LagLog: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Double] = []
    func add(_ ms: Double) { lock.withLock { all.append(ms) } }
    var values: [Double] { lock.withLock { all } }
}

enum DebugHarness {
    /// A menu item as the log shows it: its title, key and modifiers.
    @MainActor static func describe(_ item: NSMenuItem) -> String {
        item.isSeparatorItem ? "---" : "\(item.title)\(item.keyEquivalent.isEmpty ? "" : " [\(item.keyEquivalentModifierMask.rawValue >> 17):\(item.keyEquivalent)]")\(item.isHidden ? "(hidden)" : "")"
    }

    /// What the harness's window shows.
    @MainActor static var selection: String? { window.flatMap { Shown.byWindow[$0.windowNumber] } }
    /// Lines from inside the app (the key monitor...), shown by the `trace` script line.
    @MainActor static var traces: [String] = []
    @MainActor static func trace(_ line: String) { traces.append(line); if traces.count > 100 { traces.removeFirst() } }
    /// The window's switcher, as the Go menu calls it.
    @MainActor static var navigate: ((Navigation) -> Void)?
    /// The sidebar's drop, as a drag ending between its rows performs it.
    @MainActor static var dropTab: ((_ tab: String, _ space: String, _ row: Int) -> Void)?
    @MainActor static var store: HerdrStore?
    @MainActor private static var lagRun: LagRun?
    private nonisolated(unsafe) static var sources: [DispatchSourceSignal] = []

    static func install() {
        for (sig, action) in [(SIGUSR1, { MainActor.assumeIsolated { _ = capture("shot") } }), (SIGUSR2, { MainActor.assumeIsolated { runScript() } })] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler(handler: action)
            s.resume()
            sources.append(s)
        }
    }

    private static let tmp = FileManager.default.temporaryDirectory

    @MainActor private static var window: NSWindow? {
        NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.frame.height > 100 }
    }

    /// The terminal on screen in the window.
    @MainActor private static var shownSurface: GhosttySurfaceView? {
        func search(_ v: NSView) -> GhosttySurfaceView? {
            if let s = v as? GhosttySurfaceView, !s.isHidden { return s }
            return v.subviews.lazy.compactMap(search).first
        }
        return window?.contentView.flatMap(search)
    }

    // MARK: Snapshot

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    @MainActor @discardableResult static func capture(_ name: String) -> String? {
        guard let window, let handle = dlopen(nil, RTLD_NOW), let sym = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        // CGWindowListCreateImage is obsoleted in the SDK but still present; own windows only.
        let create = unsafeBitCast(sym, to: CreateImage.self)
        guard let image = create(.null, 1 << 3, UInt32(window.windowNumber), 1 << 0 | 1 << 3)?.takeRetainedValue() else { return nil }
        let url = tmp.appendingPathComponent(name == "shot" ? "herdr-mac-shot.png" : "herdr-mac-\(name).png")
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
        return url.path
    }

    // MARK: Key script

    @MainActor private static var log: [String] = []

    /// Terminals a script may type into (`HERDR_MAC_ONLY_TYPE_IN`); every other terminal is
    /// attached watch-only then. Without it, scripts are refused.
    static let allowed: Set<String>? = ProcessInfo.processInfo.environment["HERDR_MAC_ONLY_TYPE_IN"]
        .map { Set($0.split(separator: ",").map(String.init)) }

    @MainActor static func runScript() {
        guard allowed != nil else {
            log = []
            finish("refused: set HERDR_MAC_ONLY_TYPE_IN to the test terminals first")
            return
        }
        let script = (try? String(contentsOf: tmp.appendingPathComponent("herdr-mac-keys.txt"), encoding: .utf8)) ?? ""
        log = []
        if NSApp.keyWindow == nil { log.append("note: no key window (app in the background or screen locked); add `activate` to take focus") }
        run(script.split(separator: "\n").map(String.init), at: 0)
    }

    @MainActor private static func run(_ lines: [String], at i: Int) {
        guard i < lines.count else { finish("done"); return }
        let line = lines[i].trimmingCharacters(in: .whitespaces)
        let (cmd, arg) = line.firstIndex(of: " ").map { (String(line[..<$0]), String(line[line.index(after: $0)...])) } ?? (line, "")
        var delay = 0.25
        if ["key", "text", "pke"].contains(cmd), !(allowed?.contains(selection ?? "") ?? false) {
            finish("ABORT: \(cmd) with \(selection ?? "nothing") selected, not a test terminal")
            return
        }
        switch cmd {
        case "key":
            guard let (code, chars, flags) = combo(arg) else { finish("bad key: \(arg)"); return }
            press(code, chars, flags)
        case "text":
            guard arg.allSatisfy({ keyFor($0) != nil }) else { finish("bad text: \(arg)"); return }
            for c in arg { let (code, shift) = keyFor(c)!; press(code, String(c), shift ? .shift : []) }
        case "require":
            guard selection == arg else { finish("ABORT: selection is \(selection ?? "nil"), not \(arg)"); return }
            delay = 0
        case "activate":
            // Takes focus from whatever the person is doing: only when the script asks.
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            delay = 0.8
        case "wait": delay = (Double(arg) ?? 300) / 1000
        case "log": log.append("\(arg): selection=\(selection ?? "nil") key=\(NSApp.keyWindow != nil) responder=\(window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")"); delay = 0
        case "nav":
            let nav: Navigation? = switch arg {
            case "tabNext": .tabNext
            case "tabPrev": .tabPrev
            case "spaceNext": .spaceNext
            case "spacePrev": .spacePrev
            case "agentNext": .agentNext
            case "agentPrev": .agentPrev
            default:
                if arg.hasPrefix("tab:"), let n = Int(arg.dropFirst(4)) { .tabSelect(n) }
                else if arg.hasPrefix("space:"), let n = Int(arg.dropFirst(6)) { .spaceSelect(n) }
                else { nil }
            }
            guard let nav, let navigate else { finish("bad nav: \(arg)"); return }
            navigate(nav)
        case "pke":
            // A pure check: which handler would take this key? Nothing is performed.
            guard let (code, chars, flags) = combo(arg), let window,
                  let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) else { finish("bad key: \(arg)"); return }
            let combo = WindowKeys.MonitorView.combo(e)
            let action = WindowKeys.MonitorView.keyMap.action(for: combo).map { "\($0)" } ?? "-"
            let binding = (window.firstResponder as? GhosttySurfaceView)?.isBinding(e) ?? false
            log.append("pke \(arg): \(combo) → \(action) terminal-binding=\(binding)")
            delay = 0
        case "menu": log.append("menu: \(goMenu())"); delay = 0
        case "quit": NSApp.terminate(nil); delay = 0
        case "tables":
            // How the window's tables take the keyboard (the sidebar list should refuse it).
            func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
            let found = window?.contentView.map(tables) ?? []
            log.append("tables: " + found.map { "\(type(of: $0)) refuses=\($0.refusesFirstResponder) rows=\($0.numberOfRows)" }.joined(separator: ", "))
            delay = 0
        case "outline":
            // Which sidebar rows fold (a section header with the system's chevron), and whether open.
            func outlines(_ v: NSView) -> [NSOutlineView] { (v as? NSOutlineView).map { [$0] } ?? v.subviews.flatMap(outlines) }
            guard let outline = window?.contentView.map(outlines)?.first else { finish("no outline"); return }
            log.append("outline: " + (0..<outline.numberOfRows).compactMap { i -> String? in
                let item = outline.item(atRow: i)
                return outline.isExpandable(item) ? "\(i):\(outline.isItemExpanded(item) ? "open" : "folded")" : nil
            }.joined(separator: " "))
            delay = 0
        case "scheme":
            // scheme light|dark: as if the Mac changed appearance, for the terminals only.
            let runtime = GhosttyRuntime.shared
            runtime.apply(settings: runtime.settings, keys: runtime.keys, dark: arg == "dark")
            log.append("scheme \(arg)"); delay = 0
        case "rows":
            // The sidebar's rows in screen points, top-left origin (CGEvent's), with what each
            // shows: for driving a real mouse (scripts/mousedriver) at them.
            func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
            guard let window, let table = window.contentView.map(tables)?.first, let store else { finish("no sidebar"); return }
            var labels: [String] = []
            for space in store.spaces {
                labels.append("header \(store.displayName(space)) \(space.id)")
                for tab in space.tabs { for a in tab.terminals where store.terminals[a]?.isLive == true { labels.append("row \(a) tab \(tab.id)") } }
            }
            if !store.looseTerminals.isEmpty { labels.append("header Other terminals") ; labels += store.looseTerminals.map { "row \($0.address)" } }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            for i in 0..<table.numberOfRows {
                let r = window.convertToScreen(table.convert(table.rect(ofRow: i), to: nil))
                log.append(String(format: "row %d: x %.0f y %.0f w %.0f h %.0f  %@", i, r.minX, top - r.maxY, r.width, r.height, i < labels.count ? labels[i] : "?"))
            }
            delay = 0
        case "surfaces":
            // What each terminal view runs: the relay or `hc attach`, never anything else.
            let ps = Process(), out = Pipe()
            ps.executableURL = URL(fileURLWithPath: "/bin/ps")
            ps.arguments = ["-axo", "ppid=,command="]
            ps.standardOutput = out
            try? ps.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let me = String(getpid())
            let kids = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix(me + " ") && $0.contains("/usr/bin/login") }
            let other = kids.filter { $0.contains("--lost") || !($0.contains("herdr-mac-attach") || $0.contains("' 'attach' ")) }
            log.append("surfaces: \(kids.count - other.count) attached, \(other.count) other" + other.map { "\n  " + $0 }.joined())
            delay = 0
        case "modrenders":
            // modrenders: renders per mod since the last `modrenders`, and their time.
            for (name, r) in ModInstance.renders.sorted(by: { $0.value.ms > $1.value.ms }) {
                log.append(String(format: "modrenders %@: %d, %.0f ms", name, r.count, r.ms))
            }
            ModInstance.renders = [:]
            delay = 0
        case "relaunch":
            // relaunch: quits and opens this copy again, as Update and Restart does.
            Updater.relaunch(Bundle.main.bundleURL)
            delay = 0
        case "badge": log.append("badge: \(NSApp.dockTile.badgeLabel ?? "nil")"); delay = 0
        case "notifyauth":
            // Whether macOS lets this app post notifications, and why not.
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                UNUserNotificationCenter.current().getNotificationSettings { s in
                    let line = "notifyauth: granted=\(granted) error=\(error.map { "\($0)" } ?? "nil") status=\(s.authorizationStatus.rawValue) sound=\(s.soundSetting.rawValue) badge=\(s.badgeSetting.rawValue)"
                    DispatchQueue.main.async { MainActor.assumeIsolated { log.append(line) } }
                }
            }
            delay = 2
        case "notifications":
            // What's in Notification Center from this app: id, title, subtitle, body.
            UNUserNotificationCenter.current().getDeliveredNotifications { list in
                let lines = list.map { n in
                    let c = n.request.content
                    return "\(n.request.identifier) [\(c.threadIdentifier)] \(c.title) / \(c.subtitle) / \(c.body.replacingOccurrences(of: "\n", with: " | ")) sound=\(c.sound != nil)"
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { log.append("notifications: " + (lines.isEmpty ? "none" : lines.joined(separator: " ;; "))) } }
            }
            delay = 0.5
        case "visible":
            // Whether the selected sidebar row is in view.
            func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
            guard let table = window?.contentView.map(tables)?.first else { finish("no sidebar"); return }
            let row = table.selectedRow
            log.append("visible: row \(row) \(row >= 0 && table.visibleRect.contains(table.rect(ofRow: row)) ? "in view" : "OUT OF VIEW") list height \(Int(table.enclosingScrollView?.frame.height ?? 0))")
            delay = 0
        case "droptab":
            // droptab <tab> <space> <row>: what dropping a dragged tab between rows does.
            let v = arg.split(separator: " ").map(String.init)
            guard v.count == 3, let row = Int(v[2]), let dropTab else { finish("bad droptab: \(arg)"); return }
            dropTab(v[0], v[1], row)
            delay = 1
        case "recent":
            log.append("recent: " + (store?.recent.map { "\($0.title)=\($0.folder)" }.joined(separator: ", ") ?? "-"))
            delay = 0
        case "reopen":
            // reopen <folder>: File → Open Recent's item for that folder.
            guard let store, let space = store.recent.first(where: { $0.folder == arg }) else { finish("not recent: \(arg)"); return }
            Task { _ = try? await store.reopen(space) }
            delay = 1.5
        case "doc":
            log.append("doc: " + (store?.spaces.map { "\($0.id.prefix(8))[\($0.tabs.map { String($0.id.prefix(8)) }.joined(separator: ","))]" }.joined(separator: " ") ?? "-"))
            delay = 0
        case "where": log.append("where: \(window.map { "\($0.frame)" } ?? "no window")"); delay = 0
        case "windows":
            // Each open window: its id, frame, what it shows and its spaces.
            let w = Windows.shared
            for id in w.open {
                let ns = w.nsWindow(id)
                let spaces = store?.spaces.filter { w.home(of: $0) == id }.map { "\($0.id)\($0.window.map { "@\($0.prefix(8))" } ?? "")" } ?? []
                log.append("window \(id.isEmpty ? "main" : String(id.prefix(8))): \(ns.map { "\($0.frame)" } ?? "-") shows \(ns.flatMap { Shown.byWindow[$0.windowNumber] } ?? "nil") spaces \(spaces.joined(separator: " "))")
            }
            delay = 0
        case "tearoff":
            // tearoff <tab>: Move to New Window on that tab's row.
            guard let store else { finish("no store"); return }
            Windows.shared.moveToNewWindow(tab: arg, store: store)
            delay = 1.5
        case "movespace":
            // movespace <space>: Move to New Window on that space's header.
            guard let store else { finish("no store"); return }
            Windows.shared.moveToNewWindow(space: arg, store: store)
            delay = 1.5
        case "movetab":
            // movetab <tab> <window prefix | main>: let go over that window.
            let v = arg.split(separator: " ").map(String.init)
            guard v.count == 2, let store, let target = Windows.shared.open.first(where: { v[1] == "main" ? $0.isEmpty : !$0.isEmpty && $0.hasPrefix(v[1]) })
            else { finish("bad movetab: \(arg)"); return }
            Windows.shared.moveTab(v[0], to: target, store: store)
            delay = 1.5
        case "winframe", "winrows":
            // winframe <id prefix | main> x y w h: place that window (bottom-left origin) over
            // the others without the keyboard. winrows <id prefix | main>: its sidebar's rows
            // in screen points from the top left, and its terminal area's middle.
            let v = arg.split(separator: " ").map(String.init)
            guard let first = v.first, let id = Windows.shared.open.first(where: { first == "main" ? $0.isEmpty : !$0.isEmpty && $0.hasPrefix(first) }),
                  let w = Windows.shared.nsWindow(id) else { finish("no window \(arg)"); return }
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            if cmd == "winframe" {
                let n = v.dropFirst().compactMap(Double.init)
                guard n.count == 4 else { finish("bad winframe: \(arg)"); return }
                w.setFrame(NSRect(x: n[0], y: n[1], width: n[2], height: n[3]), display: true)
                w.orderFrontRegardless()
                delay = 0.5
            } else {
                func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
                guard let table = w.contentView.map(tables)?.first else { finish("no sidebar"); return }
                for i in 0..<table.numberOfRows {
                    let r = w.convertToScreen(table.convert(table.rect(ofRow: i), to: nil))
                    log.append(String(format: "row %d: x %.0f y %.0f w %.0f h %.0f", i, r.minX, top - r.maxY, r.width, r.height))
                }
                let f = w.frame
                log.append(String(format: "window: x %.0f y %.0f w %.0f h %.0f (top-left origin)", f.minX, top - f.maxY, f.width, f.height))
                delay = 0
            }
        case "newwindow":
            // newwindow <folder>: File → New Window, with its shell there.
            guard let store else { finish("no store"); return }
            let id = Windows.shared.newWindow()
            Task { _ = try? await store.newSpace(folder: arg, window: id) }
            delay = 1.5
        case "closewindow":
            // closewindow <id prefix>: as the window's close button.
            guard let id = Windows.shared.open.first(where: { !$0.isEmpty && $0.hasPrefix(arg) }) else { finish("no window \(arg)"); return }
            Windows.shared.nsWindow(id)?.performClose(nil)
            delay = 1.5
        case "holdmenu":
            // holdmenu x y: press and hold the button there until its own menu opens (as a
            // person holding it), log what that menu shows, close it.
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 2, let frame = window?.contentView?.superview,
                  let seg = frame.hitTest(NSPoint(x: v[0], y: frame.bounds.height - v[1])) as? NSSegmentedControl,
                  let window = seg.window else { finish("no button at \(arg)"); return }
            let at = seg.convert(NSPoint(x: 18, y: 18), to: nil)
            let tracking = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                MainActor.assumeIsolated {
                    guard let shown = note.object as? NSMenu else { return }
                    log.append("opened \(shown === seg.menu(forSegment: 0) ? "the segment's menu" : "another menu"): \(shown.items.map(describe))")
                }
            }
            let timer = Timer(timeInterval: 1.2, repeats: false) { _ in
                MainActor.assumeIsolated {
                    let menu = seg.menu(forSegment: 0)
                    log.append("held menu: \(menu?.items.map(describe) ?? [])")
                    menu?.cancelTracking()
                    NotificationCenter.default.removeObserver(tracking)
                    NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: at, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                       context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!, atStart: false)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            // Through the app, as a person's press comes (its monitors see it), to the button.
            NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseDown, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false)
            delay = 2
        case "mainmenu":
            // mainmenu File: build that menu of the menu bar (and its submenus) as opening it
            // would, and log its items.
            // mainmenu peek File: log it as it is, without building it.
            let peek = arg.hasPrefix("peek ")
            let name = peek ? String(arg.dropFirst(5)) : arg
            // mainmenu File > New Tab With: only that submenu.
            let path = name.components(separatedBy: " > ")
            guard let top = NSApp.mainMenu?.items.first(where: { $0.title == path[0] })?.submenu else { finish("no menu \(arg)"); return }
            let menu = path.count > 1 ? top.items.first { $0.title == path[1] }?.submenu ?? top : top
            func build(_ m: NSMenu) {
                guard !peek else { return }
                m.delegate?.menuNeedsUpdate?(m)
                m.update()
                for item in m.items { if let sub = item.submenu { build(sub) } }
            }
            build(menu)
            log.append("\(path[0]): \(top.items.map(describe))")
            for item in top.items { if let sub = item.submenu { log.append("  \(item.title): \(sub.items.map(describe))") } }
            delay = 0
        case "front":
            // Over other windows without taking the keyboard (drawn, so it can be captured).
            window?.orderFrontRegardless()
            delay = 0.5
        case "lagstart":
            // lagstart … lagstop: how late the main thread ran during the lines between, the
            // worst per line (as `mark`s them), checked every 2 ms.
            Self.lagRun = LagRun()
            let run = Self.lagRun!
            Thread.detachNewThread {
                while !run.stopped {
                    let sent = DispatchTime.now().uptimeNanoseconds
                    let got = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { run.add(Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e6); got.signal() }
                    got.wait()
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }
            delay = 0.3
        case "lagstop":
            guard let run = Self.lagRun else { finish("no lagstart"); return }
            run.stopped = true
            for (label, worst) in run.worstPerMark { log.append(String(format: "lag %@: %.0f ms", label, worst)) }
            Self.lagRun = nil
            delay = 0
        case "mark":
            Self.lagRun?.mark(arg)
            delay = 0
        case "lagwatch":
            // lagwatch 15: for that many seconds, how late the main thread runs what's queued
            // for it (libghostty shows each new frame that way), checked every 2 ms.
            let seconds = Double(arg) ?? 10
            let lags = LagLog()
            Thread.detachNewThread {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    let sent = DispatchTime.now().uptimeNanoseconds
                    let got = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { lags.add(Double(DispatchTime.now().uptimeNanoseconds - sent) / 1e6); got.signal() }
                    got.wait()
                    Thread.sleep(forTimeInterval: 0.002)
                }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let all = lags.values.sorted()
                        func over(_ ms: Double) -> Int { all.filter { $0 > ms }.count }
                        log.append(String(format: "lagwatch: %d checks, >8ms %d, >16ms %d, >33ms %d, >100ms %d, max %.0f ms",
                                          all.count, over(8), over(16), over(33), over(100), all.last ?? 0))
                        run(lines, at: i + 1)
                    }
                }
            }
            return
        case "tearprobe":
            // tearprobe 10: whether libghostty draws into the surface on screen (TearProbe).
            TearProbe.start(seconds: Double(arg) ?? 10) { line in
                log.append(line)
                run(lines, at: i + 1)
            }
            return
        case "stall":
            // stall 30 100 50: block the main thread 30 ms, every 100 ms, 50 times (a positive
            // control for tearprobe: a late main thread). Runs alongside the next lines.
            let v = arg.split(separator: " ").compactMap { Double($0) }
            let (ms, every, times) = (v.first ?? 30, v.count > 1 ? v[1] : 100, v.count > 2 ? Int(v[2]) : 50)
            for k in 0..<times {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(k) * every / 1000) { usleep(UInt32(ms * 1000)) }
            }
            delay = 0
        case "find", "findnext", "findprev", "findclose":
            // find [words]: the shown terminal's find bar as ⌘F and typing would; then the count.
            guard let find = shownSurface?.find else { finish("no shown terminal"); return }
            switch cmd {
            case "find": find.open(); if !arg.isEmpty { find.needle = arg }
            case "findnext": find.next()
            case "findprev": find.previous()
            default: find.close()
            }
            delay = 0.6
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { log.append("\(cmd) \(arg): shown=\(find.shown) needle=\(find.needle) \(find.count)") }
        case "wtitle": log.append("wtitle: \(window?.title ?? "nil") / \(window?.subtitle ?? "nil")"); delay = 0
        case "surfaceshot":
            log.append("surfaceshot: " + TearProbe.snapshot(to: tmp.appendingPathComponent("herdr-mac-surface-\(arg).png").path))
            delay = 0
        case "popmenu":
            // popmenu x y: open the menu a right-click there opens, shoot its window, close it.
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 2, let frame = window?.contentView?.superview,
                  let seg = frame.hitTest(NSPoint(x: v[0], y: frame.bounds.height - v[1])) as? NSSegmentedControl,
                  let menu = seg.menu(forSegment: 0) else { finish("no menu at \(arg)"); return }
            let timer = Timer(timeInterval: 0.8, repeats: false) { _ in
                MainActor.assumeIsolated {
                    for w in NSApp.windows where w.isVisible && "\(type(of: w))".contains("Menu") {
                        log.append("menu window \(type(of: w)) \(w.frame)")
                        log.append("open menu: " + menu.items.map { $0.isSeparatorItem ? "---" : "\($0.title)\($0.isHidden ? "(hidden)" : "")\($0.isSectionHeader ? "(header)" : "")\($0.isEnabled ? "" : "(disabled)")\($0.image == nil ? "" : "+img")" }.joined(separator: ", "))
                        guard let view = w.contentView?.superview ?? w.contentView,
                              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                        view.cacheDisplay(in: view.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: tmp.appendingPathComponent("herdr-mac-menu.png"))
                    }
                    menu.cancelTracking()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            let at = seg.convert(NSPoint(x: 18, y: 30), to: nil)
            let event = NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: 0,
                                           windowNumber: seg.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSMenu.popUpContextMenu(menu, with: event, for: seg)
            delay = 0
        case "hit":
            // hit x y: the views under that point (from the window's top left), innermost first.
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 2, let frame = window?.contentView?.superview else { finish("bad hit: \(arg)"); return }
            var view = frame.hitTest(NSPoint(x: v[0], y: frame.bounds.height - v[1]))
            while let found = view {
                log.append("hit: \(type(of: found)) id=\(found.accessibilityIdentifier()) label=\(found.accessibilityLabel() ?? "-")")
                if let seg = found as? NSSegmentedControl {
                    for i in 0..<seg.segmentCount {
                        let menu = seg.menu(forSegment: i)
                        if let menu { menu.delegate?.menuNeedsUpdate?(menu) }
                        log.append("  segment \(i): menu=\(menu.map { "\($0.items.map { $0.isSeparatorItem ? "---" : "\($0.title)\($0.isHidden ? "(hidden)" : "")\($0.image == nil ? "" : "+img")\($0.keyEquivalent.isEmpty ? "" : " [\($0.keyEquivalentModifierMask.rawValue):\($0.keyEquivalent)]")" })" } ?? "nil")")
                    }
                    log.append("  bounds=\(seg.bounds) style=\(seg.segmentStyle.rawValue)")
                }
                if found is NSTableRowView {
                    func dump(_ v: NSView, _ depth: Int) {
                        log.append("  " + String(repeating: "  ", count: depth) + "\(type(of: v)) id=\(v.identifier?.rawValue ?? "-") hidden=\(v.isHidden) alpha=\(v.alphaValue) frame=\(v.frame)")
                        for s in v.subviews { dump(s, depth + 1) }
                    }
                    dump(found, 0)
                }
                view = found.superview
            }
            delay = 0
        case "frame":
            // frame x y w h: move the window as a person would (autosave sees it).
            let v = arg.split(separator: " ").compactMap { Double($0) }
            guard v.count == 4, let window else { finish("bad frame: \(arg)"); return }
            window.setFrame(NSRect(x: v[0], y: v[1], width: v[2], height: v[3]), display: true)
            log.append("frame set: \(window.frame) autosave=\(window.frameAutosaveName)")
            delay = 0.3
        case "drag":
            // drag <seconds>: widen and narrow the window every frame, as a person dragging its edge.
            guard let window else { finish("no window"); return }
            let start = window.frame, seconds = Double(arg) ?? 4, began = Date()
            Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { timer in
                MainActor.assumeIsolated {
                    let t = Date().timeIntervalSince(began)
                    guard t < seconds else { window.setFrame(start, display: true); timer.invalidate(); return }
                    var f = start
                    f.size.width = start.width - 300 + 300 * abs(sin(t * 1.5))
                    window.setFrame(f, display: true)
                }
            }
            delay = seconds + 0.3
        case "trace":
            log.append("trace: " + (traces.isEmpty ? "(nothing)" : traces.joined(separator: " | ")))
            traces = []
            delay = 0
        case "poolstall":
            // poolstall 8: hold every one of Swift's shared threads that long, as a Task
            // waiting for a program did (PoolWatch should note it).
            let seconds = UInt32(arg) ?? 8
            for _ in 0..<(ProcessInfo.processInfo.activeProcessorCount * 2) { Task.detached { sleep(seconds) } }
            delay = 0
        case "cameforward":
            // As if the app came forward again (without taking focus from the person).
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        case "post":
            // Into the app's event queue, the way real keys arrive (run loop, then sendEvent).
            guard let (code, chars, flags) = combo(arg), let window else { finish("bad key: \(arg)"); return }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: chars,
                                            charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                    NSApp.postEvent(e, atStart: false)
                }
            }
        case "updatemanual":
            Updater.shared.check(manual: true)
            delay = 3
        case "updatemessage":
            log.append("message: \(Updater.shared.message ?? "none") | sheet: \(window?.attachedSheet != nil) | windows: \(NSApp.windows.filter { $0.isVisible }.map { String(describing: type(of: $0)) }.joined(separator: ","))")
            delay = 0
        case "updatecheck":
            Updater.shared.check(manual: false)
            delay = 2
        case "updatelog":
            log.append("update: current \(Updater.shared.currentBuild), available \(Updater.shared.available.map { "\($0.version) (\($0.build))" } ?? "none")")
            delay = 0
        case "updateinstall":
            Updater.shared.install()
            delay = 0
        case "filemenu":
            // The File menu as AppKit has it: title [modifiers+key].
            let file = NSApp.mainMenu?.items.dropFirst().first?.submenu?.items ?? []
            log.append("file: " + file.filter { !$0.isSeparatorItem }.map { i in
                let m = i.keyEquivalentModifierMask
                let mods = (m.contains(.command) ? "⌘" : "") + (m.contains(.option) ? "⌥" : "") + (m.contains(.shift) || i.keyEquivalent != i.keyEquivalent.lowercased() ? "⇧" : "")
                return "\(i.title)[\(i.keyEquivalent.isEmpty ? "" : mods + i.keyEquivalent.lowercased())]\(i.isEnabled ? "" : " (off)")"
            }.joined(separator: ", "))
            delay = 0
        case "wmenu":
            // Every menu item on a W key: which one owns ⌘W now.
            let items = NSApp.mainMenu?.items.flatMap { $0.submenu?.items ?? [] }.filter { $0.keyEquivalent.lowercased() == "w" } ?? []
            log.append("w items: " + items.map { "\($0.title)[\($0.keyEquivalent)]" }.joined(separator: ", "))
            delay = 0
        case "dialog": log.append("dialog: \(window?.attachedSheet != nil || NSApp.windows.contains { $0.isVisible && $0.className.contains("Alert") })"); delay = 0
        case "shot": log.append("shot \(arg): \(capture(arg) ?? "failed")"); delay = 0
        case "", "#": delay = 0
        default: finish("bad line: \(line)"); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { run(lines, at: i + 1) } }
    }

    @MainActor private static func finish(_ status: String) {
        log.append(status)
        try? log.joined(separator: "\n").write(to: tmp.appendingPathComponent("herdr-mac-harness.log"), atomically: true, encoding: .utf8)
    }

    /// Through NSApp.sendEvent, as a real keypress: local monitors (WindowKeys), key
    /// equivalents, menus, keyDown. Without a key window (locked screen) only the monitors
    /// see it.
    @MainActor private static func press(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) {
        guard let window else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                NSApp.sendEvent(e)
            }
        }
    }

    /// The Go menu's items: title, shortcut, enabled.
    @MainActor static func goMenu() -> String {
        guard let go = NSApp.mainMenu?.items.first(where: { $0.title == "Go" })?.submenu else { return "no Go menu" }
        go.update()
        return go.items.filter { !$0.isSeparatorItem }.map { i in
            "\(i.title)[\(i.keyEquivalentModifierMask.rawValue >> 16):\(i.keyEquivalent.debugDescription)]\(i.isEnabled ? "" : " DISABLED")"
        }.joined(separator: ", ")
    }

    /// "cmd+shift+]" → key code, characters as a US layout reports them, modifiers.
    private static func combo(_ s: String) -> (UInt16, String, NSEvent.ModifierFlags)? {
        var flags: NSEvent.ModifierFlags = []
        var parts = s.lowercased().split(separator: "+").map(String.init)
        guard let key = parts.popLast() else { return nil }
        for p in parts {
            switch p {
            case "cmd": flags.insert(.command)
            case "ctrl": flags.insert(.control)
            case "alt", "opt": flags.insert(.option)
            case "shift": flags.insert(.shift)
            default: return nil
            }
        }
        let shift = flags.contains(.shift)
        switch key {
        case "tab": return (48, "\t", flags)
        case "f2": return (120, "\u{F705}", flags.union(.function))
        case "escape", "esc": return (53, "\u{1b}", flags)
        case "return", "enter": return (36, "\r", flags)
        case "]": return (30, shift ? "}" : "]", flags)
        case "[": return (33, shift ? "{" : "[", flags)
        case "/": return (44, shift ? "?" : "/", flags)
        default:
            guard key.count == 1, let (code, _) = keyFor(Character(key)) else { return nil }
            return (code, shift ? key.uppercased() : key, flags)
        }
    }

    private static let letters: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    ]
    private static let digits: [Character: UInt16] = ["1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29]

    private static func keyFor(_ c: Character) -> (UInt16, Bool)? {
        if let code = letters[Character(c.lowercased())] { return (code, c.isUppercase) }
        if let code = digits[c] { return (code, false) }
        switch c {
        case " ": return (49, false)
        case "-": return (27, false)
        case ".": return (47, false)
        case "=": return (24, false)
        default: return nil
        }
    }
}
#else
/// Release builds: no test hooks (signals, key injection, snapshots). A debug build has them
/// (`scripts/bundle.sh debug`).
enum DebugHarness {
    @MainActor static var navigate: ((Navigation) -> Void)?
    @MainActor static var dropTab: ((_ tab: String, _ space: String, _ row: Int) -> Void)?
    @MainActor static var store: HerdrStore?
    static func install() {}
    static func trace(_ line: String) {}
}
#endif
