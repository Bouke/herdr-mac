import Foundation
import os
import Synchronization

/// Notes in the system log when Swift's shared threads (every `Task` runs on them) run
/// nothing: something holds them all, waiting (a program waited for in a `Task` did, and
/// after that no mod could run a program). Light on purpose: no thread or timer of its own.
/// While the app does something anyway, at most every 10 s, it hands them one tiny task; one
/// not run 5 s later gets a line (subsystem `herdr-mac`, category `hitches`), and so does
/// the time they run again.
public enum PoolWatch {
    static let every: UInt64 = 10_000_000_000
    static let late: UInt64 = 5_000_000_000

    /// When the last task was handed out (0: it ran), and whether it was reported late.
    private nonisolated(unsafe) static var sent: UInt64 = 0
    private nonisolated(unsafe) static var lastSent: UInt64 = 0
    private nonisolated(unsafe) static var reported = false
    private static let ran = Atomic<UInt64>(0)
    private static let logger = Logger(subsystem: "herdr-mac", category: "hitches")

    /// Starts watching, from the main thread's run loop (once, from the main thread).
    public static func start() {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 0) { _, _ in
            check(DispatchTime.now().uptimeNanoseconds)
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func check(_ now: UInt64) {
        if sent != 0 {
            if ran.load(ordering: .relaxed) >= sent {
                if reported { logger.notice("Swift's shared threads run again, after \((now - sent) / 1_000_000_000) s") }
                sent = 0
                reported = false
            } else if !reported, now - sent > late {
                reported = true
                logger.fault("Swift's shared threads have run nothing for \((now - sent) / 1_000_000_000) s: something waits on all of them (a blocking call in a Task?)")
            }
            return
        }
        guard now - lastSent > every else { return }
        sent = now
        lastSent = now
        Task.detached { ran.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed) }
    }
}
