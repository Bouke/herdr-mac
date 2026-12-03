import Foundation
import HerdrCore
import Observation
import os

/// One running mod, as the window sees it: the tree its `render()` last returned, its error
/// and log. Its JavaScript runs on a queue of its own (`ModRuntime`). Main thread only.
@MainActor @Observable
final class ModInstance {
    let name: String
    private(set) var tree: ModNode?
    private(set) var error: String?
    private(set) var log: [String] = []
    /// The height the mod asked for with Herdr's `layout.resize` (its block's px), e.g.
    /// a usage meter sizing itself to its rows. Used where the mod sits in the sidebar.
    private(set) var preferredHeight: CGFloat?

    @ObservationIgnored private let host: ModHost
    @ObservationIgnored private var runtime: ModRuntime?
    /// The mod as just saved, starting beside the running one (Herdr's hot reload): it takes
    /// over once it started; a broken save leaves the running one as it was.
    @ObservationIgnored private var next: ModRuntime?
    @ObservationIgnored private var nextTree: ModNode?
    /// Out of sight (a closed panel), the mod keeps running, as Herdr keeps a hidden one, but
    /// its trees wait here instead of redrawing a view nobody sees; shown, the last one goes up.
    @ObservationIgnored var visible = true {
        didSet { if visible, let waiting { tree = waiting; self.waiting = nil } }
    }
    @ObservationIgnored private var waiting: ModNode?

    init(name: String, host: ModHost) {
        self.name = name
        self.host = host
        host.publishIfStale()
        let runtime = ModRuntime(name: name, data: host.data, instance: self)
        self.runtime = runtime
        host.register(runtime)
        host.register(self)
    }

    func close() {
        stop(next)
        next = nil
        stop(runtime)
        runtime = nil
    }

    private func stop(_ runtime: ModRuntime?) {
        guard let runtime else { return }
        host.unregister(runtime)
        runtime.close()
    }

    /// Its files were saved: start the new version beside this one.
    func reload() {
        guard runtime != nil else { return }
        stop(next)
        nextTree = nil
        let started = ModRuntime(name: name, data: host.data, instance: self)
        next = started
        host.register(started)
    }

    func queueRender() { runtime?.queueRender() }
    func click(_ id: Int) { runtime?.click(id) }
    func input(_ id: Int, _ event: String, _ value: String) { runtime?.input(id, event, value) }

    // MARK: From the runtime

    func show(_ tree: ModNode, from source: ModRuntime) {
        if source === next { nextTree = tree; return }
        guard source === runtime else { return }
        if visible { self.tree = tree; Hitches.changed("ModInstance.tree", name) } else { waiting = tree }
    }

    func fail(_ message: String, from source: ModRuntime) {
        if source === next {
            stop(next)
            next = nil
            appendLog("not reloaded, still the version before: \(message)")
            return
        }
        guard source === runtime else { return }
        error = message
        appendLog("error: \(message)")
    }

    /// A runtime made its first tree. The saved version takes over from the running one.
    func started(_ source: ModRuntime) {
        guard source === next else { return }
        stop(runtime)
        runtime = next
        next = nil
        error = nil
        appendLog("reloaded")
        if let nextTree { self.nextTree = nil; show(nextTree, from: source) }
    }

    func appendLog(_ line: String) {
        log.append(line)
        // Also in the system log (Console: subsystem herdr-mac, category mods), for mod authors.
        Self.logger.info("\(self.name, privacy: .public): \(line, privacy: .public)")
        Hitches.changed("ModInstance.log", name)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    func run(_ name: String, _ args: JSON) {
        if name == "layout.resize", let px = args["px"].double { preferredHeight = CGFloat(px); return }
        host.run(name, args) { appendLog($0) }
    }

    func sharedChanged() { host.sharedChanged() }

    private static let logger = Logger(subsystem: "herdr-mac", category: "mods")

    #if DEBUG
    /// Renders per mod and the time they took, for the harness (`modrenders`).
    static var renders: [String: (count: Int, ms: Double)] = [:]
    #endif
}
