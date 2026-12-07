import AppKit
import GhosttyKit
import HerdrCore

/// One libghostty terminal surface in an NSView: keyboard (with IME), mouse, scroll,
/// focus, size. A reduced port of Ghostty's own `SurfaceView_AppKit.swift` (MIT).
@MainActor
public final class GhosttySurfaceView: NSView, @preconcurrency NSTextInputClient {
    nonisolated(unsafe) public private(set) var surface: ghostty_surface_t?
    public var onClose: (() -> Void)?
    /// The terminal's folder now, for links to relative paths.
    public var workingDirectory: (() -> String?)?
    /// Its find bar (⌘F), which Ghostty's search answers.
    public internal(set) weak var find: TerminalFind?
    /// Set for a terminal on another machine: what's pasted or dropped as files goes there.
    var remoteFiles: RemoteFiles?

    private var markedText = NSMutableAttributedString()
    private var keyTextAccumulator: [String]?
    private var trackingArea: NSTrackingArea?
    private var cursorShape: NSCursor = .iBeam

    /// Runs `command` (argv) in libghostty's own pty.
    public init(command: [String], workingDirectory: String? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        guard let app = GhosttyRuntime.shared.app else { return }
        var config = ghostty_surface_config_new()
        config.userdata = Unmanaged.passUnretained(self).toOpaque()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform = ghostty_platform_u(macos: ghostty_platform_macos_s(nsview: Unmanaged.passUnretained(self).toOpaque()))
        config.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
        config.font_size = 0
        config.wait_after_command = false
        config.context = GHOSTTY_SURFACE_CONTEXT_WINDOW
        // libghostty runs this through `login … bash -c "exec -l <command>"`: quote each word.
        let commandLine = Shell.line(command)
        surface = commandLine.withCString { cCommand in
            (workingDirectory ?? FileManager.default.homeDirectoryForCurrentUser.path).withCString { cDir in
                config.command = cCommand
                config.working_directory = cDir
                return ghostty_surface_new(app, &config)
            }
        }
        // libghostty starts a surface focused, and reports that the moment the relay turns
        // focus reports on: a hidden copy then took the terminal's size from the window
        // showing it (another HerdrMac's, herdr-app's). Unfocused until it has the keyboard.
        syncFocus(firstResponder: false)
        updateTrackingAreas()
        registerForDraggedTypes(Self.dropTypes + (Self.appDrops?.types ?? []))
        setColorScheme(dark: GhosttyRuntime.shared.dark)
        schemeObserver = NotificationCenter.default.addObserver(forName: GhosttyRuntime.colorSchemeChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setColorScheme(dark: GhosttyRuntime.shared.dark) }
        }
    }

    private var schemeObserver: NSObjectProtocol?

    /// Light or dark, per surface as Ghostty's own app does: only this tells a program that
    /// asked (mode 2031); the app-wide scheme only reloads the config.
    private func setColorScheme(dark: Bool) {
        guard let surface else { return }
        ghostty_surface_set_color_scheme(surface, dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
    }

    required init?(coder: NSCoder) { fatalError("not supported") }

    /// Frees the surface (ends its pty program: `hc attach`, never the core terminal).
    public func close() {
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        if let schemeObserver { NotificationCenter.default.removeObserver(schemeObserver) }
        schemeObserver = nil
        guard let surface else { return }
        self.surface = nil
        ghostty_surface_free(surface)
    }

    func surfaceDidClose() {
        close()
        onClose?()
    }

    /// Hidden (kept for quick switching): libghostty skips drawing it.
    public func setVisible(_ visible: Bool) {
        shown = visible
        // Hidden for AppKit too, not only transparent: a drop goes to the frontmost view that
        // takes it, which would otherwise be a kept terminal stacked over the shown one.
        isHidden = !visible
        syncOcclusion()
        #if DEBUG
        if ProcessInfo.processInfo.environment["HERDR_MAC_FOCUS_SHOWN"] != nil { syncFocus() }
        #endif
    }

    private var shown = true

    /// Drawn only while shown here and its window is visible at all (not minimized, hidden
    /// or covered), as Ghostty's own app does.
    private func syncOcclusion() {
        guard let surface else { return }
        var windowVisible = window.map { $0.occlusionState.contains(.visible) } ?? false
        #if DEBUG
        // Test copies sit behind the person's windows: they draw anyway, for measurements.
        if ProcessInfo.processInfo.environment["HERDR_MAC_DRAW_OCCLUDED"] != nil { windowVisible = window != nil }
        #endif
        ghostty_surface_set_occlusion(surface, shown && windowVisible)
    }

    /// The screen it's on: libghostty draws in step with that display's refresh (vsync).
    private func syncDisplay() {
        guard let surface, let id = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32 else { return }
        ghostty_surface_set_display_id(surface, id)
    }

    /// The pointer Ghostty asks for: a hand over a link (with ⌘), else the text pointer, also
    /// while a program takes the mouse (Ghostty shows an arrow then; iTerm and Terminal.app
    /// keep the text pointer). Set now when the pointer is over the terminal.
    func setCursor(_ shape: ghostty_action_mouse_shape_e) {
        cursorShape = shape == GHOSTTY_MOUSE_SHAPE_POINTER ? .pointingHand : .iBeam
        if let window, bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { cursorShape.set() }
    }

    // MARK: Size and focus

    public override var acceptsFirstResponder: Bool { true }
    public override var isFlipped: Bool { false }

    public override func becomeFirstResponder() -> Bool {
        syncFocus(firstResponder: true)
        return true
    }

    public override func resignFirstResponder() -> Bool {
        syncFocus(firstResponder: false)
        return true
    }

    /// Focused for libghostty only while it has the keyboard in the key window, as Ghostty's
    /// own app does: another app or window in front stops the cursor blinking (and tells the
    /// program, through focus reports, that the person looks elsewhere).
    private func syncFocus(firstResponder: Bool? = nil) {
        guard let surface else { return }
        let responder = firstResponder ?? (window?.firstResponder === self)
        var focused = responder && window?.isKeyWindow == true
        #if DEBUG
        // Test copies can't be the key window without taking it from the person.
        if ProcessInfo.processInfo.environment["HERDR_MAC_FOCUS_SHOWN"] != nil { focused = shown }
        #endif
        ghostty_surface_set_focus(surface, focused)
    }

    private var keyObservers: [NSObjectProtocol] = []

    /// The one that should have the keyboard (the shown terminal): taken as soon as it's in a
    /// window. A new tab is selected before its view is in the window, and asking then
    /// went nowhere: ctrl+D after ⌘T reached no terminal.
    public var wantsKeyboard = false {
        didSet { if wantsKeyboard { takeKeyboard() } }
    }

    private func takeKeyboard() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsKeyboard, let window = self.window, window.firstResponder !== self else { return }
            window.makeFirstResponder(self)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScale()
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        guard let window else { return }
        if wantsKeyboard { takeKeyboard() }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                // Becoming key races with the responder settling: look on the next turn.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.syncFocus() } }
            })
        }
        keyObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncOcclusion() }
        })
        keyObservers.append(NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncDisplay() }
        })
        syncDisplay()
        syncOcclusion()
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateSize()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateScale()
    }

    private func updateScale() {
        guard let surface, let window else { return }
        layer?.contentsScale = window.backingScaleFactor
        let scale = convertToBacking(NSRect(x: 0, y: 0, width: 1, height: 1)).size
        ghostty_surface_set_content_scale(surface, scale.width, scale.height)
        updateSize()
    }

    private func updateSize() {
        guard let surface, bounds.width > 0, bounds.height > 0 else { return }
        let size = convertToBacking(bounds.size)
        ghostty_surface_set_size(surface, UInt32(size.width), UInt32(size.height))
    }

    /// The pointer as it enters (the tracking area's cursorUpdate), as Apple suggests over cursor
    /// rects: it follows hiding and showing (switching tabs) by itself.
    public override func cursorUpdate(with event: NSEvent) { cursorShape.set() }

    public override func updateTrackingAreas() {
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect, .activeAlways], owner: self)
        addTrackingArea(area)
        trackingArea = area
        super.updateTrackingAreas()
    }

    // MARK: Mouse

    private func mods(_ event: NSEvent) -> ghostty_input_mods_e { Self.mods(event.modifierFlags) }

    /// Mouse modifiers: while a program captures the mouse (Claude Code, vim...), libghostty
    /// only looks for links with Shift held (Shift means "not for the program"), so links
    /// took ⌘⇧-click. Here ⌘ alone is passed on as ⌘⇧ then: ⌘-click opens a link, as it
    /// does when nothing captures the mouse.
    private func mouseMods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var f = flags
        if f.contains(.command), !f.contains(.shift), let surface, ghostty_surface_mouse_captured(surface) { f.insert(.shift) }
        return Self.mods(f)
    }

    /// Where the pointer last was in the view (top-left origin), to refresh link hover
    /// when ⌘ is pressed or released without moving the mouse.
    private var lastMouse: CGPoint?

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        button(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, event)
    }
    public override func mouseUp(with event: NSEvent) { button(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, event) }
    /// A program that takes the mouse gets the right-click; otherwise it opens the menu.
    public override func rightMouseDown(with event: NSEvent) {
        if !button(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_RIGHT, event) { super.rightMouseDown(with: event) }
    }
    public override func rightMouseUp(with event: NSEvent) {
        if !button(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_RIGHT, event) { super.rightMouseUp(with: event) }
    }
    public override func otherMouseDown(with event: NSEvent) { button(GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_MIDDLE, event) }
    public override func otherMouseUp(with event: NSEvent) { button(GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_MIDDLE, event) }

    /// Whether the terminal took it (a program that captures the mouse).
    @discardableResult
    private func button(_ state: ghostty_input_mouse_state_e, _ button: ghostty_input_mouse_button_e, _ event: NSEvent) -> Bool {
        guard let surface else { return false }
        mouseMoved(with: event)
        return ghostty_surface_mouse_button(surface, state, button, mouseMods(event.modifierFlags))
    }

    // MARK: Menu and drops (as Ghostty's own app, without its splits and tabs)

    public override func menu(for event: NSEvent) -> NSMenu? {
        guard event.type == .rightMouseDown, let surface else { return nil }
        let menu = NSMenu()
        if ghostty_surface_has_selection(surface) {
            menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Paste", action: #selector(paste(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Select All", action: #selector(selectAll(_:)), keyEquivalent: "").target = self
        return menu
    }

    @objc public func copy(_ sender: Any?) { perform("copy_to_clipboard") }
    @objc public func paste(_ sender: Any?) { perform("paste_from_clipboard") }
    @objc public override func selectAll(_ sender: Any?) { perform("select_all") }

    /// One of Ghostty's binding actions ("copy_to_clipboard", "search:words").
    func perform(_ action: String) {
        guard let surface else { return }
        _ = action.withCString { ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count)) }
    }

    /// Files dropped in (a screenshot onto Claude Code) are pasted as their paths, escaped
    /// for a shell; text as text. Through the program's paste handling, like a paste.
    static let dropTypes: [NSPasteboard.PasteboardType] = [.fileURL, .string]

    /// Drops of the app's own kinds (a tab dragged from a sidebar), which the app takes over a
    /// terminal: AppKit offers a drag to the view under the pointer, and a SwiftUI drop zone
    /// around this view never sees it. Set before the first terminal.
    public struct AppDrops {
        public let types: [NSPasteboard.PasteboardType]
        /// Whether one let go over this window would be taken.
        public let accepts: @MainActor (NSWindow?) -> Bool
        /// Takes it; false: not taken (it slides back).
        public let take: @MainActor (NSWindow?) -> Bool
        public init(types: [NSPasteboard.PasteboardType], accepts: @escaping @MainActor (NSWindow?) -> Bool,
                    take: @escaping @MainActor (NSWindow?) -> Bool) {
            self.types = types; self.accepts = accepts; self.take = take
        }
    }
    public static var appDrops: AppDrops?

    private func isAppDrop(_ sender: any NSDraggingInfo) -> Bool {
        Self.appDrops.map { !Set(sender.draggingPasteboard.types ?? []).isDisjoint(with: $0.types) } ?? false
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if isAppDrop(sender) { return shown && Self.appDrops?.accepts(window) == true ? .move : [] }
        return !shown || Set(sender.draggingPasteboard.types ?? []).isDisjoint(with: Self.dropTypes) ? [] : .copy
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if isAppDrop(sender) { return shown && Self.appDrops?.take(window) == true }
        guard shown, let surface else { return false }
        if let remoteFiles {
            let files = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
            if !files.isEmpty {
                pasteThere(files, temporary: false, with: remoteFiles)
                window?.makeFirstResponder(self)
                return true
            }
        }
        let parts = (sender.draggingPasteboard.pasteboardItems ?? []).compactMap { item -> String? in
            if let plist = item.propertyList(forType: .fileURL),
               let url = NSURL(pasteboardPropertyList: plist, ofType: .fileURL) as URL?, url.isFileURL {
                return Self.escapeForShell(url.path)
            }
            return item.string(forType: .string)
        }
        guard !parts.isEmpty else { return false }
        let text = parts.joined(separator: " ")
        text.withCString { ghostty_surface_paste_text(surface, $0, UInt(text.utf8.count)) }
        window?.makeFirstResponder(self)
        return true
    }

    /// Backslashes before shell-special characters, as Ghostty pastes dropped paths.
    nonisolated static func escapeForShell(_ path: String) -> String {
        var out = ""
        for c in path {
            if "\\ ()[]{}<>\"'`!#$&;|*?\t".contains(c) { out.append("\\") }
            out.append(c)
        }
        return out
    }

    public override func mouseMoved(with event: NSEvent) {
        guard let surface else { return }
        let p = convert(event.locationInWindow, from: nil)
        lastMouse = CGPoint(x: p.x, y: bounds.height - p.y)
        ghostty_surface_mouse_pos(surface, p.x, bounds.height - p.y, mouseMods(event.modifierFlags))
    }
    public override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    public override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    public override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }

    public override func mouseExited(with event: NSEvent) {
        guard let surface, NSEvent.pressedMouseButtons == 0 else { return }
        lastMouse = nil
        ghostty_surface_mouse_pos(surface, -1, -1, mods(event))
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let surface else { return }
        var x = event.scrollingDeltaX, y = event.scrollingDeltaY
        let precise = event.hasPreciseScrollingDeltas
        if precise { x *= 2; y *= 2 }
        let momentum: Int32 = switch event.momentumPhase {
        case .began: 1
        case .stationary: 2
        case .changed: 3
        case .ended: 4
        case .cancelled: 5
        case .mayBegin: 6
        default: 0
        }
        ghostty_surface_mouse_scroll(surface, x, y, (precise ? 1 : 0) | momentum << 1)
    }

    // MARK: Keyboard

    public override func keyDown(with event: NSEvent) {
        guard let surface else { interpretKeyEvents([event]); return }
        let translated = Self.flags(ghostty_surface_key_translation_mods(surface, mods(event)))
        var translationMods = event.modifierFlags
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] {
            if translated.contains(flag) { translationMods.insert(flag) } else { translationMods.remove(flag) }
        }
        let translationEvent: NSEvent = translationMods == event.modifierFlags ? event : NSEvent.keyEvent(
            with: event.type, location: event.locationInWindow, modifierFlags: translationMods,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
            characters: event.characters(byApplyingModifiers: translationMods) ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
            isARepeat: event.isARepeat, keyCode: event.keyCode) ?? event

        let action = event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS
        lastPerformKeyEvent = nil
        keyTextAccumulator = []
        defer { keyTextAccumulator = nil }
        let markedBefore = markedText.length > 0
        interpretKeyEvents([translationEvent])
        syncPreedit(clearIfNeeded: markedBefore)

        if let texts = keyTextAccumulator, !texts.isEmpty {
            for text in texts { _ = key(action, event, translationEvent: translationEvent, text: text) }
        } else {
            _ = key(action, event, translationEvent: translationEvent, text: Self.characters(translationEvent),
                    composing: markedText.length > 0 || markedBefore)
        }
    }

    public override func keyUp(with event: NSEvent) { _ = key(GHOSTTY_ACTION_RELEASE, event) }

    public override func flagsChanged(with event: NSEvent) {
        let mod: UInt32
        switch event.keyCode {
        case 0x39: mod = GHOSTTY_MODS_CAPS.rawValue
        case 0x38, 0x3C: mod = GHOSTTY_MODS_SHIFT.rawValue
        case 0x3B, 0x3E: mod = GHOSTTY_MODS_CTRL.rawValue
        case 0x3A, 0x3D: mod = GHOSTTY_MODS_ALT.rawValue
        case 0x37, 0x36: mod = GHOSTTY_MODS_SUPER.rawValue
        default: return
        }
        if hasMarkedText() { return }
        var pressed = mods(event).rawValue & mod != 0
        // With both sides held, releasing one still leaves the modifier set: check the side.
        if pressed {
            let side: UInt? = switch event.keyCode {
            case 0x3C: UInt(NX_DEVICERSHIFTKEYMASK)
            case 0x38: UInt(NX_DEVICELSHIFTKEYMASK)
            case 0x3E: UInt(NX_DEVICERCTLKEYMASK)
            case 0x3B: UInt(NX_DEVICELCTLKEYMASK)
            case 0x3D: UInt(NX_DEVICERALTKEYMASK)
            case 0x3A: UInt(NX_DEVICELALTKEYMASK)
            case 0x36: UInt(NX_DEVICERCMDKEYMASK)
            case 0x37: UInt(NX_DEVICELCMDKEYMASK)
            default: nil
            }
            if let side { pressed = event.modifierFlags.rawValue & side != 0 }
        }
        _ = key(pressed ? GHOSTTY_ACTION_PRESS : GHOSTTY_ACTION_RELEASE, event)
        // ⌘ pressed or released over a link: underline it (or not) without a mouse move.
        if let surface, let p = lastMouse, event.keyCode == 0x37 || event.keyCode == 0x36 {
            ghostty_surface_mouse_pos(surface, p.x, p.y, mouseMods(event.modifierFlags))
        }
    }

    /// Whether this key is one of the terminal's own bindings (copy, paste...). A pure
    /// question: nothing is performed.
    public func isBinding(_ event: NSEvent) -> Bool {
        guard let surface else { return false }
        var ev = keyEvent(GHOSTTY_ACTION_PRESS, event)
        var flags = ghostty_binding_flags_e(0)
        return (event.characters ?? "").withCString { ptr in
            ev.text = ptr
            return ghostty_surface_key_is_binding(surface, ev, &flags)
        }
    }

    /// Timestamp of a ⌘/ctrl key the menu was offered first (see performKeyEquivalent).
    private var lastPerformKeyEvent: TimeInterval?

    /// ⌘/ctrl keys reach views before keyDown. The terminal's own bindings (copy, paste,
    /// font size...) are taken here; other ⌘ keys go to the app's menus first and come back
    /// a second time if no menu took them. ctrl+Return and ctrl+/ only ever arrive here.
    /// Follows Ghostty's own SurfaceView_AppKit. App keys (⌘Q, ⌘W, ⌘T...) aren't Ghostty
    /// bindings here: GhosttyRuntime's config starts with `keybind = clear`, so they reach the menus.
    /// ⌘V with only an image on the clipboard (a screenshot): there's no text to paste, so the
    /// program gets ctrl+V and reads the clipboard itself, as Claude Code does. Herdr's
    /// `terminal.paste` does the same; iTerm too.
    private func pasteImageAsControlV(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "v", Self.clipboardIsImageOnly else { return false }
        return sendControlV(event)
    }

    static var clipboardIsImageOnly: Bool {
        let board = NSPasteboard.general
        return board.string(forType: .string) == nil
            && !board.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            && board.canReadObject(forClasses: [NSImage.self])
    }

    /// Herdr's `terminal.paste`: the clipboard's text, or with only an image on it, ctrl+V
    /// for the program to read the image itself.
    public func pasteClipboard(_ event: NSEvent) {
        if !(Self.clipboardIsImageOnly && sendControlV(event)) { paste(nil) }
    }

    /// Herdr's `terminal.paste_image`: ctrl+V to the program, which reads the clipboard. On
    /// another machine it would read that machine's: the image goes there, its path is pasted.
    @discardableResult
    public func sendControlV(_ event: NSEvent) -> Bool {
        if let remoteFiles, let image = RemoteFiles.clipboardImage() {
            pasteThere([image], temporary: true, with: remoteFiles)
            return true
        }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let key = NSEvent.keyEvent(with: type, location: event.locationInWindow, modifierFlags: .control,
                                             timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
                                             characters: "\u{16}", charactersIgnoringModifiers: "v",
                                             isARepeat: false, keyCode: 9 /* V */) else { return false }
            type == .keyDown ? keyDown(with: key) : keyUp(with: key)
        }
        return true
    }

    /// Sends files to the terminal's machine, then pastes their paths there (as a drop
    /// pastes paths here). Nothing arrived: the Mac's beep (why is in the log).
    private func pasteThere(_ files: [URL], temporary: Bool, with remote: RemoteFiles) {
        Task { [weak self] in
            let paths = await remote.send(files, temporary: temporary)
            guard let self, let surface = self.surface else { return }
            guard !paths.isEmpty else { return NSSound.beep() }
            let text = paths.joined(separator: " ")
            text.withCString { ghostty_surface_paste_text(surface, $0, UInt(text.utf8.count)) }
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, let surface, window?.firstResponder === self else { return false }
        if pasteImageAsControlV(event) { return true }
        var ev = keyEvent(GHOSTTY_ACTION_PRESS, event)
        var flags = ghostty_binding_flags_e(0)
        let isBinding = (event.characters ?? "").withCString { ptr in
            ev.text = ptr
            return ghostty_surface_key_is_binding(surface, ev, &flags)
        }
        if isBinding {
            keyDown(with: event)
            return true
        }

        let equivalent: String
        switch event.charactersIgnoringModifiers {
        case "\r":
            guard event.modifierFlags.contains(.control) else { return false }
            equivalent = "\r"
        case "/":
            guard event.modifierFlags.contains(.control), event.modifierFlags.isDisjoint(with: [.shift, .command, .option]) else { return false }
            equivalent = "_"
        default:
            if event.timestamp == 0 { return false }
            guard event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) else {
                lastPerformKeyEvent = nil
                return false
            }
            if let last = lastPerformKeyEvent, last == event.timestamp {
                lastPerformKeyEvent = nil
                equivalent = event.characters ?? ""
            } else {
                lastPerformKeyEvent = event.timestamp
                return false
            }
        }
        guard let final = NSEvent.keyEvent(
            with: .keyDown, location: event.locationInWindow, modifierFlags: event.modifierFlags,
            timestamp: event.timestamp, windowNumber: event.windowNumber, context: nil,
            characters: equivalent, charactersIgnoringModifiers: equivalent,
            isARepeat: event.isARepeat, keyCode: event.keyCode) else { return false }
        keyDown(with: final)
        return true
    }

    private func key(_ action: ghostty_input_action_e, _ event: NSEvent, translationEvent: NSEvent? = nil,
                     text: String? = nil, composing: Bool = false) -> Bool {
        guard let surface else { return false }
        var ev = keyEvent(action, event, translationMods: translationEvent?.modifierFlags)
        ev.composing = composing
        if let text, let first = text.utf8.first, first >= 0x20 {
            return text.withCString { ptr in ev.text = ptr; return ghostty_surface_key(surface, ev) }
        }
        return ghostty_surface_key(surface, ev)
    }

    private func keyEvent(_ action: ghostty_input_action_e, _ event: NSEvent, translationMods: NSEvent.ModifierFlags? = nil) -> ghostty_input_key_s {
        var ev = ghostty_input_key_s()
        ev.action = action
        ev.keycode = UInt32(event.keyCode)
        ev.text = nil
        ev.composing = false
        ev.mods = Self.mods(event.modifierFlags)
        ev.consumed_mods = Self.mods((translationMods ?? event.modifierFlags).subtracting([.control, .command]))
        ev.unshifted_codepoint = 0
        if event.type == .keyDown || event.type == .keyUp,
           let scalar = event.characters(byApplyingModifiers: [])?.unicodeScalars.first {
            ev.unshifted_codepoint = scalar.value
        }
        return ev
    }

    /// Text for a key event: control characters are encoded by Ghostty itself; function
    /// keys (private-use range) carry none.
    static func characters(_ event: NSEvent) -> String? {
        guard let characters = event.characters else { return nil }
        if characters.count == 1, let scalar = characters.unicodeScalars.first {
            if scalar.value < 0x20 { return event.characters(byApplyingModifiers: event.modifierFlags.subtracting(.control)) }
            if (0xF700...0xF8FF).contains(scalar.value) { return nil }
        }
        return characters
    }

    static func mods(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
        var m = GHOSTTY_MODS_NONE.rawValue
        if flags.contains(.shift) { m |= GHOSTTY_MODS_SHIFT.rawValue }
        if flags.contains(.control) { m |= GHOSTTY_MODS_CTRL.rawValue }
        if flags.contains(.option) { m |= GHOSTTY_MODS_ALT.rawValue }
        if flags.contains(.command) { m |= GHOSTTY_MODS_SUPER.rawValue }
        if flags.contains(.capsLock) { m |= GHOSTTY_MODS_CAPS.rawValue }
        let raw = flags.rawValue
        if raw & UInt(NX_DEVICERSHIFTKEYMASK) != 0 { m |= GHOSTTY_MODS_SHIFT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCTLKEYMASK) != 0 { m |= GHOSTTY_MODS_CTRL_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERALTKEYMASK) != 0 { m |= GHOSTTY_MODS_ALT_RIGHT.rawValue }
        if raw & UInt(NX_DEVICERCMDKEYMASK) != 0 { m |= GHOSTTY_MODS_SUPER_RIGHT.rawValue }
        return ghostty_input_mods_e(m)
    }

    static func flags(_ mods: ghostty_input_mods_e) -> NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if mods.rawValue & GHOSTTY_MODS_SHIFT.rawValue != 0 { f.insert(.shift) }
        if mods.rawValue & GHOSTTY_MODS_CTRL.rawValue != 0 { f.insert(.control) }
        if mods.rawValue & GHOSTTY_MODS_ALT.rawValue != 0 { f.insert(.option) }
        if mods.rawValue & GHOSTTY_MODS_SUPER.rawValue != 0 { f.insert(.command) }
        return f
    }

    // MARK: NSTextInputClient (IME)

    private func syncPreedit(clearIfNeeded: Bool = true) {
        guard let surface else { return }
        if markedText.length > 0 {
            let s = markedText.string
            s.withCString { ghostty_surface_preedit(surface, $0, UInt(s.utf8.count)) }
        } else if clearIfNeeded {
            ghostty_surface_preedit(surface, nil, 0)
        }
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        guard NSApp.currentEvent != nil else { return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        unmarkText()
        if var acc = keyTextAccumulator {
            acc.append(text)
            keyTextAccumulator = acc
            return
        }
        guard let surface else { return }
        text.withCString { ghostty_surface_text(surface, $0, UInt(text.utf8.count)) }
    }

    public override func doCommand(by selector: Selector) {}

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        switch string {
        case let s as NSAttributedString: markedText = NSMutableAttributedString(attributedString: s)
        case let s as String: markedText = NSMutableAttributedString(string: s)
        default: return
        }
        if keyTextAccumulator == nil { syncPreedit() }
    }

    public func unmarkText() {
        guard markedText.length > 0 else { return }
        markedText.mutableString.setString("")
        syncPreedit()
    }

    public func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    public func markedRange() -> NSRange { markedText.length > 0 ? NSRange(location: 0, length: markedText.length) : NSRange(location: NSNotFound, length: 0) }
    public func hasMarkedText() -> Bool { markedText.length > 0 }
    public func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    public func characterIndex(for point: NSPoint) -> Int { 0 }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let surface, let window else { return .zero }
        var x = 0.0, y = 0.0, w = 0.0, h = 0.0
        ghostty_surface_ime_point(surface, &x, &y, &w, &h)
        let local = NSRect(x: x, y: bounds.height - y, width: w, height: h)
        return window.convertToScreen(convert(local, to: nil))
    }
}
