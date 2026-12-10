# Security

## Reporting a vulnerability
Please report privately through this repository's **Security** tab → **Report a vulnerability**. Do not open a
public issue for a security problem. If that button is missing, open an issue titled "Security contact" with no
details, and you will get a private channel. Expect an acknowledgement within a week; fixes are released as soon as they
are ready, with credit if you want it.

Supported: the latest release only.

## What ghosthand protects against
ghosthand lets an AI assistant operate macOS apps. Its safety model assumes the assistant (the model) may be
wrong or manipulated, for example by text on a web page, and limits what it can do through the UI:

- **The user decides which apps.** An app is controlled only after the user allows it in a dialog shown by
  ghosthand itself, which the assistant cannot answer (ghosthand never acts on its own windows, and its keys
  go only to the target app). Escape answers "Don't Allow", Return answers nothing, and the allow buttons work only after 1 second.
  No answer in 55 seconds counts as no. After an allow, the call stops without acting, and the assistant
  makes it again (a call cut off by the client's time limit would otherwise be retried and run twice).
- **The allowlist can't be widened from the UI.** Each line of `~/.config/ghosthand/allow` carries an HMAC
  signature made with a key kept in the login Keychain; a line without a valid signature does not count.
  Only the dialog signs lines. If the key goes missing, a new one is made and no existing line counts.
- **Never controlled:** a built-in list of known password managers and security prompts, terminals, editors
  and IDEs with a built-in terminal, Script Editor / Automator / Shortcuts, System Settings and AI assistant
  apps (`hardBlocked` in `Sources/GhosthandCore/GhosthandCore.swift`). An app missing from the list, or with
  no bundle id, is not covered: keep that in mind before "Allow All Apps".
- **Credentials:** password fields are never read, typed into, pressed or focused.
- **System commands:** quit, log out, force quit, app switching, the Apple menu, the Services menu and
  keyboard access to the menu bar or Dock are refused, as keys and as menu items.
- **The user's own work:** keys, focus changes and menu commands never reach a window other than the one the
  assistant works in while the user is in that app; if the target app brings itself forward, focus returns.
- **Cleanup:** windows that appeared during the assistant's actions while you were not in that app are closed;
  an app it launched is quit unless you have gone to it yourself, it did not answer, or a window other than
  the assistant's and those it showed at launch is open in it. These are normal close and quit requests: the app itself decides what to do
  with unsaved work.

## What it does not protect against
- **Anything an allowed app can do.** If you allow a browser or a mail app, the assistant can send, post or
  buy there. Allow only what the task needs, and use your assistant's own confirmation settings.
- **Other tools of the assistant.** A shell tool, for example, is outside ghosthand: it could edit files,
  including the allowlist (the signature check then refuses those lines) or remove the Keychain key. Running
  inside the app that has Accessibility permission (your terminal, for example), it could also script clicks
  (`osascript`), on ghosthand's dialog or on any app directly; ghosthand cannot stop that. Its dialog keeps
  ghosthand's own tools from granting themselves anything.
- **The MCP client's configuration.** Whoever can edit it can change the command ghosthand runs as, or set
  `GHOSTHAND_ALLOW_FILE` (meant for tests: an allowlist read without signatures, and no dialog) or
  `GHOSTHAND_ASK=0`. Keep that configuration under your control.
- **Private APIs.** Finding windows on other Spaces uses private macOS functions; a macOS update can change them.
- **Screen content.** `screenshot` returns an image of one window; whatever it shows reaches the assistant.

## Files and data
- `~/.config/ghosthand/allow`: the allowlist (your names, with signatures).
- Login Keychain item `ghosthand.allowlist`: the signing key.
- `~/Library/Caches/ghosthand/<app>.txt` (mode 600): the latest full tree read from each app.
- ghosthand sends nothing over the network; what it reads goes only to the MCP client that runs it.
