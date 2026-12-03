import AppKit
import HerdrCore
import os

/// A terminal on another machine: its program reads that machine's clipboard and files, not
/// this Mac's. So a pasted image and dropped files go there first (`hc put`, beside the
/// terminal), and their paths there are pasted, as herdr-app does.
struct RemoteFiles {
    let address: String
    let hcPath: String

    /// For a terminal of another machine (`rohan/t7`); nil for this Mac's.
    init?(address: String, hcPath: String) {
        guard HerdrDocument.split(address).machine != nil else { return nil }
        self.address = address
        self.hcPath = hcPath
    }

    /// The clipboard's image as a PNG file of its own (a screenshot is TIFF or PNG data on
    /// the clipboard, no file). Nil without one.
    @MainActor static func clipboardImage() -> URL? {
        let board = NSPasteboard.general
        guard let data = board.data(forType: .png)
                ?? board.data(forType: .tiff).flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) })
        else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("herdr-paste-\(UUID().uuidString).png")
        do { try data.write(to: file) } catch { return nil }
        return file
    }

    /// Sends the files there and gives the paths they got, escaped for a shell, in order.
    /// `temporary`: files made for this (a pasted image), removed once sent.
    func send(_ files: [URL], temporary: Bool) async -> [String] {
        var there: [String] = []
        for file in files {
            defer { if temporary { try? FileManager.default.removeItem(at: file) } }
            do {
                let out = try await Subprocess.run(hcPath, ["put", "--json", address, file.path], timeout: 120)
                let answer = { (data: Data) in (try? JSON.parse(data)) ?? .null }
                if let path = answer(out.stdout)["path"].string {
                    there.append(GhosttySurfaceView.escapeForShell(path))
                } else {
                    let why = answer(out.stdout)["error"]["message"].string ?? answer(out.stderr)["error"]["message"].string
                        ?? String(decoding: out.stderr, as: UTF8.self)
                    Self.log.error("couldn't send \(file.lastPathComponent, privacy: .public) to \(address, privacy: .public): \(why, privacy: .public)")
                }
            } catch {
                Self.log.error("couldn't send \(file.lastPathComponent, privacy: .public) to \(address, privacy: .public): \(error, privacy: .public)")
            }
        }
        return there
    }

    private static let log = Logger(subsystem: "herdr-mac", category: "files")
}
