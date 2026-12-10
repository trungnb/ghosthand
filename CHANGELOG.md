# Changelog

All notable changes are listed here. Versions follow [Semantic Versioning](https://semver.org).

## 1.0.0 — unreleased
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
