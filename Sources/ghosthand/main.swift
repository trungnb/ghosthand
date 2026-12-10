// ghosthand: MCP stdio server that drives macOS apps through the accessibility tree.
// Usage: ghosthand (MCP over stdio) | ghosthand call <tool> '<json args>' (one call, for scripts and debugging)
import AppKit
import GhosthandCore

let maxBytes = 32 * 1024
let cacheDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/ghosthand")

let instructions = """
  Drive macOS apps by their accessibility tree, in the background (the user keeps working).
  1. snapshot an app: one element per line, each with a ref like [e14]. Refs stay valid while the element lives.
  2. act with one or more actions on refs; it returns a diff of what changed (+ added, - removed, ~ changed).
     Batch predictable steps (set a field, press a button) in one call.
  3. Menu commands: act {"menu": ["File", "New"]}, or snapshot with menubar: true.
  4. Only when the tree lacks the target (canvas, games): screenshot, then act {"click": [x, y]} with x,y in
     0...1000 over that image (an accessibility press at that point, never the user's mouse).
  Never repeat a failing action: follow the hint in its error. Stop once the result is visible in the tree.
  """

// MARK: - Tools

struct Tool { let name: String, description: String, schema: [String: Any], run: ([String: Any]) throws -> [[String: Any]] }

func text(_ s: String) -> [[String: Any]] { [["type": "text", "text": s]] }
func prop(_ type: String, _ d: String) -> [String: Any] { ["type": type, "description": d] }
func object(_ props: [String: Any], required: [String] = []) -> [String: Any] {
  ["type": "object", "properties": props, "required": required]
}

let appProp = prop("string", "App name, bundle id or pid. Launched in the background if not running.")
let windowProp = prop("string", "Window: omitted = focused, \"all\", 1-based number, or part of its title.")

func str(_ a: [String: Any], _ k: String) -> String? { a[k] as? String }
func app(_ a: [String: Any]) throws -> NSRunningApplication {
  guard let q = str(a, "app") else { throw Fail("Pass app.") }
  Prof.last = Date()
  let ap = try resolveApp(q)
  Prof.mark("resolveApp")
  Waker.start(ap)  // stopped when the call ends
  Prof.mark("Waker.start")
  Badge.mark(ap, str(a, "window"))
  Prof.mark("Badge.mark")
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

let tools: [Tool] = [
  Tool(name: "apps", description: "List running apps, whether each is allowed, and the allowed apps' windows.",
       schema: object([:])) { _ in
    let apps = regularApps()
    apps.filter { allowed($0) && !$0.isActive }.forEach { Waker.poke($0.processIdentifier) }
    pause(0.05)
    let lines = apps.map { a -> String in
      guard allowed(a) else { return describe(a) + " — not allowed" }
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
         "wait_for": prop("string", "Wait until an element matching this appears (with gone: true, disappears). Checked on each change the app announces, at least every 0.5 s."),
         "gone": prop("boolean", "With wait_for: wait for it to disappear."),
         "timeout": prop("number", "wait_for seconds (default 10)."),
       ], required: ["app"])) { a in
    let ap = try app(a), menubar = a["menubar"] as? Bool ?? false, window = str(a, "window")
    let prev = states[ap.processIdentifier]?.last
    var nodes = try snapshot(ap, window: window, menubar: menubar)
    Prof.mark("snapshot")
    if let w = str(a, "wait_for") {
      let gone = a["gone"] as? Bool ?? false
      let wait = a["timeout"] as? Double ?? 10
      let end = Date(timeIntervalSinceNow: wait.isFinite ? min(max(wait, 0), 60) : 10)
      let watched = Changes.watch(ap.processIdentifier)
      var read = Date()
      while filter(nodes, query: w).isEmpty != gone {
        guard Date() < end else { throw Fail("\"\(w)\" \(gone ? "is still there" : "did not appear") in time.") }
        pause(0.1)
        let posted = (Changes.last[ap.processIdentifier] ?? .distantPast) >= read
        guard !watched || posted || Date().timeIntervalSince(read) >= 0.5 else { continue }
        read = Date()
        nodes = try snapshot(ap, window: window, menubar: menubar)
      }
    }
    states[ap.processIdentifier]?.last = nodes
    let shown = str(a, "find").map { filter(nodes, query: $0) } ?? nodes
    let header = "\(describe(ap)) — \(nodes.count) elements" +
      (states[ap.processIdentifier]?.partial == true ? " (partial: the app answered too slowly; narrow with window)" : "") + (str(a, "find").map { ", \(shown.count) match \"\($0)\"" } ?? "")
    if a["diff"] as? Bool == true, let prev {
      let (d, cut) = cap(formatDiff(diff(old: prev, new: nodes)), bytes: maxBytes)
      return text(header + "\n" + d + (cut ? "\n(diff truncated at 32 KiB; narrow with find)" : ""))
    }
    return text(render(ap, header, shown.map(line).joined(separator: "\n"),
                       full: nodes.map(line).joined(separator: "\n")))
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
         """,
       schema: object(["app": appProp, "window": windowProp,
                       "actions": ["type": "array", "items": ["type": "object"], "description": "Actions, in order."]],
                      required: ["app", "actions"])) { a in
    let ap = try app(a)
    guard let actions = a["actions"] as? [[String: Any]], !actions.isEmpty else { throw Fail("Pass actions.") }
    guard actions.count <= 50 else { throw Fail("At most 50 actions per call.") }
    let pid = ap.processIdentifier, window = str(a, "window")
    if states[pid]?.last == nil { states[pid] = states[pid] ?? AppState() }
    let frontBefore = NSWorkspace.shared.frontmostApplication?.processIdentifier
    var log: [String] = [], failed = false
    Changes.watch(pid)  // before acting, so the settle sees what the actions cause
    while CFRunLoopRunInMode(.defaultMode, 0, true) == .handledSource {}  // older notifications land before `began`
    let began = Date()
    for (i, act) in actions.enumerated() {
      let el = { (k: String) throws -> AXUIElement in
        guard let r = act[k] as? String else { throw Fail("\"\(k)\" needs a ref like \"e3\".") }
        let e = try element(ap, r)
        Badge.flash(ap, e)
        return e
      }
      let opt = { (k: String) throws -> AXUIElement? in try (act[k] as? String).map { try element(ap, $0) } }
      do {
        let r: String
        if act["press"] != nil { r = try press(el("press")) }
        else if act["set"] != nil {
          guard let v = act["value"] as? String else { throw Fail("set needs a value (\"\" to clear the field).") }
          r = try setValue(el("set"), v)
        }
        else if let t = act["type"] as? String { r = try typeText(ap, opt("ref"), t) }
        else if let k = act["key"] as? String { r = try pressKey(ap, opt("ref"), k, times: act["times"] as? Int ?? 1) }
        else if let t = act["text"] as? String, act["select"] != nil { r = try selectText(el("select"), t, cursor: act["cursor"] as? String) }
        else if let n = act["name"] as? String, act["action"] != nil { r = try perform(el("action"), n) }
        else if act["focus"] != nil {
          let e = try el("focus")
          try refuseSecure(e)
          guard setAttr(e, "AXFocused", kCFBooleanTrue) == .success else { throw Fail("The element did not take focus.") }
          r = "focused"
        }
        else if act["scroll"] != nil { r = try scroll(ap, el("scroll"), act["direction"] as? String ?? "down", pages: act["pages"] as? Double ?? 1) }
        else if let p = act["menu"] as? [String] { r = try menu(axApp(ap), p) }
        else if let xy = act["click"] as? [Double], xy.count == 2 {
          r = try click(ap, x: xy[0], y: xy[1], right: act["right"] as? Bool ?? false,
                        count: act["count"] as? Int ?? 1, foreground: act["foreground"] as? Bool ?? false)
        } else { throw Fail("Unknown action \(act); see the tool description.") }
        log.append("\(i + 1). \(r)")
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
    do {
      // Same view as the latest snapshot (window, menu bar), so the diff compares like with like.
      let nodes = try settled(ap, window: window ?? states[pid]?.window, menubar: states[pid]?.menubar ?? false,
                              since: began, ended: ended)
      Prof.mark("settled")
      states[pid]?.last = nodes
      Badge.mark(ap, window)  // the window may have changed (new window, closed sheet)
      Prof.mark("Badge.mark")
      if let prev {
        let (d, cut) = cap(formatDiff(diff(old: prev, new: nodes)), bytes: maxBytes)
        out += d + (cut ? "\n(diff truncated at 32 KiB; take a snapshot with find to see the rest)" : "")
      } else {
        out += render(ap, describe(ap), nodes.map(line).joined(separator: "\n"))
      }
    } catch {
      states[pid]?.last = nil
      out += "No snapshot after the actions: \(error)"
    }
    if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != frontBefore {
      out += "\nNote: \(front.localizedName ?? "another app") is now frontmost."
    }
    if failed { throw Fail(out) }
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
  defer { Waker.stop(); RemoteAX.reset() }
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

func handle(_ line: String) {
  guard let msg = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
    if !line.trimmingCharacters(in: .whitespaces).isEmpty {
      send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
    }
    return
  }
  guard msg["method"] is String else {
    send(["jsonrpc": "2.0", "id": msg["id"] ?? NSNull(), "error": ["code": -32600, "message": "Invalid Request"]])
    return
  }
  guard let id = msg["id"] else { return }  // notifications need no reply
  let params = msg["params"] as? [String: Any] ?? [:]
  switch msg["method"] as? String ?? "" {
  case "initialize":
    send(["jsonrpc": "2.0", "id": id, "result": [
      "protocolVersion": params["protocolVersion"].flatMap { $0 as? String }
        .flatMap { ["2025-06-18", "2025-03-26", "2024-11-05"].contains($0) ? $0 : nil } ?? "2025-06-18",
      "capabilities": ["tools": [String: Any]()],
      "serverInfo": ["name": "ghosthand", "version": "0.1.0"],
      "instructions": instructions,
    ]])
  case "tools/list":
    send(["jsonrpc": "2.0", "id": id, "result": ["tools": tools.map {
      ["name": $0.name, "description": $0.description, "inputSchema": $0.schema]
    }]])
  case "tools/call":
    send(["jsonrpc": "2.0", "id": id,
          "result": call(params["name"] as? String ?? "", params["arguments"] as? [String: Any] ?? [:])])
  case "ping":
    send(["jsonrpc": "2.0", "id": id, "result": [String: Any]()])
  default:
    send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]])
  }
}

AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.5)  // all elements: a hung app can't stall us
let args = CommandLine.arguments
if args.count >= 3, args[1] == "call" {
  let json = args.count > 3 ? (try? JSONSerialization.jsonObject(with: Data(args[3].utf8))) as? [String: Any] : nil
  let r = call(args[2], json ?? [:])
  for c in r["content"] as? [[String: Any]] ?? [] { print(c["text"] as? String ?? "[\(c["type"] ?? "")]") }
  exit(r["isError"] == nil ? 0 : 1)
}

// Reads stdin on a background thread; handles each message on the main thread, where the app's
// run loop also keeps NSWorkspace's app list current and draws the badge.
Thread {
  while let l = readLine() { DispatchQueue.main.sync { handle(l) } }
  exit(0)
}.start()
Badge.enabled = ProcessInfo.processInfo.environment["GHOSTHAND_BADGE"] != "0"
NSApplication.shared.setActivationPolicy(.accessory)  // no Dock icon, never takes focus
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                                  object: nil, queue: .main) { n in
  (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication).map { forget($0.processIdentifier) }
}
NSApplication.shared.run()
