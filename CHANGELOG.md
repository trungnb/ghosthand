# Changelog

All notable changes are listed here. Versions follow [Semantic Versioning](https://semver.org).

## Unreleased
- `act` `expect` (`expect_gone`, `timeout`): waits for a text to show (or go) instead of for the app to go quiet,
  returns the matching lines with refs; if it never shows, says the actions ran and not to repeat them blindly.
  A partial read never counts as proof that something is gone.
- `act` action `press_text` (`role`, `timeout`): presses the one element labelled exactly so once it appears
  (case, spacing and Unicode form ignored; never text or headings); refuses when several match.
- `snapshot` `within`: reads one element's subtree; its refs join the known ones; never a diff baseline.
- Snapshots say `partial` when the 4000-element or 60-level cap cut them, not only on the time budget.
- `window: "#id"` matches the windows already listed before searching other Spaces (window phase ~50 ms → ~3 ms).
- Menu guard: only a menu item with a submenu counts as opening a menu (web menu items holding text no longer refused).

## 1.0.1 — 2026-12-10
- Claude Code plugin: `.claude-plugin/plugin.json` with the server and the `desktop` subagent, a marketplace
  entry, and `bin/ghosthand-mcp`, which compiles the server on first start.
- Tools carry `title` and `destructiveHint` (true for `act` and `done`).
- README: example prompts, what ghosthand runs, reads and sends; PRIVACY.md.

## 1.0.0 — 2026-12-10
First public release.
- MCP server over stdio with five tools: `apps`, `snapshot`, `act`, `screenshot`, `done`. Speaks both
  protocol eras: `initialize` (2024-11-05 to 2025-11-25) and per-request versions (2026-07-28).
- Reads and drives apps through the accessibility tree in the background, including windows on other Spaces.
- Permission dialog the first time an app is used; signed allowlist; apps that are never controlled.
- Work in a window of its own (`window: "#id"`), web pages in Safari and Chromium browsers, `read: true`
  reading text, compact diffs.
- Closes the windows that appeared during its actions when done, after 10 minutes idle, or on exit; quits an
  app it launched only when nothing else is open in it.
- Amber indicator around the controlled window and `◈ <app>` in the menu bar.
