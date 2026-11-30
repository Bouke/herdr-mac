import Foundation
import HerdrCore

// Prints what the app would show: the core, Herdr's spaces and tabs, loose terminals,
// then follows live changes for a few seconds. `herdr-mac-probe [seconds]`.
// `herdr-mac-probe move <tab> <space> [index]` moves a tab as the sidebar would.
let seconds = CommandLine.arguments.dropFirst().first.flatMap(Double.init) ?? 3

// `herdr-mac-probe closespace <space>`: closes it as the sidebar's Close Space does.
@MainActor func closeSpace(_ id: String) async {
    let store = HerdrStore()
    store.start()
    for _ in 0..<50 where !store.documentLoaded { try? await Task.sleep(for: .milliseconds(100)) }
    guard let space = store.spaces.first(where: { $0.id == id }) else { print("no space \(id)"); return }
    do {
        try await store.closeSpace(id: id, terminals: space.tabs.flatMap(\.terminals))
        try? await Task.sleep(for: .milliseconds(300))
        print("closed; recent: \(store.recent.map(\.title))")
    } catch { print("failed: \(error)") }
}

@MainActor func move(_ args: [String]) async {
    let store = HerdrStore()
    store.start()
    for _ in 0..<50 where store.spaces.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
    do {
        try await store.moveTab(args[0], to: args[1], at: args.count > 2 ? Int(args[2]) : nil)
        print("moved")
    } catch { print("failed: \(error)") }
}

@MainActor func run() async {
    let store = HerdrStore()
    store.start()
    for _ in 0..<50 where store.spaces.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
    print("connection:", store.connection)
    for space in store.spaces {
        print("■ \(store.displayName(space))  [\(store.state(of: space.tabs.flatMap(\.terminals))?.rawValue ?? "-")]")
        for tab in space.tabs {
            let names = tab.terminals.map { a in "\(a) \(store.terminals[a]?.displayName ?? "?") (\(store.terminals[a]?.agentState?.rawValue ?? "-"))" }
            print("   tab \(tab.displayName): \(names.joined(separator: ", "))")
        }
    }
    print("loose:", store.looseTerminals.map { "\($0.address) \($0.displayName)" })
    var last = store.terminals
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        try? await Task.sleep(for: .milliseconds(200))
        for (a, t) in store.terminals where last[a] != t {
            print("changed: \(a) state=\(t.agentState?.rawValue ?? "-") title=\(t.title ?? "-")")
        }
        last = store.terminals
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "move", args.count >= 3 { await move(Array(args.dropFirst())) }
else if args.first == "closespace", args.count == 2 { await closeSpace(args[1]) }
else { await run() }
