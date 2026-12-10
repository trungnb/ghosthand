// Asks the user, the first time Claude wants an app, whether it may control it.
// The answer comes from a dialog of this process, which the model cannot press: ghosthand never acts on
// itself (it is not a regular app) and its keys go only to the target app. Some apps are never controlled
// (isHardBlocked): credentials, terminals, system settings, scripting tools and Claude itself.
import AppKit
import CryptoKit
import GhosthandCore
import Security

/// Signs allowlist entries with a key kept in the login Keychain, so only this dialog can add trusted lines.
/// The key is made when the server starts, before any request: the file's entries at that moment are signed as
/// they are (trust on first use). A key that goes missing later is replaced without signing anything.
enum AllowKey {
  private static var key: SymmetricKey?
  private static var unusable = false  // the Keychain refused: not asked again in this process
  static var ready: Bool { load(signExisting: false) != nil }

  /// At server start.
  static func prepare() { _ = load(signExisting: true) }
  private static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                             kSecAttrService as String: "ghosthand.allowlist",
                                             kSecAttrAccount as String: "signing-key"]

  /// The entry's signature; with no usable key, a value no line can match (nothing is trusted).
  static func sign(_ entry: String) -> String {
    guard let k = load(signExisting: false) else { return UUID().uuidString }
    let mac = HMAC<SHA256>.authenticationCode(for: Data(entry.lowercased().utf8), using: k)
    return mac.prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  private static func load(signExisting: Bool) -> SymmetricKey? {
    if let key { return key }
    if unusable { return nil }
    var out: CFTypeRef?
    var q = query
    q[kSecReturnData as String] = true
    let status = SecItemCopyMatching(q as CFDictionary, &out)
    if status == errSecSuccess, let d = out as? Data {
      key = SymmetricKey(data: d)
    } else if status == errSecItemNotFound {
      var bytes = [UInt8](repeating: 0, count: 32)
      guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
      var add = query
      add[kSecValueData as String] = Data(bytes)
      guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { return nil }
      key = SymmetricKey(data: Data(bytes))
      if signExisting, let text = try? String(contentsOf: allowFile, encoding: .utf8) {
        try? signAll(text, note: "listed before signing began", sign: sign)
          .write(to: allowFile, atomically: true, encoding: .utf8)
      }
    }
    if key == nil { unusable = true }  // any other status (access refused): nothing is trusted, every app asks
    return key
  }

}

/// Apps allowed for this server process only ("Allow This Session"), by lowercased bundle id or name.
private var sessionGrants: Set<String> = []
/// Apps the user turned down (or did not answer for), and when: not asked again for 10 minutes.
private var declined: [String: Date] = [:]
/// GHOSTHAND_ASK=0, or a test allowlist (GHOSTHAND_ALLOW_FILE), never asks: an app not listed is refused.
private let askUser = ProcessInfo.processInfo.environment["GHOSTHAND_ASK"] != "0"
  && ProcessInfo.processInfo.environment["GHOSTHAND_ALLOW_FILE"] == nil

private func key(_ name: String, _ bundleID: String?) -> String { (bundleID ?? name).lowercased() }

/// What the apps tool says about an app that is not allowed yet.
func notAllowedYet(name: String, bundleID: String?) -> String {
  if isHardBlocked(bundleID) { return "never controlled" }
  if !askUser { return "not allowed" }
  if let t = declined[key(name, bundleID)], Date().timeIntervalSince(t) < 600 { return "declined by the user" }
  return "asks the user on first use"
}

/// Allowed without asking: listed in the allowlist, or allowed for this session; never a blocked app.
func allowedNow(name: String, bundleID: String?) -> Bool {
  !isHardBlocked(bundleID)
    && (isAllowed(name: name, bundleID: bundleID, list: allowList()) || sessionGrants.contains(key(name, bundleID)))
}

/// Whether Claude may control the app; asks the user the first time (the call waits for the answer).
func permit(name: String, bundleID: String?, icon: NSImage?) throws {
  if isHardBlocked(bundleID) {
    throw Fail("\(name) is never controlled (passwords, terminals, System Settings, scripting tools and Claude " +
               "itself stay with the user).")
  }
  if allowedNow(name: name, bundleID: bundleID) { return }
  let k = key(name, bundleID)
  if let t = declined[k], Date().timeIntervalSince(t) < 600 {
    throw Fail("The user did not allow \(name) a moment ago; do not ask again now. Tell the user what you need.")
  }
  guard askUser else { throw notAllowed(name) }
  switch ask(name, icon: icon) {
  case .session:
    sessionGrants.insert(k)
  case .always:
    sessionGrants.insert(k)
    let entry = bundleID ?? name
    // Kept only if it can be signed (a usable Keychain key) and read back (no "#" in it); else this session only.
    if AllowKey.ready, !entry.contains("#") { remember(entry) } else {
      FileHandle.standardError.write(Data("ghosthand: \(name) allowed for this session only (can't sign it)\n".utf8))
    }
  case .no:
    declined[k] = Date()
    throw Fail("The user did not allow Claude to control \(name). Do not retry; tell the user what you need.")
  }
}

private enum Answer { case session, always, no }

/// A dialog in front of everything, on every Space (also over a full-screen app). No answer in 2 minutes = no.
private func ask(_ name: String, icon: NSImage?) -> Answer {
  let alert = NSAlert()
  alert.messageText = "Let Claude control \(name)?"
  alert.informativeText = "Claude will read \(name)'s windows and press buttons, type and choose menu items " +
    "in it, in the background. \"Always\" adds it to \(allowFile.path), where you can remove it."
  if let icon { alert.icon = icon }
  // Return and Escape both mean no: a keystroke meant for another app must not grant anything. The allow
  // buttons also wait a second, so a click already on its way can't land on them.
  alert.addButton(withTitle: "Don't Allow")
  alert.addButton(withTitle: "Allow This Session")
  alert.addButton(withTitle: "Always Allow")
  alert.buttons[0].keyEquivalent = "\u{1b}"  // Escape; Return answers nothing
  alert.buttons[1].keyEquivalent = ""
  alert.buttons[1].isEnabled = false
  alert.buttons[2].isEnabled = false
  alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
  alert.window.level = .modalPanel
  let userApp = NSWorkspace.shared.frontmostApplication
  NSApp.activate(ignoringOtherApps: true)
  let arm = Timer(timeInterval: 1, repeats: false) { _ in alert.buttons[1...].forEach { $0.isEnabled = true } }
  let timeout = Timer(timeInterval: 120, repeats: false) { _ in NSApp.abortModal() }
  RunLoop.main.add(arm, forMode: .modalPanel)
  RunLoop.main.add(timeout, forMode: .modalPanel)
  let answer = alert.runModal()
  (arm.invalidate(), timeout.invalidate())
  userApp?.activate(options: [])  // focus goes back to the app the user was in (hide would hide the badge too)
  switch answer {
  case .alertSecondButtonReturn: return .session
  case .alertThirdButtonReturn: return .always
  default: return .no
  }
}

/// Adds the app to the user's allowlist file.
private func remember(_ entry: String) {
  try? FileManager.default.createDirectory(at: allowFile.deletingLastPathComponent(), withIntermediateDirectories: true)
  let note = "allowed from the dialog, \(ISO8601DateFormatter().string(from: Date()))"
  let line = signedLine(entry, note: note, sign: AllowKey.sign) + "\n"
  if let h = try? FileHandle(forWritingTo: allowFile) {
    defer { try? h.close() }
    _ = try? h.seekToEnd()
    try? h.write(contentsOf: Data(("\n" + line).utf8))
  } else {
    try? line.write(to: allowFile, atomically: true, encoding: .utf8)
  }
}
