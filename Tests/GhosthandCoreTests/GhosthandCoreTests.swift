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
