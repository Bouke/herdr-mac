# herdr-mac

A native macOS frontend for [herdr-core](https://github.com/herdrdev/herdr): SwiftUI with
Liquid Glass for the window, libghostty for the terminals. It shows the same spaces, tabs
and terminals as the Herdr app and runs beside it; both are clients of one herdr-core.

A prototype, and not an official Herdr project.

How it works: [docs/design.md](docs/design.md).

## Build and run

Needs macOS 26+ on Apple Silicon, Xcode with its Metal Toolchain, Zig 0.17 and herdr-core.

```sh
cp scripts/local.env.example scripts/local.env   # optional: paths on this machine
scripts/ghosttykit.sh        # once: builds Vendor/GhosttyKit.xcframework from Ghostty v1.4.0
scripts/bundle.sh            # builds build/release/HerdrMac.app (`debug`: build/debug/HerdrMacDebug.app, with test hooks)
open build/release/HerdrMac.app
```

## Using it

- The sidebar lists Herdr's spaces and tabs with each agent's status; click one to work in
  it. Terminals stay alive in herdr-core when you switch or quit.
- ⌘T a new tab like the one you're in: from Claude a new Claude in the space's folder, from
  a terminal a terminal where that one is now. ⇧⌘T always a terminal. ⌘N new space (a shell
  in your home folder, as Herdr's), ⇧⌘N new space in a folder you pick, ⌘W close tab (asks
  while a program runs).
  Hold or right-click the toolbar's + (or File → New Tab With) for a tab with an agent:
  Claude Code, Codex and the others Herdr knows that your shell finds, plus any with a
  `run` in programs.json. Its tab closes when the agent ends; if it fails, your shell stays.
  Drag a tab in the sidebar to reorder it or move it to another space (or below the last
  one, for a space of its own). Click the selected row's name, double-click it, or ⇧⌘I to
  rename a tab; a space by right-clicking it or ⌥⇧⌘I. Right-click a row or a space for
  Move To, New Tab With, Close Tab and Close Space; fold a space as in Mail. Closed spaces are under File → Open Recent, and the
  app opens on the terminal you left. herdr-app needn't run: herdr-mac keeps Herdr's spaces
  and tabs itself.
- ctrl+tab / ⌘⇧] ⌘⇧[ next/previous tab, ⌘1…9 tab N, ⌘⌥] ⌘⌥[ next/previous space,
  ctrl+1…9 space N, ⌘] ⌘[ next/previous agent, ⌘↩ or ⌃⌘F full screen, ⌘F find in the
  terminal (⌘G ⇧⌘G next/previous, ⌘E find the selection). Next and previous
  follow the sidebar, across spaces, passing over folded ones. Closing or ending
  a tab goes back to the one you came from. Your `keys.json` overrides any of them
  (`"cmd-t": "terminal"` gives ⌘T to the program).
- An agent that needs you, or finishes while you look elsewhere, posts a notification with
  its space, session and question; it goes away once you've looked or the agent goes on.
  The Dock icon counts the agents waiting for you or finished unseen.
- Looks and fonts come from herdr-app's `~/.config/herdr-app/settings.json` (font, size,
  weights, ligatures, line height, theme for light and dark, …) and its `keys.json`, live;
  then your Ghostty config for anything else about the terminal.
- Your Herdr mods run too: in the sidebar or the panel on the right (⌘⌥I), placed as in your
  Herdr layout. `~/.config/herdr-app/herdr-mac.json` can change that:

  ```json
  { "sidebar": ["usage"], "panel": ["tasks", "inbox"], "hidden": ["my-sidebar"] }
  ```

## Releases

`scripts/publish.sh "notes"` puts a build and its `version.json` in a synced folder
(`HERDR_MAC_RELEASES`, e.g. a shared OneDrive folder named `herdr-mac`). Copies of the app
on Macs that sync that folder offer the new build in their toolbar and install it
themselves.

## Develop

```sh
swift test                                # protocol, model, navigation, settings tests
swift run herdr-mac-probe 5               # prints spaces/tabs/terminals and live changes
scripts/bundle.sh debug                   # a build with test hooks (see DebugHarness.swift)
```

## License

Apache-2.0, see [LICENSE](LICENSE). Includes work from Herdr (Apache-2.0) and Ghostty (MIT);
see [NOTICE](NOTICE).
