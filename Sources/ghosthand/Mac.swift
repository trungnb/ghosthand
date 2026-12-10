// Everything that talks to macOS: Accessibility (AX), CGEvent, NSWorkspace, screencapture.
import AppKit
import GhosthandCore
import ApplicationServices

typealias Fail = InputError

/// GHOSTHAND_PROFILE=1: phase timings on stderr (never stdout).
enum Prof {
  static let on = ProcessInfo.processInfo.environment["GHOSTHAND_PROFILE"] == "1"
  static var last = Date()
  static func mark(_ label: String) {
    guard on else { return }
    let now = Date()
    FileHandle.standardError.write(Data(String(format: "  %6.1f ms  %@\n", now.timeIntervalSince(last) * 1000, label).utf8))
    last = now
  }
}

// MARK: - AX helpers

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
  var v: CFTypeRef?
  return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

@discardableResult
func setAttr(_ el: AXUIElement, _ name: String, _ v: CFTypeRef) -> AXError {
  AXUIElementSetAttributeValue(el, name as CFString, v)
}

/// CF values cast unchecked to AX types; a misbehaving app could hand back anything.
func isEl(_ v: AnyObject?) -> Bool { v.map { CFGetTypeID($0) == AXUIElementGetTypeID() } ?? false }
func elAttr(_ el: AXUIElement, _ name: String) -> AXUIElement? {
  let v = attr(el, name)
  return isEl(v) ? (v as! AXUIElement) : nil
}
func elArray(_ v: AnyObject?) -> [AXUIElement]? {
  (v as? [AnyObject]).map { $0.filter { isEl($0) }.map { $0 as! AXUIElement } }
}
func children(_ el: AXUIElement) -> [AXUIElement] { elArray(attr(el, "AXChildren")) ?? [] }

func actionNames(_ el: AXUIElement) -> [String] {
  var names: CFArray?
  return AXUIElementCopyActionNames(el, &names) == .success ? names as? [String] ?? [] : []
}

func role(_ el: AXUIElement) -> String { attr(el, "AXRole") as? String ?? "" }
func isSecure(_ el: AXUIElement) -> Bool { attr(el, "AXSubrole") as? String == "AXSecureTextField" }

func frame(_ el: AXUIElement) -> CGRect? {
  guard let p = attr(el, "AXPosition"), let s = attr(el, "AXSize"),
        CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
  var pt = CGPoint.zero, sz = CGSize.zero
  guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
  return CGRect(origin: pt, size: sz)
}

/// Hashable identity for an AX element (CFEqual / CFHash).
struct ElKey: Hashable {
  let el: AXUIElement
  static func == (a: ElKey, b: ElKey) -> Bool { CFEqual(a.el, b.el) }
  func hash(into h: inout Hasher) { h.combine(CFHash(el)) }
}

// MARK: - Permissions

/// The executable macOS charges permissions to (TCC's "responsible process"):
/// under an app bundle that is an inner helper, not the app the user sees.
func responsibleExecutable() -> String {
  typealias Fn = @convention(c) (pid_t) -> pid_t
  guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
  else { return CommandLine.arguments[0] }
  let pid = unsafeBitCast(sym, to: Fn.self)(getpid())
  var buf = [CChar](repeating: 0, count: 4096)
  return proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : CommandLine.arguments[0]
}

func requirePermission(screen: Bool = false) throws {
  let missing = screen ? (CGPreflightScreenCaptureAccess() ? nil : "Screen Recording")
    : (AXIsProcessTrusted() ? nil : "Accessibility")
  guard let what = missing else { return }
  throw Fail("""
    \(what) permission is missing. macOS charges it to:
      \(responsibleExecutable())
    The user must enable it in System Settings → Privacy & Security → \(what) (click +, Cmd+Shift+G, \
    paste the path), then fully quit and reopen the app that runs the assistant (e.g. your terminal or Claude).
    """)
}

// MARK: - Apps and allowlist

let configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/ghosthand")
/// GHOSTHAND_ALLOW_FILE: another allowlist (tests); the user's own is ~/.config/ghosthand/allow.
let allowFile = ProcessInfo.processInfo.environment["GHOSTHAND_ALLOW_FILE"].map { URL(fileURLWithPath: $0) }
  ?? configDir.appendingPathComponent("allow")

/// Re-read on every call, so edits apply without a restart.
/// Only entries the permission dialog signed count; a test allowlist (GHOSTHAND_ALLOW_FILE) is taken as is.
func allowList() -> [String] {
  let text = (try? String(contentsOf: allowFile, encoding: .utf8)) ?? ""
  return testAllowFile ? parseAllowList(text) : trustedEntries(text, sign: AllowKey.sign)
}

let testAllowFile = ProcessInfo.processInfo.environment["GHOSTHAND_ALLOW_FILE"] != nil

func allowed(_ app: NSRunningApplication) -> Bool {
  allowedNow(name: app.localizedName ?? "", bundleID: app.bundleIdentifier)
}

func regularApps() -> [NSRunningApplication] {
  NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
}

/// Spins the run loop (keeps NSWorkspace's app list current) instead of blocking it.
func pause(_ s: Double) {
  let end = Date(timeIntervalSinceNow: s)
  while Date() < end {
    if !RunLoop.current.run(mode: .default, before: end) { Thread.sleep(until: end) }  // no sources (CLI mode)
  }
}

/// Some apps bring themselves forward when acted on (Chromium on an AX focus change, apps on launch). When `app`
/// took the front from the user's app, gives it back; true if it did.
@discardableResult
func giveFocusBack(to user: NSRunningApplication?, from app: NSRunningApplication) -> Bool {
  guard let user, user.processIdentifier != app.processIdentifier, user.processIdentifier != getpid() else { return false }
  let front = Waker.frontPid() == app.processIdentifier
    || NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier
  guard front else { return false }
  user.activate(options: [])
  return true
}

/// Finds a running app by name, bundle id or pid; launches it in the background if needed.
func resolveApp(_ query: String) throws -> NSRunningApplication {
  let q = query.lowercased()
  let match = { (a: NSRunningApplication) in
    a.localizedName?.lowercased() == q || a.bundleIdentifier?.lowercased() == q || "\(a.processIdentifier)" == q
  }
  let app: NSRunningApplication
  if let found = regularApps().first(where: match) {
    app = found
  } else {
    let ws = NSWorkspace.shared
    // Running under another name ("Code" for Visual Studio Code, a localized name): that instance, not a launch.
    if let b = Bundle(url: ws.urlForApplication(withBundleIdentifier: query) ?? URL(fileURLWithPath: "/")),
       let id = b.bundleIdentifier,
       let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: {
         $0.activationPolicy == .regular }) {
      try permit(name: running.localizedName ?? query, bundleID: id, icon: running.icon)
      return running
    }
    guard let url = ws.urlForApplication(withBundleIdentifier: query)
      ?? ws.fullPath(forApplication: query).map(URL.init(fileURLWithPath:)) else {
      throw Fail("No running or installed app \"\(query)\". apps lists running ones.")
    }
    let b = Bundle(url: url)
    let name = url.deletingPathExtension().lastPathComponent  // as running apps are named ("Microsoft Edge", not "Edge")
    try permit(name: name, bundleID: b?.bundleIdentifier, icon: NSWorkspace.shared.icon(forFile: url.path))
    let cfg = NSWorkspace.OpenConfiguration()
    cfg.activates = false
    if let id = b?.bundleIdentifier,
       let running = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: {
         $0.activationPolicy == .regular }) {
      return running  // already running under another name: the user's instance, never "launched by the assistant"
    }
    let userApp = ws.frontmostApplication, before = Set(regularApps().map(\.processIdentifier))
    ws.openApplication(at: url, configuration: cfg)
    var launched: NSRunningApplication?
    for _ in 0..<50 where launched == nil {
      pause(0.2)
      launched = regularApps().first { b?.bundleIdentifier != nil ? $0.bundleIdentifier == b?.bundleIdentifier
                                                                  : $0.bundleURL == url }
    }
    guard let l = launched else { throw Fail("\(name) did not start within 10 s.") }
    pause(1)
    giveFocusBack(to: userApp, from: l)  // some apps activate themselves on launch despite activates = false
    if !before.contains(l.processIdentifier) { Opened.launchedApp(l.processIdentifier) }
    app = l
  }
  try permit(name: app.localizedName ?? query, bundleID: app.bundleIdentifier, icon: app.icon)
  return app
}

func notAllowed(_ name: String) -> Fail {
  Fail("\(name) is not allowed, and ghosthand's permission dialog is off (GHOSTHAND_ASK=0). Tell the user; they " +
       "can allow it in that dialog (only lines the dialog writes to \(allowFile.path) count).")
}

// MARK: - Snapshot

/// Roles whose children are only their own label parts.
let leafRoles: Set = ["AXButton", "AXStaticText", "AXImage", "AXCheckBox", "AXRadioButton", "AXTextField",
                      "AXSlider", "AXIncrementor", "AXPopUpButton", "AXMenuButton", "AXTextArea", "AXComboBox",
                      "AXDisclosureTriangle", "AXLink"]
let attrNames = ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue", "AXPlaceholderValue",
                 "AXEnabled", "AXFocused", "AXSelected", "AXChildren"] as CFArray

/// Ref numbers are never reused, across apps and relaunches.
var nextRef = 1

final class AppState {
  var ids: [ElKey: String] = [:]
  var byId: [String: AXUIElement] = [:]
  var last: [Node]?
  var raw: [RawNode] = []  // the latest snapshot before flattening, for reading text
  var sig: [String: String] = [:]  // ref -> role|title|description at snapshot time
  var window: String?, menubar = false  // how the latest snapshot was taken
  var shotWindow: CGWindowID?
  var partial = false  // the latest snapshot stopped at the time budget
  var capped = false  // the latest snapshot stopped at maxElements or maxDepth
  var scopedRaw: [RawNode] = []  // the latest `within` read, for reading text (never the diff baseline)
}

var states: [pid_t: AppState] = [:]
var electronTried: Set<pid_t> = []

func axApp(_ app: NSRunningApplication) -> AXUIElement {
  let el = AXUIElementCreateApplication(app.processIdentifier)
  AXUIElementSetMessagingTimeout(el, 1.5)
  if !electronTried.contains(app.processIdentifier) {
    // Electron/Chromium build their AX tree only when asked; native apps refuse it (no wait). A napping
    // app that doesn't answer yet is asked again next time.
    let err = setAttr(el, "AXManualAccessibility", kCFBooleanTrue)
    if err != .cannotComplete { electronTried.insert(app.processIdentifier) }
    if err == .success { pause(0.3) }
  }
  return el
}

/// Keeps a background app awake while a tool call works on it. An app whose windows are on another
/// Space naps: accessibility then answers "cannot complete" or takes the full timeout per read. Any
/// event wakes it for about a second, so a no-op modifier change (no key, no flags) goes to that app
/// only, every 0.3 s, until the call ends. Never sent to the frontmost app.
enum Waker {
  private static var timer: DispatchSourceTimer?

  static func start(_ app: NSRunningApplication) {
    stop()
    guard !app.isActive else { return }
    let pid = app.processIdentifier
    poke(pid)  // now, ahead of the first AX request (not in front: isActive is false)
    let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ghosthand.waker"))
    t.schedule(deadline: .now() + 0.3, repeating: 0.3)
    t.setEventHandler { if frontPid() != pid { poke(pid) } }
    t.resume()
    timer = t
  }

  static func stop() {
    timer?.cancel()
    timer = nil
  }

  /// Owner of the frontmost normal window (window server; safe off the main thread). Our own overlay sits
  /// right above the target window, so it is skipped: else the user's own app would look like it is behind.
  static func frontPid() -> pid_t? {
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])?
      .lazy.compactMap { w -> pid_t? in
        guard w[kCGWindowLayer as String] as? Int == 0, let p = w[kCGWindowOwnerPID as String] as? pid_t else { return nil }
        return p == getpid() ? nil : p
      }.first
  }

  /// One no-op modifier change to `pid` (wakes it for about a second).
  static func poke(_ pid: pid_t) {
    guard let e = CGEvent(source: nil) else { return }
    e.type = .flagsChanged
    e.flags = []
    e.postToPid(pid)
  }
}

/// Windows chosen by `sel`: nil = focused (else main, else first), "all", a 1-based number, or a title part.
/// Reads an attribute, retrying a moment while the app answers "cannot complete" (-25204): apps whose
/// windows sit on another Space are napped and answer late.
func attrRetry(_ el: AXUIElement, _ name: String) -> (value: AnyObject?, error: AXError) {
  var v: CFTypeRef?, e = AXError.failure
  for i in 0..<4 {
    let t = Date()
    e = AXUIElementCopyAttributeValue(el, name as CFString, &v)
    if e != .cannotComplete || Date().timeIntervalSince(t) > 0.5 { break }  // slow = hung or timed out: no retry
    if i < 3 { pause(0.25) }
  }
  return (e == .success ? v : nil, e)
}

/// The app's document-level windows in the window server, on any Space.
func realWindows(_ pid: pid_t) -> [[String: Any]] {
  (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []).filter {
    $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 &&
      ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
        .map { $0.width > 40 && $0.height > 40 } == true
  }
}

/// Why `app` shows no window here, and what to do instead.
func noWindowReason(_ app: NSRunningApplication) -> String {
  let name = app.localizedName ?? "The app"
  if attrRetry(axApp(app), "AXRole").error == .cannotComplete {
    return "\(name) isn't answering accessibility right now (error -25204: busy, or napping while its windows are " +
      "on another Space). Retry in a moment; if it persists, ask the user to bring \(name) to this desktop."
  }
  return "\(name) has no open window. Open one through the menu (e.g. {\"menu\": [\"File\", \"New\"]}) or ask the user."
}

/// Windows on other Spaces (the user in a full-screen app, say) are missing from AXWindows. Their AX
/// elements can still be made from a remote token (pid, 0, 'coco', element id), the way alt-tab-macos
/// finds them; _AXUIElementGetWindow ties an element to its window-server id. Both are private: when
/// missing, only the current Space's windows are found.
enum RemoteAX {
  typealias CreateFn = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
  typealias GetWinFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
  static let lib = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW)
  static let create = dlsym(lib, "_AXUIElementCreateWithRemoteToken").map { unsafeBitCast($0, to: CreateFn.self) }
  static let getWin = dlsym(lib, "_AXUIElementGetWindow").map { unsafeBitCast($0, to: GetWinFn.self) }

  static func windowID(_ el: AXUIElement) -> CGWindowID? {
    var id: CGWindowID = 0
    return getWin?(el, &id) == .success && id != 0 ? id : nil
  }

  /// Per tool call: window id -> element found, and ids already searched for (helper windows that are
  /// no AX window would otherwise be searched again on every windows() call).
  static var found: [pid_t: [CGWindowID: AXUIElement]] = [:]
  static var searched: [pid_t: Set<CGWindowID>] = [:]
  static func reset() { (found, searched) = ([:], [:]) }

  /// AX windows of `pid` for the window-server ids `want`, in `want`'s order. At most 150 ms per call,
  /// and none at all once the app stops answering.
  static func windows(_ pid: pid_t, _ want: [CGWindowID]) -> [AXUIElement] {
    guard let create, getWin != nil, !want.isEmpty else { return [] }
    var found = Self.found[pid] ?? [:]
    let todo = want.filter { found[$0] == nil && !(searched[pid] ?? []).contains($0) }
    searched[pid, default: []].formUnion(todo)
    let deadline = Date(timeIntervalSinceNow: 0.15)
    for n in UInt64(0)..<3000 where !todo.allSatisfy({ found[$0] != nil }) {
      if Date() > deadline { break }
      var token = Data(count: 20)
      token.withUnsafeMutableBytes { b in
        b.storeBytes(of: pid, toByteOffset: 0, as: pid_t.self)
        b.storeBytes(of: Int32(0), toByteOffset: 4, as: Int32.self)
        b.storeBytes(of: Int32(0x636f_636f), toByteOffset: 8, as: Int32.self)  // 'coco'
        b.storeBytes(of: n, toByteOffset: 12, as: UInt64.self)
      }
      guard let el = create(token as CFData)?.takeRetainedValue() else { continue }
      var r: CFTypeRef?
      let err = AXUIElementCopyAttributeValue(el, "AXRole" as CFString, &r)
      if err == .cannotComplete { break }  // not answering: don't spend 1.5 s per token
      guard err == .success, r as? String == "AXWindow", owner(el) == pid,
            let id = windowID(el), todo.contains(id) else { continue }
      found[id] = el
    }
    Self.found[pid] = found
    return want.compactMap { found[$0] }
  }
}

func windows(_ appEl: AXUIElement, _ sel: String?) throws -> [AXUIElement] {
  // Only real windows: a napping app can answer AXFocusedWindow with itself (whose children include
  // the menu bar with the Apple menu).
  let isWindow = { (w: AXUIElement) in role(w) == "AXWindow" }
  let listed = attrRetry(appEl, "AXWindows")
  var all = (elArray(listed.value) ?? []).filter(isWindow)
  for k in ["AXFocusedWindow", "AXMainWindow"] {
    if let w = elAttr(appEl, k), isWindow(w), !all.contains(where: { CFEqual($0, w) }) { all.append(w) }
  }
  // A window id already listed here needs no search of other Spaces (the costly part).
  if let sel, sel.hasPrefix("#"), let id = CGWindowID(sel.dropFirst()),
     let w = all.first(where: { RemoteAX.windowID($0) == id }) {
    return [w]
  }
  // Windows the window server has but AX didn't list (other Spaces), front to back.
  let known = Set(all.compactMap(RemoteAX.windowID))
  let missing = realWindows(owner(appEl)).compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
    .filter { !known.contains($0) }
  let remote = listed.error == .success ? RemoteAX.windows(owner(appEl), missing) : []  // app not answering: skip
  all += remote
  guard let sel else {
    if let f = elAttr(appEl, "AXFocusedWindow"), isWindow(f) { return [f] }
    if let m = elAttr(appEl, "AXMainWindow"), isWindow(m) { return [m] }
    return Array(all.prefix(1))  // this Space's windows first (coordinate clicks need one)
  }
  if sel == "all" { return all }
  if sel.hasPrefix("#"), let id = CGWindowID(sel.dropFirst()) {
    guard let w = all.first(where: { RemoteAX.windowID($0) == id }) else {
      throw Fail("Window \(sel) is gone (closed?). snapshot with window \"all\" lists the windows.")
    }
    return [w]
  }
  if let i = Int(sel) {
    guard i > 0, all.indices.contains(i - 1) else { throw Fail("No window \(i); the app has \(all.count).") }
    return [all[i - 1]]
  }
  let hits = all.filter { (attr($0, "AXTitle") as? String ?? "").lowercased().contains(sel.lowercased()) }
  guard !hits.isEmpty else { throw Fail("No window title contains \"\(sel)\". apps lists window titles.") }
  return hits
}

/// Reads the tree, giving each element a stable id ("e14") for as long as it lives.
/// `within`: read only that element's subtree. Its refs are added to the known ones (the others stay usable),
/// and it never replaces the full read that diffs compare against.
func snapshot(_ app: NSRunningApplication, window: String?, menubar: Bool, within: AXUIElement? = nil) throws -> [Node] {
  try requirePermission()
  let appEl = axApp(app)
  let st = states[app.processIdentifier] ?? AppState()
  states[app.processIdentifier] = st
  let budget = 8.0, deadline = Date(timeIntervalSinceNow: budget)
  Prof.mark("  snapshot: axApp")
  var roots = try within.map { [$0] } ?? windows(appEl, window)
  Prof.mark("  snapshot: windows")
  // Menu bar items, without the Apple menu (system commands: shut down, log out, force quit).
  if within == nil, menubar, let mb = attrRetry(appEl, "AXMenuBar").value, isEl(mb) { roots += children(mb as! AXUIElement).dropFirst() }
  if roots.isEmpty { throw Fail(noWindowReason(app)) }
  var ids: [ElKey: String] = [:], byId: [String: AXUIElement] = [:], sig: [String: String] = [:], count = 0
  var slow = false, capped = false, rootErr: AXError?
  let focused = elAttr(appEl, "AXFocusedUIElement").map { ElKey(el: $0) }

  /// `row`: text of the nearest row/cell up to 8 levels above (or this one), as liveIdentity reads it.
  func build(_ el: AXUIElement, _ depth: Int, _ row: (text: String, up: Int)?) -> RawNode? {
    guard count < maxElements, depth < maxDepth else { capped = true; return nil }
    guard Date() < deadline else { slow = true; return nil }
    count += 1
    var arr: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(el, attrNames, AXCopyMultipleAttributeOptions(rawValue: 0), &arr)
    if depth == 0, err != .success { rootErr = err; return nil }
    let v = (arr as? [AnyObject]) ?? []
    let get = { (i: Int) -> AnyObject? in i < v.count ? v[i] : nil }
    let r = get(0) as? String ?? "AXUnknown", secure = get(1) as? String == "AXSecureTextField"
    // Never descend into a whole menu bar (Apple menu) or the app itself; menubar: true adds the bar's items.
    if r == "AXMenuBar" || r == "AXApplication" { return nil }
    let key = ElKey(el: el)
    let ctx = rowRoles.contains(r) ? (rowText(el), 0) : row.flatMap { $0.up < 8 ? ($0.text, $0.up + 1) : nil }
    // Lists and tables: only the rows on screen (their columns repeat the cells).
    let visible = ["AXTable": "AXVisibleRows", "AXOutline": "AXVisibleRows", "AXList": "AXVisibleChildren",
                   "AXGrid": "AXVisibleChildren"][r].flatMap { attr(el, $0) }
    let kids = elArray(visible) ?? elArray(get(9)) ?? []
    let derived = childLabel(r, get(2), get(3), secure, kids)
    let mine = identity(r, label(get(2), or: derived) as AnyObject?, get(3), row: ctx?.0)
    // Same object, other content (a reused view): a new ref, so old refs to it are refused.
    let kept = (st.ids[key]).flatMap { st.sig[$0] == mine ? $0 : nil }
    let id = kept ?? ids[key] ?? { defer { nextRef += 1 }; return "e\(nextRef)" }()
    ids[key] = id
    byId[id] = el
    sig[id] = mine
    var flags: [String] = []
    if key == focused { flags.append("focused") }
    if get(6) as? Bool == false { flags.append("disabled") }
    if get(8) as? Bool == true { flags.append("selected") }
    if secure { flags.append("secure") }
    if r == "AXWindow", let id = RemoteAX.windowID(el) { flags.append("#\(id)") }  // stable, unlike its title
    var title = [get(2), get(3), get(5)].compactMap { $0 as? String }.first { !$0.isEmpty }
    if title == nil, let sub = get(1) as? String, r == "AXButton" { title = short(sub) }  // CloseButton…
    if title == nil { title = derived }
    let raw = get(4)
    let value = secure ? nil : (raw as? String ?? (raw as? NSNumber)?.stringValue)
    let descend = !leafRoles.contains(r)
    let acts = r == "AXStaticText" || r == "AXImage" ? [] : actionNames(el)
    return RawNode(id: id, role: r, title: title, value: value, actions: acts, flags: flags,
                   children: descend ? kids.compactMap { build($0, depth + 1, ctx) } : [])
  }

  // A part read alone gets the row context a full read would give it (as liveIdentity reads it), so its
  // elements keep their refs and signatures.
  let seed = within.flatMap { w in
    ancestors(w, limit: 9).enumerated().dropFirst().first { rowRoles.contains(role($0.element)) }
      .map { (text: rowText($0.element), up: $0.offset - 1) }
  }
  let raw = roots.compactMap { build($0, 0, seed) }
  let nodes = raw.flatMap(flatten)
  Prof.mark("  snapshot: build \(count) elements")
  let name = app.localizedName ?? "The app"
  (st.partial, st.capped) = (slow, capped)
  if slow && count < 200 {
    throw Fail("\(name) answers too slowly (stopped after \(Int(budget)) s, \(count) elements read), likely napping " +
               "with its window on another Space. Ask the user to bring it to this desktop, or pick a smaller window.")
  }
  if nodes.isEmpty, let e = rootErr {
    throw Fail(e == .cannotComplete ? noWindowReason(app) : "\(name)'s window can't be read (AX error \(e.rawValue)).")
  }
  if within != nil {
    st.ids.merge(ids) { $1 }
    st.byId.merge(byId) { $1 }
    st.sig.merge(sig) { $1 }
    st.scopedRaw = raw
  } else {
    (st.ids, st.byId, st.sig, st.window, st.menubar, st.raw) = (ids, byId, sig, window, menubar, raw)
  }
  return nodes
}

/// Re-reads until two reads agree (the UI settled) or `limit` seconds pass.
/// The app's own change notifications: settling waits for them to go quiet instead of
/// re-reading the whole tree until two reads agree.
enum Changes {
  private static var observers: [pid_t: AXObserver] = [:]
  private static var refused: [pid_t: Date] = [:]  // retried after a minute
  /// When each app last posted a notification (delivered while the main run loop runs, e.g. in pause()).
  static var last: [pid_t: Date] = [:]
  static let names = ["AXValueChanged", "AXUIElementDestroyed", "AXCreated", "AXFocusedUIElementChanged",
                      "AXWindowCreated", "AXTitleChanged", "AXSelectedChildrenChanged", "AXSelectedRowsChanged",
                      "AXRowCountChanged", "AXLayoutChanged", "AXSelectedTextChanged", "AXMenuOpened", "AXMenuClosed",
                      "AXSheetCreated", "AXFocusedWindowChanged", "AXExpandedChanged"]

  /// Watches `pid` from now on (once per process). False when the app accepts no notification.
  @discardableResult static func watch(_ pid: pid_t) -> Bool {
    if observers[pid] != nil { return true }
    if let t = refused[pid], Date().timeIntervalSince(t) < 60 { return false }
    refused[pid] = Date()
    var obs: AXObserver?
    let note: AXObserverCallback = { _, _, _, ref in
      Changes.last[pid_t(truncatingIfNeeded: Int(bitPattern: ref))] = Date()
    }
    guard AXObserverCreate(pid, note, &obs) == .success, let obs else { return false }
    let appEl = AXUIElementCreateApplication(pid)
    let ref = UnsafeMutableRawPointer(bitPattern: Int(pid))
    var added = 0
    for n in names {
      let e = AXObserverAddNotification(obs, appEl, n as CFString, ref)
      if e == .cannotComplete { return false }  // not answering: don't wait out the timeout 16 times
      if e == .success { added += 1 }
    }
    guard added > 0 else { return false }
    refused[pid] = nil
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    observers[pid] = obs
    return true
  }

  static func forget(_ pid: pid_t) {
    if let o = observers.removeValue(forKey: pid) {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
    }
    (last[pid], refused[pid]) = (nil, nil)
  }
}

/// Drops what was known about a process that quit (its pid can be reused).
func forget(_ pid: pid_t) {
  Changes.forget(pid)
  Opened.forget(pid)
  (states[pid], shortcutCache[pid]) = (nil, nil)
  electronTried.remove(pid)
}

/// The tree once the UI stopped changing (at most `limit` s) after actions that began at `since`.
/// Quiet time counts from the last notification or the end of the actions, whichever is later: input sent
/// with postToPid is handled after the call that sent it returned.
func settled(_ app: NSRunningApplication, window: String?, menubar: Bool, since: Date, ended: Date,
             limit: Double = 2.5) throws -> [Node] {
  let pid = app.processIdentifier, start = Date(), end = Date(timeIntervalSinceNow: limit)
  if Changes.watch(pid) {
    while Date() < end {
      pause(0.02)
      let now = Date().timeIntervalSinceReferenceDate
      let quiet = quietTime(now: now, lastNote: Changes.last[pid]?.timeIntervalSinceReferenceDate,
                            since: since.timeIntervalSinceReferenceDate, ended: ended.timeIntervalSinceReferenceDate)
      switch settleStep(elapsed: Date().timeIntervalSince(start), quiet: quiet) {
      case .wait: continue
      case .read: return try snapshot(app, window: window, menubar: menubar)
      case .compare: break
      }
      break
    }
  } else {
    pause(0.05)
  }
  var prev = try snapshot(app, window: window, menubar: menubar)
  while Date() < end {
    pause(0.1)
    let cur = try snapshot(app, window: window, menubar: menubar)
    if cur == prev { return cur }
    prev = cur
  }
  return prev
}

/// The live element for a ref from the app's latest snapshot.
func element(_ app: NSRunningApplication, _ ref: String) throws -> AXUIElement {
  guard let el = states[app.processIdentifier]?.byId[ref] else {
    throw Fail("\(ref) is not in the latest snapshot of this app; take a new snapshot and use its refs.")
  }
  var v: CFTypeRef?
  if AXUIElementCopyAttributeValue(el, "AXRole" as CFString, &v) == .invalidUIElement {
    throw Fail("\(ref) no longer exists (the UI changed); take a new snapshot.")
  }
  // Some apps reuse element objects for other content (rows after a sort or scroll).
  if let was = states[app.processIdentifier]?.sig[ref],
     was != liveIdentity(el) {
    throw Fail("\(ref) now shows something else than in the snapshot; take a new snapshot.")
  }
  return el
}

/// Rows and cells have no title: their first text (two levels down, never a password field) tells them apart.
let rowRoles: Set = ["AXRow", "AXCell"]

/// The first text of a row or cell (two levels down, never a password field): rows have no title.
func rowText(_ el: AXUIElement) -> String {
  let kids = children(el)
  // Labels only: never an editable field's value (typing into a cell must not change the row's identity).
  return (kids + kids.prefix(8).flatMap(children)).lazy.filter { !textRoles.contains(role($0)) && !isSecure($0) }
    .compactMap { role($0) == "AXStaticText" ? attr($0, "AXValue") as? String : attr($0, "AXTitle") as? String }
    .first { !$0.isEmpty } ?? ""
}

/// What a ref showed: its own role/title/description plus the text of the row or cell it is in
/// (itself or the nearest within 8 levels up), so a control in a reused cell view is told apart.
func identity(_ role: String, _ title: AnyObject?, _ desc: AnyObject?, row: String?) -> String {
  signature(role: role, title: title as? String, desc: desc as? String, text: row)
}

func liveIdentity(_ el: AXUIElement) -> String {
  let row = ancestors(el, limit: 9).first { rowRoles.contains(role($0)) }.map(rowText)
  let r = role(el), title = attr(el, "AXTitle"), desc = attr(el, "AXDescription")
  return identity(r, label(title, or: childLabel(r, title, desc, isSecure(el), children(el))) as AnyObject?, desc, row: row)
}

/// The label an unlabeled leaf (a button with a text child) shows: the first text of its children.
func childLabel(_ role: String, _ title: AnyObject?, _ desc: AnyObject?, _ secure: Bool, _ kids: [AXUIElement]) -> String? {
  guard (title as? String ?? "").isEmpty, (desc as? String ?? "").isEmpty, leafRoles.contains(role), !secure else { return nil }
  return kids.lazy.compactMap { attr($0, "AXValue") as? String ?? attr($0, "AXTitle") as? String }.first { !$0.isEmpty }
}

// MARK: - Actions

func refuseSecure(_ el: AXUIElement) throws {
  if isSecure(el) { throw Fail("Password fields are off limits; ask the user to fill this one.") }
}

/// Menu items whose shortcut is a blocked combo (Quit, Log Out, Force Quit, Hide Others) and the
/// app menu's Services submenu (acts on other apps) are never pressed.
/// An item of the menu bar's menus (not a context menu).
func inMenuBar(_ el: AXUIElement) -> Bool {
  ancestors(el, limit: 12).contains { role($0) == "AXMenuBar" }
}

func refuseBlockedMenu(_ el: AXUIElement) throws {
  if opensMenu(role: role(el), childRoles: children(el).map(role)) {
    throw Fail("Opening menus is not allowed (the keyboard could then reach the Apple menu); press the command " +
               "itself, e.g. {\"menu\": [\"File\", \"Export\", \"PDF…\"]}.")
  }
  // Services: the app menu's submenu (the bar item after the Apple menu), and the same-titled
  // submenu of context menus.
  let subs = ancestors(el, limit: 12).filter { role($0) == "AXMenuItem" && !children($0).isEmpty }
  if !subs.isEmpty {
    // The app menu's only submenu is Services (its title is localized).
    let services = elAttr(AXUIElementCreateApplication(owner(el)), "AXMenuBar").flatMap { children($0).dropFirst().first }
      .map { children($0).flatMap(children).filter { !children($0).isEmpty }.compactMap { attr($0, "AXTitle") as? String } }
    let titles = services.flatMap { $0.isEmpty ? nil : $0 } ?? ["Services"]  // more than one: block them all
    if subs.contains(where: { titles.contains(attr($0, "AXTitle") as? String ?? "\u{0}") }) {
      throw Fail("The Services menu is blocked (it acts on other apps).")
    }
  }
  // Quit (and its ⌥ alternates) is the app menu's last group (macOS convention), whatever shortcut it has.
  if role(el) == "AXMenuItem", let menu = elAttr(el, "AXParent"), let barItem = elAttr(menu, "AXParent"),
     role(barItem) == "AXMenuBarItem", let bar = elAttr(barItem, "AXParent"),
     let appMenu = children(bar).dropFirst().first, CFEqual(appMenu, barItem) {
    let items = children(menu)
    let lastGroup = items.suffix(from: (items.lastIndex(where: isSeparator) ?? -1) + 1)
    if lastGroup.contains(where: { CFEqual($0, el) }) {
      throw Fail("\(attr(el, "AXTitle") as? String ?? "Quit") is blocked (quits the app).")
    }
  }
  guard role(el) == "AXMenuItem",
        let k = menuCombo(char: attr(el, "AXMenuItemCmdChar") as? String, glyph: attr(el, "AXMenuItemCmdGlyph") as? Int,
                          modifiers: attr(el, "AXMenuItemCmdModifiers") as? Int ?? 0), isBlocked(k) else { return }
  throw Fail("\(attr(el, "AXTitle") as? String ?? "That menu item") is blocked (quit, log out, force quit).")
}

/// A key combo that is some menu item's shortcut is refused when that item would be (Services items,
/// Apple-menu items, user-remapped shortcuts of blocked items).
var shortcutCache: [pid_t: (combos: [KeyCombo], at: Date)] = [:]

/// Shortcuts that reach blocked items: everything in the Apple menu, the app menu's Quit group and its
/// Services submenu (with user-remapped shortcuts too). Read from the menu bar, cached 60 s per app.
func blockedMenuShortcuts(_ app: NSRunningApplication, _ appEl: AXUIElement) throws -> [KeyCombo] {
  let pid = app.processIdentifier
  if let c = shortcutCache[pid], Date().timeIntervalSince(c.at) < 60 { return c.combos }
  let read = attrRetry(appEl, "AXMenuBar")
  guard let v = read.value, isEl(v) else {
    if read.error == .attributeUnsupported || read.error == .noValue { return [] }  // an app without menus
    throw Fail("Can't read the app's menus to check this shortcut (AX error \(read.error.rawValue)); retry, or use menu.")
  }
  let bar = v as! AXUIElement
  let combo = { (item: AXUIElement) in
    menuCombo(char: attr(item, "AXMenuItemCmdChar") as? String, glyph: attr(item, "AXMenuItemCmdGlyph") as? Int,
              modifiers: attr(item, "AXMenuItemCmdModifiers") as? Int ?? 0)
  }
  /// Every item under `top` (bar item > AXMenu > items, submenus too), at most 600.
  func items(_ top: AXUIElement) throws -> [AXUIElement] {
    var out: [AXUIElement] = [], queue = children(top).flatMap(children)
    while !queue.isEmpty {
      guard out.count < 600 else { throw Fail("The app's menus are too large to check shortcuts; use menu instead of key.") }
      let i = queue.removeFirst()
      out.append(i)
      queue += children(i).flatMap(children)
    }
    return out
  }
  let tops = children(bar)
  var blocked: [AXUIElement] = []
  if let apple = tops.first { blocked += try items(apple) }
  if tops.count > 1, let menu = children(tops[1]).first {
    let own = children(menu)
    blocked += own.suffix(from: (own.lastIndex(where: isSeparator) ?? -1) + 1)  // Quit group
    for sub in own where !children(sub).isEmpty { blocked += [sub] + (try items(sub)) }  // Services
  }
  let combos = blocked.compactMap(combo)
  shortcutCache[pid] = (combos, Date())
  return combos
}

/// A menu separator: no title, disabled, no shortcut.
func isSeparator(_ item: AXUIElement) -> Bool {
  (attr(item, "AXTitle") as? String ?? "").isEmpty && attr(item, "AXEnabled") as? Bool == false
    && attr(item, "AXMenuItemCmdChar") == nil
}

/// Shortcuts of all Services (they act on other apps; the Services menu fills in only when opened,
/// so the menu tree can't show them): from `pbs -dump` plus the user's own in NSServicesStatus.
var serviceCache: (combos: [KeyCombo], at: Date)?
func serviceShortcuts() -> [KeyCombo] {
  if let c = serviceCache, Date().timeIntervalSince(c.at) < 60 { return c.combos }
  let p = Process(), out = Pipe()
  p.executableURL = URL(fileURLWithPath: "/System/Library/CoreServices/pbs")
  p.arguments = ["-dump"]
  (p.standardInput, p.standardOutput, p.standardError) = (FileHandle.nullDevice, out, FileHandle.nullDevice)
  var combos: [KeyCombo] = []
  if (try? p.run()) != nil {
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }  // never block on pbs
    DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: killer)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    var status: Int32 = 0
    waitpid(p.processIdentifier, &status, 0)
    killer.cancel()
    combos = serviceCombos(pbsDump: String(decoding: data, as: UTF8.self))
  }
  let user = UserDefaults(suiteName: "pbs")?.dictionary(forKey: "NSServicesStatus") ?? [:]
  combos += user.values.compactMap { ($0 as? [String: Any])?["key_equivalent"] as? String }.compactMap(serviceCombo)
  serviceCache = (combos, Date())
  return combos
}

let textRoles: Set = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

/// Press without moving the mouse: AXPress, else focus a text field, else select a row.
/// Focusing a field in another window of the app the user is in would pull their focus there.
func refuseFocusSteal(_ app: NSRunningApplication, _ el: AXUIElement) throws {
  guard app.isActive, !sameWindow(windowOf(el), elAttr(axApp(app), "AXFocusedWindow")) else { return }
  throw Fail("The user is working in another window of \(app.localizedName ?? "this app"); focusing this " +
             "element would take their focus. Use set, or wait.")
}

/// Menu commands act on the app's main window. When the call works in a window of its own, that window has to
/// be the main one: raised within the app if the user is elsewhere, refused if the user is in the app.
func readyForMenu(_ app: NSRunningApplication) throws {
  guard let w = workWindow else { return }
  let appEl = axApp(app)
  if sameWindow(elAttr(appEl, "AXMainWindow"), w) { return }
  if app.isActive {
    throw Fail("Menu commands would act on the user's window (they are in \(app.localizedName ?? "the app")); " +
               "use refs in your window instead, or wait.")
  }
  AXUIElementPerformAction(w, kAXRaiseAction as CFString)
  pause(0.15)
  guard sameWindow(elAttr(appEl, "AXMainWindow"), w) else {
    throw Fail("Your window could not be made the app's main window, so a menu command could hit another " +
               "window; use refs in your window instead.")
  }
}

func press(_ app: NSRunningApplication, _ el: AXUIElement) throws -> String {
  try refuseSecure(el)
  try refuseBlockedMenu(el)
  let r = role(el)
  if r == "AXMenuItem", inMenuBar(el) { try readyForMenu(app) }
  if textRoles.contains(r) {
    try refuseFocusSteal(app, el)
    if setAttr(el, "AXFocused", kCFBooleanTrue) == .success { return "focused" }
  }
  let actions = actionNames(el)
  var pressErr = AXError.success
  if actions.contains("AXPress") {
    pressErr = AXUIElementPerformAction(el, "AXPress" as CFString)
    if pressErr == .success { return "pressed" }
    if pressErr == .cannotComplete {
      throw Fail("AXPress on \(short(r)) got no answer (AX error -25204): it may have run. Check a new snapshot " +
                 "before retrying.")
    }
  }
  var settable: DarwinBoolean = false
  if AXUIElementIsAttributeSettable(el, "AXSelected" as CFString, &settable) == .success, settable.boolValue,
     setAttr(el, "AXSelected", kCFBooleanTrue) == .success { return "selected" }
  if pressErr != .success {
    throw Fail("AXPress on \(short(r)) failed (AX error \(pressErr.rawValue)). Take a new snapshot and check.")
  }
  throw Fail("\(short(r)) has no press action" + (actions.isEmpty ? "" : " (it has: \(actions.joined(separator: ", ")))")
             + ". Try its row/parent, the menu bar, or keys.")
}

/// `el` and its parents, at most 64 (an app could report a cycle).
func ancestors(_ el: AXUIElement, limit: Int = 64) -> [AXUIElement] {
  var out = [el]
  while out.count < limit, let p = elAttr(out[out.count - 1], "AXParent") { out.append(p) }
  return out
}

func owner(_ el: AXUIElement) -> pid_t {
  var p: pid_t = 0
  AXUIElementGetPid(el, &p)
  return p
}

func short(_ r: String) -> String { r.hasPrefix("AX") ? String(r.dropFirst(2)) : r }

func setValue(_ app: NSRunningApplication, _ el: AXUIElement, _ value: String) throws -> String {
  try refuseSecure(el)
  // Some fields (Safari's address bar) only take a new value in editing mode: focus them first, unless the
  // user is in another window of this app (focusing would pull theirs).
  if textRoles.contains(role(el)), attr(el, "AXFocused") as? Bool == false,
     !app.isActive || sameWindow(windowOf(el), elAttr(axApp(app), "AXFocusedWindow")) {
    setAttr(el, "AXFocused", kCFBooleanTrue)
  }
  let err = setAttr(el, "AXValue", value as CFString)
  guard err == .success else { throw Fail("The value can't be set here (AX error \(err.rawValue)); try type.") }
  let now = attr(el, "AXValue") as? String
  return now == value ? "set" : "set, but the field now holds \"\(now ?? "")\" (it reformatted or rejected input)"
}

/// Keys posted to each app (first sent, last sent). The app handles them later, so a focus read before it
/// has done so is stale: a tab still in its queue would move focus after the check.
var keysSent: [pid_t: (Date, Date)] = [:]

/// Waits (at most 0.4 s) until the app has handled the keys sent to it: its notifications went quiet, or none came.
func awaitKeys(_ pid: pid_t) {
  guard let (begin, end) = keysSent.removeValue(forKey: pid) else { return }
  while true {
    let now = Date(), elapsed = now.timeIntervalSince(begin)
    let quiet = quietTime(now: now.timeIntervalSinceReferenceDate,
                          lastNote: Changes.last[pid]?.timeIntervalSinceReferenceDate,
                          since: begin.timeIntervalSinceReferenceDate, ended: end.timeIntervalSinceReferenceDate)
    if settleStep(elapsed: elapsed, quiet: quiet) != .wait || elapsed >= 0.4 { return }
    CFRunLoopRunInMode(.defaultMode, 0.01, true)  // delivers the app's notifications
  }
}

/// The window an act call names (its `window`), if any: its keys must not land in another window of the app,
/// such as the user's own browser window.
var workWindow: AXUIElement?

func windowOf(_ el: AXUIElement) -> AXUIElement? { role(el) == "AXWindow" ? el : elAttr(el, "AXWindow") }

func sameWindow(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
  guard let a, let b else { return false }
  if let x = RemoteAX.windowID(a), let y = RemoteAX.windowID(b) { return x == y }
  return CFEqual(a, b)
}

/// Where key events will go: `el` (focused first) or the app's focused element; never unknown, a password
/// field, or a window other than the one the call works in.
func keyTarget(_ app: NSRunningApplication, _ el: AXUIElement?, menuOK: Bool = false) throws -> AXUIElement {
  awaitKeys(app.processIdentifier)
  let appEl = axApp(app)
  let inside = { (f: AXUIElement?) in f.map { ancestors($0, limit: 5).contains { CFEqual($0, el!) } } ?? false }
  if let el {
    try refuseSecure(el)
    if !inside(elAttr(appEl, "AXFocusedUIElement")) {
      // The user is in this app, in another window: focusing the field would pull their window's focus.
      if app.isActive, !sameWindow(windowOf(el), elAttr(appEl, "AXFocusedWindow")) {
        throw Fail("The user is working in another window of \(app.localizedName ?? "this app"); keys can't " +
                   "reach this field without taking their focus. Use set, or type with a ref, or wait.")
      }
      setAttr(el, "AXFocused", kCFBooleanTrue)
      for _ in 0..<6 where !inside(elAttr(appEl, "AXFocusedUIElement")) { pause(0.05) }
      guard inside(elAttr(appEl, "AXFocusedUIElement")) else {
        throw Fail("That element can't take keyboard focus; nothing was sent. Use set, press or menu instead.")
      }
    }
  }
  guard let f = elAttr(appEl, "AXFocusedUIElement") else {
    throw Fail("The app's focused element can't be read, so keys could land anywhere; pass a ref.")
  }
  try refuseSecure(f)
  if let w = workWindow, !sameWindow(windowOf(f), w) {
    throw Fail("Keyboard focus is in another window of the app (perhaps the user's), so keys were not sent. " +
               "Pass a ref in your window, or use set.")
  }
  // An open menu: arrow keys could walk into the Apple menu. Only Escape (to close it) goes there.
  if !menuOK, ancestors(f, limit: 8).contains(where: { role($0).hasPrefix("AXMenu") }) {
    throw Fail("A menu is open; only escape is sent to it. Use menu or press a menu item ref instead.")
  }
  return f
}

/// Inserts at the caret through AX (background, IME-safe); else Unicode key events to the app.
func typeText(_ app: NSRunningApplication, _ el: AXUIElement?, _ text: String) throws -> String {
  let t = try el ?? keyTarget(app, nil)
  try refuseSecure(t)
  let before = attr(t, "AXValue") as? String
  let setErr = setAttr(t, "AXSelectedText", text as CFString)
  if setErr == .cannotComplete {
    return "insert sent, but the app did not confirm (AX error -25204); check the snapshot before retrying"
  }
  if setErr == .success {
    let after = attr(t, "AXValue") as? String
    if after != nil, after != before { return "inserted \(text.count) characters" }
    pause(0.15)  // some apps update the value asynchronously
    if let now = attr(t, "AXValue") as? String, now != before { return "inserted \(text.count) characters" }
    // Accepted but not visible: never type it again as keys (it could go in twice).
    return "inserted \(text.count) characters (unverified: the field's value did not change; check the diff. " +
      "Web page fields often ignore this: use set with the whole new value)"
  }
  if hasControlCharacters(text) {
    throw Fail("This field needs key events, and the text has tab/return/control characters that would move " +
               "focus or press buttons; type the plain parts and send those keys with key.")
  }
  let first = try keyTarget(app, t)
  let units = Array(text.utf16), sentAt = Date()
  // Plain text in a text field keeps focus; anywhere else characters can act as shortcuts.
  defer { if !textRoles.contains(role(first)) { keysSent[app.processIdentifier] = (sentAt, Date()) } }
  for start in stride(from: 0, to: units.count, by: 20) {
    guard let f = elAttr(axApp(app), "AXFocusedUIElement"), CFEqual(f, first) else {
      throw Fail("Focus moved while typing; stopped after \(start) UTF-16 units. Take a new snapshot.")
    }
    let chunk = Array(units[start..<min(start + 20, units.count)])
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
      e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
      e?.postToPid(app.processIdentifier)
    }
    usleep(8000)
  }
  return "sent \(text.count) characters as key events (verify in the diff)"
}

func pressKey(_ app: NSRunningApplication, _ el: AXUIElement?, _ combo: String, times: Int) throws -> String {
  let k = try parseCombo(combo)
  if isBlocked(k) { throw Fail("\(combo) is blocked (quit, log out, force quit, app switching, menu bar keys).") }
  if serviceShortcuts().contains(k) { throw Fail("\(combo) is a Services shortcut (acts on other apps); blocked.") }
  if try blockedMenuShortcuts(app, axApp(app)).contains(k) {
    throw Fail("\(combo) is the shortcut of a blocked menu item (Apple menu, Quit, Services).")
  }
  if let el {
    try refuseSecure(el)
    // Return / Escape on an element that confirms / cancels: do it through AX.
    let semantic = k.flags == 0 ? [36: "AXConfirm", 53: "AXCancel"][Int(k.code)] : nil
    if let a = semantic, actionNames(el).contains(a), AXUIElementPerformAction(el, a as CFString) == .success {
      return a
    }
  }
  let esc = k.code == 53 && k.flags == 0
  var target = try keyTarget(app, el, menuOK: esc)
  let times = min(max(1, times), 100)
  for i in 0..<times {
    if i > 0 { target = try keyTarget(app, nil, menuOK: esc) }  // focus may move (tab): never into a password field
    // Outside a text field even a letter can move focus or open something (web shortcuts, a delete sheet).
    let moves = mayMoveFocus(k) || !textRoles.contains(role(target)), sentAt = Date()
    defer { if moves { keysSent[app.processIdentifier] = (sentAt, Date()) } }
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: nil, virtualKey: k.code, keyDown: down)
      e?.flags = CGEventFlags(rawValue: k.flags)
      e?.postToPid(app.processIdentifier)
    }
    usleep(30000)
  }
  return "sent \(combo)\(times > 1 ? " ×\(times)" : "") (background apps may ignore keys; verify in the diff)"
}

/// Selects `text` in an editable element, or puts the caret before/after it.
func selectText(_ el: AXUIElement, _ text: String, cursor: String?) throws -> String {
  try refuseSecure(el)
  guard let value = attr(el, "AXValue") as? String else { throw Fail("The element has no text value.") }
  let r = (value as NSString).range(of: text)
  guard r.location != NSNotFound else { throw Fail("\"\(text)\" is not in the element's text.") }
  var range = CFRange(location: cursor == "after" ? r.location + r.length : r.location,
                      length: cursor == nil ? r.length : 0)
  guard let v = AXValueCreate(.cfRange, &range), setAttr(el, "AXSelectedTextRange", v) == .success else {
    throw Fail("The element doesn't accept a selection.")
  }
  return cursor.map { "caret \($0) \"\(text)\"" } ?? "selected \"\(text)\""
}

func perform(_ app: NSRunningApplication, _ el: AXUIElement, _ name: String) throws -> String {
  try refuseSecure(el)
  try refuseBlockedMenu(el)
  let have = actionNames(el)
  guard let a = have.first(where: { $0 == name || $0 == "AX" + name || actionLabel($0) == name }) else {
    throw Fail("No \(name) here; available: \(have.isEmpty ? "none" : have.map(actionLabel).joined(separator: ", ")).")
  }
  if inMenuBar(el) { try readyForMenu(app) }  // a menu command acts on the main window, as with press
  if a == "AXRaise", app.isActive {
    throw Fail("Raising a window of \(app.localizedName ?? "the app") would take the user's focus; they are in it.")
  }
  let err = AXUIElementPerformAction(el, a as CFString)
  guard err == .success else { throw Fail("\(a) failed (AX error \(err.rawValue)).") }
  return actionLabel(a)
}

/// Moves the nearest scroll area's scroll bar by whole pages; falls back to wheel events.
func scroll(_ app: NSRunningApplication, _ el: AXUIElement, _ dir: String, pages: Double) throws -> String {
  let pages = min(max(pages.isFinite ? pages : 1, 0), 50)
  let vertical = dir == "up" || dir == "down", sign: Double = (dir == "down" || dir == "right") ? 1 : -1
  var area: AXUIElement? = el
  area = ancestors(el).first { role($0) == "AXScrollArea" }
  if let a = area, let bar = elAttr(a, vertical ? "AXVerticalScrollBar" : "AXHorizontalScrollBar"),
     let cur = attr(bar, "AXValue") as? Double {
    let content = children(a).compactMap(frame).reduce(CGRect.null) { $0.union($1) }
    let view = frame(a) ?? .zero
    let total = vertical ? content.height : content.width, seen = vertical ? view.height : view.width
    let page = total > seen ? seen / (total - seen) : 1
    let next = min(1, max(0, cur + sign * page * pages * 0.9))
    if setAttr(bar, "AXValue", next as CFNumber) == .success {
      return "scrolled \(dir) to \(Int(next * 100))%"
    }
  }
  guard let f = frame(el) else { throw Fail("Nothing scrollable found at this element.") }
  let lines = Int32(sign * pages * 10)
  let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                  wheel1: vertical ? -lines : 0, wheel2: vertical ? 0 : -lines, wheel3: 0)
  e?.location = CGPoint(x: f.midX, y: f.midY)
  e?.postToPid(app.processIdentifier)
  return "sent wheel \(dir) (verify in the diff)"
}

/// Presses a menu bar item by its titles, without opening menus on screen.
func menu(_ appEl: AXUIElement, _ path: [String]) throws -> String {
  let read = attrRetry(appEl, "AXMenuBar")
  guard let bar = read.value, isEl(bar) else {
    throw Fail(read.error == .cannotComplete ? "The app isn't answering accessibility right now (error -25204); retry in a moment."
               : "The app has no menu bar.")
  }
  let norm = { (s: String) in s.lowercased().replacingOccurrences(of: "...", with: "…").trimmingCharacters(in: .whitespaces) }
  var items = Array(children(bar as! AXUIElement).dropFirst()), trail: [String] = []  // not the Apple menu
  for (i, want) in path.enumerated() {
    let titles = items.map { attr($0, "AXTitle") as? String ?? "" }
    guard let k = titles.firstIndex(where: { norm($0) == norm(want) }) else {
      throw Fail("No \"\(want)\" in \(trail.isEmpty ? "the menu bar" : trail.joined(separator: " > ")). " +
                 "Available: \(titles.filter { !$0.isEmpty }.joined(separator: ", "))")
    }
    trail.append(titles[k])
    if i == path.count - 1 {
      try refuseBlockedMenu(items[k])
      if attr(items[k], "AXEnabled") as? Bool == false { throw Fail("\(trail.joined(separator: " > ")) is disabled now.") }
      guard AXUIElementPerformAction(items[k], "AXPress" as CFString) == .success else {
        throw Fail("\(trail.joined(separator: " > ")) could not be pressed.")
      }
      return "pressed \(trail.joined(separator: " > "))"
    }
    items = children(items[k]).flatMap(children)  // item > AXMenu > items
  }
  throw Fail("Give a menu path, e.g. [\"File\", \"New\"].")
}

// MARK: - Screenshot and coordinate click

func windowInfo(_ pid: pid_t, _ id: CGWindowID? = nil) -> [(id: CGWindowID, bounds: CGRect)] {
  let list = CGWindowListCopyWindowInfo(id == nil ? [.optionAll] : [.optionIncludingWindow], id ?? kCGNullWindowID)
    as? [[String: Any]] ?? []
  return list.compactMap { w in
    guard w[kCGWindowOwnerPID as String] as? pid_t == pid, w[kCGWindowLayer as String] as? Int == 0,
          let n = w[kCGWindowNumber as String] as? CGWindowID, id == nil || n == id,
          let b = w[kCGWindowBounds as String] as? NSDictionary,
          let r = CGRect(dictionaryRepresentation: b), r.width > 50, r.height > 50 else { return nil }
    return (n, r)
  }
}

/// The window server's id and bounds for the window `sel` picks. `exact` is false when no window
/// has the AX frame: a Stage Manager thumbnail, another Space, or minimized.
func cgWindow(_ app: NSRunningApplication, _ sel: String?, axWin given: AXUIElement? = nil)
  throws -> (id: CGWindowID, bounds: CGRect, exact: Bool)? {
  let axWin = try given ?? windows(axApp(app), sel).first
  if let id = axWin.flatMap(RemoteAX.windowID), let m = windowInfo(app.processIdentifier, id).first {
    let onScreen = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first?[
      kCGWindowIsOnscreen as String] as? Bool == true
    // On screen as itself: a Stage Manager thumbnail is on screen but smaller than the window.
    let same = axWin.flatMap(frame).map { abs(m.bounds.minX - $0.minX) + abs(m.bounds.minY - $0.minY) +
      abs(m.bounds.width - $0.width) + abs(m.bounds.height - $0.height) < 4 } == true
    return (m.id, m.bounds, onScreen && same)
  }
  let cands = windowInfo(app.processIdentifier)
  let win = axWin.flatMap(frame)
  let close = { (b: CGRect) in win.map { abs(b.minX - $0.minX) + abs(b.minY - $0.minY) + abs(b.width - $0.width) < 3 } ?? false }
  let matches = cands.filter { close($0.bounds) }
  if matches.count == 1 { return (matches[0].id, matches[0].bounds, true) }  // two alike: can't tell which
  return cands.first.map { ($0.id, $0.bounds, false) }
}

/// PNG of one window (works when covered or in the background), at most 1280 px wide.
func screenshot(_ app: NSRunningApplication, window: String?) throws -> (Data, String) {
  try requirePermission(screen: true)
  guard let w = try cgWindow(app, window) else {
    throw Fail("No capturable window for \(app.localizedName ?? "the app").")
  }
  let file = FileManager.default.temporaryDirectory.appendingPathComponent("ghosthand-\(getpid()).png")
  defer { try? FileManager.default.removeItem(at: file) }
  for (cmd, args) in [("/usr/sbin/screencapture", ["-x", "-o", "-l", "\(w.id)", "-t", "png", file.path]),
                      ("/usr/bin/sips", ["-Z", "1280", file.path])] {
    let p = Process()  // stdout is the MCP stream: tools must not write to it
    (p.executableURL, p.arguments) = (URL(fileURLWithPath: cmd), args)
    (p.standardOutput, p.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
    try p.run()
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: killer)
    var status: Int32 = 0  // waitpid, not waitUntilExit: that can return early inside NSApplication
    waitpid(p.processIdentifier, &status, 0)
    killer.cancel()
    guard status == 0 else { throw Fail("\(URL(fileURLWithPath: cmd).lastPathComponent) failed or timed out; retry.") }
  }
  states[app.processIdentifier]?.shotWindow = w.id
  let data = try Data(contentsOf: file)
  let warn = w.exact ? "" : " Warning: the window is not shown as itself (Stage Manager thumbnail, another Space or " +
    "minimized), so clicks on it are refused; use refs or the menu bar."
  return (data, "Window \(Int(w.bounds.width))×\(Int(w.bounds.height)) pt. For click, give x,y in 0...1000 over this image." + warn)
}

/// Clicks a point of the last screenshotted window: through AX in the background, or as a real
/// click with the app brought forward (then the user's app and cursor are put back).
/// Foreground clicks take the user's mouse and bring the app forward: off unless GHOSTHAND_FOREGROUND=1.
let foregroundAllowed = ProcessInfo.processInfo.environment["GHOSTHAND_FOREGROUND"] == "1"
let noForeground = "ghosthand never takes your mouse or screen (GHOSTHAND_FOREGROUND=1 would allow it)"

func click(_ app: NSRunningApplication, x: Double, y: Double, right: Bool, count: Int, foreground: Bool) throws -> String {
  let pid = app.processIdentifier
  guard let wid = states[pid]?.shotWindow else {
    throw Fail("Take a screenshot of this app first; click coordinates are 0...1000 over it.")
  }
  /// The screen point now (the window may have moved, e.g. out of the Stage Manager strip).
  func point() throws -> CGPoint {
    guard let b = windowInfo(pid, wid).first?.bounds else { throw Fail("That window is gone; take a new screenshot.") }
    let p = try toScreen(x: x, y: y, bounds: (b.minX, b.minY, b.width, b.height))
    return CGPoint(x: p.x, y: p.y)
  }
  func hit(_ el: AXUIElement, _ p: CGPoint) -> AXUIElement? {
    var h: AXUIElement?
    return AXUIElementCopyElementAtPosition(el, Float(p.x), Float(p.y), &h) == .success ? h : nil
  }
  /// Shown as itself. What is on top at the point is checked by the hit test: it must belong to the app.
  /// The hit element lies in the screenshot's window (not another window of the app covering it).
  func inShot(_ el: AXUIElement) -> Bool {
    (role(el) == "AXWindow" ? el : elAttr(el, "AXWindow")).flatMap(RemoteAX.windowID) == wid
  }
  func clear(_ p: CGPoint) throws -> Bool {
    let axWin = try windows(axApp(app), "all").first { RemoteAX.windowID($0) == wid }  // the screenshot's window
    guard let w = try cgWindow(app, nil, axWin: axWin), w.id == wid, w.exact else { return false }
    return true
  }
  if foreground && !foregroundAllowed {
    throw Fail("Foreground clicks are off: \(noForeground). Use refs, the menu bar or keys instead.")
  }
  if !foreground {
    let p = try point()
    guard try clear(p), var el = hit(AXUIElementCreateSystemWide(), p), owner(el) == pid, inShot(el) else {
      throw Fail("That point of the window is not visible (covered, Stage Manager thumbnail, another Space or " +
                 "minimized); use refs or the menu bar, or ask the user to show that window.")
    }
    if ancestors(el, limit: 5).contains(where: isSecure) { throw Fail("That point is a password field; ask the user to fill it.") }
    if right { return try perform(app, el, "AXShowMenu") }
    if count == 1 {
      for _ in 0..<4 {
        do { return try press(app, el) + " " + short(role(el)) } catch {
          guard "\(error)".contains("has no press action") else { throw error }  // a refusal: stop
        }
        guard let parent = elAttr(el, "AXParent"), owner(parent) == pid else { break }
        el = parent
      }
    }
    throw Fail("No accessibility action at that point; use refs, the menu bar or keys" +
               (foregroundAllowed ? ", or retry with foreground: true." : "."))
  }
  let previous = NSWorkspace.shared.frontmostApplication
  let cursor = CGEvent(source: nil)?.location ?? .zero
  if previous?.processIdentifier != pid {
    Waker.stop()  // never send events to the app once it is in front
    app.activate(options: [])
    pause(0.6)
  }
  defer {  // also when nothing was clicked
    CGWarpMouseCursorPosition(cursor)
    if let prev = previous, prev.processIdentifier != pid { prev.activate(options: []) }
  }
  let pt = try point()
  let ready = { () throws -> Bool in
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, try point() == pt, try clear(pt),
          let h = hit(AXUIElementCreateSystemWide(), pt), owner(h) == pid, inShot(h) else { return false }
    if ancestors(h, limit: 5).contains(where: isSecure) {
      throw Fail("That point is a password field; ask the user to fill it.")
    }
    return true
  }
  guard try ready() else {
    throw Fail("\(app.localizedName ?? "The app") could not be brought forward with that point visible; nothing was clicked.")
  }
  let (down, up, btn): (CGEventType, CGEventType, CGMouseButton) =
    right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
  CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: btn)?.post(tap: .cghidEventTap)
  for i in 1...min(max(1, count), 3) {
    guard try ready() else { throw Fail("Something covered the point mid-click; stopped after \(i - 1) click(s).") }
    for t in [down, up] {
      let e = CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: pt, mouseButton: btn)
      e?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
      e?.postToPid(pid)  // only the app gets it, even if a window appeared on top since ready()
      usleep(30000)
    }
  }
  pause(0.3)
  return "clicked at (\(Int(pt.x)), \(Int(pt.y))) in the foreground; switching back to the previous app"
}
