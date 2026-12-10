import Foundation
import Testing
@testable import GhosthandCore

private func raw(_ id: String, _ role: String, _ title: String? = nil, value: String? = nil,
                 actions: [String] = [], flags: [String] = [], _ kids: [RawNode] = []) -> RawNode {
  RawNode(id: id, role: role, title: title, value: value, actions: actions, flags: flags, children: kids)
}

@Suite struct Flatten {
  @Test func promotesChildrenOfAnonymousContainersAndDropsNoise() {
    let tree = raw("e1", "AXWindow", "Doc", [
      raw("e2", "AXGroup", nil, [
        raw("e3", "AXButton", "Save"),
        raw("e4", "AXScrollBar"),
      ]),
      raw("e5", "AXGroup", "Toolbar", [raw("e6", "AXButton", "Open")]),
    ])
    let nodes = flatten(tree)
    #expect(nodes.map(\.id) == ["e1", "e3", "e5", "e6"])
    #expect(nodes.map(\.depth) == [0, 1, 1, 2])
  }

  @Test func foldsTextOnlyChildrenIntoTheLabel() {
    let row = raw("e1", "AXRow", nil, [
      raw("e2", "AXCell", nil, actions: ["AXOpen"], [raw("e3", "AXStaticText", value: "Downloads"), raw("e4", "AXImage", "arrow")]),
    ])
    let nodes = flatten(row)
    #expect(nodes.map(\.id) == ["e1", "e2"])
    #expect(nodes[1].title == "Downloads")
  }

  @Test func scrollAreaWithOnlyPagingActionsIsAnonymous() {
    let tree = raw("e1", "AXScrollArea", actions: ["AXScrollUpByPage", "AXScrollDownByPage"], [raw("e2", "AXButton", "OK")])
    #expect(flatten(tree).map(\.id) == ["e2"])
  }
}

@Suite struct Actions {
  @Test func customActionsShowTheirName() {
    #expect(actionLabel("Name:Copy\nTarget:0x0\nSelector:(null)") == "Copy")
    #expect(actionLabel("AXShowMenu") == "ShowMenu")
    let n = Node(id: "e1", depth: 0, role: "AXStaticText", title: nil, value: "1",
                 actions: ["Name:Copy\nTarget:0x0\nSelector:(null)"], flags: [])
    #expect(line(n) == "[e1] StaticText = \"1\" (Copy)")
  }
}

@Suite struct Format {
  @Test func lineShowsRoleTitleValueFlagsAndSecondaryActions() {
    let n = Node(id: "e3", depth: 1, role: "AXTextField", title: "Name", value: "Bob",
                 actions: ["AXPress", "AXShowMenu"], flags: ["focused"])
    #expect(line(n) == "  [e3] TextField \"Name\" = \"Bob\" {focused} (ShowMenu)")
  }

  @Test func clipsLongTextAndEscapesNewlines() {
    let n = Node(id: "e1", depth: 0, role: "AXStaticText", title: nil,
                 value: "a\nb" + String(repeating: "x", count: 200), actions: [], flags: [])
    let l = line(n)
    #expect(l.contains("a\\nb"))
    #expect(l.hasSuffix("…\""))
    #expect(l.count < 110)
  }
}

@Suite struct Diffing {
  let a = Node(id: "e1", depth: 0, role: "AXTextField", title: "Q", value: "a", actions: [], flags: [])
  let b = Node(id: "e2", depth: 0, role: "AXButton", title: "Go", value: nil, actions: [], flags: [])
  let c = Node(id: "e3", depth: 0, role: "AXStaticText", title: nil, value: "result", actions: [], flags: [])

  @Test func findsAddedRemovedAndChangedById() {
    var a2 = a
    a2.value = "ab"
    let d = diff(old: [a, b], new: [a2, c])
    #expect(d.added.map(\.id) == ["e3"])
    #expect(d.removed.map(\.id) == ["e2"])
    #expect(d.changed.map(\.new.id) == ["e1"])
    #expect(formatDiff(d) == """
      + [e3] StaticText = "result"
      - [e2] Button "Go"
      ~ [e1] TextField "Q" = "ab" (was = "a")
      """)
  }

  @Test func depthMoveAloneIsNotAChange() {
    var a2 = a
    a2.depth = 3
    #expect(diff(old: [a], new: [a2]).isEmpty)
    #expect(formatDiff(diff(old: [a], new: [a2])) == "(no change)")
  }
}

@Suite struct Capping {
  @Test func cutsAtLineBoundary() {
    let text = (1...100).map { "line \($0)" }.joined(separator: "\n")
    let (out, cut) = cap(text, bytes: 50)
    #expect(cut)
    #expect(out == (1...7).map { "line \($0)" }.joined(separator: "\n"))
    #expect(cap("short", bytes: 50) == ("short", false))
    #expect(cap(String(repeating: "x", count: 80), bytes: 50) == ("", true))
  }
}

@Suite struct Filtering {
  @Test func matchesRoleTitleOrValueCaseInsensitively() {
    let ns = [
      Node(id: "e1", depth: 2, role: "AXButton", title: "Save", value: nil, actions: [], flags: []),
      Node(id: "e2", depth: 1, role: "AXTextField", title: nil, value: "hello", actions: [], flags: []),
    ]
    #expect(filter(ns, query: "button").map(\.id) == ["e1"])
    #expect(filter(ns, query: "AXTextField").map(\.id) == ["e2"])
    #expect(filter(ns, query: "HELL").map(\.id) == ["e2"])
    #expect(filter(ns, query: "save").first?.depth == 0)
  }
}

@Suite struct Keys {
  @Test func parsesCombos() throws {
    let k = try parseCombo("cmd+shift+t")
    #expect(k.code == 17)
    #expect(k.flags == KeyFlag.command | KeyFlag.shift)
    #expect(try parseCombo("Return").code == 36)
    #expect(try parseCombo("cmd++").code == 24)
    #expect(throws: (any Error).self) { try parseCombo("cmd+nope") }
    #expect(throws: (any Error).self) { try parseCombo("hyper+a") }
  }

  @Test func menuShortcutsMapToCombos() throws {
    // AXMenuItemCmdModifiers: 0 = cmd, +1 shift, +2 option, +4 control, +8 no cmd. Glyph 27 = Esc.
    #expect(menuCombo(char: "Q", glyph: nil, modifiers: 0) == (try parseCombo("cmd+q")))
    #expect(menuCombo(char: "Q", glyph: nil, modifiers: 1) == (try parseCombo("cmd+shift+q")))
    #expect(menuCombo(char: nil, glyph: 27, modifiers: 2) == (try parseCombo("cmd+opt+esc")))
    #expect(menuCombo(char: "s", glyph: nil, modifiers: 8) == (try parseCombo("s")))
    #expect(menuCombo(char: nil, glyph: nil, modifiers: 0) == nil)
    #expect(isBlocked(menuCombo(char: "Q", glyph: nil, modifiers: 0)!))
    #expect(!isBlocked(menuCombo(char: "S", glyph: nil, modifiers: 0)!))
  }

  @Test func blocksSessionAndSystemCombos() throws {
    for c in ["cmd+q", "cmd+opt+esc", "ctrl+cmd+q", "cmd+shift+q", "cmd+tab"] {
      #expect(isBlocked(try parseCombo(c)), "\(c)")
    }
    for c in ["ctrl+f1", "ctrl+f2", "ctrl+f3", "ctrl+f4", "ctrl+f7", "ctrl+f8", "cmd+opt+h",
              "ctrl+left", "ctrl+right", "ctrl+up", "ctrl+down", "cmd+shift+/"] {
      #expect(isBlocked(try parseCombo(c)), "\(c)")  // keyboard access to menu bar / Dock; Hide Others
    }
    #expect(!isBlocked(try parseCombo("cmd+w")))
    #expect(!isBlocked(try parseCombo("f2")))
    #expect(!isBlocked(try parseCombo("cmd+/")))
    #expect(!isBlocked(try parseCombo("q")))
  }
}

@Suite struct Coordinates {
  @Test func mapsNormalizedPointIntoWindowBounds() throws {
    let p = try toScreen(x: 500, y: 500, bounds: (x: 100, y: 200, w: 400, h: 300))
    #expect(p.x == 300 && p.y == 350)
    #expect(throws: (any Error).self) { try toScreen(x: 1001, y: 0, bounds: (x: 0, y: 0, w: 10, h: 10)) }
  }
}

@Suite struct Identity {
  @Test func recycledRowsDifferByText() {
    let a = signature(role: "AXRow", title: nil, desc: "", text: "Invoice.pdf")
    #expect(a != signature(role: "AXRow", title: nil, desc: "", text: "Notes.txt"))
    #expect(a == signature(role: "AXRow", title: "", desc: nil, text: "Invoice.pdf"))
    #expect(signature(role: "AXRow", title: nil, desc: nil, text: nil)
            != signature(role: "AXCell", title: nil, desc: nil, text: nil))
  }
}

@Suite struct KeyEvents {
  @Test func controlCharactersAreDetected() {
    #expect(hasControlCharacters("a\tb"))
    #expect(hasControlCharacters("line\r"))
    #expect(hasControlCharacters("x\u{1B}"))
    #expect(!hasControlCharacters("Tiếng Việt có dấu 👍"))
    #expect(!hasControlCharacters("👨‍👩‍👧 family"))  // zero-width joiner is a format char, not control
  }
}

@Suite struct ServiceShortcuts {
  // NSServices NSKeyEquivalent: Command implied, an uppercase letter implies Shift; @ cmd $ shift ~ option ^ control.
  @Test func keyEquivalentsMapToCombos() throws {
    #expect(serviceCombo("Y") == (try parseCombo("cmd+shift+y")))
    #expect(serviceCombo("y") == (try parseCombo("cmd+y")))
    #expect(serviceCombo("$^@C") == (try parseCombo("cmd+shift+ctrl+c")))
    #expect(serviceCombo("$^~@C") == (try parseCombo("cmd+shift+ctrl+opt+c")))
    #expect(serviceCombo("*") == (try parseCombo("cmd+shift+8")))
    #expect(serviceCombo("") == nil)
  }

  @Test func readsThePbsDump() throws {
    let dump = """
    (
        { NSMenuItem = { default = "Make Sticky"; }; NSKeyEquivalent = { default = Y; }; },
        { NSMenuItem = { default = "Spell"; }; NSKeyEquivalent = { }; },
        { NSKeyEquivalent = { default = "$^@C"; }; NSUUID = {length = 20, bytes = 0xe12700e7111bb967}; },
        { NSKeyEquivalent = { default = "\\\\"; }; }
    )
    """
    #expect(serviceCombos(pbsDump: dump) ==
            [try parseCombo("cmd+shift+y"), try parseCombo("cmd+shift+ctrl+c"), try parseCombo("cmd+\\")])
  }
}

@Suite struct AllowlistFile {
  @Test func commentsAndBlankLinesAreIgnored() {
    let text = "# Apps ghosthand may control\n#TextEdit\n# *\n  Calculator  # math\n\nNotes\n"
    #expect(parseAllowList(text) == ["Calculator", "Notes"])
    #expect(parseAllowList("TextEdit\r\n# *\r\nNotes\r\n") == ["TextEdit", "Notes"])
  }
}

@Suite struct Allowlist {
  @Test func matchesNameOrBundleIdAndSupportsWildcard() {
    let list = ["TextEdit", "com.apple.calculator"]
    #expect(isAllowed(name: "textedit", bundleID: "com.apple.TextEdit", list: list))
    #expect(isAllowed(name: "Calculator", bundleID: "com.apple.calculator", list: list))
    #expect(!isAllowed(name: "Mail", bundleID: "com.apple.mail", list: list))
    #expect(isAllowed(name: "Mail", bundleID: "com.apple.mail", list: ["*"]))
    #expect(!isAllowed(name: "Mail", bundleID: "com.apple.mail", list: []))
  }
}

@Suite struct Settling {
  @Test func readsOnceTheAppWentQuiet() {
    #expect(settleStep(elapsed: 0.1, quiet: 0.09) == .read)
    #expect(settleStep(elapsed: 0.1, quiet: 0.03) == .wait)
  }
  @Test func comparesReadsWhenTheAppSaysNothingOrNeverStops() {
    #expect(settleStep(elapsed: 0.1, quiet: nil) == .wait)
    #expect(settleStep(elapsed: 0.15, quiet: nil) == .compare)  // app without notifications, or a no-op
    #expect(settleStep(elapsed: 0.4, quiet: 0.01) == .compare)  // a clock or progress bar keeps posting
  }
}

@Suite struct CompactMenus {
  @Test func menusKeepOnlyCommands() {
    let item = { (id: String, t: String?, f: [String]) in raw(id, "AXMenuItem", t, actions: ["AXCancel", "AXPick"], flags: f) }
    let bar = raw("e1", "AXMenuBarItem", "File", actions: ["AXCancel", "AXPick"], [
      raw("e2", "AXMenu", actions: ["AXCancel"], [item("e3", "New", []), item("e4", nil, ["disabled"]), item("e5", "Open…", [])])])
    #expect(flatten(bar).map(line) == ["[e1] MenuBarItem \"File\"", "  [e3] MenuItem \"New\"", "  [e5] MenuItem \"Open…\""])
  }
  @Test func windowsDontListRaise() {
    #expect(flatten(raw("e1", "AXWindow", "Doc", actions: ["AXRaise"])).map(line) == ["[e1] Window \"Doc\""])
  }
}

@Suite struct QuietTime {
  @Test func countsFromTheEndOfTheActionsWhenTheLastNotificationCameDuringThem() {
    // A focus notification at 0.0 s, typing sent until 0.5 s: at 0.52 s the app has been quiet only 20 ms.
    #expect(quietTime(now: 0.52, lastNote: 0.0, since: 0.0, ended: 0.5) == 0.52 - 0.5)
    #expect(quietTime(now: 0.9, lastNote: 0.7, since: 0.0, ended: 0.5) == 0.9 - 0.7)
    #expect(quietTime(now: 0.9, lastNote: -1, since: 0.0, ended: 0.5) == nil)  // before the actions
    #expect(quietTime(now: 0.9, lastNote: nil, since: 0.0, ended: 0.5) == nil)
  }
}

@Suite struct ValueChanges {
  private func node(_ v: String) -> Node { Node(id: "e3", depth: 0, role: "AXTextArea", title: nil, value: v, actions: [], flags: []) }
  @Test func longTypingShowsItsEnd() {
    let typed = String(repeating: "abcdefghij", count: 30) + "END"
    let out = formatDiff(diff(old: [node("hello")], new: [node("hello" + typed)]))
    #expect(out.contains("END\""))
    #expect(out.contains("\"hello"))
    #expect(out.count < 200)
  }
  @Test func anEditInsideALongValueShowsTheEditOnBothSides() {
    let a = String(repeating: "a", count: 200), b = String(repeating: "b", count: 200)
    let out = formatDiff(diff(old: [node(a + "cat" + b)], new: [node(a + "dog" + b)]))
    #expect(out.contains("= \"…aaaaaaaaaaaaaaadogbbbbbbbbbbbbbbb…\""))
    #expect(out.contains("(was = \"…aaaaaaaaaaaaaaacatbbbbbbbbbbbbbbb…\")"))
    #expect(out.count < 200)
  }
  @Test func shortValuesStayWhole() {
    #expect(formatDiff(diff(old: [node("15")], new: [node("27")])) == "~ [e3] TextArea = \"27\" (was = \"15\")")
  }
}

@Suite struct UnchangedValues {
  @Test func aLongValueThatDidNotChangeShowsItsStart() {
    let text = "Dear Ann, " + String(repeating: "x", count: 200)
    let old = Node(id: "e3", depth: 0, role: "AXTextArea", title: nil, value: text, actions: [], flags: [])
    let new = Node(id: "e3", depth: 0, role: "AXTextArea", title: nil, value: text, actions: [], flags: ["focused"])
    let out = formatDiff(diff(old: [old], new: [new]))
    #expect(out.contains("= \"Dear Ann, "))
  }
}

@Suite struct Labels {
  @Test func anUnreadableTitleFallsBackToTheChildText() {
    // A multi-attribute AX read puts an error value (not nil) where an attribute is missing.
    #expect(label(NSNumber(value: -25205), or: "Save") == "Save")
  }
  @Test func anEmptyTitleFallsBackToTheChildText() {
    #expect(label("", or: "Save") == "Save")
  }
  @Test func aTitleWins() {
    #expect(label("Open", or: "Save") == "Open")
    #expect(label(nil, or: "Save") == "Save")
  }
}

@Suite struct FocusMovingKeys {
  @Test func charactersDoNotMoveFocus() throws {
    for k in ["a", "7", "shift+a", ",", "delete"] { #expect(!mayMoveFocus(try parseCombo(k)), "\(k)") }
  }
  @Test func navigationAndShortcutsMayMoveFocus() throws {
    for k in ["tab", "shift+tab", "return", "escape", "space", "down", "cmd+n", "ctrl+f2", "alt+a"] {
      #expect(mayMoveFocus(try parseCombo(k)), "\(k)")
    }
  }
}

@Suite struct NeverControlled {
  @Test func credentialTerminalSettingsAndClaudeAppsAreBlocked() {
    for b in ["com.apple.Terminal", "com.googlecode.iterm2", "com.apple.keychainaccess", "com.apple.Passwords",
              "com.apple.systempreferences", "com.1password.1password", "com.anthropic.claudefordesktop",
              "com.apple.ScriptEditor2", "com.apple.shortcuts"] {
      #expect(isHardBlocked(b), "\(b)")
    }
  }
  @Test func ordinaryAppsAreNot() {
    for b in ["com.apple.Safari", "com.microsoft.edgemac", "com.apple.TextEdit", nil] { #expect(!isHardBlocked(b)) }
  }
  @Test func evenAStarAllowlistDoesNotAllowThem() {
    #expect(!isAllowed(name: "Terminal", bundleID: "com.apple.Terminal", list: ["*"]))
    #expect(isAllowed(name: "Safari", bundleID: "com.apple.Safari", list: ["*"]))
  }
}

@Suite struct FullText {
  @Test func aFullLineKeepsLongText() {
    let text = "This domain is for use in documentation examples without needing permission. " +
      String(repeating: "More words follow here. ", count: 10) + "THE END"
    let n = Node(id: "e9", depth: 1, role: "AXStaticText", title: nil, value: text, actions: [], flags: [])
    #expect(line(n, full: true).hasSuffix("THE END\""))
    #expect(!line(n).contains("THE END"))
  }
}

@Suite struct SignedAllowList {
  private let sign = { (e: String) in "s" + e.lowercased() }  // stand-in for the HMAC
  @Test func onlyEntriesWithAValidSignatureCount() {
    let text = "TextEdit  # ok:stextedit\nCalculator\n*  # ok:wrong\nFinder # note\n"
    #expect(trustedEntries(text, sign: sign) == ["TextEdit"])
    #expect(untrustedEntries(text, sign: sign) == ["Calculator", "*", "Finder"])
  }
  @Test func signingALineKeepsItsEntryAndNote() {
    #expect(signedLine("Safari", note: "from the dialog", sign: sign) == "Safari  # ok:ssafari from the dialog")
    #expect(trustedEntries(signedLine("Safari", note: "x", sign: sign), sign: sign) == ["Safari"])
  }
  @Test func editorsWithTerminalsAreBlocked() {
    for b in ["com.microsoft.VSCode", "com.todesktop.230313mt7fbt9", "com.jetbrains.pycharm", "dev.zed.Zed"] {
      #expect(isHardBlocked(b), "\(b)")
    }
  }
}

@Suite struct WebReading {
  func n(_ id: String, _ role: String, _ title: String? = nil, _ value: String? = nil,
         _ kids: [RawNode] = [], actions: [String] = ["AXShowMenu"]) -> RawNode {
    RawNode(id: id, role: role, title: title, value: value, actions: actions, flags: [], children: kids)
  }
  var page: RawNode {
    n("e1", "AXWindow", "Wiki", nil, [
      n("e2", "AXButton", "Back", actions: ["AXPress"]),
      n("e3", "AXWebArea", "Screen reader", nil, [
        n("e4", "AXHeading", nil, "1", [n("e5", "AXStaticText", nil, "Screen reader", actions: [])]),
        n("e6", "AXGroup", nil, nil, [
          n("e7", "AXStaticText", nil, "A ", actions: []),
          n("e8", "AXLink", "screen reader", nil, [n("e9", "AXStaticText", nil, "screen reader", actions: [])]),
          n("e10", "AXStaticText", nil, " reads text.", actions: []),
        ]),
        n("e11", "AXGroup", "", "", [n("e12", "AXList", nil, "", [
          n("e13", "AXGroup", nil, nil, [n("e14", "AXLink", "Article")]),
        ])]),
        n("e15", "AXTextField", "Search", nil, [], actions: ["AXShowMenu", "AXConfirm"]),
      ]),
    ], actions: [])
  }
  @Test func showMenuInPagesIsNoise() {
    let lines = flatten(page).map(line)
    #expect(!lines.contains { $0.contains("ShowMenu") })
    #expect(!lines.contains { $0.contains("] Group") || $0.contains("] List") })
    #expect(lines.contains { $0.contains("TextField \"Search\" (Confirm)") })
  }
  @Test func readingTextMergesParagraphsAndKeepsRefs() {
    #expect(readLines(page) == [
      "[e1] Window \"Wiki\"",
      "[e2] Button \"Back\"",
      "# Screen reader",
      "A [screen reader](e8) reads text.",
      "[Article](e14)",
      "[e15] TextField \"Search\" (Confirm)",
    ])
  }
  @Test func largeDiffIsSummarized() {
    let added = (0..<100).map { Node(id: "e\($0)", depth: 1, role: $0 == 0 ? "AXHeading" : "AXStaticText",
                                      title: $0 == 0 ? "News" : nil, value: "t\($0)", actions: [], flags: []) }
    let removed = [Node(id: "x1", depth: 0, role: "AXStaticText", title: nil, value: "old", actions: [], flags: [])]
    let s = briefDiff(diff(old: removed, new: added), limit: 40)
    #expect(s.split(separator: "\n").count < 10)
    #expect(s.contains("+100") && s.contains("-1") && s.contains("Heading \"News\""))
    let small = diff(old: removed, new: Array(added.prefix(3)))
    #expect(briefDiff(small, limit: 40) == formatDiff(small))
  }
}

@Suite struct MoreBlockedEditors {
  @Test func moreEditorsWithTerminalsAreBlocked() {
    #expect(isHardBlocked("com.google.android.studio"))
    #expect(isHardBlocked("dev.zed.Zed-Preview"))
  }
}

@Suite struct FocusedLayout {
  @Test func aFocusedGroupInAPageKeepsItsLine() {
    let page = RawNode(id: "e1", role: "AXWebArea", title: "P", value: nil, actions: [], flags: [], children: [
      RawNode(id: "e2", role: "AXList", title: nil, value: nil, actions: ["AXShowMenu"], flags: ["focused"], children: [
        RawNode(id: "e3", role: "AXLink", title: "A", value: nil, actions: ["AXPress"], flags: [], children: []),
      ]),
    ])
    #expect(flatten(page).map(line).contains { $0.contains("[e2] List {focused}") })
  }
}

@Suite struct AssistantHosts {
  @Test func appsThatRunAssistantsAreNeverControlled() {
    for b in ["com.anthropic.claude-code", "com.openai.codex", "com.google.antigravity", "com.google.antigravity-ide",
              "com.google.GeminiMacOS", "com.github.githubapp", "com.openai.chat"] {
      #expect(isHardBlocked(b), "\(b)")
    }
  }
}

@Suite struct ProtocolVersions {
  func meta(_ v: String) -> [String: Any] { ["_meta": ["io.modelcontextprotocol/protocolVersion": v]] }
  @Test func requestsWithoutMetaAreLegacy() { #expect(requestEra([:]) == .legacy) }
  @Test func modernVersionIsServedStatelessly() { #expect(requestEra(meta("2026-07-28")) == .modern("2026-07-28")) }
  @Test func unknownVersionIsRefused() { #expect(requestEra(meta("1900-01-01")) == .unsupported("1900-01-01")) }
  @Test func legacyVersionInMetaIsLegacy() { #expect(requestEra(meta("2025-11-25")) == .legacy) }
  @Test func initializeAgreesOnALegacyVersion() {
    #expect(initializeVersion("2025-11-25") == "2025-11-25")
    #expect(initializeVersion("2024-11-05") == "2024-11-05")
    #expect(initializeVersion("2099-01-01") == "2025-11-25")
    #expect(initializeVersion(nil) == "2025-11-25")
  }
}

@Suite struct QuittingLaunchedApps {
  let ours: Set<UInt32> = [7], launch: Set<UInt32> = [3]
  func may(launched: Bool = true, userInApp: Bool = false, userUsedIt: Bool = false, _ open: Set<UInt32>?) -> Bool {
    mayQuitLaunched(launched: launched, userInApp: userInApp, userUsedIt: userUsedIt, openNow: open, ours: ours,
                    shownAtLaunch: launch)
  }
  @Test func quitWhenOnlyTheAssistantsAndLaunchWindowsAreOpen() {
    #expect(may([7, 3]))
    #expect(may([3]))  // the assistant opened none: still the app it launched
    #expect(may([]))
  }
  @Test func neverWhenTheWindowListCouldNotBeRead() { #expect(!may(nil)) }
  @Test func neverWhileAnotherWindowIsOpen() { #expect(!may([7, 3, 9])) }
  @Test func neverWhenTheUserIsInItOrUsedItOrDidNotLaunchIt() {
    #expect(!may(userInApp: true, [7]))
    #expect(!may(userUsedIt: true, [7]))
    #expect(!may(launched: false, [7]))
  }
  @Test func windowsSoonAfterLaunchAreTheApps() {
    #expect(shownAtLaunch(secondsSinceLaunch: 2))
    #expect(!shownAtLaunch(secondsSinceLaunch: 30))
    #expect(!shownAtLaunch(secondsSinceLaunch: nil))
  }
}

@Suite struct RequestIDs {
  func parsed(_ json: String) -> Any { (try! JSONSerialization.jsonObject(with: Data("[\(json)]".utf8)) as! [Any])[0] }
  @Test func stringsAndIntegersAreIDs() {
    #expect(isRequestID(parsed("1")))
    #expect(isRequestID(parsed("\"a\"")))
  }
  @Test func othersAreNot() {
    for j in ["null", "true", "1.5", "{}", "[]"] { #expect(!isRequestID(parsed(j)), "\(j)") }
  }
}

@Suite struct SubmenuOpeners {
  @Test func menuBarItemsAndItemsWithASubmenuOpenMenus() {
    #expect(opensMenu(role: "AXMenuBarItem", childRoles: []))
    #expect(opensMenu(role: "AXMenuBarItem", childRoles: ["AXMenu"]))
    #expect(opensMenu(role: "AXMenuItem", childRoles: ["AXMenu"]))
  }
  @Test func leafItemsDoNotEvenWithTextInside() {
    #expect(!opensMenu(role: "AXMenuItem", childRoles: []))
    // A web page's menu item (ARIA menuitem) holds its label as children.
    #expect(!opensMenu(role: "AXMenuItem", childRoles: ["AXStaticText"]))
    #expect(!opensMenu(role: "AXMenuItem", childRoles: ["AXGroup", "AXStaticText"]))
    #expect(!opensMenu(role: "AXButton", childRoles: ["AXMenu"]))
  }
}

@Suite struct PartialReads {
  @Test func completeReadsSayNothing() {
    #expect(partialNote(timedOut: false, capped: false) == "")
  }
  @Test func timeBudgetAndNodeCapAreBothReported() {
    #expect(partialNote(timedOut: true, capped: false).contains("too slowly"))
    let capped = partialNote(timedOut: false, capped: true)
    #expect(capped.contains("partial"))
    #expect(capped.contains("4000"))
    #expect(partialNote(timedOut: true, capped: true).contains("too slowly"))
    #expect(partialNote(timedOut: true, capped: true).contains("4000"))
  }
}

@Suite struct Expectations {
  @Test func appearingIsMetOnAnyMatch() {
    #expect(expectState(matches: 1, gone: false, partial: false) == .met)
    #expect(expectState(matches: 2, gone: false, partial: true) == .met)  // what was read is real
    #expect(expectState(matches: 0, gone: false, partial: false) == .waiting)
    #expect(expectState(matches: 0, gone: false, partial: true) == .waiting)
  }
  @Test func goneNeedsACompleteRead() {
    #expect(expectState(matches: 0, gone: true, partial: false) == .met)
    // A partial read may just not have reached it: not proof that it disappeared.
    #expect(expectState(matches: 0, gone: true, partial: true) == .unconfirmed)
    #expect(expectState(matches: 1, gone: true, partial: false) == .waiting)
  }
}

@Suite struct PressByText {
  private func node(_ id: String, _ role: String, _ title: String?, value: String? = nil) -> Node {
    Node(id: id, depth: 0, role: role, title: title, value: value, actions: [], flags: [])
  }
  let nodes = [
    Node(id: "e1", depth: 0, role: "AXHeading", title: "Xoá nguồn", value: nil, actions: [], flags: []),
    Node(id: "e2", depth: 0, role: "AXMenuItem", title: "Xoá nguồn", value: nil, actions: [], flags: []),
    Node(id: "e3", depth: 0, role: "AXButton", title: "Xoá", value: nil, actions: [], flags: []),
    Node(id: "e4", depth: 0, role: "AXStaticText", title: "Xoá", value: "Xoá", actions: [], flags: []),
    Node(id: "e5", depth: 0, role: "AXButton", title: "Huỷ", value: nil, actions: [], flags: []),
  ]
  @Test func exactLabelOnlyNeverASubstring() {
    #expect(textMatches(nodes, text: "Xoá", role: nil).map(\.id) == ["e3"])
    #expect(textMatches(nodes, text: "nguồn", role: nil).isEmpty)
  }
  @Test func caseSpacesAndUnicodeFormIgnored() {
    #expect(textMatches(nodes, text: "  xoá NGUỒN ", role: nil).map(\.id) == ["e2"])
    let decomposed = "Xoa\u{0301}"  // "Xoá" with a combining accent
    #expect(textMatches(nodes, text: decomposed, role: nil).map(\.id) == ["e3"])
  }
  @Test func textAndHeadingsAreNeverPressed() {
    #expect(!textMatches(nodes, text: "Xoá nguồn", role: nil).contains { $0.id == "e1" })
    #expect(!textMatches(nodes, text: "Xoá", role: nil).contains { $0.id == "e4" })
  }
  @Test func anEmptyLabelMatchesNothing() {
    let withUntitled = nodes + [node("e7", "AXButton", nil), node("e8", "AXCheckBox", "")]
    #expect(textMatches(withUntitled, text: "", role: nil).isEmpty)
    #expect(textMatches(withUntitled, text: "   ", role: nil).isEmpty)
  }
  @Test func roleNarrowsWithOrWithoutPrefix() {
    let two = nodes + [node("e6", "AXLink", "Xoá")]
    #expect(textMatches(two, text: "Xoá", role: nil).map(\.id) == ["e3", "e6"])
    #expect(textMatches(two, text: "Xoá", role: "Link").map(\.id) == ["e6"])
    #expect(textMatches(two, text: "Xoá", role: "AXButton").map(\.id) == ["e3"])
  }
}
