import Foundation
import Observation

/// One terminal, for views: each fact a property of its own, set only when it changes, so a
/// view follows just what it shows. A sidebar row follows its own terminal, the window the
/// shown one's title; an agent starting to work (a status change, many per minute) redraws
/// its status mark, not the window (which held the main thread for 100 ms, enough to tear
/// the shown terminal).
@MainActor @Observable
public final class TerminalModel {
    public let address: String
    public private(set) var isLive: Bool
    public private(set) var displayName: String
    public private(set) var cwd: String?
    public private(set) var program: String?
    public private(set) var agentApp: String?
    public private(set) var shownState: AgentState?
    public private(set) var agentMessage: String?
    public private(set) var needsSeen: Bool
    public private(set) var isShell: Bool

    init(_ t: CoreTerminal) {
        address = t.address
        isLive = t.isLive
        displayName = t.displayName
        cwd = t.cwd
        program = t.program
        agentApp = t.agentApp
        shownState = t.shownState
        agentMessage = t.agentMessage
        needsSeen = t.needsSeen
        isShell = t.isShell
    }

    func update(_ t: CoreTerminal) {
        set(\.isLive, t.isLive, "isLive")
        set(\.displayName, t.displayName, "displayName")
        set(\.cwd, t.cwd, "cwd")
        set(\.program, t.program, "program")
        set(\.agentApp, t.agentApp, "agentApp")
        set(\.shownState, t.shownState, "shownState")
        set(\.agentMessage, t.agentMessage, "agentMessage")
        set(\.needsSeen, t.needsSeen, "needsSeen")
        set(\.isShell, t.isShell, "isShell")
    }

    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<TerminalModel, T>, _ value: T, _ name: String) {
        guard self[keyPath: key] != value else { return }
        self[keyPath: key] = value
        Hitches.changed("TerminalModel.\(name)", address)
    }
}
