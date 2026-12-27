# briarWM

A BSP tiling window manager for macOS. Windows tile automatically, you drive
everything from a YAML file with i3-style keybindings, and there is no GUI to configure.

It runs with System Integrity Protection fully enabled. Tiling and workspaces use the public
Accessibility API. briarWM also reads a few private but non-SIP CoreGraphics/SkyLight
symbols to tell which macOS desktop a window is on, and does without if they are ever
unavailable.

## Features

- Automatic BSP tiling. Each new window splits the focused pane along its longer edge,
  or the direction you preselect.
- i3-style keybindings: vim `h/j/k/l` to focus, add `shift` to move or swap, inner and
  outer gaps.
- Workspaces like i3's, numbered across all monitors, each with its own layout. Switching is
  instant, and windows can be sent from one to another. The menu bar shows the number you're
  on and what is on the others. See [Workspaces](#workspaces).
- Multi-monitor. Every monitor shows a workspace of its own. Unplug one, sleep, or lock the
  screen and the layouts are left alone, then put back once the displays have settled.
- Resize (direct and a modal mode), balance, toggle split orientation, zoom to fill the
  tiling area, floating windows, per-app float rules, and live gaps tweaks.
- Preset layouts. `cycle layout` snaps the workspace through even/main/tiled presets,
  tmux `Ctrl-b Space` style.
- Focus indicator. A glowing border pulses around the window that takes focus
  (configurable color, opacity, and fade; off with one line).
- Native tabs stay one tile. A tab group (Ghostty, Safari, Terminal) tiles as a single
  pane that follows the front tab.
- Windows keep their place. Minimize one, hide its app, or take it fullscreen, and the rest
  fill the gap. It returns to the same spot at the same size.
- YAML config with hot reload. A valid config applies on save. A broken one keeps your
  current settings and flags the error in the menu bar.
- A real app with a menu-bar item and Open at Login, and no Dock icon.

## Requirements

- macOS 14 or later.
- A working Swift toolchain. Check it with:

  ```sh
  echo 'import Foundation; print("ok")' | swift -
  ```

  If it complains that the SDK does not match the compiler, reinstall the Command Line
  Tools: `sudo rm -rf /Library/Developer/CommandLineTools && sudo xcode-select --install`.

## Install

```sh
make cert       # once per Mac: a self-signed certificate for the builds
make install    # build briarWM.app and copy it to /Applications
open /Applications/briarWM.app
```

On first launch briarWM asks for Accessibility permission. Enable briarWM in
System Settings > Privacy & Security > Accessibility and it restarts itself, adopts your
open windows, and tiles them.

macOS ties that permission to the app's signature. With the certificate from `make cert`
the signature stays the same, so the permission survives rebuilds. If you skip it the app
still works, but every rebuild asks again.

The menu-bar icon has Edit Config, Reload Config, Show Log, and Open at Login. Edit Config
creates `~/.config/briarWM/config.yaml` from the example the first time. With no config
file, briarWM uses the settings and keybindings in `config.example.yaml`, which is compiled
into the app.

Launching briarWM rearranges the windows on the desktop you're on. Windows that can't be
tiled (System Settings, fixed-size dialogs) are left floating.

## Workspaces

`mod+3` goes to workspace 3 and `mod+shift+3` sends the focused window there. A number you
haven't used yet opens on the monitor you're on and lives there from then on. An empty one is
gone once you leave it. When a monitor is unplugged its workspaces move to the main one, and
they go back when it returns. Cmd+Tab, the Dock and links take you to the workspace of the
window they open.

These are not the desktops of Mission Control. macOS has no reliable way for an app to switch
those, and since macOS 14.5 it ignores requests to move another app's window to one. So
briarWM moves the windows of the other workspaces out of view itself. That has a few
consequences:

- Use one macOS desktop per monitor. More of them work, but `mod+1` to `mod+5` won't take you
  there. Native fullscreen is fine.
- macOS doesn't let a window leave the screen completely. Hidden windows wait at a bottom
  corner, where you may notice a strip one pixel wide, and Mission Control still shows them.
- Quitting briarWM brings every window back into view. If it is ever killed, start it again
  and it picks up where it was.

To have `mod+1` and the rest switch between macOS desktops instead, set `workspaces: macos`.
Each desktop still keeps its own layout, but windows can't be sent to another one on macOS
14.5 and later.

## Configuration

Config lives at `~/.config/briarWM/config.yaml` and hot-reloads on save. Every field is
optional and falls back to a default. See [`config.example.yaml`](config.example.yaml)
for the full reference. A small taste:

```yaml
modifier: alt            # what `mod` means: alt | cmd | ctrl | shift | hyper
workspaces: own          # own | macos, see above

gaps:
  inner: 10              # between windows
  outer: 6              # screen margin

layout:
  default_ratio: 0.5     # new split's share for the existing window
  auto_split: longer_edge

keybindings:
  "mod+h": "focus left"
  "mod+shift+h": "move left"
  "mod+e": "toggle split"
  "mod+f": "fullscreen"
  "mod+shift+space": "toggle float"
  "mod+1": "workspace 1"
  "mod+shift+1": "move workspace 1"
  "mod+return": "exec terminal"

floating:
  bundle_ids:
    - com.apple.systempreferences
```

`mod` (or i3's `$mod`) in a binding expands to whatever `modifier:` says, so switching
to `cmd` is a one-line change. Spelling the modifier out (`"alt+h"`) works too.

`make check` validates more than YAML syntax. It fails on unknown keys and modifier names, bad
`insert_at` / `auto_split` / `preset_cycle` values, bindings whose key or action doesn't
parse, `mode` actions that reference undefined modes, and regexes that don't compile.

### Default keybindings (`mod` = Alt/Option)

| Action | Keys |
|---|---|
| focus left/down/up/right | `mod+h/j/k/l` (or arrows) |
| move/swap window | `mod+shift+h/j/k/l` |
| preselect split horizontal / vertical | `mod+ctrl+h` / `mod+ctrl+v` |
| toggle split orientation | `mod+e` |
| cycle preset layouts | `mod+t` (order set by `layout.preset_cycle`) |
| resize (direct) | `mod+ctrl+arrows` (expand toward the arrow, shrink if flush to that edge) |
| resize mode (modal) | `mod+r`, then `h/j/k/l`, `escape` to exit |
| give every window the same area | `mod+shift+e` |
| fullscreen (zoom) | `mod+f` |
| toggle floating | `mod+shift+space` |
| float whole workspace (again snaps back) | `mod+ctrl+space` |
| focus tiled ↔ floating | `mod+space` |
| close window | `mod+shift+q` |
| go to workspace 1-5 | `mod+1` ... `mod+5` |
| send window to workspace 1-5 | `mod+shift+1` ... `mod+shift+5` |
| terminal / launcher | `mod+return` / `mod+d` |
| reload / restart config | `mod+shift+c` / `mod+shift+r` |
| dump tree to log | `mod+shift+t` |

Not bound by default: `workspace next`, `workspace prev`, `workspace back_and_forth`, and
`move workspace to monitor left` (or `right`, `up`, `down`). Bind `workspace 6` and up if five
aren't enough. Change `modifier:` if Alt's dead-key behavior gets in your way.

## Develop

```sh
make build     # swift build
make test      # swift-testing unit suite (pure tree/layout/geometry/keycodes/config)
make run       # build and run in the foreground
make check CONFIG=path/to/config.yaml
make app       # build .build/briarWM.app
make sign      # sign the debug binary with the `make cert` certificate
```

`make run` starts the debug binary, which needs its own Accessibility permission. Run
`make cert` once and `make sign` after building to keep it. Only one briarWM runs at a time,
so quit the app first.

The icon is drawn in code (`Sources/briarWM/App/BrandMark.swift`) and rendered by `make app`.

Follow the branch and commit conventions in [`AGENTS.md`](AGENTS.md): work on a feature
branch, never commit straight to `main`.

### Architecture

```
Sources/briarWM/
  AX/        AXClient, AXWindow, AXApplication   # Accessibility wrappers + observers
  Tree/      Orientation, BSPNode, BSPTree       # BSP data model and algorithms
  Layout/    LayoutEngine, Tiler                 # pure tree to rects, then apply via AX
  Screen/    ScreenManager, Geometry, SpacesManager  # displays, coords, private Space APIs
  Hotkey/    HotkeyManager, Keycodes, Keymap     # Carbon global hotkeys + binding parse
  Config/    Config, ConfigLoader, ConfigWatcher # YAML schema, load, hot reload
  Command/   Action, CommandRouter               # command vocabulary + dispatch
  Core/      WindowManager, WindowRegistry       # the orchestrator
  Lifecycle/ AppWatcher                          # NSWorkspace/screen notifications
  App/       AppDelegate, PermissionGate, StatusItem, LoginItem, BrandMark
```

The tree, layout, and geometry logic is pure and unit-tested. AX, Carbon, and AppKit are
kept thin around it.

## Logs

```sh
tail -f ~/.local/state/briarWM/briarWM.log
```
