# ghosthand

An MCP server that lets an AI assistant drive macOS apps through the **accessibility tree**, in the
background, instead of screenshots. Swift, no dependencies.

**Optimised for Claude Code.** It is built and used every day with Claude Code: its tool descriptions and
instructions are tuned for Claude, and [`agents/desktop.md`](agents/desktop.md) is a Claude Code subagent that
keeps UI trees out of the main conversation. Other MCP clients that run a stdio server work too (Codex and
Antigravity load it; Cursor is untested), with less testing.

**Status: 1.0.1. Tested on macOS 27.2.1 only** (Apple silicon). Other macOS versions are untested.

Inspired by the computer-use features of assistants such as Codex and Antigravity, and by the open-source
projects [claude-background-control](https://github.com/lhwlhw0829-cmd/claude-background-control),
[mcp-server-macos-use](https://github.com/mediar-ai/mcp-server-macos-use) and
[alt-tab-macos](https://github.com/lwouis/alt-tab-macos). ghosthand's code is its own; see
[NOTICE](NOTICE).

## Examples
Ask Claude in plain words; it picks the tools:
- "In Notes, make a note called Groceries with milk, eggs and bread."
- "Open example.com in Safari in a window of your own and tell me what the page says."
- "In Calculator, work out 1234 × 56 and tell me the result."
- "Which apps are running, and which windows does TextEdit have open?"
- "In TextEdit, open a new document, write a short thank-you note and leave it unsaved for me."

## Tools
| Tool | |
|---|---|
| `apps` | Running apps, allowed or not, windows of allowed ones |
| `snapshot` | UI as text: `[e14] Button "Save" = "value" {focused} (ShowMenu)`; `find`, `window`, `menubar`, `diff`, `wait_for` (returns only what it waited for), `read` (reading text for pages), `within` (read one part only; never a diff baseline); says `partial` when the time budget or the 4000-element/60-level cap cut the read |
| `act` | Batch of actions on refs (`press`, `set`, `type`, `key`, `select`, `action`, `focus`, `scroll`, `menu`, `click`, `press_text`: press the one element with exactly this label once it appears), returns the diff (a change over 40 lines, such as a new page, as its size plus new windows and headings); with `expect`, waits for that text instead of for the app to go quiet and returns its lines with refs |
| `screenshot` | One window as PNG; fallback for canvas content, click with x,y in 0…1000 |
| `done` | Finished with an app: close the windows the assistant opened there, or quit it if the assistant launched it |

Refs (`e14`) are bound to the element itself, stay the same across snapshots while it lives, and are
refused once it is gone. Everything runs in the background: ghosthand never moves your mouse, types into
the app you are using or switches your Space. A real mouse click (`click` with `foreground: true`, which
brings the app forward and then restores your app and cursor) is refused unless the server runs with
`GHOSTHAND_FOREGROUND=1`.

## Install as a Claude Code plugin
In Claude Code (the CLI, or the Code tab of the Claude desktop app), on a Mac:
```
/plugin marketplace add trungnb/ghosthand
/plugin install ghosthand@ghosthand
```
This adds the server and the `desktop` subagent. The plugin contains ghosthand's Swift source, not a binary:
its first start, and the first after each update, compiles it on your Mac with the Swift toolchain
(`xcode-select --install` if you have neither Xcode nor the Command Line Tools) into the plugin's data folder,
`~/.claude/plugins/data/<plugin id>/`. That takes 1 to 2 minutes; if the server shows as failed meanwhile,
reconnect it from `/mcp` once the build is done (the error says so and names the build log). The build uses
no network: ghosthand has no dependencies. Then grant the permissions below to the app running Claude Code.
The plugin does not work in claude.ai chat or Cowork: it needs to run on your Mac.

## Install from source
```bash
git clone https://github.com/trungnb/ghosthand && cd ghosthand
swift build -c release
```
After each build the Keychain asks once whether this ghosthand may read its allowlist key: click Always Allow.
(The build is signed ad hoc, so the Keychain trusts exactly that binary and nothing else that calls itself ghosthand.)

The server is `.build/release/ghosthand` (use its absolute path below). Give **Accessibility** (and Screen
Recording, only for `screenshot`) to the app that starts the server, in System Settings > Privacy & Security:
your terminal, Cursor, Antigravity, Claude and so on. Until then each call fails with an error naming that app.

### Claude Code
```bash
claude mcp add ghosthand -s user -- /path/to/ghosthand
cp agents/desktop.md ~/.claude/agents/   # optional: the desktop subagent
```
To make it Claude's first choice for desktop apps, add a line to `~/.claude/CLAUDE.md`, for example:
"For macOS apps, use the ghosthand tools (or the desktop subagent) before screenshot-based computer use."

### Codex
```bash
codex mcp add ghosthand -- /path/to/ghosthand
```
or in `~/.codex/config.toml`:
```toml
[mcp_servers.ghosthand]
command = "/path/to/ghosthand"
```

### Cursor
`~/.cursor/mcp.json` (all projects) or `.cursor/mcp.json` (one project):
```json
{ "mcpServers": { "ghosthand": { "command": "/path/to/ghosthand" } } }
```

### Antigravity
```bash
agy mcp add ghosthand /path/to/ghosthand
```
or the same `mcpServers` JSON as Cursor in `<workspace>/.agents/mcp_config.json`.

### Other clients
Any MCP client that starts a stdio server: command `/path/to/ghosthand`, no arguments. ghosthand speaks
both protocol eras: the `initialize` handshake (versions 2025-11-25, 2025-06-18, 2025-03-26, 2024-11-05)
and the per-request version of 2026-07-28 (`server/discover`). `scripts/mcp_check.py` checks both.

Checked live: Claude Code; Codex 0.174 and the Antigravity CLI loaded the server and its five tool schemas
(no tool was called in those two). Cursor is untested. The permission dialog waits up to 55 s for your
answer, inside the 60 s some clients allow a tool call by default (Codex's `tool_timeout_sec`); after an allow
the call stops without acting and the assistant makes it again.

## Known limitations
- The first call to an app that is not running spends up to about 15 s launching it. With a long `wait_for`
  in the same call, a client with a 60 s tool limit (Codex's default) can cut the call: launch first, then wait.
- The list of never-controlled apps is fixed: a terminal or password manager missing from it is not covered,
  which matters most with "Allow All Apps".
- Windows an app restores more than about 4 s after launch, while the assistant is acting in it, can be taken
  for the assistant's and closed by `done` (the app keeps running).
- Other Spaces rely on private macOS functions; a macOS update can break them. Only macOS 27.2.1 is tested.
- The permission dialog and the Keychain prompt have no automated test, and the dialog's latest changes
  (Allow All Apps, no Tab to the allow buttons) have not been tried by hand yet.

## What it runs, reads and sends
- Runs: the compiled `ghosthand` server, started by your AI client over stdio; with the plugin, also
  `bin/ghosthand-mcp`, which compiles the server with `swift build` when needed.
- Reads: the accessibility tree (and, for `screenshot`, one window's pixels) of apps you allow, only when the
  assistant calls a tool.
- Sends: nothing over the network. Tool results (UI text, screenshots) go to your AI client, which sends them to
  its model like any other tool result. No telemetry, no analytics.
- Stores, on your Mac only: the allowlist `~/.config/ghosthand/allow` and its signing key in your login
  Keychain (`ghosthand.allowlist`); the latest full UI tree of each app it read, in
  `~/Library/Caches/ghosthand/<app>.txt` (readable by you only, overwritten on the next read, so a long
  snapshot can be searched instead of resent); screenshots only as a temporary file, deleted at once.
  See [PRIVACY.md](PRIVACY.md).

## Safety
- Any app can be controlled, but the first time the assistant asks for one, a dialog of ghosthand's own
  asks you: Don't Allow, Allow This Session, Always Allow (that app), or Allow All Apps (every app but the
  blocked ones, from now on, without asking again). The last two add a line to `~/.config/ghosthand/allow`
  (a bundle id or name, or `*` for all apps), re-read on every call; delete the line to take it back.
  Escape answers Don't Allow and Return answers nothing; the allow buttons work after 1 second and can't be
  reached with Tab. No answer in 55 seconds counts as no; a no is not asked again for 10 minutes.
  `GHOSTHAND_ASK=0` turns the dialog off (unlisted apps are refused).
- Each allowlist line carries a signature (`# ok:…`) made with a key kept in your login Keychain, so a line
  written any other way (for example by the assistant typing into an editor) does not count; the dialog
  asks again. Only the dialog signs lines.
- Never controlled, whatever the allowlist says: a built-in list (`hardBlocked` in GhosthandCore) of known
  password stores and security prompts, terminals, editors with a built-in terminal (VS Code, Cursor,
  Windsurf, Zed, VSCodium, Xcode, Android Studio, JetBrains IDEs), Script Editor / Automator / Shortcuts,
  System Settings, and AI assistant apps that could host ghosthand itself. An app missing from that list is
  not covered.
- Password fields are never read, typed into, pressed or focused; keys go only to a known, non-password focus.
- Quit / log out / force quit / hide others / app switching / keyboard access to the menu bar and Dock are
  blocked, as keys and as menu items; the Apple menu, the Services menu and every Services shortcut
  (read from `pbs -dump`) can't be reached.
- A ref acts only on the element it named in the snapshot (refused once gone or showing something else).
- Background clicks only press the target app's own element at a visible point of its window.
- If the app brings itself forward during an action (Chromium does on focus changes), your app gets focus back.
- Keys never go to another window of the app than the one the assistant works in (`window`), and a field in
  another window is not focused, nor a menu command sent, while you are in that app.
- The full tree of the last snapshot is written to `~/Library/Caches/ghosthand/<bundle>.txt` (mode 600).
- ghosthand has no network code. What it reads goes to your MCP client, and from there to whatever model
  that client uses. See [SECURITY.md](SECURITY.md).

## Test
```bash
scripts/test.sh            # pure logic (swift test with the Testing plugin path CLT needs)
scripts/mcp_check.py       # MCP protocol, both eras; touches no app
scripts/e2e.sh             # real apps: TextEdit + Calculator must be allowed
```
CLI for scripts: `ghosthand call snapshot '{"app":"TextEdit"}'`. `ghosthand --version` prints the version.

## Other Spaces
Works while you stay in another Space (e.g. your assistant full-screen): windows there are missing from
AXWindows, so ghosthand finds them through private AX calls (`_AXUIElementCreateWithRemoteToken`,
`_AXUIElementGetWindow`, an approach alt-tab-macos uses) and keeps the target app awake during a call with a
no-op modifier event every 0.3 s (apps on other Spaces nap and answer -25204). The indicator appears on
that window only when it is on screen. Coordinate clicks need a visible window; refs and menus don't.
Private calls can change with any macOS update.

## Speed
After actions, act waits for the app's own change notifications (AXObserver) to go quiet for 80 ms, then
reads the tree once; apps that post none fall back to comparing two reads. Typical warm calls: snapshot
20–40 ms, act 150–250 ms (Calculator). An app napping on another Space adds its wake-up time to the first
call. `GHOSTHAND_PROFILE=1` prints phase timings on stderr.

## Indicator
While the assistant works in a window: a faint amber rim and a light circling the window's edge (nothing of
the app is covered), a glow ring around each element an action touches, and a menu bar item
"◈ <app>" naming the app(s) under control, visible from every Space. All disappear 20 s after the last
call. `GHOSTHAND_BADGE=0` turns them off.

## Browsers and your own windows
The assistant works in a window of its own: it opens one (File > New Window), reads its `{#id}` from the
reply and passes `window: "#id"` on every call, so your windows and tabs stay untouched. Pages are in the
accessibility tree (Safari natively, Chromium browsers too; tested with Microsoft Edge): go to a URL by `set` on
the address field then `Confirm` (Safari) or `key return` (Chromium); fill web fields with `set`, press links
and buttons by ref. `snapshot` with `read: true` gives the page as reading text: each paragraph one line,
links inline as `[text](e12)`, headings as `# text`; with `find`, only matching lines. In pages the
context-menu action every element offers is not listed, so layout groups collapse. Elsewhere text is cut at
80 characters; `find` shows its matches whole.

Measured once on a Wikipedia article in Safari (open own window, go to URL, wait, read the article):
about 2.3 s and 19.3k characters returned. Tested
with Safari and Microsoft Edge on macOS 27.2.1, window on another Space, your app kept in front.

## Cleanup
Windows that appear during the assistant's actions while you are not in that app are the assistant's. They are
closed when the assistant calls `done`, after 10 minutes without a call to that app, and when the session
ends. An app the assistant launched is then quit (a normal quit request), unless you have gone to that app
yourself, it did not answer, or a window other than the assistant's and those it showed at launch is open. A window waiting for an answer (save?) is left open. Tracking lives in the server process: windows
from an earlier session are not known.

## Contributing, license
See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). Licensed under the
[Apache License 2.0](LICENSE).

ghosthand is an independent project, not affiliated with, endorsed by or sponsored by Apple, Anthropic,
OpenAI, Google, Cursor or any other company named here. Product names belong to their owners and are used
only to describe compatibility.
