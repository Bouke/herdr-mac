import CoreServices
import Foundation
import HerdrCore
@preconcurrency import JavaScriptCore

/// One mod's JavaScript, on a queue of its own: its context, timers, programs, folder watches
/// and `render()`, down to the tree the window draws. The main thread only gets that tree, so
/// a slow mod slows its own panel, never the terminals (libghostty shows each new frame from
/// the main thread: a mod redrawing there for 100 ms tore the shown terminal).
///
/// What a mod reads comes from `ModData` (made on the main thread whenever it changes); what
/// it does (`run`, `log`) goes to the main thread without waiting. Mods can't tell: the API is
/// Herdr's, unchanged.
final class ModRuntime: @unchecked Sendable {
    let name: String
    private let data: ModData
    /// Main thread only (`toMain`).
    private weak var instance: ModInstance?
    private let queue: DispatchQueue

    // The rest: on `queue` only.
    private var context: JSContext!
    private var timers: [DispatchSourceTimer] = []
    private var watches: [Int: FSEventStreamRef] = [:]
    private var nextWatch = 1
    private var renderQueued = false
    private var closed = false
    private var failed = false
    /// What `render()` returned last: the same again (a panel refreshed with nothing new, as
    /// Changes does while a build writes ignored files) costs no parse and no redraw.
    private var rendered: String?

    private var folder: URL { ModHost.appHome.appendingPathComponent("mods/\(name)") }

    init(name: String, data: ModData, instance: ModInstance) {
        self.name = name
        self.data = data
        self.instance = instance
        queue = DispatchQueue(label: "herdr-mac.mod.\(name)", qos: .userInitiated)
        queue.async { self.start() }
    }

    // MARK: From the main thread

    /// `cx.notify()`, and what mods read changing: render once, after whatever else is queued.
    func queueRender() {
        queue.async { [self] in
            guard !renderQueued else { return }
            renderQueued = true
            queue.async { [self] in
                renderQueued = false
                render()
            }
        }
    }

    func click(_ id: Int) {
        queue.async { [self] in
            guard !closed else { return }
            context.objectForKeyedSubscript("__click")?.call(withArguments: [id])
            queueRender()
        }
    }

    func input(_ id: Int, _ event: String, _ value: String) {
        queue.async { [self] in
            guard !closed else { return }
            context.objectForKeyedSubscript("__input")?.call(withArguments: [id, event, value])
            queueRender()
        }
    }

    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            context?.objectForKeyedSubscript("__close")?.call(withArguments: [])
            timers.forEach { $0.cancel() }
            timers.removeAll()
            for id in Array(watches.keys) { unwatch(id) }
        }
    }

    // MARK: On the queue

    private func toMain(_ f: @escaping @MainActor (ModInstance) -> Void) {
        DispatchQueue.main.async { [weak instance] in
            MainActor.assumeIsolated { if let instance { f(instance) } }
        }
    }

    private func start() {
        guard let context = JSContext() else { fail("JavaScriptCore didn't start"); return }
        self.context = context
        context.name = "mod \(name)"
        context.exceptionHandler = { [weak self] _, exception in
            let stack = exception?.objectForKeyedSubscript("stack")?.toString() ?? ""
            self?.fail((exception?.toString() ?? "error") + (stack.isEmpty || stack == "undefined" ? "" : "\n" + stack))
        }
        context.setObject(bridge(), forKeyedSubscript: "__host" as NSString)
        context.evaluateScript(ModPrelude.source, withSourceURL: URL(string: "herdr-mac://prelude.js"))
        guard !failed else { return }
        context.objectForKeyedSubscript("__start").call(withArguments: [folder.appendingPathComponent("main.js").path, "{}"])
        guard !failed else { return }
        render()
        guard !failed else { return }
        toMain { $0.started(self) }
    }

    private func fail(_ message: String) {
        failed = true
        toMain { $0.fail(message, from: self) }
    }

    private func render() {
        #if DEBUG
        let began = DispatchTime.now().uptimeNanoseconds
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6, name = name
            DispatchQueue.main.async { ModInstance.renders[name, default: (0, 0)].count += 1; ModInstance.renders[name]!.ms += ms }
        }
        #endif
        guard !closed, !failed, let r = context.objectForKeyedSubscript("__render")?.call(withArguments: []),
              let s = r.toString(), s != rendered, let json = try? JSON.parse(Data(s.utf8)) else { return }
        rendered = s
        let tree = ModNode(json)
        toMain { $0.show(tree, from: self) }
    }

    // MARK: The host object (`__host` in JavaScript); every call comes on the queue

    private func bridge() -> JSValue {
        let o = JSValue(newObjectIn: context)!
        func set(_ name: String, _ block: Any) { o.setObject(block, forKeyedSubscript: name as NSString) }
        let mod = name

        set("log", { [weak self] (line: String) in self?.toMain { $0.appendLog(line) } } as @convention(block) (String) -> Void)
        set("notify", { [weak self] in self?.queueRender() } as @convention(block) () -> Void)
        set("after", { [weak self] (ms: Double, fn: JSValue) in self?.schedule(ms, repeats: false, fn) } as @convention(block) (Double, JSValue) -> Void)
        set("every", { [weak self] (ms: Double, fn: JSValue) in self?.schedule(ms, repeats: true, fn) } as @convention(block) (Double, JSValue) -> Void)
        set("data", { [data] (name: String) -> String in
            String(decoding: data.json(name, mod: mod).data(), as: UTF8.self)
        } as @convention(block) (String) -> String)
        set("storageLoad", { ModStorage.load(mod) } as @convention(block) () -> String)
        set("storageSave", { (json: String) in ModStorage.save(mod, json) } as @convention(block) (String) -> Void)
        set("shared", { [data] (key: String) -> String in
            String(decoding: data.shared(key).data(), as: UTF8.self)
        } as @convention(block) (String) -> String)
        set("setShared", { [weak self, data] (key: String, value: String) in
            // Read back at once by this mod; every mod renders again (as in Herdr).
            data.setShared(key, (try? JSON.parse(Data(value.utf8))) ?? .null)
            self?.toMain { $0.sharedChanged() }
        } as @convention(block) (String, String) -> Void)
        set("run", { [weak self] (name: String, args: String) in
            let json = (try? JSON.parse(Data(args.utf8))) ?? [:]
            self?.toMain { $0.run(name, json) }
        } as @convention(block) (String, String) -> Void)
        set("exec", { [weak self] (cmd: String, args: String, cwd: JSValue, timeout: Double, ok: JSValue, fail: JSValue) in
            let argv = ((try? JSON.parse(Data(args.utf8)))?.array ?? []).compactMap(\.string)
            self?.exec(cmd, argv, cwd: cwd.isString ? cwd.toString() : nil, timeout: timeout, ok: ok, fail: fail)
        } as @convention(block) (String, String, JSValue, Double, JSValue, JSValue) -> Void)
        set("readTextFile", { [weak self] (path: String, ok: JSValue, fail: JSValue) in
            guard let self else { return }
            let url = Self.url(path)
            DispatchQueue.global(qos: .userInitiated).async {
                let text = try? String(contentsOf: url, encoding: .utf8)
                self.queue.async { if let text { ok.call(withArguments: [text]) } else { fail.call(withArguments: ["can't read \(path)"]) } }
            }
        } as @convention(block) (String, JSValue, JSValue) -> Void)
        set("writeTextFile", { (path: String, text: String, ok: JSValue, fail: JSValue) in
            // As in Herdr: writes only under the Herdr home.
            let url = Self.url(path)
            guard url.standardizedFileURL.path.hasPrefix(ModHost.appHome.path + "/") else {
                fail.call(withArguments: ["mods write only under \(ModHost.appHome.path)"]); return
            }
            do { try text.write(to: url, atomically: true, encoding: .utf8); ok.call(withArguments: []) }
            catch { fail.call(withArguments: ["\(error)"]) }
        } as @convention(block) (String, String, JSValue, JSValue) -> Void)
        set("watch", { [weak self] (dir: String, ok: JSValue, fail: JSValue) -> Int in
            self?.watch(dir, ok: ok, fail: fail) ?? 0
        } as @convention(block) (String, JSValue, JSValue) -> Int)
        set("unwatch", { [weak self] (id: Int) in self?.unwatch(id) } as @convention(block) (Int) -> Void)
        set("home", { FileManager.default.homeDirectoryForCurrentUser.path } as @convention(block) () -> String)
        set("appHome", { ModHost.appHome.path } as @convention(block) () -> String)
        set("moduleSource", { (path: String) -> String in
            let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? "throw new Error('cannot read \(path)')"
            return ModSource.wrap(source, url: URL(fileURLWithPath: path).absoluteString)
        } as @convention(block) (String) -> String)
        set("resolve", { (from: String, spec: String) -> String in
            URL(fileURLWithPath: spec, relativeTo: URL(fileURLWithPath: from).deletingLastPathComponent()).standardizedFileURL.path
        } as @convention(block) (String, String) -> String)
        return o
    }

    private static func url(_ path: String) -> URL {
        if path.hasPrefix("~/") { return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(String(path.dropFirst(2))) }
        return path.hasPrefix("/") ? URL(fileURLWithPath: path) : ModHost.appHome.appendingPathComponent(path)
    }

    private func schedule(_ ms: Double, repeats: Bool, _ fn: JSValue) {
        guard !closed else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = DispatchTimeInterval.microseconds(Int(max(ms, 1) * 1000))
        timer.schedule(deadline: .now() + interval, repeating: repeats ? interval : .never)
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, !self.closed else { return }
            if !repeats, let timer { timer.cancel(); self.timers.removeAll { $0 === timer } }
            fn.call(withArguments: [])
        }
        timers.append(timer)
        timer.resume()
    }

    /// `exec`: the program, found on the person's usual PATH (an app started from Finder
    /// has a minimal one), with a timeout.
    private func exec(_ cmd: String, _ args: [String], cwd: String?, timeout: Double, ok: JSValue, fail: JSValue) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin", env["PATH"] ?? ""]
            .joined(separator: ":")
        let queue = queue
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = [cmd] + args
            p.environment = env
            if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch {
                let message = "can't run \(cmd): \(error)"
                queue.async { fail.call(withArguments: [message]) }
                return
            }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + min(max(timeout, 100), 600_000) / 1000, execute: killer)
            async let stdout = out.fileHandleForReading.readDataToEndOfFile()
            async let stderr = err.fileHandleForReading.readDataToEndOfFile()
            let (o, e) = await (stdout, stderr)
            p.waitUntilExit()
            killer.cancel()
            let result: JSON = ["code": .number(Double(p.terminationStatus)), "stdout": .string(String(decoding: o, as: UTF8.self)),
                                "stderr": .string(String(decoding: e, as: UTF8.self))]
            let text = String(decoding: result.data(), as: UTF8.self)
            queue.async { ok.call(withArguments: [text]) }
        }
    }

    /// `watchFolder`: resolves with the changed paths the next time anything under `dir`
    /// changes (FSEvents, recursive), then stops.
    private func watch(_ dir: String, ok: JSValue, fail: JSValue) -> Int {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            fail.call(withArguments: ["no such folder: \(dir)"])
            return 0
        }
        let id = nextWatch
        nextWatch += 1
        final class Box { let fire: ([String]) -> Void; init(_ f: @escaping ([String]) -> Void) { fire = f } }
        let box = Box { [weak self] paths in
            // After the stream's own callback: a stream isn't stopped from inside it.
            self?.queue.async { [weak self] in
                guard let self, self.watches[id] != nil else { return }
                self.unwatch(id)
                ok.call(withArguments: [String(decoding: JSON.array(paths.map(JSON.string)).data(), as: UTF8.self)])
            }
        }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passRetained(box).toOpaque(), retain: nil,
                                       release: { info in info.map { Unmanaged<AnyObject>.fromOpaque($0).release() } },
                                       copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let list = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String]) ?? []
            let box = Unmanaged<AnyObject>.fromOpaque(info).takeUnretainedValue() as! Box
            box.fire(Array(list.prefix(count)))
        }
        guard let stream = FSEventStreamCreate(nil, callback, &ctx, [dir] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        else { fail.call(withArguments: ["can't watch \(dir)"]); return 0 }
        // Its events come on the mod's own queue.
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        watches[id] = stream
        return id
    }

    private func unwatch(_ id: Int) {
        guard let stream = watches.removeValue(forKey: id) else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
