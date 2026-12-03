import AppKit
import SwiftUI

/// A herdr-core terminal, live in libghostty. The surface runs `herdr-mac-attach` (shipped
/// next to the app's executable), which shares the terminal politely with other windows:
/// it takes the terminal's size only while this surface has keyboard focus. Removing the
/// view ends only the attach; the terminal keeps running in herdr-core. With its find bar (⌘F).
public struct TerminalView: View {
    let address: String
    let hcPath: String
    let observe: Bool
    /// The one shown: started with the size, given keyboard focus. Hidden copies (kept for
    /// quick switching) never take the size and don't draw.
    let active: Bool
    /// Whether the shown one takes the keyboard: not while the window types elsewhere (a name).
    let keyboard: Bool
    /// Its folder now (herdr-core knows it), for ⌘-clicked relative paths.
    let cwd: () -> String?
    let onDetach: () -> Void

    /// `observe`: watch only (`hc attach --observe`): never types into or resizes the terminal.
    public init(address: String, hcPath: String, observe: Bool = false, active: Bool = true, keyboard: Bool = true,
                cwd: @escaping () -> String? = { nil }, onDetach: @escaping () -> Void = {}) {
        self.cwd = cwd
        self.address = address
        self.hcPath = hcPath
        self.observe = observe
        self.active = active
        self.keyboard = keyboard
        self.onDetach = onDetach
    }

    @State private var find = TerminalFind()

    public var body: some View {
        Surface(address: address, hcPath: hcPath, observe: observe, active: active,
                keyboard: keyboard && !find.typing, cwd: cwd, find: find, onDetach: onDetach)
            .overlay(alignment: .topTrailing) {
                if find.shown { FindBar(find: find) }
            }
            // The shown one's, for the Find menu; in the background so the surface keeps its place.
            .background { if active { Color.clear.focusedSceneValue(\.terminalFind, find) } }
    }

    static var relay: String? {
        let path = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/herdr-mac-attach").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }
}

/// The libghostty surface itself.
private struct Surface: NSViewRepresentable {
    let address: String
    let hcPath: String
    let observe: Bool
    let active: Bool
    let keyboard: Bool
    let cwd: () -> String?
    let find: TerminalFind
    let onDetach: () -> Void

    func makeNSView(context: Context) -> GhosttySurfaceView {
        let command: [String]
        if !observe, let relay = TerminalView.relay {
            command = [relay, "--hc", hcPath] + (active ? ["--active"] : []) + [address]
        } else {
            command = [hcPath, "attach", "--history", "5000"] + (observe ? ["--observe"] : []) + [address]
        }
        let view = GhosttySurfaceView(command: command)
        view.onClose = onDetach
        view.workingDirectory = cwd
        view.find = find
        find.surface = view
        view.remoteFiles = RemoteFiles(address: address, hcPath: hcPath)
        view.setVisible(active)
        view.wantsKeyboard = active && keyboard
        return view
    }

    func updateNSView(_ view: GhosttySurfaceView, context: Context) {
        view.onClose = onDetach
        view.workingDirectory = cwd
        view.setVisible(active)
        // Shown again: it gets the keyboard (and so, through the relay, the size).
        view.wantsKeyboard = active && keyboard
    }

    static func dismantleNSView(_ view: GhosttySurfaceView, coordinator: ()) {
        view.onClose = nil
        view.close()
    }
}
