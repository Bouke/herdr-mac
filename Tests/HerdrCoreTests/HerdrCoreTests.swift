import Foundation
import Testing
@testable import HerdrCore

@Test func framesSurviveArbitraryChunking() {
    let frames = [
        Frame(channel: 0, kind: .data, payload: Data(#"{"id":1}"#.utf8)),
        Frame(channel: 7, kind: .close, payload: Data()),
        Frame(channel: 300, kind: .data, payload: Data(repeating: 0xAB, count: 70_000)),
    ]
    let wire = frames.map { $0.encoded() }.reduce(Data(), +)
    var decoder = FrameDecoder()
    var got: [Frame] = []
    var i = wire.startIndex
    while i < wire.endIndex {
        let j = min(i + 5, wire.endIndex)
        got += decoder.push(wire.subdata(in: i..<j))
        i = j
    }
    #expect(got == frames)
}

@Test func headerIsLittleEndianChannelKindLength() {
    let bytes = [UInt8](Frame(channel: 0x0102, kind: .credit, payload: Data([9, 9])).encoded())
    #expect(bytes == [0x02, 0x01, 0, 0, 1, 2, 0, 0, 0, 9, 9])
}

@Test func spacesComeFromTheDocumentTree() throws {
    let doc = try JSON.parse(Data(#"""
    {"spaces":[{"id":"sp1","name":"","folder":"/x/repo","tabs":[
      {"id":"tb1","name":"","root":{"type":"row","children":[
        {"type":"block","content":{"terminal":"t1"}},
        {"type":"column","children":[{"type":"block","content":{"terminal":"t2"}},{"type":"block","content":{"mod":"files"}}]}]}},
      {"id":"tb2","name":"fix","root":{"type":"block","content":{"terminal":"t3"}}}]}]}
    """#.utf8))
    let spaces = HerdrDocument.spaces(from: doc)
    #expect(spaces.count == 1)
    #expect(spaces[0].tabs.map(\.terminals) == [["t1", "t2"], ["t3"]])
    #expect(spaces[0].tabs.map(\.displayName) == ["1", "fix"])
}

@Test func eventsUpdateStatusAndIgnoreStaleSeq() {
    var events = TerminalEvents()
    events.reset(snapshot: ["seq": 5, "terminals": [["address": "t1", "state": "live", "status": ["app": "claude-code", "state": "working"]]]])
    let line = { (seq: Int, type: String, data: JSON) -> Data in
        let event: JSON = ["method": "event", "params": ["seq": .number(Double(seq)), "type": .string(type), "terminal": "t1", "data": data]]
        return event.data() + Data("\n".utf8)
    }
    _ = events.push(line(4, "status", ["status": ["app": "claude-code", "state": "blocked"]]))
    #expect(events.byAddress["t1"]?.agentState == .working)
    let pushed = events.push(line(6, "status", ["status": ["app": "claude-code", "state": "done"]]))
    #expect(pushed.terminals)
    #expect(events.byAddress["t1"]?.agentState == .done)
    _ = events.push(line(7, "removed", [:]))
    #expect(events.byAddress["t1"] == nil)
}

@Test func mostUrgentStateWins() {
    #expect([AgentState.idle, .working, .done].min() == .done)
    #expect([AgentState.working, .blocked].min() == .blocked)
}

@Test func shellQuotingSurvivesHostileWords() throws {
    let argv = ["/Users/me/odd dir/hc", "attach", "t7'; rm -rf ~; echo '", "$(whoami)", "a\"b`c`"]
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "printf '%s\\n' " + Shell.line(Array(argv.dropFirst()))]
    let out = Pipe()
    p.standardOutput = out
    try p.run()
    p.waitUntilExit()
    let lines = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").map(String.init)
    #expect(lines == Array(argv.dropFirst()))
    #expect(Shell.quote("it's") == #"'it'\''s'"#)
}

@Test func eventsMatchHerdrAppSemantics() {
    var events = TerminalEvents()
    events.reset(snapshot: ["seq": 1, "terminals": [["address": "t1", "state": "live", "title": "a"]]])
    let line = { (seq: Int, type: String, t: String, data: JSON) -> Data in
        let event: JSON = ["method": "event", "params": ["seq": .number(Double(seq)), "type": .string(type), "terminal": .string(t), "data": data]]
        return event.data() + Data("\n".utf8)
    }
    // A change for a terminal we don't know is ignored; created adds it whole.
    #expect(!events.push(line(2, "title", "t9", ["title": "x"])).terminals)
    #expect(events.push(line(3, "created", "t9", ["address": "t9", "state": "live"])).terminals)
    // labels with a record replace the terminal whole.
    _ = events.push(line(4, "labels", "t1", ["record": ["address": "t1", "state": "live", "title": "b", "labels": ["k": "v"]]]))
    #expect(events.byAddress["t1"]?.title == "b" && events.byAddress["t1"]?.label("k") == "v")
    // lost keeps it live without a pid or foreground; finished marks it finished.
    _ = events.push(line(5, "lost", "t1", ["reason": "x"]))
    #expect(events.byAddress["t1"]?.isLive == true && events.byAddress["t1"]?.raw["foreground"] == .null)
    _ = events.push(line(6, "finished", "t9", ["exit_code": 0]))
    #expect(events.byAddress["t9"]?.isLive == false)
    // A doc event asks for a reload; missed replaces everything.
    #expect(events.push(line(7, "doc", "", [:])).docs)
    let missed: JSON = ["method": "missed", "params": ["seq": 20, "terminals": [["address": "t5", "state": "live"]]]]
    let pushed = events.push(missed.data() + Data("\n".utf8))
    #expect(pushed.terminals && pushed.docs && Array(events.byAddress.keys) == ["t5"])
    // Lines split across chunks still apply.
    let split = line(21, "title", "t5", ["title": "joined"])
    _ = events.push(split.prefix(10))
    _ = events.push(split.dropFirst(10))
    #expect(events.byAddress["t5"]?.title == "joined")
}

/// Real shapes from herdr-core 0.1.22 (ids shortened): a labels event carries only `labels`.
@Test func aLabelsEventKeepsTheTerminalLive() throws {
    var events = TerminalEvents()
    let snapshot = try JSON.parse(Data(#"""
    {"seq":17466,"terminals":[{"address":"t7","argv":["/opt/homebrew/bin/fish","-l"],"cols":151,"created_ms":1700000000000,
     "cwd":"/x","die_with_parent":false,"exit_code":null,"finished_ms":null,"foreground":{"argv":["claude"],"cwd":"/x","name":"claude","pid":101},
     "identity":"ghostty","keep":true,"labels":{"herdr.seen":"7","herdr.space":"sp1","herdr.tab":"tb1"},"name":null,"notify":true,"parent":null,
     "pid":100,"reason":null,"reported":true,"rm":false,"rows":43,"screen":"exact","signal":null,"state":"live",
     "status":{"app":"claude-code","state":"working"},"status_ms":1,"template":null,"title":"t","turn":1}]}
    """#.utf8))
    events.reset(snapshot: snapshot)
    #expect(events.byAddress["t7"]?.isLive == true)
    let line = #"{"jsonrpc":"2.0","method":"event","params":{"data":{"labels":{"herdr-mac.probe":"1","herdr.seen":"7","herdr.space":"sp1","herdr.tab":"tb1"}},"seq":17467,"terminal":"t7","type":"labels"}}"#
    _ = events.push(Data((line + "\n").utf8))
    #expect(events.byAddress["t7"]?.isLive == true)
    #expect(events.byAddress["t7"]?.label("herdr-mac.probe") == "1")
}

@Test func aTabStartedHereShowsBeforeHerdrWritesIt() {
    let doc = [Space(id: "sp1", name: "", folder: "/r", machine: nil, tabs: [SpaceTab(id: "tb1", name: "", index: 0, terminals: ["t1"])])]
    let mine = PendingTab(space: "sp1", folder: "/r", tab: SpaceTab(id: "tbNew", name: "", index: 0, terminals: ["t9"]))
    let fresh = PendingTab(space: "spNew", folder: "/s", tab: SpaceTab(id: "tbX", name: "", index: 0, terminals: ["t8"]))
    let merged = HerdrDocument.merge(doc, pending: [mine, fresh])
    #expect(merged[0].tabs.map(\.terminals) == [["t1"], ["t9"]])
    #expect(merged[0].tabs[1].displayName == "2", "numbered after the space's tabs")
    #expect(merged.map(\.id) == ["sp1", "spNew"], "a new space goes last")
    // Once Herdr's document has the tab, the pending one adds nothing.
    let written = [Space(id: "sp1", name: "", folder: "/r", machine: nil, tabs: doc[0].tabs + [SpaceTab(id: "tbNew", name: "", index: 1, terminals: ["t9"])])]
    #expect(HerdrDocument.merge(written, pending: [mine]) == written)
}

@Test func aProvisionalTerminalGivesWayToTheRealOne() {
    var events = TerminalEvents()
    events.reset(snapshot: ["seq": 1, "terminals": []])
    events.provisional(["address": "t9", "state": "live", "cwd": "/r"])
    #expect(events.byAddress["t9"]?.isLive == true)
    let created: JSON = ["method": "event", "params": ["seq": 2, "type": "created", "terminal": "t9",
                                                        "data": ["address": "t9", "state": "live", "cwd": "/r", "title": "real"]]]
    _ = events.push(created.data() + Data("\n".utf8))
    #expect(events.byAddress["t9"]?.title == "real")
    // A created event that came first is never overwritten by the provisional record.
    events.provisional(["address": "t9", "state": "live"])
    #expect(events.byAddress["t9"]?.title == "real")
}

@Test func onlyShellsAtTheirPromptAreSafeToClose() {
    let t = { (raw: JSON) in CoreTerminal(raw) }
    #expect(t(["address": "t1", "foreground": ["name": "zsh"]]).isShell)
    #expect(t(["address": "t1", "foreground": ["name": "-fish"]]).isShell)
    #expect(t(["address": "t1", "argv": ["/opt/homebrew/bin/fish", "-l"]]).isShell)
    #expect(!t(["address": "t1", "foreground": ["name": "vim"]]).isShell)
    #expect(!t(["address": "t1", "foreground": ["name": "zsh"], "status": ["app": "claude-code", "state": "idle"]]).isShell,
            "an agent is never just a shell")
}

@Test func doneIsOnlyDoneUntilSomeoneLooked() {
    let t = { (state: String, turn: Int, seen: String?) -> CoreTerminal in
        var labels: [String: JSON] = [:]
        if let seen { labels["herdr.seen"] = .string(seen) }
        return CoreTerminal(["address": "t1", "status": ["app": "claude-code", "state": .string(state)],
                             "turn": .number(Double(turn)), "labels": .object(labels)])
    }
    #expect(t("done", 47, "47").shownState == .idle, "seen: idle again, as in Herdr")
    #expect(t("done", 48, "47").shownState == .done, "a newer turn finished unseen")
    #expect(t("done", 48, nil).shownState == .done)
    #expect(t("done", 48, "47").needsSeen && !t("done", 47, "47").needsSeen)
    #expect(t("working", 48, "47").shownState == .working)
    #expect(t("blocked", 48, "48").shownState == .blocked, "blocked stays until answered")
}

@Test func aResizeIsKeptButNotAnnounced() {
    var events = TerminalEvents()
    events.reset(snapshot: ["seq": 1, "terminals": [["address": "t1", "state": "live", "cols": 80, "rows": 24]]])
    let line: JSON = ["method": "event", "params": ["seq": 2, "type": "size", "terminal": "t1", "data": ["cols": 120, "rows": 40]]]
    #expect(!events.push(line.data() + Data("\n".utf8)).terminals, "a window being resized must not re-render everything")
    #expect(events.byAddress["t1"]?.raw["cols"].int == 120)
}

@Test func parsingKeepsBoolsNumbersAndNesting() throws {
    let j = try JSON.parse(Data(#"{"a": true, "b": 1, "c": 1.5, "d": [false, null, "x"], "e": {"f": 0}}"#.utf8))
    #expect(j["a"] == .bool(true) && j["b"] == .number(1) && j["c"] == .number(1.5))
    #expect(j["d"] == .array([.bool(false), .null, .string("x")]) && j["e"]["f"] == .number(0))
}

@Test func labelledTerminalsKeepTheirSpaceWithoutHerdr() throws {
    func t(_ a: String, _ space: String?, _ tab: String?, _ ms: Double, live: Bool = true) throws -> CoreTerminal {
        var labels: JSON = [:]
        if let space { labels["herdr.space"] = .string(space) }
        if let tab { labels["herdr.tab"] = .string(tab) }
        return CoreTerminal(["address": .string(a), "state": .string(live ? "live" : "finished"), "cwd": "/r",
                             "created_ms": .number(ms), "labels": labels])
    }
    let terminals = [try t("t3", "sp1", "tbB", 3), try t("t1", "sp1", "tbA", 1), try t("t2", "sp1", "tbA", 2),
                     try t("t4", nil, nil, 4), try t("t5", "sp2", "tbC", 5, live: false), try t("t6", "sp1", "tbZ", 6)]
    let tabs = HerdrDocument.labelledTabs(terminals, placed: ["t6"])
    #expect(tabs.map(\.tab.id) == ["tbA", "tbB"], "oldest first; unlabelled, ended and placed terminals left out")
    #expect(tabs[0].tab.terminals == ["t1", "t2"])
    let spaces = HerdrDocument.merge([], pending: tabs)
    #expect(spaces.map(\.id) == ["sp1"] && spaces[0].tabs.count == 2)
    let remote = HerdrDocument.labelledTabs([try t("air/t1", "sp9", "tb9", 7)], placed: [])
    #expect(remote.isEmpty, "another machine's terminal names that machine's spaces, not this Mac's")
}

@Test func anotherMachinesDocumentKeepsItsIdsApart() throws {
    let doc = try JSON.parse(Data(#"""
        {"spaces": [{"id": "sp1", "name": "", "folder": "/Users/b/x", "tabs": [{"id": "tb1", "name": "",
          "root": {"type": "row", "children": [{"type": "block", "content": {"terminal": "t1"}},
                                                 {"type": "block", "title": "logs", "content": {"terminal": "t2"}}]}}]}]}
        """#.utf8))
    let here = HerdrDocument.spaces(from: doc)
    #expect(here[0].id == "sp1" && here[0].machine == nil && here[0].tabs[0].terminals == ["t1", "t2"])
    let there = HerdrDocument.spaces(from: doc, machine: "air")
    #expect(there[0].id == "air/sp1" && there[0].machine == "air" && there[0].folder == "/Users/b/x")
    #expect(there[0].tabs[0].id == "air/tb1" && there[0].tabs[0].terminals == ["air/t1", "air/t2"])
    #expect(there[0].tabs[0].paneNames == ["air/t2": "logs"])
    #expect(HerdrDocument.split("air/tb1") == ("air", "tb1") && HerdrDocument.split("t7") == (nil, "t7"))
}

@Test func machinesThatStayByName() throws {
    let list = Machine.list(from: try JSON.parse(Data(#"""
        {"machines": [{"name": "vps", "state": "needs_login"}, {"name": "sandbox", "state": "connected", "temporary": true},
                      {"name": "air", "state": "connected"}]}
        """#.utf8)))
    #expect(list.map(\.name) == ["air", "vps"], "sorted, short-lived ones left out")
    #expect(list[0].connected && !list[1].connected)
}

@Test func attentionFollowsHerdrsRule() {
    #expect(Attention.of(prev: "working", new: "blocked", looking: true) == .blocked, "needing you alerts even while looking")
    #expect(Attention.of(prev: "blocked", new: "error", looking: false) == nil, "still needing you: once is enough")
    #expect(Attention.of(prev: "working", new: "done", looking: false) == .done)
    #expect(Attention.of(prev: "working", new: "done", looking: true) == nil, "finished in front of you: no alert")
    #expect(Attention.of(prev: "blocked", new: "idle", looking: false) == .done)
    #expect(Attention.of(prev: "idle", new: "done", looking: false) == nil, "not busy before")
    #expect(Attention.of(prev: "working", new: nil, looking: false) == nil, "stopped reporting")
}

@Test func movingATabChangesOnlyWhereItIs() throws {
    let doc = try JSON.parse(Data("""
    {"spaces": [
      {"id": "sp1", "name": "", "folder": "/a", "tabs": [
        {"id": "tb1", "name": "", "root": {"id": "tb1", "type": "row", "children": [{"id": "p1", "type": "block", "content": {"terminal": "t1"}}]}},
        {"id": "tb2", "name": "x", "root": {"id": "tb2", "type": "row", "children": []}}]},
      {"id": "sp2", "name": "b", "folder": "/b", "tabs": [
        {"id": "tb3", "name": "", "root": {"id": "tb3", "type": "row", "children": []}}]}]}
    """.utf8))
    let toFront = try #require(HerdrDocument.moving(tab: "tb1", to: "sp2", at: 0, in: doc))
    #expect(HerdrDocument.spaces(from: toFront).map { $0.tabs.map(\.id) } == [["tb2"], ["tb1", "tb3"]])
    #expect(toFront["spaces"].array?[1]["tabs"].array?[0] == doc["spaces"].array?[0]["tabs"].array?[0], "the tab moves whole")
    let reordered = try #require(HerdrDocument.moving(tab: "tb1", to: "sp1", at: nil, in: doc))
    #expect(HerdrDocument.spaces(from: reordered).map { $0.tabs.map(\.id) } == [["tb2", "tb1"], ["tb3"]])
    let emptied = try #require(HerdrDocument.moving(tab: "tb3", to: "sp1", at: 1, in: doc))
    #expect(HerdrDocument.spaces(from: emptied).map { $0.tabs.map(\.id) } == [["tb1", "tb3", "tb2"]], "a space without tabs closes")
    #expect(HerdrDocument.moving(tab: "tb9", to: "sp1", at: nil, in: doc) == nil)
    #expect(HerdrDocument.moving(tab: "tb1", to: "sp9", at: nil, in: doc) == nil)
}

@Test func adoptingAndClosingFollowHerdr() throws {
    let doc = try JSON.parse(Data("""
    {"spaces": [
      {"id": "sp1", "name": "", "folder": "/a", "extra": 1, "tabs": [
        {"id": "tb1", "name": "", "root": {"id": "tb1", "type": "row", "children": [{"id": "p1", "type": "block", "content": {"terminal": "t1"}}]}},
        {"id": "tb2", "name": "", "root": {"id": "tb2", "type": "row", "children": [
          {"id": "p2", "type": "block", "size": {"weight": 0.5}, "content": {"terminal": "t2"}},
          {"id": "c1", "type": "column", "size": {"weight": 0.5}, "children": [
            {"id": "p3", "type": "block", "content": {"terminal": "t3"}}, {"id": "p4", "type": "block", "content": {"terminal": "t4"}}]}]}}]}]}
    """.utf8))
    // Adopted: beside its tab's last pane, as a new tab, or as a new space.
    let beside = try #require(HerdrDocument.adding(terminal: "t9", tab: "tb1", space: "sp1", folder: "/x", in: doc))
    #expect(HerdrDocument.spaces(from: beside)[0].tabs[0].terminals == ["t1", "t9"])
    #expect(beside["spaces"].array?[0]["tabs"].array?[0]["root"]["children"].array?[1]["size"]["weight"] == .number(0.5))
    let newTab = try #require(HerdrDocument.adding(terminal: "t9", tab: "tbN", space: "sp1", folder: "/x", in: doc))
    #expect(HerdrDocument.spaces(from: newTab)[0].tabs.map(\.id) == ["tb1", "tb2", "tbN"])
    let newSpace = try #require(HerdrDocument.adding(terminal: "t9", tab: "tbN", space: "spN", folder: "/x", in: doc))
    #expect(HerdrDocument.spaces(from: newSpace).map(\.id) == ["sp1", "spN"] && newSpace["spaces"].array?[1]["folder"] == "/x")
    #expect(HerdrDocument.adding(terminal: "t3", tab: "tb1", space: "sp1", folder: "/x", in: doc) == nil, "already shown")
    // Ended: the column left with one pane gives way to it; its share goes to the neighbor before it.
    let one = try #require(HerdrDocument.removing(terminals: ["t3"], in: doc))
    let children = one["spaces"].array?[0]["tabs"].array?[1]["root"]["children"].array ?? []
    #expect(children.map { $0["id"] } == ["p2", "p4"] && children[1]["size"]["weight"] == .number(0.5))
    #expect(one["spaces"].array?[0]["extra"] == .number(1), "fields herdr-mac doesn't know are kept")
    let tabGone = try #require(HerdrDocument.removing(terminals: ["t1"], in: doc))
    #expect(HerdrDocument.spaces(from: tabGone)[0].tabs.map(\.id) == ["tb2"])
    let spaceGone = try #require(HerdrDocument.removing(terminals: ["t1", "t2", "t3", "t4"], in: doc))
    #expect(HerdrDocument.spaces(from: spaceGone).isEmpty)
    #expect(HerdrDocument.removing(terminals: ["t8"], in: doc) == nil)
    #expect(HerdrDocument.spaces(from: try #require(HerdrDocument.removing(tab: "tb1", in: doc)))[0].tabs.map(\.id) == ["tb2"])
}

@Test func aDropBetweenRowsLandsBetweenTabs() {
    let rows = ["a", "b", "b", "c"] // tab b is split: two rows
    #expect(HerdrDocument.tabIndex(dropping: "x", atRow: 0, rows: rows) == 0)
    #expect(HerdrDocument.tabIndex(dropping: "x", atRow: 2, rows: rows) == 2, "inside a split tab: after it")
    #expect(HerdrDocument.tabIndex(dropping: "x", atRow: 4, rows: rows) == 3)
    #expect(HerdrDocument.tabIndex(dropping: "a", atRow: 3, rows: rows) == 1, "its own rows don't count")
    #expect(HerdrDocument.tabIndex(dropping: "c", atRow: 1, rows: rows) == 1)
}

@Test func closedSpacesGoToOpenRecent() {
    let a = RecentSpace(name: "", folder: "/r/app"), b = RecentSpace(name: "Work", folder: "/r/w")
    #expect(RecentSpace.recording([a], in: [b, a]) == [a, b], "newest first, each once")
    #expect(RecentSpace.recording([a], in: (0..<12).map { RecentSpace(name: "", folder: "/f\($0)") }).count == 10)
    #expect(a.title == "app" && b.title == "Work" && RecentSpace(name: "", folder: NSHomeDirectory()).title == "~")
}

@Test func keysFollowKeysJsonThenHerdrMacsDefaults() throws {
    let keys = HerdrKeys(try JSON.parse(Data("""
    {"global": {"cmd-w": "mod.open:safe-close", "cmd-t": "terminal", "ctrl-shift-]": "tab.next", "cmd-}": "space.next",
                "cmd-k": {"command": "tab.select", "args": {"index": 4}}},
     "terminal": {"ctrl-shift-]": "send:x"}}
    """.utf8)))
    let map = KeyMap(keys)
    #expect(map.action(for: KeyCombo([.command], "w")) == .command("tab.close", nil), "a Herdr mod it can't run: herdr-mac's own")
    #expect(map.action(for: KeyCombo([.command], "t")) == .terminal, "keys.json gives ⌘T to the program")
    #expect(map.action(for: KeyCombo([.control, .shift], "]")) == .send("x"), "terminal wins over global")
    #expect(map.action(for: KeyCombo([.command, .shift], "]")) == .command("space.next", nil), "cmd-} is cmd-shift-]")
    #expect(map.action(for: KeyCombo([.command], "enter")) == .command("fullscreen.toggle", nil), "a default keys.json doesn't name")
    #expect(map.action(for: KeyCombo([.command], "k"))?.navigation == .tabSelect(4))
    #expect(map.action(for: KeyCombo([.command], "x")) == nil)
    #expect(map.combo(for: .command("tab.new", nil)) == nil, "⌘T is the program's now: no key opens a tab")
    #expect(map.combo(for: .command("space.next", nil))?.description == "cmd-shift-]")
    #expect(KeyCombo("cmd--") == KeyCombo([.command], "-") && KeyCombo("cmd-+") == KeyCombo([.command, .shift], "="))
    #expect(KeyCombo("fn-f")?.modifiers == [.function] && KeyCombo("cmd-return")?.key == "enter")
}

@Test func renamingAndANewSpaceFollowHerdr() throws {
    let doc = try JSON.parse(Data("""
    {"spaces": [
      {"id": "sp1", "name": "", "folder": "/a", "tabs": [
        {"id": "tb1", "name": "", "root": {"id": "tb1", "type": "row", "children": [{"id": "p1", "type": "block", "content": {"terminal": "t1"}}]}},
        {"id": "tb2", "name": "", "root": {"id": "tb2", "type": "row", "children": [{"id": "p2", "type": "block", "content": {"terminal": "t2"}}]}}]}]}
    """.utf8))
    let named = try #require(HerdrDocument.renaming("sp1", to: "  Work ", in: doc))
    #expect(HerdrDocument.spaces(from: named)[0].name == "Work", "trimmed")
    let tab = try #require(HerdrDocument.renaming("tb2", to: "fix login", in: doc))
    #expect(HerdrDocument.spaces(from: tab)[0].tabs[1].displayName == "fix login")
    #expect(HerdrDocument.spaces(from: try #require(HerdrDocument.renaming("tb2", to: "", in: tab)))[0].tabs[1].displayName == "2")
    let pane = try #require(HerdrDocument.renaming(pane: "t2", to: "api", in: doc))
    #expect(HerdrDocument.spaces(from: pane)[0].tabs[1].paneNames == ["t2": "api"])
    let unnamed = try #require(HerdrDocument.renaming(pane: "t2", to: " ", in: pane))
    #expect(unnamed["spaces"].array?[0]["tabs"].array?[1]["root"]["children"].array?[0]["title"] == .null, "no title left")
    #expect(HerdrDocument.renaming("sp9", to: "x", in: doc) == nil)
    let own = try #require(HerdrDocument.moving(tab: "tb2", toNewSpace: "spN", folder: "/b", in: doc))
    #expect(HerdrDocument.spaces(from: own).map { "\($0.id):\($0.tabs.map(\.id))" } == ["sp1:[\"tb1\"]", "spN:[\"tb2\"]"])
    let last = try #require(HerdrDocument.moving(tab: "tb1", toNewSpace: "spM", folder: "/c", in: own))
    #expect(HerdrDocument.spaces(from: last).map(\.id) == ["spN", "spM"], "its emptied space closes")
}

@Test func closingASpaceDropsItWhole() throws {
    let doc = try JSON.parse(Data(#"{"spaces": [{"id": "sp1", "name": "", "folder": "/a", "tabs": []}, {"id": "sp2", "name": "", "folder": "/b", "tabs": []}]}"#.utf8))
    #expect(HerdrDocument.spaces(from: try #require(HerdrDocument.removing(space: "sp1", in: doc))).map(\.id) == ["sp2"])
    #expect(HerdrDocument.removing(space: "sp9", in: doc) == nil)
}

@Test func aWaitingAgentsQuestionFromItsScreen() {
    let claude = """
    ⏺ I can fix it two ways.
    ╭──────────────────────────────────────╮
    │ Do you want to make this edit to Model.swift? │
    │ ❯ 1. Yes                               │
    │   2. Yes, allow all edits this session │
    │   3. No, and tell Claude what to do    │
    │   4. Type something.                   │
    ╰──────────────────────────────────────╯
     Enter to select · ↑/↓ to navigate · Esc to cancel
    ~/Developer/app  opus · 12% context
    """
    #expect(ScreenQuestion.from(claude) == "Do you want to make this edit to Model.swift?\n1. Yes\n2. Yes, allow all edits this session\n3. No, and tell Claude what to do")
    let plain = "building...\ndone\nShall I push it?\n> "
    #expect(ScreenQuestion.from(plain) == "Shall I push it?")
    #expect(ScreenQuestion.from("a\nb\nc\nd\ne\nf").split(separator: "\n").count == 4, "no question: the last lines")
}

@Test func linksFromTerminalOutputOpenOnlyWhatsSafe() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("links-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("Tool.app"), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: dir.appendingPathComponent("notes.txt"))
    defer { try? FileManager.default.removeItem(at: dir) }
    func decision(_ s: String) -> String {
        switch UntrustedURL(s).decision { case .allow: "allow"; case .confirm: "confirm"; case .deny(let r): "deny \(r)" }
    }
    #expect(decision("https://herdr.dev/docs") == "allow")
    #expect(decision("mailto:a@b.c") == "allow")
    #expect(decision("vscode://file/x") == "confirm", "another app's scheme: ask first")
    #expect(decision(dir.appendingPathComponent("notes.txt").absoluteString) == "allow")
    #expect(decision(dir.appendingPathComponent("Tool.app").absoluteString) == "deny unsafeFile", "an app runs code")
    #expect(decision(dir.appendingPathComponent("gone.txt").absoluteString) == "deny inaccessibleFile")
    #expect(decision("https://example.com/\u{202E}gpj.exe") == "deny unsafeCharacters")
    #expect(decision("Sources/x.swift") == "deny malformedURL", "a bare path isn't a URL")
    // Paths as a terminal shows them.
    #expect(UntrustedURL.fileURL("notes.txt:42:7", cwd: dir.path).path == dir.appendingPathComponent("notes.txt").path)
    #expect(UntrustedURL.fileURL("../a/./b", cwd: "/r/s").path == "/r/a/b")
    #expect(UntrustedURL.fileURL("~/x", cwd: "/r").path == NSHomeDirectory() + "/x")
}

@Test func agentsAreHerdrsWithProgramsJsonOverThem() throws {
    let programs = try JSON.parse(Data(#"{"programs": {"claude": {"run": ["my-claude"]}, "codex": {"name": "Codex (work)"}, "mytool": {"name": "My Tool", "run": ["mytool", "--fast"]}, "lazygit": {"name": "Git"}}}"#.utf8))
    let agents = KnownAgents.all(programs: programs)
    #expect(agents.first == KnownAgent(id: "claude", name: "Claude Code", run: ["my-claude"]))
    #expect(agents.first { $0.id == "codex" } == KnownAgent(id: "codex", name: "Codex (work)", run: ["codex", "--no-daemon"]))
    #expect(agents.last == KnownAgent(id: "mytool", name: "My Tool", run: ["mytool", "--fast"]))
    #expect(!agents.contains { $0.id == "lazygit" }, "no run: not an agent")
}

@Test func anAgentRunsInTheShellThatStaysWhenItFails() {
    let agent = KnownAgent(id: "codex", name: "Codex", run: ["codex", "--no-daemon"])
    #expect(KnownAgents.argv(agent, shell: "/opt/homebrew/bin/fish")
        == ["/opt/homebrew/bin/fish", "-l", "-i", "-c", "'codex' '--no-daemon' || exec '/opt/homebrew/bin/fish' -l -i"])
    // A shell whose flags and `||` we don't know: started from sh, ending in it.
    #expect(KnownAgents.argv(agent, shell: "/opt/homebrew/bin/nu")
        == ["/bin/sh", "-l", "-i", "-c", "'codex' '--no-daemon' || exec '/opt/homebrew/bin/nu'"])
    #expect(KnownAgents.check([agent]) == "command -v 'codex' >/dev/null 2>&1 && echo 'herdr-agent:codex'")
    #expect(KnownAgents.found(in: "path: /usr/bin\n\u{1b}]1337;CurrentDir=/x\u{07}herdr-agent:codex\nherdr-agent:claude") == ["codex", "claude"])
}

@Test func installedAsksTheShell() async {
    let agents = [KnownAgent(id: "sh", name: "Sh", run: ["sh"]), KnownAgent(id: "nope", name: "Nope", run: ["no-such-program-herdr"])]
    #expect(await KnownAgents.installed(agents, shell: "/bin/zsh").map(\.id) == ["sh"])
}

@Test func theAgentInATerminalIsKnownByItsReport() {
    let agents = [KnownAgent(id: "claude", name: "Claude Code", run: ["claude"]), KnownAgent(id: "codex", name: "Codex", run: ["codex"])]
    func terminal(_ app: String?) -> CoreTerminal {
        CoreTerminal(["address": "t1", "state": "live", "status": app.map { .object(["app": .string($0), "state": "idle"]) } ?? .null])
    }
    #expect(KnownAgents.running(in: terminal("claude-code"), among: agents)?.id == "claude")
    #expect(KnownAgents.running(in: terminal("codex"), among: agents)?.id == "codex")
    #expect(KnownAgents.running(in: terminal("pi"), among: agents) == nil)
    #expect(KnownAgents.running(in: terminal(nil), among: agents) == nil)
}

@Test func sshConfigHostsWithIncludes() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: "\(home)/.ssh/config.d", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: home) }
    try """
        # mine
        Host vps box   # two names
            HostName 10.0.0.7
        Host *.internal !bastion jump
        Include config.d/*
        Host=mini
        Host *
            ServerAliveInterval 30
        """.write(toFile: "\(home)/.ssh/config", atomically: true, encoding: .utf8)
    try "Host air\nHost vps\n".write(toFile: "\(home)/.ssh/config.d/home", atomically: true, encoding: .utf8)
    #expect(SSHConfig.hosts(home: home) == ["vps", "box", "jump", "air", "mini"], "patterns out, includes in place, each once")
}

@Test func tabsStartedOnAnotherMachineJoinItsSpaces() {
    let air = Space(id: "air/sp1", name: "", folder: "/Users/b", machine: "air", tabs: [SpaceTab(id: "air/tb1", name: "", index: 0, terminals: ["air/t1"])])
    let merged = HerdrDocument.merge([air], pending: [
        PendingTab(space: "air/sp1", folder: nil, tab: SpaceTab(id: "air/tb2", name: "", index: 0, terminals: ["air/t2"])),
        PendingTab(space: "air/sp9", folder: nil, tab: SpaceTab(id: "air/tb9", name: "", index: 0, terminals: ["air/t9"])),
    ])
    #expect(merged.map(\.id) == ["air/sp1", "air/sp9"])
    #expect(merged[0].tabs.map(\.id) == ["air/tb1", "air/tb2"] && merged[0].tabs[1].index == 1)
    #expect(merged[1].machine == "air", "a new space started there is that machine's")
}

@Test func anAgentOnAnotherMachineRunsInItsOwnShell() async throws {
    // As that machine's core runs a line: `sh -c`, the account's shell from $SHELL.
    let out = try await Subprocess.run("/bin/sh", ["-c", KnownAgents.line(running: ["printf", "%s|", "it's", "here"])],
                                       environment: ["SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin"], timeout: 10)
    #expect(out.code == 0 && out.text.hasSuffix("it's|here|"))
}

@Test func sessionLinksNameATerminalHereOrOnAnotherMachine() {
    for address in ["t7", "rohan/t7"] {
        let url = SessionLink.url(scheme: "herdr-mac", terminal: address)!
        #expect(url.absoluteString == "herdr-mac://terminal/\(address)")
        #expect(SessionLink.terminal(in: url, scheme: "herdr-mac") == address)
    }
    #expect(SessionLink.terminal(in: URL(string: "herdr-mac://space/sp1")!, scheme: "herdr-mac") == nil)
    #expect(SessionLink.terminal(in: URL(string: "herdr-mac-debug://terminal/t7")!, scheme: "herdr-mac") == nil)
    #expect(SessionLink.terminal(in: URL(string: "herdr-mac://terminal/")!, scheme: "herdr-mac") == nil)
}

@Test func aSpaceKeepsItsWindowInTheDocument() throws {
    let doc = try JSON.parse(Data("""
    {"spaces": [
      {"id": "sp1", "name": "", "folder": "/a", "color": "teal", "tabs": [
        {"id": "tb1", "name": "", "root": {"id": "tb1", "type": "row", "children": [{"id": "p1", "type": "block", "content": {"terminal": "t1"}}]}},
        {"id": "tb2", "name": "", "root": {"id": "tb2", "type": "row", "children": []}}]},
      {"id": "sp2", "name": "", "folder": "/b", "window": "w1", "tabs": []}]}
    """.utf8))
    #expect(HerdrDocument.spaces(from: doc).map(\.window) == [nil, "w1"])

    let placed = try #require(HerdrDocument.placing(spaces: ["sp1"], in: "w2", in: doc))
    #expect(HerdrDocument.spaces(from: placed).map(\.window) == ["w2", "w1"])
    #expect(placed["spaces"].array?[0]["color"] == "teal", "what herdr-app keeps stays")
    #expect(HerdrDocument.placing(spaces: ["sp1"], in: "w2", in: placed) == nil, "already there")
    let back = try #require(HerdrDocument.placing(spaces: ["sp2"], in: nil, in: doc))
    #expect(back["spaces"].array?[1]["window"] == .null && HerdrDocument.spaces(from: back).map(\.window) == [nil, nil])
    if case .object(let fields) = back["spaces"].array?[1] { #expect(fields["window"] == nil, "no field, as Herdr writes a space") }

    let torn = try #require(HerdrDocument.moving(tab: "tb2", toNewSpace: "sp3", folder: "/c", window: "w3", in: doc))
    #expect(HerdrDocument.spaces(from: torn).map(\.window) == [nil, "w1", "w3"])
    let started = try #require(HerdrDocument.adding(terminal: "t9", tab: "tb9", space: "sp9", folder: "/d", window: "w4", in: doc))
    #expect(HerdrDocument.spaces(from: started).last?.window == "w4")
    let pending = HerdrDocument.merge([], pending: [PendingTab(space: "sp9", folder: nil, tab: SpaceTab(id: "tb9", name: "", index: 0, terminals: ["t9"]), window: "w4")])
    #expect(pending.first?.window == "w4", "shown in its window before Herdr writes it")
}
