import AppKit
import GhosttyKit
import HerdrCore

/// What a ⌘-click on a link in a terminal opens. Ghostty decides what's a link (and underlines
/// it); what may open is decided as Ghostty's own app does (UntrustedURL): the web and mail
/// at once, another app's scheme after asking, nothing that runs code. A path is found from
/// the terminal's folder, without a `:line[:column]` suffix; one that isn't there gets the
/// Mac's beep (Ghostty shows an alert for that; a mistyped or old path doesn't need one).
@MainActor
enum TerminalLinks {
    static func open(_ text: String, kind: ghostty_action_open_url_kind_e, cwd: String?) {
        if kind == GHOSTTY_ACTION_OPEN_URL_KIND_OSC8 { return untrusted(text) }
        let file = UntrustedURL.fileURL(text, cwd: cwd)
        // "README.md:42" parses as a URL with a scheme; a file that's there is a path.
        let scheme = URL(string: text)?.scheme
        guard scheme == nil || FileManager.default.fileExists(atPath: file.path) else { return untrusted(text) }
        guard !UntrustedURL.containsUnsafeCharacters(text) else { return untrusted(text) }
        guard FileManager.default.fileExists(atPath: file.path) else { return NSSound.beep() }
        untrusted(file.absoluteString)
    }

    private static func untrusted(_ value: String) {
        let target = UntrustedURL(value)
        switch target.decision {
        case .allow(let url): NSWorkspace.shared.open(url)
        case .confirm(let url): UntrustedURLAlert.presentConfirmation(for: url, displayString: target.displayString)
        case .deny(let reason): UntrustedURLAlert.presentBlock(reason: reason, displayString: target.displayString)
        }
    }
}
