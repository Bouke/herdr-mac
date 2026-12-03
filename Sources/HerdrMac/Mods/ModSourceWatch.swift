import CoreServices
import Foundation

/// Saves in `mods/`, by mod: what herdr-app reloads a mod for. Not the files the app writes
/// for editors (`jsconfig.json`, `.d.ts`), hidden ones or `node_modules`. One FSEvents stream
/// for the folder, so nothing runs until something is saved.
final class ModSourceWatch {
    private var stream: FSEventStreamRef?
    private let changed: ([String]) -> Void

    /// `changed` gets the names of the mods whose files changed, on the main queue.
    init(_ folder: URL, changed: @escaping ([String]) -> Void) {
        self.changed = changed
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watch = Unmanaged<ModSourceWatch>.fromOpaque(info).takeUnretainedValue()
            let list = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String]) ?? []
            watch.saved(Array(list.prefix(count)))
        }
        let root = folder.resolvingSymlinksInPath().path
        guard let stream = FSEventStreamCreate(nil, callback, &ctx, [root] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               0.25, FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        else { return }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func saved(_ paths: [String]) {
        let names = Set(paths.compactMap(Self.mod))
        if !names.isEmpty { changed(names.sorted()) }
    }

    /// The mod a changed file belongs to, if it's one a reload is for.
    static func mod(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let at = parts.lastIndex(of: "mods"), parts.count > at + 2 else { return nil }
        let inside = parts[(at + 2)...]
        guard let file = inside.last, file != "jsconfig.json", !file.hasSuffix(".d.ts"),
              !inside.contains(where: { $0.hasPrefix(".") || $0 == "node_modules" }) else { return nil }
        return parts[at + 1]
    }
}
