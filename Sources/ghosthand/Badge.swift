// Shows the user which window ghosthand is working in, attached to that window:
// one click-through, window-sized transparent overlay per window, ordered right above it, following
// it ~30 times a second and staying on its Space. Inside it, drawn only on the window's edge so nothing of
// the app is covered: a faint clay hairline rim and a comet of light that keeps circling it, plus a brief
// glow ring (clipped to the window) around each element an action touches. A menu bar item names the
// app(s) under control, seen from every Space, until 20 s after the last call.
// Ordered directly above the window, so whatever covers the window covers it too (a check of the
// windows above wrongly counted the Dock's full-screen transparent window). Hidden while the window is a
// Stage Manager thumbnail, on another Space or minimized. Never takes focus. GHOSTHAND_BADGE=0 turns it off.
import AppKit
import QuartzCore

enum Badge {
  /// Claude's clay orange and a darker shade (values UNVERIFIED against Anthropic's brand guide).
  static let clay = NSColor(srgbRed: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255, alpha: 1)
  static let clayDark = NSColor(srgbRed: 0xC1 / 255, green: 0x5F / 255, blue: 0x3C / 255, alpha: 1)
  static var enabled = false
  static let idle: TimeInterval = 20
  /// Window corner radius (macOS 26 windows measure about 10–13 pt) and one lap of the comet.
  static let corner: CGFloat = 12, lap: CFTimeInterval = 2.6
  /// The comet: a short bright head and longer, fainter tails (length pt, width pt, opacity).
  static let comet: [(CGFloat, CGFloat, Float)] = [(150, 1.5, 0.22), (70, 2, 0.5), (26, 2.6, 1)]

  final class Overlay {
    let panel: NSPanel, edge: [CAShapeLayer], axWindow: AXUIElement  // edge[0]: the rim, then the comet
    var until: Date, bounds = CGRect.null, ticks = 0
    init(panel: NSPanel, edge: [CAShapeLayer], axWindow: AXUIElement) {
      (self.panel, self.edge, self.axWindow) = (panel, edge, axWindow)
      until = Date(timeIntervalSinceNow: Badge.idle)
    }
  }

  private static var overlays: [CGWindowID: Overlay] = [:]
  private static var current: [pid_t: CGWindowID] = [:]
  private static var timer: Timer?
  private static var controlled: [pid_t: (name: String, until: Date)] = [:]
  private static var status: NSStatusItem?

  /// Shows (or keeps) the indicator on the window `sel` picks.
  static func mark(_ app: NSRunningApplication, _ sel: String?) {
    guard enabled else { return }
    controlled[app.processIdentifier] = (app.localizedName ?? "an app", Date(timeIntervalSinceNow: idle))
    showStatus()
    if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in tick() } }
    // Already marked (the same window by id, or the app's current one when no window is named): just keep it.
    // With no window named, the marked one only while it is still the app's focused window.
    let focused = { elAttr(axApp(app), "AXFocusedWindow").flatMap(RemoteAX.windowID) }
    let known = sel.flatMap { $0.hasPrefix("#") ? CGWindowID($0.dropFirst()) : nil }
      ?? (sel == nil ? current[app.processIdentifier].flatMap { $0 == focused() ? $0 : nil } : nil)
    if let id = known, let o = overlays[id] {
      current[app.processIdentifier] = id
      o.until = Date(timeIntervalSinceNow: idle)
      return
    }
    guard let axWin = try? windows(axApp(app), sel).first,
          let w = try? cgWindow(app, sel, axWin: axWin),
          w.exact || RemoteAX.windowID(axWin).map({ $0 == w.id }) ?? false else { return }  // never another window
    current[app.processIdentifier] = w.id
    let o = overlays[w.id] ?? make(axWin)
    o.until = Date(timeIntervalSinceNow: idle)
    overlays[w.id] = o
    follow(w.id, o)
  }

  /// "✳ Calculator" in the menu bar while Claude controls it; gone when nothing is.
  private static func showStatus() {
    let names = controlled.values.map(\.name).sorted()
    guard !names.isEmpty else {
      status.map { NSStatusBar.system.removeStatusItem($0) }
      status = nil
      return
    }
    if status == nil { status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength) }
    let title = NSMutableAttributedString(string: "✳ ", attributes: [.foregroundColor: clay])
    title.append(NSAttributedString(string: names.joined(separator: ", ")))
    status?.button?.attributedTitle = title
    status?.button?.toolTip = "Claude is controlling " + names.joined(separator: ", ") + " (ghosthand)"
  }

  /// A glow ring around element `el`, only if it is in the marked window; clipped to it, fading out.
  static func flash(_ app: NSRunningApplication, _ el: AXUIElement) {
    guard enabled, let wid = current[app.processIdentifier], let o = overlays[wid], o.panel.isVisible,
          let win = elAttr(el, "AXWindow"), CFEqual(win, o.axWindow),
          let r = frame(el)?.insetBy(dx: -3, dy: -3).intersection(o.bounds), !r.isEmpty else { return }
    let ring = CALayer()
    ring.frame = local(r, o)
    ring.borderColor = clay.cgColor
    ring.borderWidth = 3
    // Round controls get a round ring, others a rounded rectangle.
    ring.cornerRadius = abs(r.width - r.height) < 6 ? min(r.width, r.height) / 2 : 7
    ring.shadowColor = clay.cgColor
    ring.shadowRadius = 8
    ring.shadowOpacity = 1
    o.panel.contentView?.layer?.addSublayer(ring)
    CATransaction.begin()
    CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
    let fade = CABasicAnimation(keyPath: "opacity")
    (fade.fromValue, fade.toValue, fade.duration) = (1.0, 0.0, 1.4)
    fade.timingFunction = CAMediaTimingFunction(name: .easeIn)  // stays bright, then fades
    ring.opacity = 0
    ring.add(fade, forKey: "fade")
    CATransaction.commit()
  }

  private static func make(_ axWin: AXUIElement) -> Overlay {
    let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    (p.isOpaque, p.backgroundColor, p.hasShadow, p.ignoresMouseEvents) = (false, .clear, false, true)
    p.collectionBehavior = [.transient, .ignoresCycle]  // lives on the Space it is shown on, like the window
    let root = NSView()
    root.wantsLayer = true
    root.layer?.masksToBounds = true  // rings never leave the window
    p.contentView = root
    let rim = CAShapeLayer()
    (rim.lineWidth, rim.opacity) = (1, 0.35)
    let edge = [rim] + comet.map { _, width, opacity in
      let l = CAShapeLayer()
      (l.lineWidth, l.opacity, l.lineCap) = (width, opacity, .round)
      (l.shadowColor, l.shadowRadius, l.shadowOpacity, l.shadowOffset) = (clay.cgColor, 5, 1, .zero)
      return l
    }
    for l in edge {
      (l.fillColor, l.strokeColor) = (nil, clay.cgColor)
      root.layer?.addSublayer(l)
    }
    return Overlay(panel: p, edge: edge, axWindow: axWin)
  }

  /// Rim and comet for a window of `size`: the comet's dashes run once round the rim per lap.
  private static func shape(_ o: Overlay, _ size: CGSize) {
    let r = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
    let path = CGPath(roundedRect: r, cornerWidth: corner, cornerHeight: corner, transform: nil)
    let around = 2 * (r.width + r.height) - 8 * corner + 2 * .pi * corner
    for (l, (length, _, _)) in zip(o.edge.dropFirst(), comet) {
      l.lineDashPattern = [NSNumber(value: Double(length)), NSNumber(value: Double(around - length))]
      let run = CABasicAnimation(keyPath: "lineDashPhase")  // the dash's front moves along the rim
      (run.fromValue, run.toValue, run.duration, run.repeatCount) = (length, length - around, lap, .infinity)
      l.add(run, forKey: "orbit")
    }
    o.edge.forEach { $0.path = path }
  }

  /// Screen rect (top-left origin) to the overlay's layer coordinates (bottom-left origin).
  private static func local(_ r: CGRect, _ o: Overlay) -> CGRect {
    CGRect(x: r.minX - o.bounds.minX, y: o.bounds.maxY - r.maxY, width: r.width, height: r.height)
  }

  /// The window's frame with a 0.1 s timeout (read 30 times a second: a hung app must not stall the server).
  /// The timeout belongs to this element object, which a snapshot may share: it goes back to the global one.
  private static func quickFrame(_ el: AXUIElement) -> CGRect? {
    AXUIElementSetMessagingTimeout(el, 0.1)
    defer { AXUIElementSetMessagingTimeout(el, 0) }
    return frame(el)
  }

  /// Moves the overlay onto the window and re-orders it right above. Hides it while the window
  /// can't be shown; returns false once the window no longer exists.
  @discardableResult
  private static func follow(_ id: CGWindowID, _ o: Overlay) -> Bool {
    let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] ?? []
    guard let w = info.first else { return false }
    guard w[kCGWindowIsOnscreen as String] as? Bool == true,
          let b = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
          let ax = quickFrame(o.axWindow),  // as itself: not a thumbnail, and the same window
          abs(ax.width - b.width) + abs(ax.height - b.height) + abs(ax.minX - b.minX) + abs(ax.minY - b.minY) < 4 else {
      o.panel.orderOut(nil)
      return true
    }
    o.ticks += 1
    let moved = b != o.bounds
    if moved {
      let resized = b.size != o.bounds.size
      o.bounds = b
      let top = NSScreen.screens.first?.frame.height ?? 0
      o.panel.setFrame(CGRect(x: b.minX, y: top - b.maxY, width: b.width, height: b.height), display: false)
      if resized {
        CATransaction.begin()
        CATransaction.setDisableActions(true)  // follow the window, no implicit animation
        shape(o, b.size)
        CATransaction.commit()
      }
    }
    if moved || !o.panel.isVisible || o.ticks % 15 == 0 { o.panel.order(.above, relativeTo: Int(id)) }
    return true
  }


  private static func tick() {
    for (id, o) in overlays where Date() >= o.until || !follow(id, o) {
      o.panel.orderOut(nil)
      overlays[id] = nil
      current = current.filter { $0.value != id }
    }
    let before = controlled.count
    controlled = controlled.filter { Date() < $0.value.until }
    if controlled.count != before { showStatus() }
    if overlays.isEmpty && controlled.isEmpty { timer?.invalidate(); timer = nil }
  }
}
