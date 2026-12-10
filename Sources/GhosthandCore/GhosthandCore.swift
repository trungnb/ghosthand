// Pure logic for ghosthand: no OS calls, unit-tested.
import Foundation

/// An element as read from the accessibility API, before pruning.
public struct RawNode {
  public var id: String, role: String, title: String?, value: String?
  public var actions: [String], flags: [String], children: [RawNode]
  public init(id: String, role: String, title: String?, value: String?, actions: [String],
              flags: [String], children: [RawNode]) {
    (self.id, self.role, self.title, self.value) = (id, role, title, value)
    (self.actions, self.flags, self.children) = (actions, flags, children)
  }
}

/// One line of the text tree. `id` is stable for the element's lifetime.
public struct Node: Equatable {
  public var id: String, depth: Int, role: String, title: String?, value: String?
  public var actions: [String], flags: [String]
  public init(id: String, depth: Int, role: String, title: String?, value: String?,
              actions: [String], flags: [String]) {
    (self.id, self.depth, self.role, self.title, self.value) = (id, depth, role, title, value)
    (self.actions, self.flags) = (actions, flags)
  }
}

// MARK: - Tree text

/// Roles never worth a line.
let noiseRoles: Set = ["AXScrollBar", "AXValueIndicator", "AXGrowArea", "AXRuler"]
/// Layout-only roles: without a label they are dropped and their children promoted.
let containerRoles: Set = ["AXGroup", "AXUnknown", "AXSplitGroup", "AXScrollArea", "AXLayoutArea",
                           "AXLayoutItem", "AXSection", "AXGenericElement", "AXMenu"]
/// Actions implied by the role (every menu item can be picked or cancelled, every window raised): not worth listing.
let defaultActions: Set = ["AXPress", "AXPick", "AXCancel", "AXRaise", "AXShowDefaultUI", "AXShowAlternateUI", "AXScrollToVisible",
                           "AXScrollLeftByPage", "AXScrollRightByPage", "AXScrollUpByPage", "AXScrollDownByPage"]
let decorRoles: Set = ["AXStaticText", "AXImage"]

/// Depth-first list of the meaningful elements, anonymous containers collapsed.
public func flatten(_ root: RawNode) -> [Node] {
  var out: [Node] = []
  func walk(_ n: RawNode, _ depth: Int, _ web: Bool) {
    if noiseRoles.contains(n.role) { return }
    // In a page every element offers a context menu: not worth listing, and it would keep layout groups.
    let web = web || n.role == "AXWebArea"
    // A menu separator: an untitled, disabled item.
    if n.role == "AXMenuItem", n.title?.isEmpty ?? true, n.children.isEmpty, n.flags.contains("disabled") { return }
    var n = n
    if web { n.actions.removeAll { $0 == "AXShowMenu" } }
    if n.title?.isEmpty == true { n.title = nil }  // pages give layout groups "" rather than no label
    if n.value?.isEmpty == true { n.value = nil }
    // An unlabeled element whose children are only text/images: their text becomes its label.
    if n.title == nil, n.value == nil, !n.children.isEmpty, !decorRoles.contains(n.role),
       n.children.allSatisfy({ decorRoles.contains($0.role) && $0.children.isEmpty }) {
      n.title = n.children.lazy.compactMap { $0.role == "AXStaticText" ? ($0.value ?? $0.title) : nil }
        .first { !$0.isEmpty }
      if n.title != nil { n.children = [] }
    }
    let anonymous = (containerRoles.contains(n.role) || web && n.role == "AXList") && n.title == nil && n.value == nil
      && n.actions.allSatisfy(defaultActions.contains) && !n.flags.contains { $0 == "focused" || $0 == "selected" }
    if anonymous { return n.children.forEach { walk($0, depth, web) } }
    out.append(Node(id: n.id, depth: depth, role: n.role, title: n.title, value: n.value,
                    actions: n.actions, flags: n.flags))
    n.children.forEach { walk($0, depth + 1, web) }
  }
  walk(root, 0, false)
  return out
}

/// "AXShowMenu" → "ShowMenu"; a custom action ("Name:Copy\nTarget:…") → "Copy".
public func actionLabel(_ a: String) -> String {
  if a.hasPrefix("Name:") { return String(a.dropFirst(5).prefix { $0 != "\n" }) }
  return short(a)
}

func short(_ role: String) -> String { role.hasPrefix("AX") ? String(role.dropFirst(2)) : role }

func escape(_ s: some StringProtocol) -> String {
  s.replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\"", with: "\\\"")
}

func quote(_ s: String, max: Int = 80) -> String {
  let flat = escape(s)
  return "\"" + (flat.count > max ? flat.prefix(max) + "…" : flat) + "\""
}

/// Both values of a changed field, quoted around what changed (15 characters of context each side, a long
/// change shown by its start and end), so typing or an edit deep in a long text stays visible.
func excerpts(_ old: String, _ new: String, max: Int = 80) -> (old: String, new: String) {
  let o = Array(old), n = Array(new)
  var pre = 0
  while pre < min(o.count, n.count), o[pre] == n[pre] { pre += 1 }
  var suf = 0
  while suf < min(o.count, n.count) - pre, o[o.count - 1 - suf] == n[n.count - 1 - suf] { suf += 1 }
  func window(_ c: [Character]) -> String {
    if c.count <= max { return quote(String(c), max: Int.max) }
    let from = Swift.max(0, pre - 15), to = Swift.min(c.count, c.count - suf + 15)
    let changed = c[from..<to]
    let body = changed.count <= max ? String(changed)
      : String(changed.prefix(max / 2)) + "…" + String(changed.suffix(max / 2))
    return "\"" + (from > 0 ? "…" : "") + escape(body) + (to < c.count ? "…" : "") + "\""
  }
  return (window(o), window(n))
}

/// `  [e3] TextField "Name" = "Bob" {focused} (ShowMenu)`
public func line(_ n: Node) -> String { line(n, full: false) }
/// `full`: titles and values whole, not cut at 80 characters (reading text, e.g. a web page).
public func line(_ n: Node, full: Bool) -> String {
  String(repeating: "  ", count: n.depth) + "[\(n.id)] " + body(n, max: full ? Int.max : 80)
}

func body(_ n: Node, quotedValue: String? = nil, max: Int = 80) -> String {
  var s = short(n.role)
  if let t = n.title, !t.isEmpty { s += " " + quote(t, max: max) }
  if let v = n.value, !v.isEmpty { s += " = " + (quotedValue ?? quote(v, max: max)) }
  if !n.flags.isEmpty { s += " {" + n.flags.joined(separator: ",") + "}" }
  let extra = n.actions.filter { !defaultActions.contains($0) }.map(actionLabel)
  if !extra.isEmpty { s += " (" + extra.joined(separator: ",") + ")" }
  return s
}

// MARK: - Diff

public struct Diff {
  public var added: [Node] = [], removed: [Node] = [], changed: [(old: Node, new: Node)] = []
  public var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty }
}

/// Compares by id; a pure depth move is not a change.
public func diff(old: [Node], new: [Node]) -> Diff {
  let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
  let after = Set(new.map(\.id))
  var d = Diff()
  for n in new {
    guard let o = before[n.id] else { d.added.append(n); continue }
    var moved = o
    moved.depth = n.depth
    if moved != n { d.changed.append((o, n)) }
  }
  d.removed = old.filter { !after.contains($0.id) }
  return d
}

public func formatDiff(_ d: Diff) -> String {
  if d.isEmpty { return "(no change)" }
  let what = { (o: Node, n: Node) -> String in
    var was: [String] = []
    if o.title != n.title { was.append(quote(o.title ?? "")) }
    if o.value != n.value { was.append("= " + excerpts(o.value ?? "", n.value ?? "").old) }
    if o.flags != n.flags { was.append("{" + o.flags.joined(separator: ",") + "}") }
    return was.isEmpty ? "" : " (was " + was.joined(separator: " ") + ")"
  }
  return (d.added.map { "+ [\($0.id)] " + body($0) }
    + d.removed.map { "- [\($0.id)] " + body($0) }
    + d.changed.map { c in
      // Only a changed value is cut around the change; an unchanged one shows its start like any other.
      let v = c.old.value == c.new.value ? nil : excerpts(c.old.value ?? "", c.new.value ?? "").new
      return "~ [\(c.new.id)] " + body(c.new, quotedValue: v) + what(c.old, c.new)
    })
    .joined(separator: "\n")
}

// MARK: - Output size

/// Cuts `text` to at most `bytes` UTF-8 bytes on a line boundary.
public func cap(_ text: String, bytes: Int) -> (String, Bool) {
  if text.utf8.count <= bytes { return (text, false) }
  var out = "", used = 0
  for l in text.split(separator: "\n", omittingEmptySubsequences: false) {
    let cost = l.utf8.count + (out.isEmpty ? 0 : 1)
    if used + cost > bytes { break }
    out += (out.isEmpty ? "" : "\n") + l
    used += cost
  }
  return (out, true)
}

/// Elements whose role (with or without "AX"), title or value contains `query`; flattened to depth 0.
public func filter(_ nodes: [Node], query: String) -> [Node] {
  let q = query.lowercased()
  return nodes.filter { n in
    [n.role, short(n.role), n.title ?? "", n.value ?? ""].contains { $0.lowercased().contains(q) }
  }.map { var n = $0; n.depth = 0; return n }
}

// MARK: - Keys

/// CGEventFlags raw values.
public enum KeyFlag {
  public static let shift: UInt64 = 0x20000, control: UInt64 = 0x40000
  public static let option: UInt64 = 0x80000, command: UInt64 = 0x100000
}

public struct KeyCombo: Equatable { public var code: UInt16, flags: UInt64 }

public struct InputError: Error, CustomStringConvertible {
  public let description: String
  public init(_ d: String) { description = d }
}

/// ANSI virtual key codes (same table as claude-background-control, MIT).
let keyCodes: [String: UInt16] = [
  "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
  "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
  "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
  "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
  ".": 47, "`": 50, "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
  "escape": 53, "esc": 53, "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116,
  "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
  "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101,
  "f10": 109, "f11": 103, "f12": 111,
]

let modifiers: [String: UInt64] = [
  "cmd": KeyFlag.command, "command": KeyFlag.command, "super": KeyFlag.command,
  "shift": KeyFlag.shift, "opt": KeyFlag.option, "option": KeyFlag.option, "alt": KeyFlag.option,
  "ctrl": KeyFlag.control, "control": KeyFlag.control,
]

/// "cmd+shift+t", "Return", "cmd++" (plus is the "=" key).
public func parseCombo(_ s: String) throws -> KeyCombo {
  var parts = s.lowercased().split(separator: "+", omittingEmptySubsequences: false)
    .map { $0.trimmingCharacters(in: .whitespaces) }
  if parts.count > 2, parts.suffix(2) == ["", ""] { parts.removeLast(2); parts.append("=") }
  let key = parts.removeLast()
  var flags: UInt64 = 0
  for m in parts {
    guard let f = modifiers[m] else { throw InputError("Unknown modifier \"\(m)\". Use cmd, shift, opt, ctrl.") }
    flags |= f
  }
  guard let code = keyCodes[key] else { throw InputError("Unknown key \"\(key)\" in \"\(s)\".") }
  return KeyCombo(code: code, flags: flags)
}

/// Quit, log out, force quit and app switching never go out.
public func isBlocked(_ k: KeyCombo) -> Bool {
  let cmd = k.flags & KeyFlag.command != 0, opt = k.flags & KeyFlag.option != 0
  let ctrl = k.flags & KeyFlag.control != 0
  return (cmd && k.code == 12) || (cmd && k.code == 48)  // quit, log out; app switcher
    || (cmd && opt && k.code == 53) || (cmd && opt && k.code == 4)  // force quit; hide others
    || (cmd && k.flags & KeyFlag.shift != 0 && k.code == 44)  // Help search: reaches Apple-menu items
    // ctrl+F1–F8: keyboard access (menu bar, Dock, next window, status menus); ctrl+arrows: Spaces, Mission Control
    || (ctrl && [122, 120, 99, 118, 98, 100, 123, 124, 125, 126].contains(k.code))
}

// MARK: - Coordinates and allowlist

/// Maps x, y in 0...1000 over a window to screen points.
public func toScreen(x: Double, y: Double, bounds: (x: Double, y: Double, w: Double, h: Double))
  throws -> (x: Double, y: Double) {
  guard (0...1000).contains(x), (0...1000).contains(y) else {
    throw InputError("x and y are 0...1000 over the window screenshot; got (\(x), \(y)).")
  }
  return (bounds.x + x / 1000 * bounds.w, bounds.y + y / 1000 * bounds.h)
}

/// `list` holds app names or bundle ids (case-insensitive); "*" allows every app.
public func isAllowed(name: String, bundleID: String?, list: [String]) -> Bool {
  if isHardBlocked(bundleID) { return false }
  let want = Set([name, bundleID ?? ""].map { $0.lowercased() })
  return list.contains { $0 == "*" || want.contains($0.lowercased()) }
}

/// A menu item's shortcut as a combo, from AXMenuItemCmdChar / CmdGlyph / CmdModifiers
/// (modifiers: 0 = cmd, +1 shift, +2 option, +4 control, +8 no cmd; glyph 27 = Esc).
public func menuCombo(char: String?, glyph: Int?, modifiers: Int) -> KeyCombo? {
  guard let key = char.map({ $0.lowercased() }) ?? (glyph == 27 ? "esc" : nil),
        let code = keyCodes[key] else { return nil }
  var flags: UInt64 = modifiers & 8 == 0 ? KeyFlag.command : 0
  if modifiers & 1 != 0 { flags |= KeyFlag.shift }
  if modifiers & 2 != 0 { flags |= KeyFlag.option }
  if modifiers & 4 != 0 { flags |= KeyFlag.control }
  return KeyCombo(code: code, flags: flags)
}

/// Whether pressing this element opens a menu: a menu bar item, or a menu item with a submenu
/// (an AXMenu child). Other children (a web page's menu item holds its label as text) do not count.
public func opensMenu(role: String, childRoles: [String]) -> Bool {
  role == "AXMenuBarItem" || (role == "AXMenuItem" && childRoles.contains("AXMenu"))
}

/// Allowlist file lines: text before `#`, trimmed; blank and comment-only lines dropped.
public func parseAllowList(_ text: String) -> [String] {
  text.split(whereSeparator: \.isNewline).map { l in
    l[..<(l.firstIndex(of: "#") ?? l.endIndex)].trimmingCharacters(in: .whitespaces)
  }.filter { !$0.isEmpty }
}

/// What an element showed when a ref was handed out; a different one later means the app reused the
/// element object for other content. `text` is the row/cell's own text (rows have no title).
public func signature(role: String, title: String?, desc: String?, text: String?) -> String {
  [role, title ?? "", desc ?? "", text ?? ""].joined(separator: "\u{1F}")
}

/// Tab, return, escape… typed as key events would move focus or trigger buttons.
public func hasControlCharacters(_ s: String) -> Bool {
  s.unicodeScalars.contains { $0.properties.generalCategory == .control }  // Cc only: not ZWJ (Cf)
}

/// A Services shortcut (NSKeyEquivalent): Command implied, an uppercase letter implies Shift;
/// prefixes @ cmd, $ shift, ~ option, ^ control. Shifted symbols use the US layout.
public func serviceCombo(_ keyEquivalent: String) -> KeyCombo? {
  var flags = KeyFlag.command, key = Substring(keyEquivalent)
  let mods: [Character: UInt64] = ["@": KeyFlag.command, "$": KeyFlag.shift, "~": KeyFlag.option, "^": KeyFlag.control]
  while key.count > 1, let f = mods[key.first!] { flags |= f; key = key.dropFirst() }
  guard key.count == 1, let ch = key.first else { return nil }
  let shifted: [Character: String] = ["*": "8", "!": "1", "@": "2", "#": "3", "%": "5", "&": "7", "(": "9", ")": "0",
                                      "+": "=", "?": "/", ":": ";", "\"": "'", "<": ",", ">": ".", "_": "-"]
  if ch.isUppercase || shifted[ch] != nil { flags |= KeyFlag.shift }
  guard let code = keyCodes[shifted[ch] ?? ch.lowercased()] else { return nil }
  return KeyCombo(code: code, flags: flags)
}

/// Every Services shortcut in `pbs -dump` output. It looks like an old-style property list but isn't one
/// (NSUUID prints as `{length = 20, bytes = 0x…}`), so read just the `NSKeyEquivalent = { default = X; }` blocks.
public func serviceCombos(pbsDump: String) -> [KeyCombo] {
  let re = try! NSRegularExpression(pattern: #"NSKeyEquivalent\s*=\s*\{\s*default\s*=\s*(?:"((?:[^"\\]|\\.)*)"|([^\s;"]+))\s*;"#)
  let ns = pbsDump as NSString
  return re.matches(in: pbsDump, range: NSRange(location: 0, length: ns.length)).compactMap { m in
    let r = m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range(at: 2)
    let unescaped = ns.substring(with: r).replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
    return serviceCombo(unescaped)
  }
}

// MARK: - Settling after actions

public enum Settle: Equatable { case wait, read, compare }

/// What to do `elapsed` s after actions, when the app's last change notification came `quiet` s ago (nil:
/// none yet). `read`: it went quiet for 80 ms, take one snapshot. `compare`: no notification within 150 ms
/// (an app that doesn't post them, or nothing changed) or still posting after 400 ms (a clock, a progress
/// bar), so compare successive reads instead.
public func settleStep(elapsed: Double, quiet: Double?) -> Settle {
  if let quiet, quiet >= 0.08 { return .read }
  return elapsed >= (quiet == nil ? 0.15 : 0.4) ? .compare : .wait
}

/// Seconds the app has been quiet: since its last notification or the end of the actions, whichever is later
/// (input sent with postToPid is handled after the action returned). nil: no notification since the actions began.
public func quietTime(now: Double, lastNote: Double?, since: Double, ended: Double) -> Double? {
  guard let lastNote, lastNote >= since else { return nil }
  return now - max(lastNote, ended)
}

/// The label an element is known by: its title, else the text its children show.
/// `title` is what the AX read returned, which may be an error value rather than a string.
public func label(_ title: Any?, or derived: String?) -> String? {
  guard let t = title as? String, !t.isEmpty else { return derived }
  return t
}

/// Whether a key can move keyboard focus or open something (tab, return, escape, space, arrows, shortcuts);
/// plain characters and delete typed into a field cannot.
public func mayMoveFocus(_ k: KeyCombo) -> Bool {
  let command: UInt64 = 1 << 20, control: UInt64 = 1 << 18, option: UInt64 = 1 << 19
  if k.flags & (command | control | option) != 0 { return true }
  let printable = (0...51).contains(Int(k.code)) && ![36, 48, 49].contains(k.code)  // not return, tab, space
  return !printable
}

/// Apps never controlled, whatever the allowlist says: password stores and security prompts, terminals
/// and scripting tools (they would run anything outside the assistant's own permission checks), System Settings,
/// and AI assistant apps (their permission prompts are the user's).
public let hardBlocked: Set<String> = [
  "com.apple.keychainaccess", "com.apple.passwords", "com.apple.securityagent", "com.apple.loginwindow",
  "com.agilebits.onepassword7", "com.1password.1password", "com.bitwarden.desktop",
  "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty",
  "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
  "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts",
  "com.apple.systempreferences",
  // Apps that run AI assistants (bundle ids read from installed copies; com.openai.chat, earlier ChatGPT builds, is
  // not installed here).
  "com.anthropic.claudefordesktop", "com.anthropic.claude-code", "com.openai.codex", "com.google.antigravity",
  "com.google.antigravity-ide", "com.google.geminimacos", "com.github.githubapp", "com.openai.chat",
  // Editors with a built-in terminal.
  "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.todesktop.230313mt7fbt9", "com.exafunction.windsurf",
  "dev.zed.zed", "dev.zed.zed-preview", "com.vscodium", "com.apple.dt.xcode", "com.google.android.studio",
]

public func isHardBlocked(_ bundleID: String?) -> Bool {
  bundleID.map { hardBlocked.contains($0.lowercased()) || $0.lowercased().hasPrefix("com.jetbrains.") } ?? false
}

/// Allowlist lines as (entry, whether its "# ok:<signature>" matches). The signature is made by the permission
/// dialog with a key only ghosthand holds, so an entry written any other way (an editor driven by the model)
/// does not count until the user confirms it in the dialog.
private func allowLines(_ text: String, sign: (String) -> String) -> [(String, Bool)] {
  text.split(whereSeparator: \.isNewline).compactMap { l in
    let hash = l.firstIndex(of: "#") ?? l.endIndex
    let entry = l[..<hash].trimmingCharacters(in: .whitespaces)
    guard !entry.isEmpty else { return nil }
    let comment = hash < l.endIndex ? l[l.index(after: hash)...].trimmingCharacters(in: .whitespaces) : ""
    let sig = comment.split(separator: " ").first.flatMap { $0.hasPrefix("ok:") ? String($0.dropFirst(3)) : nil }
    return (entry, sig == sign(entry))
  }
}

public func trustedEntries(_ text: String, sign: (String) -> String) -> [String] {
  allowLines(text, sign: sign).filter(\.1).map(\.0)
}

public func untrustedEntries(_ text: String, sign: (String) -> String) -> [String] {
  allowLines(text, sign: sign).filter { !$0.1 }.map(\.0)
}

public func signedLine(_ entry: String, note: String, sign: (String) -> String) -> String {
  "\(entry)  # ok:\(sign(entry)) \(note)"
}

// MARK: - Reading text

/// Inline content of a page: runs of these read as one sentence.
let inlineRoles: Set = ["AXStaticText", "AXLink", "AXImage"]
/// Structure that adds nothing to reading: walked through without a line.
let passRoles = containerRoles.union(["AXWebArea", "AXList", "AXTable", "AXRow", "AXCell", "AXColumn", "AXOutline"])

/// The tree as reading text: each paragraph one line with its links inline as [text](ref), headings as "# text",
/// other elements (buttons, fields, windows) as their usual line without indentation.
public func readLines(_ root: RawNode) -> [String] {
  var out: [String] = []
  func plain(_ n: RawNode) -> String {
    n.role == "AXStaticText" ? (n.value ?? n.title ?? "") : n.children.map(plain).joined()
  }
  func inline(_ n: RawNode) -> String {
    switch n.role {
    case "AXStaticText": return n.value ?? n.title ?? ""
    case "AXLink":
      let t = n.title.flatMap { $0.isEmpty ? nil : $0 } ?? plain(n)
      return "[\(tidy(t))](\(n.id))"
    case "AXImage": return n.title.flatMap { $0.isEmpty ? nil : "[image: \($0)]" } ?? ""
    default: return n.children.map(inline).joined()
    }
  }
  /// A container holding only inline content: one paragraph.
  func paragraph(_ n: RawNode) -> Bool {
    containerRoles.contains(n.role) && !n.children.isEmpty
      && n.children.allSatisfy { inlineRoles.contains($0.role) || paragraph($0) }
  }
  func emit(_ s: String) { let t = tidy(s); if !t.isEmpty { out.append(t) } }
  func walk(_ n: RawNode, _ web: Bool) {
    if noiseRoles.contains(n.role) { return }
    let web = web || n.role == "AXWebArea"
    if n.role == "AXHeading" {
      let level = min(max(Int(n.value ?? "") ?? 2, 1), 6)
      let t = tidy(n.children.isEmpty ? (n.title ?? "") : n.children.map(inline).joined())
      if !t.isEmpty { out.append(String(repeating: "#", count: level) + " " + t) }
      return
    }
    if paragraph(n) { return emit(inline(n)) }
    if passRoles.contains(n.role) {
      var run = ""
      for c in n.children {
        if inlineRoles.contains(c.role) { run += inline(c); continue }
        emit(run)
        run = ""
        walk(c, web)
      }
      return emit(run)
    }
    if inlineRoles.contains(n.role) { return emit(inline(n)) }
    let decor = !n.children.isEmpty && n.children.allSatisfy { decorRoles.contains($0.role) }
    let title = n.title ?? (decor ? tidy(plain(n)) : nil)
    let shown = Node(id: n.id, depth: 0, role: n.role, title: title, value: n.value,
                     actions: web ? n.actions.filter { $0 != "AXShowMenu" } : n.actions, flags: n.flags)
    out.append("[\(n.id)] " + body(shown))
    if !decor { n.children.forEach { walk($0, web) } }
  }
  walk(root, false)
  return out
}

/// Whitespace runs as one space, trimmed.
func tidy(_ s: String) -> String {
  s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// The diff, or for a change too large to list (a new page or window) its size and the new windows and headings.
public func briefDiff(_ d: Diff, limit: Int) -> String {
  let total = d.added.count + d.removed.count + d.changed.count
  if total <= limit { return formatDiff(d) }
  let key: Set = ["AXWindow", "AXSheet", "AXWebArea", "AXHeading"]
  let shown = d.added.filter { key.contains($0.role) }.prefix(6).map { "+ [\($0.id)] " + body($0) }
  return (["Large change: +\(d.added.count) -\(d.removed.count) ~\(d.changed.count) (a new page, window or view)."]
    + shown + ["Read it with snapshot: read: true for a page, or find."]).joined(separator: "\n")
}

// MARK: - MCP protocol versions

/// Versions where each request carries its version in _meta (no handshake).
public let modernVersions = ["2026-07-28"]
/// Versions with an initialize handshake, newest first.
public let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

public enum Era: Equatable { case legacy, modern(String), unsupported(String) }

/// How to serve a request: a version in _meta picks a modern version (or is refused if unknown);
/// no version, or a legacy one, follows the initialize handshake's rules.
public func requestEra(_ params: [String: Any]) -> Era {
  guard let meta = params["_meta"] as? [String: Any],
        let v = meta["io.modelcontextprotocol/protocolVersion"] as? String else { return .legacy }
  if modernVersions.contains(v) { return .modern(v) }
  return legacyVersions.contains(v) ? .legacy : .unsupported(v)
}

/// The version answered to initialize: the client's if known, else the newest legacy one.
public func initializeVersion(_ requested: String?) -> String {
  requested.flatMap { legacyVersions.contains($0) ? $0 : nil } ?? legacyVersions[0]
}

// MARK: - Cleanup decisions

/// Whether new windows of an app the assistant launched count as shown at launch (restored, possibly the user's).
public func shownAtLaunch(secondsSinceLaunch: Double?) -> Bool { secondsSinceLaunch.map { $0 < 5 } ?? false }

/// Whether an app the assistant launched may be quit: the user is not in it and has not used it since, its window
/// list was read (`openNow` nil = not read), and every open window is the assistant's or was shown at launch (a
/// normal quit keeps those for next time).
public func mayQuitLaunched(launched: Bool, userInApp: Bool, userUsedIt: Bool, openNow: Set<UInt32>?,
                            ours: Set<UInt32>, shownAtLaunch: Set<UInt32>) -> Bool {
  guard launched, !userInApp, !userUsedIt, let openNow else { return false }
  return openNow.subtracting(ours).subtracting(shownAtLaunch).isEmpty
}

// MARK: - JSON-RPC

/// A request id MCP accepts: a string or an integer (never null, a boolean or a fraction).
public func isRequestID(_ v: Any) -> Bool {
  if v is String { return true }
  guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
  return n.doubleValue == n.doubleValue.rounded()
}

// MARK: - Partial reads, waiting, picking by label

/// The most elements and the deepest level one snapshot reads.
public let maxElements = 4000, maxDepth = 60

/// Why a snapshot is incomplete, for its header ("" when complete).
public func partialNote(timedOut: Bool, capped: Bool) -> String {
  var why: [String] = []
  if timedOut { why.append("the app answered too slowly") }
  if capped { why.append("stopped at \(maxElements) elements or \(maxDepth) levels") }
  return why.isEmpty ? "" : " (partial: \(why.joined(separator: "; ")); narrow with window or within)"
}

/// Where waiting for an element stands after one read.
public enum Expect: Equatable { case met, waiting, unconfirmed }

/// `matches`: elements matching what is waited for in the latest read. An element seen is real even in a partial
/// read; its absence from a partial read proves nothing, so "gone" stays unconfirmed.
public func expectState(matches: Int, gone: Bool, partial: Bool) -> Expect {
  if gone { return matches > 0 ? .waiting : (partial ? .unconfirmed : .met) }
  return matches > 0 ? .met : .waiting
}

/// Roles press_text never picks: text, headings and layout.
let unpressableRoles: Set = ["AXStaticText", "AXHeading", "AXImage", "AXGroup", "AXWindow", "AXWebArea",
                             "AXScrollArea", "AXSplitter", "AXToolbar", "AXTabGroup", "AXUnknown"]

func labelKey(_ s: String) -> String {
  s.precomposedStringWithCanonicalMapping.lowercased()
    .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
}

/// Elements whose label is exactly `text` (case, spacing and Unicode form ignored; never a substring), of `role`
/// when given (with or without "AX"), never text, headings or containers.
public func textMatches(_ nodes: [Node], text: String, role: String?) -> [Node] {
  let want = labelKey(text)
  guard !want.isEmpty else { return [] }
  let r = role.map { $0.hasPrefix("AX") ? $0 : "AX" + $0 }
  return nodes.filter { n in
    !unpressableRoles.contains(n.role) && (r == nil || n.role == r) && labelKey(n.title ?? "") == want
  }
}
