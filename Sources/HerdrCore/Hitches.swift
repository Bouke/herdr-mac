import Foundation

/// When the main thread holds on to a run of its run loop longer than a frame, libghostty's
/// next frame waits for it, and libghostty may then draw into the surface still on screen
/// (tearing; see docs/design.md). This notes such runs, with what we changed in them (the
/// cause of a SwiftUI update) and which views were made again (its effect), in
/// ~/Library/Logs/HerdrMac/hitches.log, with how much of it the main thread itself ran (the
/// rest it waited for a CPU):
///
///     2026-12-02 21:47:03.412  24 ms (cpu 23 ms)  events  changed: ModInstance.tree ×1 (changes), TerminalModel.msg ×3 (t1d t52)
///         rebuilt: ModNodeView ×3204, TerminalRow ×3
///
/// Light on purpose (performance and battery): no thread of its own, nothing while the app is
/// idle; a clock read per run of the run loop, and a counter per change and per view made
/// (counted from waking to sleeping: a change is drawn in the last run before sleeping).
/// Main thread only.
public enum Hitches {
    /// Longer than this (a frame at 120 Hz, with some room): noted.
    static let threshold: UInt64 = 10_000_000
    /// Longer than this is a modal loop or a menu being tracked, not a hitch.
    static let ignoreOver: UInt64 = 1_000_000_000

    private nonisolated(unsafe) static var started: UInt64 = 0
    /// The main thread's own CPU time when the run started: a long run with little of it
    /// waited for a CPU (the Mac busy elsewhere) rather than working.
    private nonisolated(unsafe) static var startedCPU: UInt64 = 0
    private nonisolated(unsafe) static var kind = ""
    private nonisolated(unsafe) static var changes: [String: (count: Int, details: [String])] = [:]
    private nonisolated(unsafe) static var rebuilds: [String: Int] = [:]
    private nonisolated(unsafe) static var lastWrite: UInt64 = 0
    private nonisolated(unsafe) static var skipped = 0
    private static let writer = DispatchQueue(label: "herdr-mac.hitches", qos: .utility)
    private static let log: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/HerdrMac")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("hitches.log")
    }()

    /// Starts watching the main run loop (once, from the main thread).
    public static func start() {
        // A run starts on waking (handling what woke it: the main queue, timers, a port) and
        // before timers (events and sources). Counts go from waking to sleeping: a change
        // made in one run is drawn (SwiftUI, Core Animation) in the last one, before sleeping.
        let begin = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity([.afterWaiting, .beforeTimers]).rawValue, true, CFIndex.min) { _, activity in
            let now = DispatchTime.now().uptimeNanoseconds
            if activity == .afterWaiting { reset() } else if started != 0 { finish(now) }
            started = now
            startedCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            kind = activity == .afterWaiting ? "queue" : "events"
        }
        // Last before sleeping: after SwiftUI's and Core Animation's commits, which are part of it.
        let end = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
            if started != 0 { finish(DispatchTime.now().uptimeNanoseconds) }
            started = 0
            reset()
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), begin, .commonModes)
        CFRunLoopAddObserver(CFRunLoopGetMain(), end, .commonModes)
    }

    /// We changed state views observe (`what`, e.g. "TerminalModel.msg"; `detail`, e.g. its terminal).
    public static func changed(_ what: String, _ detail: String? = nil) {
        var entry = changes[what] ?? (0, [])
        entry.count += 1
        if let detail, entry.details.count < 4, !entry.details.contains(detail) { entry.details.append(detail) }
        changes[what] = entry
    }

    /// A view's body was made again.
    public static func rebuilt(_ view: String) {
        rebuilds[view, default: 0] += 1
    }

    private static func reset() {
        if !changes.isEmpty { changes.removeAll(keepingCapacity: true) }
        if !rebuilds.isEmpty { rebuilds.removeAll(keepingCapacity: true) }
    }

    private static func finish(_ now: UInt64) {
        let took = now - started
        guard took > threshold, took < ignoreOver else { return }
        // At most one line a second: under load it would otherwise write a stream.
        guard now - lastWrite > 1_000_000_000 else { skipped += 1; return }
        lastWrite = now
        let changed = changes.sorted { $0.value.count > $1.value.count }
            .map { "\($0.key) ×\($0.value.count)" + ($0.value.details.isEmpty ? "" : " (\($0.value.details.joined(separator: " ")))") }
        let rebuilt = rebuilds.sorted { $0.value > $1.value }.map { "\($0.key) ×\($0.value)" }
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startedCPU
        var line = "\(Self.time())  \(took / 1_000_000) ms (cpu \(cpu / 1_000_000) ms)  \(kind)"
        line += changed.isEmpty ? "  changed: nothing of ours" : "  changed: " + changed.joined(separator: ", ")
        if !rebuilt.isEmpty { line += "\n    rebuilt: " + rebuilt.joined(separator: ", ") }
        if skipped > 0 { line += "\n    (\(skipped) more since the last line)"; skipped = 0 }
        let url = log
        writer.async {
            guard let data = (line + "\n").data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    private static func time() -> String {
        var t = timeval()
        gettimeofday(&t, nil)
        var tm = tm()
        var secs = t.tv_sec
        localtime_r(&secs, &tm)
        return String(format: "%04d-%02d-%02d %02d:%02d:%02d.%03d", tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday,
                      tm.tm_hour, tm.tm_min, tm.tm_sec, Int(t.tv_usec / 1000))
    }
}
