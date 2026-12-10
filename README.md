# ghosthand

MCP server that lets Claude drive macOS apps through the **accessibility tree**, in the background,
instead of screenshots. Design borrowed from Codex Computer Use (diffs, semantic actions), Antigravity
(refs that can't go stale, menu bar through AX, Electron support, guiding errors, 0–1000 coordinates),
claude-background-control (permission help, wait_for) and macos-use (full tree to a file, set_selected,
app-switch notes). Swift, no dependencies.

## Tools
| Tool | |
|---|---|
| `apps` | Running apps, allowed or not, windows of allowed ones |
| `snapshot` | UI as text: `[e14] Button "Save" = "value" {focused} (ShowMenu)`; `find`, `window`, `menubar`, `diff`, `wait_for` (returns only what it waited for), `read` (reading text for pages) |
| `act` | Batch of actions on refs (`press`, `set`, `type`, `key`, `select`, `action`, `focus`, `scroll`, `menu`, `click`), returns the diff (a change over 40 lines, such as a new page, as its size plus new windows and headings) |
| `screenshot` | One window as PNG; fallback for canvas content, click with x,y in 0…1000 |
| `done` | Finished with an app: close the windows Claude opened there, or quit it if Claude launched it |

Refs (`e14`) are bound to the element itself, stay the same across snapshots while it lives, and are
refused once it is gone. Everything runs in the background: ghosthand never moves your mouse, types into the app you are using or
switches your Space. A real mouse click (`click` with `foreground: true`, which brings the app forward and
then restores your app and cursor) is refused unless the server runs with `GHOSTHAND_FOREGROUND=1`.

## Safety
- Any app can be controlled, but the first time Claude asks for one, a dialog of ghosthand's own asks you:
  Allow This Session, Don't Allow, or Always Allow (added to `~/.config/ghosthand/allow`: name or bundle id per
  line, `*` = all, re-read on every call). Return and Escape answer Don't Allow; the allow buttons work after
  1 second. No answer in 2 minutes counts as no; a no is not asked again for 10 minutes. `GHOSTHAND_ASK=0`
  turns the dialog off (unlisted apps are refused).
- Each allowlist line carries a signature (`# ok:…`) made with a key kept in your login Keychain, so a line
  written any other way (for example by Claude typing into an editor) does not count; the dialog asks again.
  The first run signs the lines already in the file.
- Never controlled, whatever the allowlist says: password stores and security prompts, terminals, editors with a
  built-in terminal (VS Code, Cursor, Windsurf, Zed, VSCodium, Xcode, JetBrains IDEs), Script Editor / Automator /
  Shortcuts, System Settings and Claude itself.
- Password fields are never read, typed into, pressed or focused; keys go only to a known, non-password focus.
- Quit / log out / force quit / hide others / app switching / keyboard access to the menu bar and Dock are
  blocked, as keys and as menu items; the Apple menu, the Services menu and every Services shortcut
  (read from `pbs -dump`) can't be reached.
- A ref acts only on the element it named in the snapshot (refused once gone or showing something else).
- Background clicks only press the target app's own element at a visible point of its window.
- If the app brings itself forward during an action (Chromium does on focus changes), your app gets focus back.
- Keys never go to another window of the app than the one Claude works in (`window`), and a field in another
  window is not focused, nor a menu command sent, while you are in that app.
- The full tree of the last snapshot is written to `~/Library/Caches/ghosthand/<bundle>.txt` (mode 600).

## Build, test, install
```bash
swift build -c release
scripts/test.sh            # pure logic (swift test with the Testing plugin path CLT needs)
scripts/e2e.sh             # real apps: TextEdit + Calculator must be allowed
claude mcp add ghosthand -s user -- "$PWD/.build/release/ghosthand"
```
Needs Accessibility (and Screen Recording for `screenshot`) for the process macOS charges:
the error message names it. CLI for scripts: `ghosthand call snapshot '{"app":"TextEdit"}'`.

## Other Spaces
Works while the user stays in another Space (e.g. Claude full-screen): windows there are missing from
AXWindows, so ghosthand finds them through private AX calls (`_AXUIElementCreateWithRemoteToken`,
`_AXUIElementGetWindow`, as alt-tab-macos does) and keeps the target app awake during a call with a no-op
modifier event every 0.3 s (apps on other Spaces nap and answer -25204). The indicator appears on that window only when it is on screen.
window is actually on screen. Coordinate clicks need a visible window; refs and menus don't.

## Speed
After actions, act waits for the app's own change notifications (AXObserver) to go quiet for 80 ms, then
reads the tree once; apps that post none fall back to comparing two reads. Typical warm calls: snapshot
20–40 ms, act 150–250 ms (Calculator). An app napping on another Space adds its wake-up time to the first
call. `GHOSTHAND_PROFILE=1` prints phase timings on stderr.

## Indicator
While Claude works in a window: a faint clay rim and a comet of light circling the window's edge (nothing of
the app is covered), a glow ring around each element an action touches, and a menu bar item
"✳ <app>" naming the app(s) under control, visible from every Space. All disappear 20 s after the last
call. `GHOSTHAND_BADGE=0` turns them off.

## Browsers and your own windows
Claude works in a window of its own: it opens one (File > New Window), reads its `{#id}` from the
snapshot and passes `window: "#id"` on every call, so your windows and tabs stay untouched. Pages are in the
accessibility tree (Safari natively, Chromium browsers such as Edge and Chrome too): go to a URL by `set` on the
address field then `Confirm` (Safari) or `key return` (Chromium); fill web fields with `set`, press links and
buttons by ref. `snapshot` with `read: true` gives the page as reading text: each paragraph one line, links
inline as `[text](e12)`, headings as `# text`; with `find`, only matching lines. In pages the context-menu
action every element offers is not listed, so layout groups collapse. Elsewhere text is cut at 80 characters;
`find` shows its matches whole.

Measured once on a Wikipedia article in Safari (open own window, go to URL, wait, read the article):
about 4.3 s and 49.5k characters returned before these changes, about 2.3 s and 19.3k after. Tested with Safari
and Microsoft Edge on macOS 26, window on another Space, user's app kept in front.

## Cleanup
Windows that appear during Claude's actions while you are not in that app, and apps Claude launched, are Claude's. They are closed (an app
is quit only if nothing else of yours is open in it and you are not using it) when Claude calls `done`, after
10 minutes without a call to that app, and when the session ends. A window waiting for an answer (save?) is
left open. Tracking lives in the server process: windows from an earlier session are not known.
