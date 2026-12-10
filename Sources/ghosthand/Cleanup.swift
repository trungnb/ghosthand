// Closes what Claude opened once it is no longer used: windows that appeared during its actions and apps
// it launched. Runs on `done`, after 10 minutes without a call to that app, and when the server stops.
// Only those windows are touched; an app is quit only if Claude launched it and no other window is open.
import AppKit

enum Opened {
  private static var mine: [pid_t: Set<CGWindowID>] = [:]
  private static var launched: Set<pid_t> = []
  private static var lastUse: [pid_t: Date] = [:]
  private static var timer: Timer?
  static let idle: TimeInterval = 600

  static func ids(_ pid: pid_t) -> Set<CGWindowID> {
    Set(realWindows(pid).compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
  }

  /// Notes a call to `pid`, and the windows it has now that it did not have `before` the call.
  static func used(_ pid: pid_t, before: Set<CGWindowID>? = nil) {
    if let before {
      let new = ids(pid).subtracting(before)
      if !new.isEmpty { mine[pid, default: []].formUnion(new) }
    }
    lastUse[pid] = Date()
    if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in sweep() } }
  }

  /// An app Claude launched: its first windows are Claude's too.
  static func launchedApp(_ pid: pid_t) {
    launched.insert(pid)
    mine[pid, default: []].formUnion(ids(pid))
    used(pid)
  }

  /// Closes Claude's windows in `app`, or quits it when Claude launched it and only Claude's windows are open.
  /// Never touches the window the user is in.
  static func close(_ app: NSRunningApplication) -> String {
    let pid = app.processIdentifier, name = app.localizedName ?? "the app"
    let userApp = NSWorkspace.shared.frontmostApplication
    defer { giveFocusBack(to: userApp, from: app) }  // closing a window can bring its app forward
    lastUse[pid] = nil
    // Open = in the accessibility tree: an app can keep a closed window's surface around (Safari does).
    let axWindows = (try? windows(axApp(app), "all")) ?? []
    let axIds = { Set(((try? windows(axApp(app), "all")) ?? []).compactMap(RemoteAX.windowID)) }
    let ours = mine[pid] ?? [], now = Set(axWindows.compactMap(RemoteAX.windowID))
    let open = now.intersection(ours)
    guard !open.isEmpty else {
      mine[pid] = nil  // the user closed them (an app left running without windows may still be in use)
      return "No window Claude opened is still open in \(name)."
    }
    let others = now.subtracting(ours)
    let userWindow = app.isActive ? elAttr(axApp(app), "AXFocusedWindow").flatMap(RemoteAX.windowID) : nil
    for w in axWindows {
      guard let id = RemoteAX.windowID(w), open.contains(id), id != userWindow, let b = elAttr(w, "AXCloseButton")
      else { continue }
      AXUIElementPerformAction(b, kAXPressAction as CFString)
    }
    pause(0.4)
    let after = axIds(), left = after.intersection(ours)
    mine[pid] = left.isEmpty ? nil : left
    if launched.contains(pid), others.isEmpty, after.isEmpty, !app.isActive {
      app.terminate()  // Claude launched it and closed all it had open: a normal quit
      launched.remove(pid)
      return "Closed Claude's window(s) in \(name) and asked it to quit (Claude launched it)."
    }
    return "Closed \(open.count - left.count) of \(open.count) window(s) Claude opened in \(name)" +
      (left.isEmpty ? "." : "; \(left.count) still open (in use, or waiting for an answer such as saving), left as is.")
  }

  /// Apps not called for `idle` seconds: close what Claude opened there.
  private static func sweep() {
    let cutoff = Date(timeIntervalSinceNow: -idle)
    for (pid, t) in lastUse where t < cutoff {
      guard let app = NSRunningApplication(processIdentifier: pid) else { lastUse[pid] = nil; continue }
      FileHandle.standardError.write(Data("ghosthand: idle: \(close(app))\n".utf8))
    }
    if lastUse.isEmpty { timer?.invalidate(); timer = nil }
  }

  /// When the server stops (the session ended).
  static func closeAll() {
    for pid in Set(mine.keys).union(launched) {
      guard let app = NSRunningApplication(processIdentifier: pid) else { continue }
      FileHandle.standardError.write(Data("ghosthand: exit: \(close(app))\n".utf8))
    }
  }

  static func forget(_ pid: pid_t) { (mine[pid], lastUse[pid]) = (nil, nil); launched.remove(pid) }
}
