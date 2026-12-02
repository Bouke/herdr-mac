#if DEBUG
import AppKit
import CoreImage
import IOSurface
import ObjectiveC
import TerminalKit

/// `tearprobe <seconds>`: whether libghostty draws into the IOSurface the shown terminal's
/// layer has on screen. Made for a terminal running `scripts/tearpattern.py`, whose frames are each one colour
/// (frame N: red, green, blue, yellow, cyan, magenta by N mod 6).
///
/// - Every `setContents:` on the surface's layer (libghostty's present, on the main thread) is
///   counted, with the frame its surface holds then; a jump of more than one frame between two
///   presents means frames finished that the main thread never put on screen.
/// - After each Core Animation commit (a run loop observer ordered after CA's), the layer's
///   contents is what the window server shows from its next composite on.
/// - A sampler thread reads that committed surface every 200 µs: mixed colours mean it's half
///   drawn while on screen (a tear); one colour other than the committed frame's means a newer
///   frame was drawn into it while on screen.
final class TearProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var committed: IOSurfaceRef?
    private var committedFrame = -1
    private var committedOverwritten = false
    private var stopped = false

    // Main thread only.
    private var lastSetFrame = -1
    private var setsThisTurn = 0
    private(set) var sets = 0, turnsWithBacklog = 0, maxSetsPerTurn = 0, skipped = 0, repeats = 0
    private(set) var commits = 0

    // Sampler (under lock).
    private var samples = 0, torn = 0, overwritten = 0, overwrittenCommits = 0, unreadable = 0

    @MainActor static var current: TearProbe?
    private weak var layer: CALayer?
    private var observer: CFRunLoopObserver?

    /// Frame index (0...5) by colour class: bit 0 red, bit 1 green, bit 2 blue.
    private static let frameOfClass: [Int: Int] = [1: 0, 2: 1, 4: 2, 3: 3, 6: 4, 5: 5]

    /// The colour classes at a grid of points inside the terminal's cells (not its padding).
    static func classes(_ surface: IOSurfaceRef) -> Set<Int>? {
        // Read without locking: a lock waits for (or refuses while) the GPU writes, and a
        // surface half written is exactly what this looks for. Its memory is shared with the GPU.
        let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
        let bpr = IOSurfaceGetBytesPerRow(surface), w = IOSurfaceGetWidth(surface), h = IOSurfaceGetHeight(surface)
        // tearpattern.py draws a 60×10 block from the top left: points well inside it.
        guard w > 600, h > 360 else { return nil }
        var found = Set<Int>()
        for iy in 0..<8 {
            let y = 50 + 40 * iy
            for ix in 0..<11 {
                let x = 50 + 50 * ix
                let p = base + y * bpr + x * 4
                found.insert((p[2] > 128 ? 1 : 0) | (p[1] > 128 ? 2 : 0) | (p[0] > 128 ? 4 : 0))
            }
        }
        return found
    }

    /// The shown terminal's layer contents as a PNG, and the colour classes the probe reads there.
    @MainActor static func snapshot(to path: String) -> String {
        func surfaces(_ v: NSView) -> [GhosttySurfaceView] { (v as? GhosttySurfaceView).map { [$0] } ?? v.subviews.flatMap(surfaces) }
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.height > 100 }),
              let view = window.contentView.flatMap({ surfaces($0).first { !$0.isHidden } }),
              let contents = view.layer?.contents as AnyObject?, CFGetTypeID(contents) == IOSurfaceGetTypeID() else { return "no surface" }
        let surface = unsafeBitCast(contents, to: IOSurfaceRef.self)
        let image = CIImage(ioSurface: surface)
        let rep = NSBitmapImageRep(ciImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        return "\(IOSurfaceGetWidth(surface))x\(IOSurfaceGetHeight(surface)) classes \(classes(surface).map { "\($0.sorted())" } ?? "nil") -> \(path)"
    }

    static func frame(_ surface: IOSurfaceRef) -> Int {
        guard let c = classes(surface), c.count == 1, let f = frameOfClass[c.first!] else { return -1 }
        return f
    }

    @MainActor static func start(seconds: Double, done: @escaping @MainActor (String) -> Void) {
        func surfaces(_ v: NSView) -> [GhosttySurfaceView] { (v as? GhosttySurfaceView).map { [$0] } ?? v.subviews.flatMap(surfaces) }
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.height > 100 }),
              let view = window.contentView.flatMap({ surfaces($0).first { !$0.isHidden } }), let layer = view.layer
        else { done("tearprobe: no shown terminal"); return }
        let probe = TearProbe()
        probe.layer = layer
        current = probe
        hook(type(of: layer))
        // After Core Animation's own commit observer (order 2000000).
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, true, 2_000_001) { _, _ in
            MainActor.assumeIsolated { TearProbe.current?.afterCommit() }
        }
        probe.observer = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        Thread.detachNewThread { probe.sample() }
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: seconds)
            probe.lock.withLock { probe.stopped = true }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let observer = probe.observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                    current = nil
                    done(probe.report(seconds: seconds))
                }
            }
        }
    }

    private static var hooked = Set<ObjectIdentifier>()

    /// Counts libghostty's presents: `setContents:` on its layer class, then CALayer's own.
    @MainActor private static func hook(_ cls: AnyClass) {
        guard !hooked.contains(ObjectIdentifier(cls)) else { return }
        hooked.insert(ObjectIdentifier(cls))
        let sel = NSSelectorFromString("setContents:")
        guard let method = class_getInstanceMethod(CALayer.self, sel) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        let block: @convention(block) (AnyObject, AnyObject?) -> Void = { layer, contents in
            if Thread.isMainThread { MainActor.assumeIsolated { TearProbe.current?.didSet(layer, contents) } }
            original(layer, sel, contents)
        }
        class_addMethod(cls, sel, imp_implementationWithBlock(block), method_getTypeEncoding(method))
        // libghostty's layer draws a frame on the main thread when Core Animation asks it to
        // display (`display`, overridden by its class): counted apart, as such presents.
        let displaySel = NSSelectorFromString("display")
        if let m = class_getInstanceMethod(cls, displaySel) {
            typealias Display = @convention(c) (AnyObject, Selector) -> Void
            let own = unsafeBitCast(method_getImplementation(m), to: Display.self)
            let wrapped: @convention(block) (AnyObject) -> Void = { layer in
                let probe = Thread.isMainThread ? MainActor.assumeIsolated { TearProbe.current } : nil
                let mine = probe.map { layer === $0.layer } ?? false
                if mine { MainActor.assumeIsolated { probe?.displays += 1; probe?.inDisplay = true } }
                own(layer, displaySel)
                if mine { MainActor.assumeIsolated { probe?.inDisplay = false } }
            }
            method_setImplementation(m, imp_implementationWithBlock(wrapped))
        }
    }

    private(set) var displays = 0, displayPresents = 0
    private var inDisplay = false

    @MainActor private func didSet(_ layer: AnyObject, _ contents: AnyObject?) {
        guard layer === self.layer, let contents, CFGetTypeID(contents) == IOSurfaceGetTypeID() else { return }
        let f = Self.frame(unsafeBitCast(contents, to: IOSurfaceRef.self))
        sets += 1
        if inDisplay { displayPresents += 1 }
        setsThisTurn += 1
        if f >= 0, lastSetFrame >= 0 {
            let delta = (f - lastSetFrame + 6) % 6
            if delta == 0 { repeats += 1 } else { skipped += delta - 1 }
        }
        if f >= 0 { lastSetFrame = f }
    }

    @MainActor private func afterCommit() {
        if setsThisTurn > 1 { turnsWithBacklog += 1 }
        maxSetsPerTurn = max(maxSetsPerTurn, setsThisTurn)
        setsThisTurn = 0
        guard let contents = layer?.contents as AnyObject?, CFGetTypeID(contents) == IOSurfaceGetTypeID() else { return }
        let surface = unsafeBitCast(contents, to: IOSurfaceRef.self)
        let changed = lock.withLock { committed.map { $0 !== surface } ?? true }
        guard changed else { return }
        let f = Self.frame(surface)
        commits += 1
        lock.withLock {
            committed = surface
            committedFrame = f
            committedOverwritten = false
        }
    }

    private func sample() {
        while true {
            let (surface, frame, stop) = lock.withLock { (committed, committedFrame, stopped) }
            if stop { return }
            if let surface {
                let c = Self.classes(surface)
                lock.withLock {
                    guard committed === surface else { return }
                    samples += 1
                    guard let c else { unreadable += 1; return }
                    let mark = { if !self.committedOverwritten { self.committedOverwritten = true; self.overwrittenCommits += 1 } }
                    if c.count > 1 { torn += 1; mark() }
                    else if frame >= 0, let f = Self.frameOfClass[c.first!], f != frame { overwritten += 1; mark() }
                }
            }
            usleep(200)
        }
    }

    @MainActor private func report(seconds: Double) -> String {
        lock.withLock {
            String(format: "tearprobe %.0fs: presents %d (%.0f/s), commits %d, turns with >1 present %d (max %d), frames skipped %d, repeats %d; samples %d, torn %d, overwritten-on-screen %d, commits overwritten %d of %d (%.1f%%), unreadable %d; display calls %d, presents from display %d",
                   seconds, sets, Double(sets) / seconds, commits, turnsWithBacklog, maxSetsPerTurn, skipped, repeats,
                   samples, torn, overwritten, overwrittenCommits, commits, commits > 0 ? 100 * Double(overwrittenCommits) / Double(commits) : 0, unreadable, displays, displayPresents)
        }
    }
}
#endif
