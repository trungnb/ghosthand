# ghosthand

MCP server that lets Claude drive macOS apps through the **accessibility tree**, in the background,
instead of screenshots. Design borrowed from Codex Computer Use (diffs, semantic actions), Antigravity
(refs that can't go stale, menu bar through AX, Electron support, guiding errors, 0–1000 coordinates),
claude-background-control (permission help, wait_for) and macos-use (full tree to a file, set_selected,
app-switch notes). Swift, no dependencies.

## Tools
| Tool | |
|---|---|
| `ax_apps` | Running apps, allowed or not, windows of allowed ones |
| `ax_snapshot` | UI as text: `[e14] Button "Save" = "value" {focused} (ShowMenu)`; `find`, `window`, `menubar`, `diff`, `wait_for` |
| `ax_act` | Batch of actions on refs (`press`, `set`, `type`, `key`, `select`, `action`, `focus`, `scroll`, `menu`, `click`), returns the diff |
| `ax_screenshot` | One window as PNG; fallback for canvas content, click with x,y in 0…1000 |

Refs (`e14`) are bound to the element itself, stay the same across snapshots while it lives, and are
refused once it is gone. Everything runs in the background: ghosthand never moves your mouse, types into the app you are using or
switches your Space. A real mouse click (`click` with `foreground: true`, which brings the app forward and
then restores your app and cursor) is refused unless the server runs with `GHOSTHAND_FOREGROUND=1`.

## Safety
- Only apps listed in `~/.config/ghosthand/allow` (name or bundle id per line, `*` = all), re-read on every call.
- Password fields are never read, typed into, pressed or focused; keys go only to a known, non-password focus.
- Quit / log out / force quit / hide others / app switching / keyboard access to the menu bar and Dock are
  blocked, as keys and as menu items; the Apple menu, the Services menu and every Services shortcut
  (read from `pbs -dump`) can't be reached.
- A ref acts only on the element it named in the snapshot (refused once gone or showing something else).
- Background clicks only press the target app's own element at a visible point of its window.
- While working, a clay-orange orb sits right of the controlled window's traffic lights and each touched
  element glows briefly; both show only where that window is actually visible. `GHOSTHAND_BADGE=0` turns them off.
- The full tree of the last snapshot is written to `~/Library/Caches/ghosthand/<bundle>.txt` (mode 600).

## Build, test, install
```bash
swift build -c release
scripts/test.sh            # pure logic (swift test with the Testing plugin path CLT needs)
scripts/e2e.sh             # real apps: TextEdit + Calculator must be allowed
claude mcp add ghosthand -s user -- "$PWD/.build/release/ghosthand"
```
Needs Accessibility (and Screen Recording for `ax_screenshot`) for the process macOS charges:
the error message names it. CLI for scripts: `ghosthand call ax_snapshot '{"app":"TextEdit"}'`.

## Other Spaces
Works while the user stays in another Space (e.g. Claude full-screen): windows there are missing from
AXWindows, so ghosthand finds them through private AX calls (`_AXUIElementCreateWithRemoteToken`,
`_AXUIElementGetWindow`, as alt-tab-macos does) and keeps the target app awake during a call with a no-op
modifier event every 0.3 s (apps on other Spaces nap and answer -25204). The indicator appears on that window only when it is on screen.
window is actually on screen. Coordinate clicks need a visible window; refs and menus don't.

## Speed
After actions, ax_act waits for the app's own change notifications (AXObserver) to go quiet for 80 ms, then
reads the tree once; apps that post none fall back to comparing two reads. Typical warm calls: snapshot
20–40 ms, ax_act 150–250 ms (Calculator). An app napping on another Space adds its wake-up time to the first
call. `GHOSTHAND_PROFILE=1` prints phase timings on stderr.

## Indicator
While Claude works in a window: a faint clay rim and a comet of light circling the window's edge (nothing of
the app is covered), a glow ring around each element an action touches, and a menu bar item
"✳ <app>" naming the app(s) under control, visible from every Space. All disappear 20 s after the last
call. `GHOSTHAND_BADGE=0` turns them off.
