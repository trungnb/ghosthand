# Privacy

ghosthand runs entirely on your Mac. It has no server, account, telemetry or analytics, and it makes no network
connections of its own.

**What it reads.** When your AI assistant calls one of its tools, ghosthand reads the accessibility tree of the
app named in the call (and, for `screenshot`, the pixels of one of its windows). It reads only apps you have
allowed in its permission dialog, never the apps on its built-in list (password managers and security prompts,
terminals, scripting tools, code editors with a terminal, System Settings, AI assistants), and nothing when no
tool is called.

**Where that goes.** The result of each call goes back to the AI client that started ghosthand (Claude Code,
for example), which sends it to its model like any other tool result. What happens to it there is governed by
that client's and model provider's privacy terms, not by ghosthand.

**What it stores, on your Mac only.**
- `~/.config/ghosthand/allow`: the apps you allowed, each line signed with a key kept in your login Keychain
  (item `ghosthand.allowlist`).
- `~/Library/Caches/ghosthand/<app>.txt`: the latest full UI tree read from each app, readable by your user only
  and overwritten on the next read. Delete the folder at any time.
- Screenshots: a temporary file, deleted as soon as it has been read.
- Plugin install only: the compiled server and its build log, in `~/.claude/plugins/data/<plugin id>/`.

**Removing it.** Remove the server from your client (or uninstall the plugin), then delete the files above and
the Keychain item.

Questions: open an issue at https://github.com/trungnb/ghosthand/issues. Security reports: see
[SECURITY.md](SECURITY.md).
