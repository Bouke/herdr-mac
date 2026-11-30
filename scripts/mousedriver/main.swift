// Drives the real mouse for UI tests a person can't script: drags in the sidebar, clicks.
// It moves the person's pointer, so it runs only when they've said to (and puts the pointer
// back after). Needs Accessibility permission once (System Settings → Privacy & Security →
// Accessibility). Build: scripts/mousedriver.sh. Run: open -W -g <app> --args <script> <log>.
//
// Script lines, screen points with a top-left origin (as the harness's `rows` prints them):
//   move x y | down | up | click x y | drag x y [ms] | wait ms
import AppKit
import ApplicationServices

let args = CommandLine.arguments
let logURL = URL(fileURLWithPath: args.count > 2 ? args[2] : NSTemporaryDirectory() + "mousedriver.log")
var lines: [String] = []
func log(_ s: String) { lines.append(s); try? lines.joined(separator: "\n").write(to: logURL, atomically: true, encoding: .utf8) }

guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary) else {
    log("not trusted: allow MouseDriver in System Settings → Privacy & Security → Accessibility, then run again")
    exit(2)
}
guard args.count > 1, let script = try? String(contentsOfFile: args[1], encoding: .utf8) else { log("no script"); exit(1) }

let source = CGEventSource(stateID: .hidSystemState)
let start = CGEvent(source: nil)?.location ?? .zero
var at = start, pressed = false

func post(_ type: CGEventType, _ p: CGPoint) {
    guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left) else { return }
    // A press is a single click, as a hand's is: AppKit starts drags only from a real click.
    if type != .mouseMoved { e.setIntegerValueField(.mouseEventClickState, value: 1) }
    e.post(tap: .cghidEventTap)
}
func pause(_ ms: Double) { Thread.sleep(forTimeInterval: ms / 1000) }

for raw in script.split(separator: "\n") {
    let w = raw.split(separator: " ").map(String.init)
    guard let cmd = w.first, !cmd.hasPrefix("#") else { continue }
    let n = w.dropFirst().compactMap(Double.init)
    switch cmd {
    case "move" where n.count >= 2: at = CGPoint(x: n[0], y: n[1]); post(pressed ? .leftMouseDragged : .mouseMoved, at); pause(50)
    case "down": post(.leftMouseDown, at); pressed = true; pause(80)
    case "up": post(.leftMouseUp, at); pressed = false; pause(80)
    case "click" where n.count >= 2:
        at = CGPoint(x: n[0], y: n[1]); post(.mouseMoved, at); pause(50)
        post(.leftMouseDown, at); pause(60); post(.leftMouseUp, at); pause(100)
    case "drag" where n.count >= 2:
        // In small steps over `ms`, as a hand moves: AppKit needs a few moves to start a drag.
        let to = CGPoint(x: n[0], y: n[1]), ms = n.count > 2 ? n[2] : 600, steps = max(10, Int(ms / 16))
        let from = at
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            at = CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t)
            post(pressed ? .leftMouseDragged : .mouseMoved, at)
            pause(ms / Double(steps))
        }
    case "wait" where n.count >= 1: pause(n[0])
    default: log("bad line: \(raw)"); continue
    }
    log("ok: \(raw)")
}
if pressed { post(.leftMouseUp, at) }
post(.mouseMoved, start)
log("done")
