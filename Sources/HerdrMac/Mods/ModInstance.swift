import Foundation
import HerdrCore
import Observation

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
    }

    func close() {
        guard let runtime else { return }
        host.unregister(runtime)
        runtime.close()
        self.runtime = nil
    }

    func queueRender() { runtime?.queueRender() }
    func click(_ id: Int) { runtime?.click(id) }
    func input(_ id: Int, _ event: String, _ value: String) { runtime?.input(id, event, value) }

    // MARK: From the runtime

    func show(_ tree: ModNode) {
        if visible { self.tree = tree; Hitches.changed("ModInstance.tree", name) } else { waiting = tree }
    }

    func fail(_ message: String) {
        error = message
        appendLog("error: \(message)")
    }

    func appendLog(_ line: String) {
        log.append(line)
        Hitches.changed("ModInstance.log", name)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    func run(_ name: String, _ args: JSON) {
        if name == "layout.resize", let px = args["px"].double { preferredHeight = CGFloat(px); return }
        host.run(name, args) { appendLog($0) }
    }

    func sharedChanged() { host.sharedChanged() }

    #if DEBUG
    /// Renders per mod and the time they took, for the harness (`modrenders`).
    static var renders: [String: (count: Int, ms: Double)] = [:]
    #endif
}
