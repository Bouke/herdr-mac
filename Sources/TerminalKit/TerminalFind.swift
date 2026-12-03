import AppKit
import SwiftUI

/// A terminal's find bar (⌘F). Ghostty does the finding, on a thread of its own: it marks
/// every match in the screen and the scrollback and scrolls to the selected one. This holds
/// what the bar shows. The words are the Mac's (the find pasteboard), as in every Mac app:
/// what was looked for in Mail is there on ⌘F, and what is looked for here is there in Mail.
@MainActor @Observable
public final class TerminalFind: Equatable {
    public private(set) var shown = false
    /// What to find; Ghostty looks again as it changes.
    public var needle = "" { didSet { if needle != oldValue { search() } } }
    /// The matches, and the selected one (from 0); nil while Ghostty is still looking.
    private(set) var total: Int?
    private(set) var selected: Int?
    /// The field has the keyboard: the terminal leaves it there meanwhile.
    var typing = false
    /// Raised to give the field the keyboard.
    private(set) var focusRequests = 0

    @ObservationIgnored weak var surface: GhosttySurfaceView?
    @ObservationIgnored private var pending: Task<Void, Never>?

    public init() {}

    public nonisolated static func == (a: TerminalFind, b: TerminalFind) -> Bool { a === b }

    /// Shows the bar with the keyboard in it, with the Mac's words.
    public func open() {
        if !shown {
            shown = true
            let words = Self.board.string(forType: .string) ?? ""
            if words != needle { needle = words } else { search() }
        }
        focusRequests += 1
    }

    /// The Mac's words, changed in another app while this one was behind: an open bar takes
    /// them when the app comes forward again.
    func takeMacWords() {
        let words = Self.board.string(forType: .string) ?? ""
        if shown, words != needle { needle = words }
    }

    /// Hides the bar and its marks; the keyboard goes back to the terminal.
    public func close() {
        guard shown else { return }
        shown = false
        typing = false
        pending?.cancel()
        total = nil
        selected = nil
        surface?.perform("end_search")
    }

    public func next() { navigate("next") }
    public func previous() { navigate("previous") }

    private func navigate(_ way: String) {
        guard shown, !needle.isEmpty else { return open() }
        surface?.perform("navigate_search:\(way)")
    }

    /// The terminal's selection becomes the words to find (Ghostty answers with `started`).
    public func useSelection() { surface?.perform("search_selection") }

    /// Ghostty's start_search: with words for ⌘E, shown without taking the keyboard.
    func started(with words: String) {
        let wasShown = shown
        shown = true
        guard !words.isEmpty else { return }
        if words != needle { needle = words } else if !wasShown { search() }
    }

    func found(total: Int?) { self.total = total }
    func found(selected: Int?) { self.selected = selected }

    /// One or two letters match nearly everywhere: those wait for the next key a moment, as
    /// in Ghostty's own app.
    private func search() {
        guard shown else { return }
        pending?.cancel()
        total = nil
        selected = nil
        let words = needle
        pending = Task { [weak self] in
            if (1...2).contains(words.count) { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled, let self, self.shown else { return }
            if Self.board.string(forType: .string) ?? "" != words {
                Self.board.clearContents()
                Self.board.setString(words, forType: .string)
            }
            self.surface?.perform("search:\(words)")
        }
    }

    /// The Mac's words to find, shared by its apps.
    private static var board: NSPasteboard { NSPasteboard(name: .find) }

    public var count: String {
        guard !needle.isEmpty, let total else { return "" }
        if total == 0 { return "Not found" }
        if let selected { return "\(selected + 1) of \(total)" }
        return total == 1 ? "1 match" : "\(total) matches"
    }
}

extension FocusedValues {
    /// The shown terminal's find bar, for the Find menu.
    @Entry public var terminalFind: TerminalFind?
}

/// The bar, over the terminal's top right corner as in Ghostty's own app. Over it, not above
/// it: making the terminal shorter would resize it in herdr-core, and the program would draw
/// again (moving what was found).
struct FindBar: View {
    @Bindable var find: TerminalFind
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find", text: $find.needle)
                .textFieldStyle(.plain)
                .frame(width: 180)
                .focused($focused)
                // Return finds the next, ⇧Return the one before, as in Safari.
                .onSubmit { NSEvent.modifierFlags.contains(.shift) ? find.previous() : find.next() }
                .onExitCommand { find.close() }
            // As wide as a long count always, so the field doesn't move as the count changes.
            ZStack(alignment: .trailing) {
                Text("9999 matches").hidden()
                Text(find.count)
            }
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize()
            Button { find.previous() } label: { Image(systemName: "chevron.up") }
                .help("Find Previous")
            Button { find.next() } label: { Image(systemName: "chevron.down") }
                .help("Find Next")
            Button("Done") { find.close() }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .glassEffect(in: .capsule)
        .padding(8)
        // Asked once the field is in the window (a task starts after it appears): asked while
        // the bar was still being put there, the field never got it the first time.
        .task(id: find.focusRequests) { focused = true }
        .onChange(of: focused) { find.typing = focused }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in find.takeMacWords() }
    }
}
