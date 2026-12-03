import Foundation

/// An agent people start from a menu: Herdr's own list (herdr-app's `knownAgents`), with what
/// the person's programs.json adds or changes, field by field (`name`, `run`; its icon is the
/// program's, `ProgramIcons`).
public struct KnownAgent: Equatable, Hashable, Sendable, Identifiable {
    /// Its key in Herdr's program table (`claude`, `codex`).
    public let id: String
    public let name: String
    public let run: [String]

    public init(id: String, name: String, run: [String]) {
        self.id = id; self.name = name; self.run = run
    }
}

public enum KnownAgents {
    /// Herdr's agents, in Herdr's order.
    static let builtIn: [KnownAgent] = [
        ("claude", "Claude Code", ["claude"]), ("codex", "Codex", ["codex", "--no-daemon"]), ("pi", "Pi", ["pi"]),
        ("opencode", "OpenCode", ["opencode"]), ("cursor", "Cursor", ["agent"]), ("copilot", "Copilot", ["copilot"]),
        ("amp", "Amp", ["amp"]), ("gemini", "Gemini", ["gemini"]), ("grok", "Grok", ["grok"]),
        ("antigravity", "Antigravity", ["agy"]), ("crush", "Crush", ["crush"]), ("dsh-tui", "DeepSeek Harness", ["dsh-tui"]),
        ("goose", "goose", ["goose"]), ("hermes", "Hermes", ["hermes"]), ("kimi", "Kimi", ["kimi"]),
        ("kiro", "Kiro", ["kiro-cli"]), ("omp", "oh-my-pi", ["omp"]), ("pig", "PiG", ["pig"]), ("qoder", "Qoder", ["qodercli"]),
    ].map { KnownAgent(id: $0.0, name: $0.1, run: $0.2) }

    /// Herdr's agents with programs.json's `programs` over them: an entry changes what it
    /// names, and one of its own with a `run` is added.
    public static func all(programs: JSON) -> [KnownAgent] {
        let own = programs["programs"].object ?? [:]
        func merged(_ id: String, over base: KnownAgent?) -> KnownAgent? {
            let entry = own[id] ?? .null
            let run = entry["run"].array?.compactMap(\.string) ?? base?.run
            guard let run, !run.isEmpty else { return nil }
            return KnownAgent(id: id, name: entry["name"].string ?? base?.name ?? id, run: run)
        }
        let known = Set(builtIn.map(\.id))
        return builtIn.compactMap { merged($0.id, over: $0) }
            + own.keys.filter { !known.contains($0) }.sorted().compactMap { merged($0, over: nil) }
    }

    /// The one running in `terminal`, by the name it reports itself under (`claude-code` is
    /// `claude`, as its icon is): started from a menu or typed in a shell alike.
    public static func running(in terminal: CoreTerminal, among agents: [KnownAgent]) -> KnownAgent? {
        running(app: terminal.agentApp, among: agents)
    }

    public static func running(app: String?, among agents: [KnownAgent]) -> KnownAgent? {
        guard let app else { return nil }
        let base = app.split(separator: "-").first.map(String.init)
        return agents.first { $0.id == app } ?? agents.first { $0.id == base }
    }

    /// The shell script that prints which of `agents` the shell finds, a marked line each
    /// (a login shell's profile may print its own lines, and escapes, before them).
    static func check(_ agents: [KnownAgent]) -> String {
        Set(agents.compactMap(\.run.first)).sorted()
            .map { "command -v \(Shell.quote($0)) >/dev/null 2>&1 && echo \(Shell.quote(mark + $0))" }
            .joined(separator: "; ")
    }
    static let mark = "herdr-agent:"

    static func found(in output: String) -> Set<String> {
        Set(output.split(whereSeparator: \.isNewline).compactMap { line in
            line.range(of: mark).map { String(line[$0.upperBound...]) }
        })
    }

    /// The ones this Mac has, asked of the shell they'll run in (with its PATH and, for bash
    /// and zsh, its functions).
    public static func installed(_ agents: [KnownAgent], shell: String = userShell) async -> [KnownAgent] {
        // A login shell that never ends (a profile waiting for input) mustn't keep the list.
        let output = try? await Subprocess.run(launcher(shell), ["-l", "-i", "-c", check(agents)], timeout: 30)
        let found = found(in: output?.text ?? "")
        return agents.filter { $0.run.first.map(found.contains) == true }
    }

    /// The same, asked of another machine in its account's shell there (`hc exec --on`), as
    /// herdr-app's `knownAgents({on})`. Nothing when it can't be asked.
    public static func installed(_ agents: [KnownAgent], on machine: String, hc: String) async -> [KnownAgent] {
        let line = "exec \"${SHELL:-/bin/sh}\" -l -i -c \(Shell.quote(check(agents)))"
        let output = try? await Subprocess.run(hc, ["exec", "--on", machine, "--", "/bin/sh", "-c", line], timeout: 30)
        let found = found(in: output?.text ?? "")
        return agents.filter { $0.run.first.map(found.contains) == true }
    }

    /// What herdr-core runs for it: the agent in the person's login shell. Its tab closes when
    /// the agent ends well, as it was started for the agent; when it fails, the person's shell
    /// stays, to see why (as Terminal.app's "close if the shell exited cleanly").
    public static func argv(_ agent: KnownAgent, shell: String = userShell) -> [String] {
        argv(running: agent.run, shell: shell)
    }

    /// Any command run the same way (`hc machine login`, which asks for a password).
    public static func argv(running command: [String], shell: String = userShell) -> [String] {
        let then = launcher(shell) == shell ? "\(Shell.quote(shell)) -l -i" : Shell.quote(shell)
        return [launcher(shell), "-l", "-i", "-c", "\(Shell.line(command)) || exec \(then)"]
    }

    /// The same for another machine, whose shell isn't known here: a line for its `sh -c`
    /// that runs the command in the account's own shell (`$SHELL`), there.
    /// (Inside, plain `"$SHELL"`: fish has no `${…:-…}`.)
    public static func line(running command: [String]) -> String {
        "exec \"${SHELL:-/bin/sh}\" -l -i -c \(Shell.quote("\(Shell.line(command)) || exec \"$SHELL\" -l -i"))"
    }

    /// The shell agents start in: the person's when it's one whose `-l -i -c` and `||` are
    /// known (Herdr's list), else sh.
    static func launcher(_ shell: String) -> String {
        ["sh", "bash", "zsh", "dash", "ksh", "fish"].contains(URL(fileURLWithPath: shell).lastPathComponent) ? shell : "/bin/sh"
    }

    public static var userShell: String {
        getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } } ?? "/bin/zsh"
    }
}
