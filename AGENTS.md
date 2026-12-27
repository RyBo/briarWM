# AGENTS.md — working on briarWM

briarWM is a simple **BSP tiling window manager for macOS**, written in Swift (SwiftPM).
Automatic binary space partitioning, i3-gaps keybindings, YAML config, pure Accessibility
API (no SIP disabling). See `README.md` for the user-facing overview.

## Commands

```sh
make build      # swift build
make test       # swift test  (unit suite)
make run        # build + run in foreground (Ctrl-C to stop)
make check      # validate ~/.config/briarWM/config.yaml  (or CONFIG=path)
make app        # build .build/briarWM.app (release, icon, signature)
make cert       # once per Mac: certificate that keeps the Accessibility grant across rebuilds
make sign       # sign the debug binary with it
```

## Branches, commits & PRs

- **Never commit to `main`.** Start any new feature or bug fix on its own branch off
  `main`: `feat/<short-name>`, `fix/<short-name>`, or `cleanup/<short-name>`. Open a PR
  back into `main` and let it merge from there.
- **Write commit messages like a person, not a bot.** Say what changed and why in plain,
  direct language. Use a short imperative summary line, then a sentence or two of context
  if it helps.
- **No AI tells.** No em-dashes. No "comprehensive", "seamless", "robust", "leverage",
  "delve", "streamline", or similar filler. No bulleted brag lists in the body. If a human
  reviewer would roll their eyes at it, cut it.
- Keep the subject line under ~70 characters. Reference issues when there is one.

## Toolchain gotchas (read before debugging build failures)

- **Swift 5 language mode.** `Package.swift` sets `swiftLanguageModes: [.v5]`. The app is
  single-threaded on the main run loop and uses C callbacks / global state that Swift 6
  strict concurrency rejects. Don't switch to Swift 6 mode without a real concurrency pass.
- **Tests use `swift-testing`, not XCTest.** Command Line Tools ship `import Testing` but
  **not** XCTest (that's Xcode-only). Write tests with `@Test` / `@Suite` / `#expect`.
- **Compiler/SDK must match.** If a build fails with "this SDK is not supported by the
  compiler" or `PackageDescription` link errors, the Command Line Tools install is
  inconsistent — reinstall it (`sudo rm -rf /Library/Developer/CommandLineTools &&
  sudo xcode-select --install`). It is not a code problem. Sanity check:
  `echo 'import Foundation; print("ok")' | swift -`.

## Architecture & conventions

```
Sources/briarWM/
  Tree/      Orientation, BSPNode, BSPTree   # BSP data model + algorithms  (PURE)
  Layout/    LayoutEngine, Tiler             # LayoutEngine pure; Tiler applies via AX
  Screen/    Geometry, ScreenManager, SpacesManager  # Geometry pure; ScreenManager = AppKit; SpacesManager = private CGS
  Hotkey/    Keycodes, Keymap, HotkeyManager # Keycodes/Keymap pure; HotkeyManager = Carbon
  Command/   Action, CommandRouter           # Action pure (parsing); router dispatches
  Config/    Config, ConfigLoader, ConfigWatcher  # Config pure (Decodable); loader = Yams
  AX/        AXClient, AXWindow, AXApplication     # Accessibility wrappers + AXObserver
  Core/      WindowManager (+Focus, +Commands, +Spaces, +Tabs, +Workspaces), WindowRegistry  # the orchestrator
  Lifecycle/ AppWatcher                            # NSWorkspace / screen notifications
  App/       AppDelegate, PermissionGate, StatusItem, LoginItem, BrandMark
  Util/      Log
```

- **Keep the pure layer pure.** `Tree`, `LayoutEngine`, `Geometry`, `Keycodes`, `Action`,
  and the `Config` structs must not import AppKit/AX. That's what makes them unit-testable
  (see `Tests/briarWMTests/`). Add new tests there for any pure logic you touch.
- **Single-threaded on the main run loop.** AX observers and Carbon hotkeys both require it;
  no locking is used or needed. Do AX work on the main thread.
- **Feedback-loop safety.** When briarWM sets a window's frame it records the desired frame;
  AX move/resize notifications that match it are ignored, others are treated as a user drag
  (snap back). Preserve this when changing tiling.
- **One tree per Space (desktop).** `WindowManager.trees` is keyed by `SpaceID`; each tree
  also carries its `display`. The core invariant: **`retile` only applies frames to windows
  on the *active* Space of their display** (`isActive`) — hidden desktops recompute but never
  touch AX. `reconcileSpaces()` (driven by Space-change/app-activation notifications and a
  backstop timer in `AppWatcher`) re-homes windows whose real Space drifted. Space membership
  comes from `SpacesManager` (private, non-SIP CGS/SkyLight via `dlsym`); when it's
  unavailable everything falls back to a per-display pseudo-Space = the old behavior. Keep
  the private API surface confined to `SpacesManager`.
- **Two kinds of desktop, one code path.** With `workspaces: own` (the default) the keys of
  `trees` are briarWM's workspaces, `WindowManager.workspace(n)`; with `macos` they are real
  Spaces. Only `activeSpace`, `resolveSpace` and the reconcile entry points know the
  difference. `+Workspaces` owns everything specific to `own`: which monitor a workspace lives
  on, which one it shows, and `syncVisibility()`, which moves the windows of the others into a
  corner (`Geometry.hidingSpot`). Tests run in both modes unless `FakeMac.run(only:)` says
  otherwise.
- **Floats need a home.** A tile belongs to its tree's workspace, a float to
  `ws.floatHome[id]`. Change floating only through `setFloating`, never on the registry.
- **Focus changes come back late.** macOS carries out `focus(windowID:)` a moment after it
  returns, and a report about it looks just like the user pressing Cmd+Tab. `FocusFlight` keeps
  track of what we asked for. Go through `focus` / `focusNothing` and `whoseFocusChange`, or two
  quick key presses can send the user back and forth.
- **Hidden windows are the user's windows.** Whatever ends briarWM has to run
  `showAllWindows()`, and `layout.json` must hold enough to find them after a crash.
- **Away windows keep their place.** A minimized, hidden or native-fullscreen window stays in
  its tree as an away leaf (`BSPTree.away`) that the layout closes over. Use `windowIDs` for
  what is laid out and `allWindowIDs` for every leaf.
- **Display changes go through `settleSoon()`.** A reconnect, wake or unlock is a burst of
  notifications with macOS moving windows the whole time. Nothing touches a window until it has
  been quiet for `settleDelay` (or `settleLimit` has passed), then `settle()` does it once.
- **An app switch looks at that one app** (`reconcile(app:)`). Only the poll and desktop
  switches ask every app, because each question is a round trip to that app.
- **Commands ask `currentFocus()`** what they act on. `focusedID` is a cache fed by events and
  knows nothing about dialogs, so don't aim a command with it.
- **Test whole scenarios on `FakeMac`** (`Tests/briarWMTests/FakeMac.swift`): simulated
  monitors, apps and windows driven through the real `WindowManager`. `ManagerFuzzTests` runs
  random sequences on it. Set `BRIARWM_FUZZ_SEEDS=400` for a longer run, or
  `BRIARWM_FUZZ_SEED=1234` to replay one that failed, with briarWM's log.
  `FakeMac` can also be slow or stubborn (`focusDelay`, `staleList`, `App.hung`), which is where
  the bugs are.
- **Coordinates:** everything in the tiling path is AX (top-left origin). Convert exactly
  once at the NSScreen boundary via `Geometry`.

## Originality

briarWM is *inspired by* i3 / bspwm / Amethyst / AeroSpace and deliberately speaks their
keybinding dialect, but contains no copied code — implement from the public Apple APIs and
first principles. Don't paste source from those projects.

## Config & logs

- Config: `~/.config/briarWM/config.yaml` (hot-reloads on save). Template: `config.example.yaml`.
- Logs: `~/.local/state/briarWM/briarWM.log` (`tail -f` while iterating).
- Layout state: `~/.local/state/briarWM/layout.json` — debounced snapshot of every tree,
  restored on the next same-session startup by CGWindowID match (stale after reboot).
