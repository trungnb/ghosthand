// ghosthand: MCP stdio server that drives macOS apps through the accessibility tree.
// Usage: ghosthand (MCP over stdio) | ghosthand call <tool> '<json args>' (one call, for scripts and debugging)
//        | ghosthand --version
import AppKit
import GhosthandCore

let ghosthandVersion = "1.0.1"
let maxBytes = 32 * 1024
let cacheDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/ghosthand")

let instructions = """
  Drive macOS apps by their accessibility tree, in the background (the user keeps working).
  1. snapshot an app: one element per line, each with a ref like [e14]. Refs stay valid while the element lives.
  2. act with one or more actions on refs; it returns a diff of what changed (+ added, - removed, ~ changed).
     Batch predictable steps (set a field, press a button) in one call. Give act expect: a text the result
     shows, and it waits for exactly that and returns those lines with their refs (no snapshot needed after).
     press_text presses the one element labelled exactly so once it appears (a menu item, a dialog button), so
     open a menu, pick an item and confirm fit in one act.
  3. Menu commands: act {"menu": ["File", "New"]}, or snapshot with menubar: true.
  4. Only when the tree lacks the target (canvas, games): screenshot, then act {"click": [x, y]} with x,y in
     0...1000 over that image (an accessibility press at that point, never the user's mouse).
  5. Work beside the user in a browser or any multi-window app in a window of your own: open one (e.g. menu
     File > New Window: act's reply shows it as + Window … {#id}), and pass window "#id" on every call; the
     user's windows stay untouched.
     Web pages are in the tree. Go to a URL: set the address field, then action Confirm on it (no Confirm:
     key return with that ref), with expect set to a text the new page shows. Read a page with snapshot
     read: true (paragraphs whole, links as [text](ref)); in the same call, wait_for waits first, find keeps
     only some lines, within: "eN" reads only that part of the page (faster on big pages).
     Never use screenshot for web pages. Elsewhere text is cut at 80 characters; find shows matches whole.
  6. When finished with an app, call done: it closes the windows you opened (or quits an app you launched).
  Never repeat a failing action: follow the hint in its error. Stop once the result is visible in the tree.
  """

// MARK: - Tools

struct Tool { let name: String, description: String, schema: [String: Any], run: ([String: Any]) throws -> [[String: Any]] }

func text(_ s: String) -> [[String: Any]] { [["type": "text", "text": s]] }
func prop(_ type: String, _ d: String) -> [String: Any] { ["type": type, "description": d] }
func object(_ props: [String: Any], required: [String] = []) -> [String: Any] {
  // No empty "required": older (draft-04) validators reject it.
  required.isEmpty ? ["type": "object", "properties": props] : ["type": "object", "properties": props, "required": required]
}

let appProp = prop("string", "App name, bundle id or pid. Launched in the background if not running.")
/// One act action: one of the verbs, with the fields it uses (see act's description).
let actionSchema: [String: Any] = object([
  "press": prop("string", "Ref to press."), "set": prop("string", "Ref whose value to replace."),
  "value": prop("string", "With set: the new value."), "type": prop("string", "Text to insert at the caret."),
  "ref": prop("string", "With type or key: the target ref (optional)."), "key": prop("string", "Key combo, e.g. cmd+s."),
  "times": prop("integer", "With key: how many times."), "select": prop("string", "Ref of the text to select in."),
  "text": prop("string", "With select: the text."), "cursor": prop("string", "With select: before or after."),
  "action": prop("string", "Ref for a secondary action."), "name": prop("string", "With action: its name."),
  "focus": prop("string", "Ref to focus."), "scroll": prop("string", "Ref to scroll."),
  "direction": prop("string", "With scroll: up, down, left or right."), "pages": prop("number", "With scroll: pages."),
  "menu": ["type": "array", "items": ["type": "string"], "description": "Menu bar path, e.g. [\"File\", \"Save…\"]."],
  "click": ["type": "array", "items": ["type": "number"], "description": "[x, y] in 0...1000 over the last screenshot."],
  "right": prop("boolean", "With click: right click."), "count": prop("integer", "With click: click count."),
  "foreground": prop("boolean", "With click: a real mouse click (only with GHOSTHAND_FOREGROUND=1)."),
  "press_text": prop("string", "Exact label of the one element to press, waited for until it appears."),
  "role": prop("string", "With press_text: only elements of this role, e.g. MenuItem or Button."),
  "timeout": prop("number", "With press_text: seconds to wait for it (default 5; all waits of one call end within about 35 s)."),
])
let windowProp = prop("string", "Window: omitted = focused, \"all\", \"#id\" (the {#id} on its Window line; " +
                     "stable while it is open), a 1-based number, or part of its title.")

func str(_ a: [String: Any], _ k: String) -> String? { a[k] as? String }
func app(_ a: [String: Any]) throws -> NSRunningApplication {
  guard let q = str(a, "app") else { throw Fail("Pass app.") }
  Prof.last = Date()
  let ap = try resolveApp(q)
  Opened.used(ap.processIdentifier)
  Prof.mark("resolveApp")
  Waker.start(ap)  // stopped when the call ends
  Prof.mark("Waker.start")
  let window = str(a, "window")
  DispatchQueue.main.async { Badge.mark(ap, window) }  // after the reply: the indicator never delays a call
  return ap
}

/// Writes the full tree (user-only file) and returns the capped text.
func render(_ app: NSRunningApplication, _ header: String, _ body: String, full: String? = nil) -> String {
  let name = (app.bundleIdentifier ?? "\(app.processIdentifier)") + ".txt"
  let file = cacheDir.appendingPathComponent(name)
  let fm = FileManager.default
  try? fm.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDir.path)
  let fd = open(file.path, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0o600)  // never readable by others
  if fd >= 0 {
    fchmod(fd, 0o600)
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    h.write(Data((header + "\n" + (full ?? body)).utf8))
  }
  let (out, cut) = cap(body, bytes: maxBytes)
  return header + "\n" + out + (cut ? "\n(truncated at 32 KiB; full tree in \(file.path). Narrow with find or window.)" : "")
}

func describe(_ app: NSRunningApplication) -> String {
  "\(app.localizedName ?? "?") (\(app.bundleIdentifier ?? "-"), pid \(app.processIdentifier))"
}

/// When one tool call's waits must all have ended: some MCP clients cut a call at 60 s by default, and a reply
/// lost after actions ran invites blind repeats.
/// 45 s, as waits start no read that could end past it, plus one final read (up to 8 s): under 60 s in all.
func callDeadline() -> Date { Date(timeIntervalSinceNow: 45) }

/// Re-reads until `count` of the latest read says what is waited for is there (with gone: no longer there) or
/// `timeout` s pass; re-reads on each change the app announces, at least every 0.5 s.
/// `by`: the call's own deadline; every wait in one call ends by it.
func waitFor(_ ap: NSRunningApplication, window: String?, menubar: Bool, within: AXUIElement? = nil, first: [Node],
             gone: Bool, timeout: Double, by: Date, count: ([Node]) -> Int) throws -> (nodes: [Node], state: Expect) {
  let pid = ap.processIdentifier
  let end = min(by, Date(timeIntervalSinceNow: timeout.isFinite ? max(timeout, 0) : 10))
  let watched = Changes.watch(pid)
  var nodes = first, read = Date()
  while true {
    let partial = states[pid].map { $0.partial || $0.capped } ?? false
    let state = expectState(matches: count(nodes), gone: gone, partial: partial)
    // A re-read can take up to the 8 s snapshot budget: none that would end past the call's deadline.
    if state == .met || Date() >= end || Date().addingTimeInterval(8.5) >= by { return (nodes, state) }
    pause(0.1)
    let posted = (Changes.last[pid] ?? .distantPast) >= read
    guard !watched || posted || Date().timeIntervalSince(read) >= 0.5 else { continue }
    read = Date()
    nodes = try snapshot(ap, window: window, menubar: menubar, within: within)
  }
}

/// Why a wait ended without its condition, for the reply.
func waitFailure(_ what: String, _ state: Expect, gone: Bool) -> String {
  switch (state, gone) {
  case (.unconfirmed, _): return "\(what) was not seen, but the read was partial, so it may still be there; " +
    "narrow with window or within."
  case (_, true): return "\(what) is still there"
  default: return "\(what) did not appear"
  }
}

let tools: [Tool] = [
  Tool(name: "apps", description: "List running apps, whether each is allowed, and the allowed apps' windows.",
       schema: object([:])) { _ in
    let apps = regularApps()
    apps.filter { allowed($0) && !$0.isActive }.forEach { Waker.poke($0.processIdentifier) }
    pause(0.05)
    let lines = apps.map { a -> String in
      guard allowed(a) else {
        return describe(a) + " — " + notAllowedYet(name: a.localizedName ?? "", bundleID: a.bundleIdentifier)
      }
      let el = AXUIElementCreateApplication(a.processIdentifier)
      AXUIElementSetMessagingTimeout(el, 1)
      let wins = (elArray(attr(el, "AXWindows")) ?? []).enumerated()
        .map { "  window \($0.offset + 1): \"\(attr($0.element, "AXTitle") as? String ?? "")\"" }
      return ([describe(a) + " — allowed"] + wins).joined(separator: "\n")
    }
    return text(lines.joined(separator: "\n") + "\nAllowlist: \(allowFile.path)")
  },

  Tool(name: "snapshot",
       description: "Read an app's UI as text: one element per line with a ref [eN], its role, \"title\", = \"value\", " +
         "{flags} and (secondary actions). Use the refs with act.",
       schema: object([
         "app": appProp, "window": windowProp,
         "menubar": prop("boolean", "Also list the menu bar (menu items can be pressed by ref)."),
         "find": prop("string", "Only elements whose role, title or value contains this."),
         "diff": prop("boolean", "Only what changed since this app's previous snapshot."),
         "read": prop("boolean", "Reading text, best for web pages and documents: each paragraph one line with links " +
                      "inline as [text](ref), headings as # text, buttons and fields as usual. With find: matching lines."),
         "wait_for": prop("string", "Wait until an element matching this appears (with gone: true, disappears). Checked on each change the app announces, at least every 0.5 s."),
         "gone": prop("boolean", "With wait_for: wait for it to disappear."),
         "timeout": prop("number", "wait_for seconds (default 10, at most about 35)."),
         "within": prop("string", "Ref (from an earlier snapshot) of the part to read, e.g. a page's list: faster on " +
                        "big pages; its refs work with act. Never a diff baseline."),
       ], required: ["app"])) { a in
    let deadline = callDeadline()  // before a possible launch, which counts too
    let ap = try app(a), menubar = a["menubar"] as? Bool ?? false, window = str(a, "window")
    let root = try str(a, "within").map { try element(ap, $0) }
    if root != nil, a["diff"] as? Bool == true { throw Fail("diff compares whole reads; drop within or diff.") }
    let prev = states[ap.processIdentifier]?.last
    var nodes = try snapshot(ap, window: window, menubar: menubar, within: root)
    Prof.mark("snapshot")
    if let w = str(a, "wait_for") {
      let gone = a["gone"] as? Bool ?? false
      let (n, state) = try waitFor(ap, window: window, menubar: menubar, within: root, first: nodes, gone: gone,
                                   timeout: a["timeout"] as? Double ?? 10, by: deadline) {
        filter($0, query: w).count
      }
      nodes = n
      if state != .met { throw Fail(waitFailure("\"\(w)\"", state, gone: gone) + " in time.") }
    }
    if root == nil { states[ap.processIdentifier]?.last = nodes }
    let read = a["read"] as? Bool ?? false
    // After wait_for, only what it waited for (the rest is one snapshot away), unless find or read asks otherwise.
    let query = str(a, "find") ?? (read || a["gone"] as? Bool == true ? nil : str(a, "wait_for"))
    let shown = query.map { filter(nodes, query: $0) } ?? nodes
    let full = query != nil  // found lines show their whole text
    let st = states[ap.processIdentifier]
    let partial = partialNote(timedOut: st?.partial == true, capped: st?.capped == true) +
      (root != nil ? " (within \(str(a, "within") ?? ""))" : "")
    if read {
      var lines = ((root != nil ? st?.scopedRaw : st?.raw) ?? []).flatMap(readLines)
      if let q = query?.lowercased() { lines = lines.filter { $0.lowercased().contains(q) } }
      let header = "\(describe(ap)) — reading text, \(lines.count) lines" + partial +
        (query.map { " matching \"\($0)\"" } ?? "")
      return text(render(ap, header, lines.joined(separator: "\n"), full: nodes.map(line).joined(separator: "\n")))
    }
    let header = "\(describe(ap)) — \(nodes.count) elements" + partial +
      (query.map { ", \(shown.count) match \"\($0)\"" } ?? "")
    if a["diff"] as? Bool == true, let prev {
      let (d, cut) = cap(formatDiff(diff(old: prev, new: nodes)), bytes: maxBytes)
      return text(header + "\n" + d + (cut ? "\n(diff truncated at 32 KiB; narrow with find)" : ""))
    }
    return text(render(ap, header, shown.map { line($0, full: full) }.joined(separator: "\n"),
                       full: nodes.map(line).joined(separator: "\n")))
  },

  Tool(name: "done",
       description: "Finished with an app: close the windows you opened in it, or quit it if you launched it " +
         "and nothing else is open. Also happens by itself after 10 minutes without a call, and when the session ends.",
       schema: object(["app": prop("string", "App name, bundle id or pid.")], required: ["app"])) { a in
    let q = (str(a, "app") ?? "").lowercased()
    guard let ap = regularApps().first(where: {
      $0.localizedName?.lowercased() == q || $0.bundleIdentifier?.lowercased() == q || "\($0.processIdentifier)" == q
    }) else { return text("\(str(a, "app") ?? "That app") is not running; nothing to close.") }
    let name = ap.localizedName ?? "That app"
    // Only apps the assistant worked in: no accessibility call reaches any other (blocked apps included).
    guard Opened.knows(ap.processIdentifier) else { return text("Nothing the assistant opened in \(name) to close.") }
    return text(Opened.close(ap))
  },

  Tool(name: "act",
       description: """
         Run actions in order on one app (background; stops at the first error), then return the diff.
         Each action is one object:
         {"press":"e3"}  press a button/link/menu item, focus a text field, or select a row
         {"set":"e5","value":"text"}  replace a field's value
         {"type":"text","ref":"e5"}  insert at the caret (ref optional: focused element)
         {"key":"cmd+s","ref":"e5","times":1}  key combo (ref optional); return/escape use AX confirm/cancel when offered
         {"select":"e5","text":"word","cursor":"before|after"}  select text, or put the caret before/after it
         {"action":"e3","name":"ShowMenu"}  a secondary action listed in the snapshot
         {"focus":"e5"}   {"scroll":"e9","direction":"down","pages":1}
         {"menu":["File","Save…"]}  press a menu bar item
         {"click":[x,y],"right":false,"count":1}  x,y 0...1000 over the last screenshot
         {"press_text":"Delete","role":"Button","timeout":5}  wait until exactly one element has this label, press it
         With expect, act waits until that text is shown (expect_gone: until it is gone) instead of for the app
         to go quiet, and returns the matching lines; if it never shows, the actions still ran (never repeat them
         blindly: snapshot to see where things stand).
         """,
       schema: object(["app": appProp, "window": windowProp,
                       "actions": ["type": "array", "items": actionSchema, "description": "Actions, in order."],
                       "expect": prop("string", "Text the result shows (role, title or value contains it)."),
                       "expect_gone": prop("boolean", "With expect: wait until it is gone instead."),
                       "timeout": prop("number", "expect seconds (default 10; all waits of one call end within about 35 s).")],
                      required: ["app", "actions"])) { a in
    let deadline = callDeadline()  // before a possible launch, which counts too
    let ap = try app(a)
    guard let actions = a["actions"] as? [[String: Any]], !actions.isEmpty else { throw Fail("Pass actions.") }
    guard actions.count <= 50 else { throw Fail("At most 50 actions per call.") }
    let pid = ap.processIdentifier, window = str(a, "window")
    workWindow = try window.flatMap { try windows(axApp(ap), $0).first }
    defer { workWindow = nil }
    if states[pid]?.last == nil { states[pid] = states[pid] ?? AppState() }
    var userApp = NSWorkspace.shared.frontmostApplication
    let frontBefore = userApp?.processIdentifier
    var tookFocus = false
    let windowsBefore = Opened.ids(pid), windowsRead = Date()
    var log: [String] = [], failed = false
    Changes.watch(pid)  // before acting, so the settle sees what the actions cause
    while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}  // older notifications land before `began`
    let began = Date()
    for (i, act) in actions.enumerated() {
      // The app the user is in now (they may have switched since the call began).
      if let f = NSWorkspace.shared.frontmostApplication, f.processIdentifier != pid { userApp = f }
      let el = { (k: String) throws -> AXUIElement in
        guard let r = act[k] as? String else { throw Fail("\"\(k)\" needs a ref like \"e3\".") }
        let e = try element(ap, r)
        Badge.flash(ap, e)
        return e
      }
      let opt = { (k: String) throws -> AXUIElement? in try (act[k] as? String).map { try element(ap, $0) } }
      do {
        let r: String
        if act["press"] != nil { r = try press(ap, el("press")) }
        else if act["set"] != nil {
          guard let v = act["value"] as? String else { throw Fail("set needs a value (\"\" to clear the field).") }
          r = try setValue(ap, el("set"), v)
        }
        else if let t = act["type"] as? String { r = try typeText(ap, opt("ref"), t) }
        else if let k = act["key"] as? String { r = try pressKey(ap, opt("ref"), k, times: act["times"] as? Int ?? 1) }
        else if let t = act["text"] as? String, act["select"] != nil { r = try selectText(el("select"), t, cursor: act["cursor"] as? String) }
        else if let n = act["name"] as? String, act["action"] != nil { r = try perform(ap, el("action"), n) }
        else if act["focus"] != nil {
          let e = try el("focus")
          try refuseSecure(e)
          try refuseFocusSteal(ap, e)
          guard setAttr(e, "AXFocused", kCFBooleanTrue) == .success else { throw Fail("The element did not take focus.") }
          r = "focused"
        }
        else if let t = act["press_text"] as? String {
          let w = window ?? states[pid]?.window, mb = states[pid]?.menubar ?? false, role = act["role"] as? String
          let first = try snapshot(ap, window: w, menubar: mb)
          let (nodes, state) = try waitFor(ap, window: w, menubar: mb, first: first, gone: false,
                                           timeout: act["timeout"] as? Double ?? 5, by: deadline) {
            textMatches($0, text: t, role: role).count
          }
          let hits = textMatches(nodes, text: t, role: role)
          guard state == .met, let hit = hits.first else {
            throw Fail(waitFailure("An element labelled \"\(t)\"" + (role.map { " (\($0))" } ?? ""), state, gone: false) +
                       " within the wait; snapshot to see what is there.")
          }
          // One match in a partial read does not show it is the only one.
          if states[pid].map({ $0.partial || $0.capped }) == true {
            throw Fail("Found \"\(t)\" (\(hit.id)), but the read was partial, so others may have the same label; " +
                       "snapshot with find or within and press its ref.")
          }
          guard hits.count == 1 else {
            throw Fail("\(hits.count) elements are labelled \"\(t)\": " +
                       hits.map { "\($0.id) \(short($0.role))" }.joined(separator: ", ") + "; pass role, or press a ref.")
          }
          let e = try element(ap, hit.id)
          Badge.flash(ap, e)
          r = try press(ap, e) + " \(short(hit.role)) \"\(t)\" (\(hit.id))"
        }
        else if act["scroll"] != nil { r = try scroll(ap, el("scroll"), act["direction"] as? String ?? "down", pages: act["pages"] as? Double ?? 1) }
        else if let p = act["menu"] as? [String] { try readyForMenu(ap); r = try menu(axApp(ap), p) }
        else if let xy = act["click"] as? [Double], xy.count == 2 {
          r = try click(ap, x: xy[0], y: xy[1], right: act["right"] as? Bool ?? false,
                        count: act["count"] as? Int ?? 1, foreground: act["foreground"] as? Bool ?? false)
        } else { throw Fail("Unknown action \(act); see the tool description.") }
        log.append("\(i + 1). \(r)")
        if act["foreground"] as? Bool != true, giveFocusBack(to: userApp, from: ap) { tookFocus = true }
        FileHandle.standardError.write(Data("ghosthand: \(ap.localizedName ?? "") \(act) → \(r)\n".utf8))
      } catch {
        log.append("\(i + 1). FAILED: \(error)" + (i < actions.count - 1 ? " (the rest was not run)" : ""))
        failed = true
        break
      }
    }
    Prof.mark("actions")
    let ended = Date()
    let prev = states[pid]?.last
    var out = log.joined(separator: "\n") + "\n"
    var unmet: String?
    do {
      // Same view as the latest snapshot (window, menu bar), so the diff compares like with like.
      let w = window ?? states[pid]?.window, mb = states[pid]?.menubar ?? false
      var nodes: [Node]
      if let want = str(a, "expect"), !failed {
        // Wait for exactly what the caller expects, not for the whole app to go quiet.
        let gone = a["expect_gone"] as? Bool ?? false
        let (n, state) = try waitFor(ap, window: w, menubar: mb, first: try snapshot(ap, window: w, menubar: mb),
                                     gone: gone, timeout: a["timeout"] as? Double ?? 10, by: deadline) {
          filter($0, query: want).count
        }
        nodes = n
        if state == .met {
          let hits = filter(nodes, query: want)
          out += gone ? "Expected \"\(want)\" gone: yes.\n"
            : "Expected \"\(want)\": \(hits.count) found\n" + cap(hits.map { line($0, full: true) }
                .joined(separator: "\n"), bytes: maxBytes / 2).0 + "\n"
        } else {
          unmet = waitFailure("Expected \"\(want)\"", state, gone: gone) + " in time. The actions above ran; " +
            "do not repeat them blindly: snapshot to see where things stand."
        }
      } else {
        nodes = try settled(ap, window: w, menubar: mb, since: began, ended: ended)
      }
      Prof.mark("settled")
      states[pid]?.last = nodes
      Badge.mark(ap, window)  // the window may have changed (new window, closed sheet)
      Prof.mark("Badge.mark")
      if let prev {
        let (d, cut) = cap(briefDiff(diff(old: prev, new: nodes), limit: 40), bytes: maxBytes)
        out += d + (cut ? "\n(diff truncated at 32 KiB; take a snapshot with find to see the rest)" : "")
      } else {
        out += render(ap, describe(ap), nodes.map(line).joined(separator: "\n"))
      }
    } catch {
      states[pid]?.last = nil
      out += "No snapshot after the actions: \(error)"
      if let want = str(a, "expect"), !failed {
        unmet = "Expected \"\(want)\" could not be checked. The actions above ran; do not repeat them blindly: " +
          "snapshot to see where things stand."
      }
    }
    if giveFocusBack(to: userApp, from: ap) { tookFocus = true }
    if Opened.ids(pid) != windowsBefore {  // a new window can bring its app forward a moment later
      pause(0.3)
      if giveFocusBack(to: userApp, from: ap) { tookFocus = true }
    }
    // Windows the actions opened are closed when no longer used; not while the user is in the app, whose new
    // windows could be theirs.
    Opened.used(pid, before: frontBefore == pid || ap.isActive ? nil : windowsBefore, readAt: windowsRead)
    if tookFocus {
      out += "\nNote: \(ap.localizedName ?? "the app") brought itself forward; focus went back to " +
        "\(userApp?.localizedName ?? "the user's app")."
    } else if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != frontBefore {
      out += "\nNote: \(front.localizedName ?? "another app") is now frontmost."
    }
    if let unmet { out += "\n" + unmet }
    if failed || unmet != nil { throw Fail(out) }
    return text(out)
  },

  Tool(name: "screenshot",
       description: "PNG of one window, even if covered. Fallback for content the tree lacks; click with x,y in 0...1000 over it.",
       schema: object(["app": appProp, "window": windowProp], required: ["app"])) { a in
    let ap = try app(a)
    let (png, note) = try screenshot(ap, window: str(a, "window"))
    return [["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"]] + text(note)
  },
]

func call(_ name: String, _ args: [String: Any]) -> [String: Any] {
  guard let t = tools.first(where: { $0.name == name }) else {
    return ["content": text("Unknown tool \(name)"), "isError": true]
  }
  Opened.busy = true
  defer { Waker.stop(); RemoteAX.reset(); Opened.busy = false }
  do { return ["content": try t.run(args)] } catch { return ["content": text("\(error)"), "isError": true] }
}

// MARK: - Stdio JSON-RPC

func send(_ msg: [String: Any]) {
  let fallback: [String: Any] = ["jsonrpc": "2.0", "id": msg["id"] ?? NSNull(),
                                  "error": ["code": -32603, "message": "Reply could not be encoded"]]
  // Invalid objects raise an Objective-C exception rather than throw: check first.
  guard var data = try? JSONSerialization.data(withJSONObject: JSONSerialization.isValidJSONObject(msg) ? msg : fallback)
  else { return }
  data.append(0x0A)
  FileHandle.standardOutput.write(data)
}

/// Human-readable tool names for clients that show them (MCP Tool.title and annotations.title).
let toolTitles = ["apps": "List apps", "snapshot": "Read app UI", "act": "Operate app UI",
                  "screenshot": "Screenshot a window", "done": "Finish with an app"]

func handle(_ line: String) {
  guard let parsed = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
    if !line.trimmingCharacters(in: .whitespaces).isEmpty {
      send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
    }
    return
  }
  guard let msg = parsed as? [String: Any] else {  // a batch (no MCP version since 2025-06-18 has them)
    send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid Request: batches are not supported"]])
    return
  }
  guard msg["method"] is String else {
    if msg["result"] != nil || msg["error"] != nil { return }  // a response from the client: we sent no request
    send(["jsonrpc": "2.0", "id": msg["id"] ?? NSNull(), "error": ["code": -32600, "message": "Invalid Request"]])
    return
  }
  guard let id = msg["id"] else { return }  // notifications need no reply
  guard isRequestID(id) else {
    return send(["jsonrpc": "2.0", "id": NSNull(),
                 "error": ["code": -32600, "message": "Invalid Request: id must be a string or an integer"]])
  }
  let params = msg["params"] as? [String: Any] ?? [:]
  let method = msg["method"] as? String ?? ""
  // Both protocol eras: initialize-based (2025-11-25 and earlier) and per-request _meta (2026-07-28).
  let era = requestEra(params)
  if case .unsupported(let v) = era {
    return send(["jsonrpc": "2.0", "id": id, "error": ["code": -32022, "message": "Unsupported protocol version",
                 "data": ["supported": modernVersions + legacyVersions, "requested": v]]])
  }
  let modern = era != .legacy
  func reply(_ r: [String: Any]) {
    var r = r
    if modern { r["resultType"] = "complete" }
    send(["jsonrpc": "2.0", "id": id, "result": r])
  }
  let capabilities: [String: Any] = ["tools": [String: Any]()]
  let cacheMs = 3_600_000  // the server's identity and tools don't change while it runs
  switch method {
  case "server/discover":
    send(["jsonrpc": "2.0", "id": id, "result": [
      "resultType": "complete", "supportedVersions": modernVersions + legacyVersions, "capabilities": capabilities,
      "_meta": ["io.modelcontextprotocol/serverInfo": ["name": "ghosthand", "version": ghosthandVersion]],
      "instructions": instructions, "ttlMs": cacheMs, "cacheScope": "public",
    ]])
  case "initialize":
    reply(["protocolVersion": initializeVersion(params["protocolVersion"] as? String), "capabilities": capabilities,
           "serverInfo": ["name": "ghosthand", "version": ghosthandVersion], "instructions": instructions])
  case "tools/list":
    var r: [String: Any] = modern ? ["ttlMs": cacheMs, "cacheScope": "public"] : [:]  // CacheableResult (2026-07-28)
    r["tools"] = tools.map { t -> [String: Any] in
      ["name": t.name, "description": t.description, "inputSchema": t.schema,
       // Only apps changes nothing: snapshot and screenshot launch an app that is not running. Those three
       // reach web pages and whatever an app sends (act can post or send in a browser or mail app).
       // act can press any button (Delete, Send); done closes windows and quits apps it opened.
       "title": toolTitles[t.name] ?? t.name,
       "annotations": ["title": toolTitles[t.name] ?? t.name, "readOnlyHint": t.name == "apps",
                       "destructiveHint": ["act", "done"].contains(t.name),
                       "openWorldHint": ["act", "snapshot", "screenshot"].contains(t.name)]]
    }
    reply(r)
  case "tools/call":
    reply(call(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:]))
  case "ping":
    reply([:])
  default:
    send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
  }
}

AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.5)  // all elements: a hung app can't stall us
let args = CommandLine.arguments
if args.count == 2, args[1] == "--version" { print("ghosthand \(ghosthandVersion)"); exit(0) }
if args.count >= 3, args[1] == "call" {
  oneShot = true
  let json = args.count > 3 ? (try? JSONSerialization.jsonObject(with: Data(args[3].utf8))) as? [String: Any] : nil
  let r = call(args[2], json ?? [:])
  for c in r["content"] as? [[String: Any]] ?? [] { print(c["text"] as? String ?? "[\(c["type"] ?? "")]") }
  exit(r["isError"] == nil ? 0 : 1)
}

// Reads stdin on a background thread; handles each message on the main thread, where the app's
// run loop also keeps NSWorkspace's app list current and draws the badge.
Thread {
  while let l = readLine() { DispatchQueue.main.sync { handle(l) } }
  DispatchQueue.main.sync { Opened.closeAll() }  // the session ended: close what the assistant opened
  exit(0)
}.start()
Badge.enabled = ProcessInfo.processInfo.environment["GHOSTHAND_BADGE"] != "0"
NSApplication.shared.setActivationPolicy(.accessory)  // no Dock icon, never takes focus
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                  object: nil, queue: .main) { n in
  (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication).map { forget($0.processIdentifier) }
}
NSApplication.shared.run()
