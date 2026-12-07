# herdr-mac: a native macOS frontend for herdr-core

Status: prototype.

## Why

Herdr's window is drawn by GPUI. GPUI has no backdrop blur, no system materials and no
Liquid Glass, so Herdr can only imitate a macOS look. herdr-core (`hc`) owns every terminal
and agent and exposes them over a documented JSON-RPC API, so a second, native client can
show the same world. This repo is that client: SwiftUI for the chrome, libghostty for the
terminals. It runs beside herdr-app: same terminals, same spaces and tabs.

## Architecture

```
┌──────────────────── HerdrMac.app (SwiftUI) ─────────────────────┐
│  NavigationSplitView: glass sidebar · terminal · mod inspector   │
│     │                              │                             │
│  HerdrStore (@Observable)        TerminalView → GhosttySurfaceView│
│     │ spaces/tabs/terminals        │ pty: herdr-mac-attach <t>   │
│  HcClient (framed JSON-RPC)        │                             │
└─────┼──────────────────────────────┼─────────────────────────────┘
      │ hc connect                    │ hc connect (its own)
      └───────────► herdr-core ◄──────┘
```

### HerdrCore (library)

A Swift port of herdr-app's `src/hc.rs` (Apache-2.0):

- `HcClient` spawns `hc connect`, sends `hello {framed: true}` as one JSON line, then speaks
  frames: `u32 channel LE | u8 kind | u32 len LE | payload`. Channel 0 carries JSON-RPC.
  Kinds: DATA 0, CREDIT 1, CLOSE 2, RESIZE 3, FOCUS 4, FACTS 5, AUTOMATIC_INPUT 6.
- `HerdrStore` subscribes to events (a channel with credit, topped up per received byte),
  applies them as herdr-app does (`TerminalEvents`), and reads the `herdr-app` core document
  for Space → Tab → terminals. It writes that document too, as herdr-app does (`doc.get`,
  change, `doc.set` with the version read; a `conflict` means someone else wrote: read and
  change again), so nothing needs herdr-app running: new tabs and spaces, closing a tab,
  moving one, and reconciling with the core (panes whose program exited or was killed close,
  and their tab and space when emptied; live terminals labelled with a Herdr space no tab
  shows are adopted there). A running herdr-app takes the newer document. A terminal carrying Herdr's `herdr.space`/`herdr.tab` labels
  that no tab of the document holds shows in that tab anyway, as Herdr shows it, so tabs keep
  their space while herdr-app isn't running to adopt them. A `size` event is kept but not
  announced (it fires on every step of a window resize). Tabs started here show at once, before Herdr writes them into
  its document (`PendingTab`), and are selected as herdr-core's event for them comes in; their
  writes go one after the other, so tabs keep the order they were started in.
- `Navigator`: tab/space/agent next, previous and N, as Herdr numbers them; next and previous
  tab and agent follow the sidebar across spaces, passing over folded ones. `NavMemory`
  remembers the terminal per tab and space and the order they were shown in (⌘W and a
  terminal ending go back to the previous one).
- `HerdrSettings` / `HerdrKeys`: the person's herdr-app `settings.json` and `keys.json`
  translated to Ghostty config (fonts, weights, ligatures, cell size, theme per appearance
  with Herdr's palettes; `send:` key bindings).
- `ModSource` (ES module rewriting for mods) and `UpdateFeed` (releases in a synced folder).

### Terminals: libghostty and the attach relay

- `GhosttyKit.xcframework` is built from Ghostty's latest release (v1.4.0, Zig 0.17; Zig 0.15
  can't link against the macOS 27 SDK) with `scripts/ghosttykit.sh`.
- `GhosttyRuntime` owns the one `ghostty_app_t` (wakeups, clipboard, actions) and its config:
  our defaults, then the person's Ghostty config, then their Herdr settings; reloaded live.
- `GhosttySurfaceView` (NSView + NSTextInputClient) is a reduced port of Ghostty's own
  `SurfaceView_AppKit.swift` (MIT): keyboard with IME, mouse, scroll, focus, size. While a
  program captures the mouse, ⌘ is passed as ⌘⇧ so ⌘-click still opens links.
- libghostty draws on its own thread but puts each new frame on screen from the main thread
  (the layer's IOSurface). A main thread a few frames late let it draw on into the surface
  still shown, which tore the picture; so nothing animates through SwiftUI for long (the
  working agent's spinner is an `NSProgressIndicator`, which animates on its own thread),
  and a change in one terminal redraws only what shows it: views read a `TerminalModel` per
  terminal (each fact observed on its own) and `liveAddresses`, not the store's
  `terminals`; the window's toolbar and its title are modifiers of their own (`WindowToolbar`,
  `WindowTitle`), so neither makes the window again: read in `ContentView`, each change of the
  shown terminal's title held the main thread 16-40 ms. libghostty keeps three IOSurfaces
  and draws into the next as soon as the GPU is done with it, not when it's off screen, so a
  main thread one or two frames late is enough. The debug harness's `lagwatch` and
  `lagstart`/`mark`/`lagstop` measure how late the main thread is; `tearprobe` (with
  `scripts/tearpattern.py` in the shown terminal) counts frames drawn into the surface on
  screen, and `stall` makes the main thread late on purpose to check it.
- `Hitches` notes, in every build, each run of the main run loop longer than 10 ms in the
  system log (`log show --predicate 'subsystem == "herdr-mac"'`, or Console): how long, how much of it the main thread ran itself
  (little: it waited for a CPU or slept), what we changed since waking (`Hitches.changed`,
  the cause of a SwiftUI update) and which views were made again (`Hitches.rebuilt`, its
  effect). Two run loop observers and counters, no thread of its own: nothing while idle.
- Links: `TerminalLinks` takes Ghostty's open-URL action. A path is looked up from the
  terminal's folder (herdr-core's cwd); a missing file beeps. Everything goes through
  Ghostty's own untrusted-URL policy (`UntrustedURL`, MIT): web and mail open, other apps'
  schemes ask first, apps, scripts and odd characters are blocked. OSC 8 links are always
  that policy's, whatever their text says.
- Ghostty's embedding API only runs a command in its own pty, so each surface runs
  `herdr-mac-attach <address>`, shipped in the app. It attaches over the framed protocol and
  shares the terminal with other windows: it attaches without taking the size (`resumed`)
  unless it's the one shown, learns keyboard focus from the surface (focus reporting on its
  own pty) and only then sends FOCUS and RESIZE, and sends what the surface writes without
  focus (replies to a program's queries) as AUTOMATIC_INPUT, which never takes the size.
  It tells herdr-core the surface's colors and cell size (`display` on attach, FACTS after a
  light/dark change or a focus), asked from the surface on its own pty, so herdr-core answers
  a program's color queries with them and tells it of light/dark changes (Claude Code's auto
  theme). It has no detach key.
- A surface never falls back to a login shell: one there would run outside herdr-core and
  end with the app. Our config's own `command` (loaded last) is `herdr-mac-attach --lost`,
  which only says the tab couldn't attach; and the app sets no app-wide color scheme, which
  with a conditional Ghostty config (`theme = light:…,dark:…`) made libghostty rebuild a new
  surface's config and drop its command. The harness's `surfaces` checks every view runs a
  relay or `hc attach`; test builds run it in both appearances (`scheme light|dark`).
- As in Herdr, every tab's terminals stay attached (hidden ones don't draw, and AppKit treats
  them as hidden, so drops reach the shown one): switching shows one at once, and a
  program's images survive.

### App

- Sidebar: spaces as sections, each tab's terminals as rows (idle ones lighter), terminals
  no tab holds under "Other terminals"; mods placed in the sidebar sit under the list. A row
  drags its tab (all of a split tab's rows) between rows, within its space or to another, or
  onto a "New Space" zone under the last space (there only while a row is dragged); the
  tab's terminals get the new space's `herdr.space` label too. Spaces fold as Mail's groups
  (kept per space). Renaming happens in place (Herdr's `name` for a space or tab, a pane's
  `title` for a session); a space header has a new-tab button on hover; context menus have
  Move To, Close Tab and Close Space (asks, then Open Recent keeps it). The window opens on
  the terminal shown last, once Herdr's document is read.
- SwiftUI's `List` doesn't offer all of that, so `Sidebar.swift` reaches into the
  `NSTableView` behind it (not documented; a macOS update may break it): it refuses the
  keyboard (no accent flash on click), the header's + shows while the system shows its
  disclosure chevron (that button's `isHidden`, in the row view), a drag from it is noticed
  (by the drag pasteboard) for the drop zone, and the selected row is kept in view when
  the list resizes. An own `NSOutlineView` sidebar, as Mail's and the Finder's, would do
  these with documented API.
- New tab with an agent (`KnownAgents`): Herdr's list of agents with programs.json's over
  it, the ones the login shell finds (asked when the app comes forward). An agent runs in
  that shell (sh for one whose flags and `||` aren't known, as Herdr does): `agent || exec
  shell`, so its tab closes when it ends well and the shell stays when it fails. The toolbar's + opens the list when held, from
  SwiftUI, and when right-clicked, as Safari's Back: `ToolbarMenus` opens the menu SwiftUI
  put on the button's segment (a toolbar has no right-click of its own in SwiftUI). It's filled
  first, as SwiftUI leaves a new one empty after the view changes. AppKit draws Terminal's
  ⇧⌘T there only once SwiftUI has filled the menu bar's File menu (which it does when that
  opens, and undoes when the window's actions change), so `ToolbarMenus` fills it on each
  press of the button. ⌘T (`tab.new`) starts a
  tab like the shown one: the agent that reports itself there (`KnownAgents.running`) in the
  space's folder, else a terminal in the shown one's folder; ⇧⌘T (`terminal.open`) a
  terminal. Also File → New Tab
  With and a space's context menu.
- Keys (`KeyMap`, a per-window key monitor before the terminal and the menus): the
  person's `keys.json` (`global`, then `terminal`, which wins), then herdr-mac's own defaults
  for keys it doesn't name (Herdr's keys, and ⌘↩ full screen as in iTerm), then the key goes
  on to the menus and the terminal. `"terminal"` gives a key to the program, `send:` types
  text (a Ghostty keybinding). A command herdr-mac can't carry out (a Herdr mod, splits)
  falls back to the default for that key, so ⌘W closes a tab where `keys.json` opens a mod
  for it. Keys match by the layout's character for the key, as in Herdr. The File and Go
  menus show the key each command has now. ⌘N and ⌘W being Herdr's (new space, close tab),
  the File menu has its own New Window (⌥⌘N) and Close Window (⇧⌘W) in place of the
  system's, as Safari has.
- File → Open Recent: spaces that closed (their last tab closed or moved away, here or in
  herdr-app), as Herdr keeps them in `recent`; one opens again as a new space in its folder,
  with its name and a fresh shell. herdr-mac's own list (Herdr's is per screen, in its
  `view.json`).
- Windows (`Windows`): each shows its own spaces. A window other than the main one has an
  id, written on the spaces it shows as `"window"` in Herdr's document (herdr-app keeps
  fields it doesn't know on a space and a tab, and ignores this one). The main window shows
  the spaces without one, and those whose window isn't open on this Mac (closed, or made on
  another Mac). Move to New Window on a tab moves it into a new space there (its whole
  space when it's that space's only tab); on a space header, the space. A tab dragged out of
  the sidebar and let go where no window is goes to a new window there (`TabDragWatch`:
  where nothing took the drop); let go over another window, into the space that window
  shows (its sidebar: where it's dropped). A tab a window showed is shown where it went,
  that window brought forward. ⌥⌘N opens a window with a new space and a shell, as Terminal.app's. Closing a
  window moves its spaces to the main one; it closes by itself when its last space leaves,
  as Safari's with its last tab. Which windows are open is this Mac's own, kept for the
  next launch (quitting closes them through SwiftUI; `applicationShouldTerminate` tells
  them apart from a close). Until a placement is written, the store shows the space where
  it's going: another client adopting a new terminal from its labels writes it in no window.
- Each window comes back where it was (its own saved frame: AppKit's restore picks a screen
  by size, the wrong one when two screens are the same size).
- Light/dark follows the system unless herdr-app's `appearance` says otherwise.
- Notifications (`Alerts`): an agent that needs the person, or finishes while they don't look
  at it, posts a macOS notification: the space as title, the session as subtitle, what it
  asks (read from its screen, `ScreenQuestion`) or "Finished". One per agent (its address is
  the identifier), grouped by space (thread), a system sound for "needs you" only (System
  Settings decides), and taken away once it's old news (working again, looked at, marked
  seen in Herdr, ended), so persistent notifications and grouping off stay tidy. Clicked,
  it shows the terminal. Quiet while herdr-app runs, which alerts for the same agents.
  The Dock icon counts the agents waiting (blocked or error) or finished unseen (done),
  until answered or looked at here or in another client, and bounces once when one starts waiting while the app is behind. The
  terminal bell makes no sound (as Ghostty's default): it bounces the Dock icon once, so the
  notification is the only sound and System Settings governs it.
- Updates: `scripts/publish.sh` puts the zip and a `version.json` (build, size, SHA-256,
  notes) in a synced folder named `herdr-mac`; the app finds it under
  `~/Library/CloudStorage/OneDrive-*`, offers newer builds in the toolbar, checks the zip and
  replaces itself.
- Packaging: SwiftPM and `scripts/bundle.sh`; no .xcodeproj. Debug builds include test hooks
  (`DebugHarness`: snapshots, scripted keys, the sidebar's rows on screen and its drop, over
  signals); release builds don't. What only a real mouse does (dragging in the list) goes
  through `scripts/mousedriver.sh`, a small app that moves the pointer from a script; it needs
  Accessibility permission once, and moves the person's pointer, so only when they say so.
- The icon is an Icon Composer file (`Resources/AppIcon.icon`), compiled by `actool`, so
  macOS draws it in Liquid Glass, with its own dark, clear and tinted versions.

## Mods

herdr-mac runs the person's Herdr mods (`~/.config/herdr-app/mods/*/main.js`) unchanged, in
JavaScriptCore, one context per placed copy:

- Each copy runs on a queue of its own (`ModRuntime`): its JavaScript, timers, programs,
  folder watches and `render()`, down to the recorded tree. The main thread only draws that
  tree, so a slow mod never holds up a terminal's frames (see Terminals): the Changes panel
  working through a build used to tear the shown terminal. What mods read (`ModData`) is
  made once per change, off the main thread too (`ModSnapshot`: the store's facts are copied
  on the main thread, the JSON for every terminal is made on a queue), and read from their
  queues without waiting;
  `run` and `log` go to the main thread without waiting; a mod reads back its own
  `setShared` at once. A render that returns the same tree as before costs nothing more.
- A mod in a closed panel keeps running, as Herdr keeps a hidden one (the inspector keeps its
  content, so it opens at once), but its trees wait until it's shown again. The host watches
  the store, so a mod's view isn't made again with every agent's status.

- `ModSource` rewrites `import`/`export` into a function the host calls.
- A prelude provides "gpui-kit lite": elements record their builder calls (`div()`,
  `h_flex()`, `.px(14)`, `.bg(...)`, `.hover(...)`, `.on_click(...)`), plus `cx` (timers,
  spawn with Task, notify), `InputState`/`Input`, virtual lists and the `herdr` module. Unknown
  builder calls are recorded and ignored. `localStorage` is kept between launches (herdr-mac's
  own copy, first filled from Herdr's `data/<mod>/store.json`).
- `ModNodeView` draws the recorded tree with SwiftUI, translating GPUI's flex layout
  (stretch, `flex_1`/`min_h(0)`, justify, absolute positioning, percentage widths, scrolling).
  Its elements are equatable: a new tree redraws only what changed in it (Changes during a
  build made its whole panel again several times a second, 20 ms each on the main thread).
  `theme()` gives macOS colors under Herdr's names, so mods fit the window.
- `ModHost` answers the `herdr` API from herdr-mac's own data in herdr.d.ts's shapes; shared
  state is read from herdr-app's `shared.json` (never written); `layout()` returns the
  person's Herdr layout with the mod shown.
- Places (`ModPlaces`): a sidebar slot and the inspector panel (one tab per mod). By default
  they follow the person's Herdr layout; `~/.config/herdr-app/herdr-mac.json` can set
  `sidebar`, `panel` and `hidden` (mods that are part of a person's own Herdr window).

## Direction

- Commands as the single mutation path, with herdr-app's names (`tab.new`,
  `space.select:2`), so `keys.json` can reach all of them.
- A layout file with native containers (sidebar, content, inspector, toolbar, splits).
- Native components for new mods (List, Label with SF Symbols, Badge, glass groups) next to
  the gpui-kit compatibility layer, so mods written for herdr-mac look native.
- The sidebar as an own `NSOutlineView` (see Sidebar), not SwiftUI's `List`.
