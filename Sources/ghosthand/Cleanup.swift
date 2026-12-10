// Closes what the assistant opened once it is no longer used: windows that appeared during its actions and apps
// it launched. Runs on `done`, after 10 minutes without a call to that app, and when the server stops.
// Only those windows are touched; an app the assistant launched is quit only if the user has not used it, its window
// list could be read, and only the assistant's windows and those shown at launch are open (see mayQuitLaunched).
import AppKit
import GhosthandCore

enum Opened {
  private static var mine: [pid_t: Set<CGWindowID>] = [:]
  private static var launched: [pid_t: Date] = [:]
  /// Windows an app the assistant launched showed at launch (restored, possibly the user's): never closed one by
  /// one, but no reason to keep the app running (a normal quit keeps them for next time).
  private static var atLaunch: [pid_t: Set<CGWindowID>] = [:]
  /// Launched apps the user went to: theirs now, never quit.
  private static var userUsed: Set<pid_t> = []
  private static var activations: NSObjectProtocol?
  private static var lastUse: [pid_t: Date] = [:]
  private static var timer: Timer?
  static let idle: TimeInterval = 600
  /// A tool call is running: the idle sweep waits (its waker and window lookups would replace the call's).
  /// When a call ends, a launched app still in front is the user's: a call gives focus back when its app comes
  /// forward by itself.
  static var busy = false { didSet { if !busy { for pid in launched.keys { noteVisit(pid) } } } }

  static func ids(_ pid: pid_t) -> Set<CGWindowID> {
    Set(realWindows(pid).compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
  }

  /// Notes a call to `pid`, and the windows it has now that it did not have `before` (read at `readAt`).
  static func used(_ pid: pid_t, before: Set<CGWindowID>? = nil, readAt: Date = Date()) {
    // Windows already there soon after a launch are the app's own (some come after launchedApp looked).
    if let t = launched[pid], shownAtLaunch(secondsSinceLaunch: readAt.timeIntervalSince(t)) {
      atLaunch[pid, default: []].formUnion((before ?? ids(pid)).subtracting(mine[pid] ?? []))
    }
    if let before {
      let new = ids(pid).subtracting(before)
      if !new.isEmpty { mine[pid, default: []].formUnion(new) }
    }
    lastUse[pid] = Date()
    if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in sweep() } }
  }

  static func launchedApp(_ pid: pid_t) {
    launched[pid] = Date()
    // Restored windows can take a few seconds: wait until the window list holds still for a second (at most 4 s),
    // so they are not taken for windows the assistant's first actions open.
    var seen = ids(pid), stillSince = Date()
    let deadline = Date(timeIntervalSinceNow: 4)
    while Date() < deadline, Date().timeIntervalSince(stillSince) < 1 {
      pause(0.25)
      let now = ids(pid)
      if now != seen { (seen, stillSince) = (now, Date()) }
    }
    atLaunch[pid] = seen
    if activations == nil {
      activations = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { n in
        // An app also comes forward by itself (at launch, during a call: focus is given back), so it counts as
        // the user's only if it is still in front a second later, outside a call.
        guard let pid = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
        else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { noteVisit(pid) } }
      }
    }
    used(pid)
  }

  /// A launched app in front outside a call is the user's; during a call, looked at again once it ends.
  private static func noteVisit(_ pid: pid_t) {
    guard launched[pid] != nil, !busy, NSRunningApplication(processIdentifier: pid)?.isActive == true else { return }
    userUsed.insert(pid)
  }

  /// Closes the assistant's windows in `app`, or quits it when the assistant launched it and only the assistant's windows are open.
  /// Never touches the window the user is in.
  static func close(_ app: NSRunningApplication) -> String {
    let pid = app.processIdentifier, name = app.localizedName ?? "the app"
    let userApp = NSWorkspace.shared.frontmostApplication
    Waker.start(app)  // an app napping on another Space would answer nothing (the idle sweep finds it so)
    defer { Waker.stop(); giveFocusBack(to: userApp, from: app) }  // closing a window can bring its app forward
    lastUse[pid] = nil
    // Open = in the accessibility tree: an app can keep a closed window's surface around (Safari does).
    // nil = the list could not be read: nothing is closed or quit.
    func read() -> [AXUIElement]? {
      let el = axApp(app)
      guard attrRetry(el, "AXWindows").error == .success, let all = try? windows(el, "all") else { return nil }
      return all
    }
    // For quitting, a window counts as open if either the accessibility tree or the window server has it: a window
    // whose AX read failed must not look closed. (Surfaces of windows the assistant closed are its own.)
    func openForQuit(_ ax: [AXUIElement]) -> Set<CGWindowID> { Set(ax.compactMap(RemoteAX.windowID)).union(ids(pid)) }
    guard let axWindows = read() else {
      lastUse[pid] = Date()  // tried again at the next idle sweep
      return "\(name) did not answer; nothing closed. Call done again later."
    }
    let ours = mine[pid] ?? [], now = Set(axWindows.compactMap(RemoteAX.windowID))
    let open = now.intersection(ours)
    guard !open.isEmpty else {
      mine[pid] = nil
      return quitIfLaunched(app, now: openForQuit(axWindows), ours: ours)
        ?? "No window the assistant opened is still open in \(name)."
    }
    let userWindow = app.isActive ? elAttr(axApp(app), "AXFocusedWindow").flatMap(RemoteAX.windowID) : nil
    for w in axWindows {
      guard let id = RemoteAX.windowID(w), open.contains(id), id != userWindow, let b = elAttr(w, "AXCloseButton")
      else { continue }
      AXUIElementPerformAction(b, kAXPressAction as CFString)
    }
    pause(0.4)
    let afterAX = read(), after = afterAX.map { Set($0.compactMap(RemoteAX.windowID)) }
    let left = (after ?? now).intersection(ours)
    mine[pid] = left.isEmpty ? nil : left
    if left.isEmpty, let afterAX, let quit = quitIfLaunched(app, now: openForQuit(afterAX), ours: ours) {
      return "Closed the assistant's window(s). " + quit
    }
    return "Closed \(open.count - left.count) of \(open.count) window(s) the assistant opened in \(name)" +
      (left.isEmpty ? "." : "; \(left.count) still open (in use, or waiting for an answer such as saving), left as is.")
  }

  /// Quits an app the assistant launched when only the assistant's windows are open (`now`, as just read) and the
  /// user is not in it. A normal quit: the app asks about unsaved work.
  private static func quitIfLaunched(_ app: NSRunningApplication, now: Set<CGWindowID>, ours: Set<CGWindowID>) -> String? {
    let pid = app.processIdentifier
    guard mayQuitLaunched(launched: launched[pid] != nil, userInApp: app.isActive, userUsedIt: userUsed.contains(pid),
                          openNow: now, ours: ours, shownAtLaunch: atLaunch[pid] ?? []) else { return nil }
    app.terminate()
    forget(pid)
    return "Asked \(app.localizedName ?? "the app") to quit (the assistant launched it)."
  }

  /// Apps not called for `idle` seconds: close what the assistant opened there.
  private static func sweep() {
    guard !busy else { return }
    defer { RemoteAX.reset() }
    let cutoff = Date(timeIntervalSinceNow: -idle)
    for (pid, t) in lastUse where t < cutoff {
      guard let app = NSRunningApplication(processIdentifier: pid) else { lastUse[pid] = nil; continue }
      FileHandle.standardError.write(Data("ghosthand: idle: \(close(app))\n".utf8))
    }
    if lastUse.isEmpty { timer?.invalidate(); timer = nil }
  }

  /// When the server stops (the session ended).
  static func closeAll() {
    defer { RemoteAX.reset() }
    for pid in Set(mine.keys).union(launched.keys) {
      guard let app = NSRunningApplication(processIdentifier: pid) else { continue }
      FileHandle.standardError.write(Data("ghosthand: exit: \(close(app))\n".utf8))
    }
  }

  /// Whether the assistant called on `pid` in this session (only those apps are cleaned up).
  static func knows(_ pid: pid_t) -> Bool { lastUse[pid] != nil || mine[pid] != nil || launched[pid] != nil }

  static func forget(_ pid: pid_t) {
    (mine[pid], lastUse[pid], launched[pid], atLaunch[pid]) = (nil, nil, nil, nil)
    userUsed.remove(pid)
  }
}
