import Cocoa
import ApplicationServices

/// Claude mode: reads the Claude desktop app's window through the Accessibility API and turns it into sessions,
/// messages, prompts and buttons the phone can show as real text. It relies on the roles and labels the app gives
/// to screen readers, not on pixels, and only ever returns what is in the window right now. Nothing is stored or logged.
final class ClaudeApp {
    static let shared = ClaudeApp()
    static let bundleID = "com.anthropic.claudefordesktop"

    private let queue = DispatchQueue(label: "macremote.claude")
    private var cached: (at: Date, state: State)?
    private var primed: pid_t = 0

    // Elements the phone may press, by a number that stays the same for as long as the element exists.
    private struct Ref: Hashable {
        let element: AXUIElement
        static func == (a: Ref, b: Ref) -> Bool { CFEqual(a.element, b.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }
    private var keys: [Ref: Int] = [:]
    private var pressable: [Int: Pressable] = [:]
    // A new range each launch, so a number from before a restart can't mean a different button now.
    private var nextKey = Int.random(in: 1...1_000_000) * 100_000

    struct Pressable {
        let element: AXUIElement
        let label: String
        /// For buttons in a prompt: a fingerprint of the prompt's text, so an answer can't land on a different question.
        /// For sessions: their group.
        let context: String
        /// Plain navigation (sessions, Chat/Code, New, menus) may be found again by name if the app has redrawn it.
        /// Answers and anything in the conversation may not.
        let byName: Bool

        func matches(_ label: String, _ context: String) -> Bool {
            self.label == label && (self.context == context || (byName && context.isEmpty))
        }
    }

    struct State {
        var json: [String: Any]
        /// While a dialog is open, the app hides everything behind it.
        var hasDialog: Bool { (json["prompt"] as? [String: Any])?["dialog"] as? Bool == true }
        var version: String
        var pid: pid_t
        var windowID: CGWindowID
        var composer: AXUIElement?
        var draft: String
        var feedStart: AXUIElement?
        var feedEnd: AXUIElement?
        var pressable: [Int: Pressable]
    }

    // MARK: - Reading

    func read(maxAge: TimeInterval = 0.25) async throws -> State {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try self.readNow(maxAge: maxAge)) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Blocking version, for the input queue.
    func readSync() throws -> State { try queue.sync { try readNow(maxAge: 0) } }

    static func runningApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }

    private func readNow(maxAge: TimeInterval) throws -> State {
        if let cached, Date().timeIntervalSince(cached.at) < maxAge { return cached.state }
        guard Permissions.accessibility else {
            throw RemoteError("MacRemote needs Accessibility permission on the Mac "
                              + "(System Settings → Privacy & Security → Accessibility).", 403)
        }
        // macOS doesn't expose app windows while the screen is locked.
        if Session.isLocked { return remember(empty("locked", pid: 0)) }
        guard let app = Self.runningApp() else {
            let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) != nil
            return remember(empty(installed ? "notRunning" : "notInstalled", pid: 0))
        }
        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 2)
        if primed != pid {
            // Electron apps only build this tree when asked.
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            primed = pid
        }
        guard let window = mainWindow(axApp) else { return remember(empty("noWindow", pid: pid)) }
        let root = Node(window, depth: 0)
        guard let web = root.first({ $0.role == "AXWebArea" && !$0.kids.isEmpty }) else { return remember(empty("loading", pid: pid)) }
        return remember(build(web, window: window, pid: pid))
    }

    private func remember(_ state: State) -> State {
        cached = (Date(), state)
        pressable = state.pressable
        if keys.count > 6000 { keys = keys.filter { state.pressable[$0.value] != nil } }
        return state
    }

    private func empty(_ status: String, pid: pid_t) -> State {
        State(json: ["status": status], version: status, pid: pid, windowID: 0, composer: nil, draft: "",
              feedStart: nil, feedEnd: nil, pressable: [:])
    }

    private func mainWindow(_ app: AXUIElement) -> AXUIElement? {
        func isStandard(_ w: AXUIElement) -> Bool { AX.string(w, kAXSubroleAttribute) == kAXStandardWindowSubrole }
        for attribute in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = AX.element(app, attribute), isStandard(w) { return w }
        }
        return (AX.value(app, kAXWindowsAttribute) as? [AXUIElement])?.first(where: isStandard)
    }

    // MARK: - Building the phone's view of the window

    private func build(_ web: Node, window: AXUIElement, pid: pid_t) -> State {
        var found: [Int: Pressable] = [:]
        func number(_ n: Node) -> Int {
            let ref = Ref(element: n.element)
            return keys[ref] ?? { let k = nextKey; nextKey += 1; keys[ref] = k; return k }()
        }
        func press(_ n: Node, _ label: String, context: String = "", byName: Bool = false) -> Int {
            let key = number(n)
            found[key] = Pressable(element: n.element, label: label, context: context, byName: byName)
            return key
        }
        func navigate(_ n: Node, _ label: String, group: String = "") -> Int { press(n, label, context: group, byName: true) }

        var json: [String: Any] = ["status": "ok"]

        // Which part of the app: Chat and Cowork, or Code.
        if let sidebar = web.first({ $0.subrole == "AXLandmarkComplementary" && $0.label == "Sidebar" }) {
            let modes = sidebar.all { $0.role == "AXRadioButton" }
            if modes.count > 1 { json["modes"] = modes.map { ["k": navigate($0, $0.label), "l": $0.label, "on": $0.isOn] as [String: Any] } }
        }
        if let show = web.first({ $0.role == "AXButton" && $0.label == "Show sidebar" }) {
            json["showSidebar"] = ["k": navigate(show, show.label), "l": show.label] as [String: Any]
        }

        // Sessions or chats in the sidebar, under their group headings.
        var sessions: [[String: Any]] = []
        if let nav = web.first({ $0.subrole == "AXLandmarkNavigation" }) {
            var group = ""
            nav.walk { n in
                if n.role == "AXHeading" { group = n.label.isEmpty ? n.text : n.label; return false }
                if n.role == "AXButton" || n.role == "AXLink", ["New", "New chat", "New session"].contains(n.label) {
                    json["new"] = ["k": navigate(n, n.label), "l": n.label] as [String: Any]
                    return false
                }
                if n.role == "AXButton", n.label.hasPrefix("New session in ") {
                    sessions.append(["new": navigate(n, n.label), "l": n.label, "g": group])
                    return false
                }
                if n.role == "AXLink" {
                    let parts = n.all { $0.role == "AXStaticText" }.map { $0.value.trimmed }.filter { !$0.isEmpty }
                    let title = parts.first ?? n.label
                    guard !title.isEmpty else { return false }
                    sessions.append(["k": navigate(n, title, group: group), "t": title, "s": parts.dropFirst().joined(separator: " · "), "g": group])
                    return false
                }
                return true
            }
        }
        json["sessions"] = sessions

        // The conversation itself.
        let pane = web.first { $0.subrole == "AXLandmarkRegion" && $0.label == "Primary pane" }
            ?? web.first { $0.subrole == "AXLandmarkMain" } ?? web
        let toolbar = pane.first { $0.role == "AXToolbar" && $0.label == "Session tools" }
        if let heading = toolbar?.first({ $0.role == "AXHeading" }) { json["title"] = heading.label }

        let feed = pane.first { $0.roleDescription == "feed" }
        var messages: [[String: Any]] = [], ids: Set<String> = []
        let rows = feed.map { feedRows($0) } ?? []
        for row in rows {
            if row.role == "AXButton" {
                if row.label.hasPrefix("Load ") {
                    if row.label.contains("later"), !messages.isEmpty { messages.append(["r": "gap", "id": "gap\(messages.count)"]) }
                    if row.label.contains("earlier") { json["older"] = true }
                    continue
                }
                if Self.isChrome(row.label) { continue }
            }
            let role = row.first { $0.role == "AXHeading" && $0.text.hasPrefix("You said:") } == nil ? "assistant" : "user"
            let isTool = row.isMessageRow && row.domID.contains(":grp:") // its buttons open things on the Mac
            let blocks = BlockBuilder(inFeed: true, quiet: isTool) { press($0, $1) }.blocks(row)
            guard !blocks.isEmpty else { continue }
            // "_r_25a_…›msg_…": the first part changes when the app redraws, the second belongs to the message.
            var id = row.first { $0.isMessageRow }?.domID.components(separatedBy: "›").last ?? "e\(number(row))"
            if !ids.insert(id).inserted { id += "~\(number(row))"; ids.insert(id) }
            messages.append(["r": role, "id": id, "b": blocks])
        }
        json["messages"] = messages

        // The message box and the buttons in its row.
        let composer = pane.all { $0.role == "AXTextArea" && $0.isIn(feed) == false }.last { $0.label == "Prompt" || $0.enabled }
        let composerRow = composer.flatMap { box in
            box.ancestor { n in n.first { $0.role == "AXButton" || $0.role == "AXPopUpButton" } != nil }
        }
        // The Stop button turns into Send as soon as something is typed or attached, so ask the conversation too.
        var busy = pane.first { $0.label.hasPrefix("Currently streaming") || ($0.role == "AXStaticText" && $0.value == "Claude is responding") } != nil
        var draft = ""
        if let composer {
            draft = composer.value.trimmed
            json["draft"] = draft
            if let stop = composerRow?.first({ $0.role == "AXButton" && $0.label.hasPrefix("Stop") }) {
                busy = true
                json["stop"] = ["k": navigate(stop, stop.label), "l": stop.label] as [String: Any]
            }
        }
        json["canType"] = composer != nil
        json["busy"] = busy

        // Pop-up buttons near the message box: model, folder, branch…
        var bar: [[String: Any]] = []
        var around = composerRow // the largest part of the pane around the message box that leaves out the conversation
        while let up = around?.parent, around !== pane, !up.contains(feed) { around = up }
        around?.walk { n in
            if n.isSidePane { return false }
            if n.role == "AXPopUpButton", !n.label.isEmpty, !n.label.hasPrefix("Add") { bar.append(["k": navigate(n, n.label), "l": n.label]) }
            return true
        }
        json["bar"] = bar

        // Anything else that wants an answer: permission requests, questions, dialogs.
        let dialog = web.all { ["AXApplicationDialog", "AXApplicationAlertDialog"].contains($0.subrole) }.last
        var asks: [Node] = dialog.map { [$0] } ?? []
        if asks.isEmpty, let feed {
            // Siblings of the scrolling conversation, up to the pane, without the title bar and the message box's row.
            var inner: Node = feed
            while let up = inner.parent, inner !== pane {
                for kid in up.kids where kid !== inner && !kid.contains(composer) && !kid.contains(toolbar) && !kid.isSidePane { asks.append(kid) }
                if let withComposer = up.kids.first(where: { $0 !== inner && $0.contains(composer) }), let composerRow {
                    asks += withComposer.siblings(alongside: composerRow)
                }
                inner = up
            }
            // A question is asked in the conversation's column. Whatever stands wholly beside that column is a panel.
            if let column = AX.frame(feed.element), column.width > 1 {
                asks.removeAll { ask in
                    guard ask.first({ ["AXButton", "AXRadioButton", "AXCheckBox"].contains($0.role) }) != nil,
                          let f = AX.frame(ask.element), f.width > 1 else { return false }
                    return f.minX >= column.maxX - 1 || f.maxX <= column.minX + 1
                }
            }
        }
        var attached: [String] = []
        func question(_ press: @escaping (Node, String) -> Int) -> [[String: Any]] {
            let blocks = asks.flatMap { BlockBuilder(inFeed: false, press: press).blocks($0) }
            if dialog != nil { return blocks }
            let split = Self.splitAttachments(blocks)
            attached = split.names
            return split.rest
        }
        let context = String(BlockBuilder.signature(question { _, _ in 0 }).stableHash, radix: 36)
        let promptBlocks = question { press($0, $1, context: context) }
        if !attached.isEmpty { json["attached"] = attached }
        if promptBlocks.contains(where: { ["btn", "choice"].contains($0["t"] as? String ?? "") }) {
            json["prompt"] = ["ctx": context, "b": promptBlocks, "dialog": dialog != nil] as [String: Any]
        }

        // The plan, when its pane is open: text to read before answering.
        if let plan = pane.first({ $0.isSidePane && $0.label == "Plan" }) {
            let blocks = BlockBuilder(inFeed: false) { _, _ in 0 }.blocks(plan).filter { !["btn", "choice"].contains($0["t"] as? String ?? "") }
            if !blocks.isEmpty { json["plan"] = blocks }
        }

        // An open menu (after tapping a pop-up button), with any submenu's items after its own.
        var options: [[String: Any]] = [], listed: Set<Int> = []
        for menu in web.all({ ["AXMenu", "AXListBox"].contains($0.role) || ["menu", "listbox", "list box"].contains($0.roleDescription) }) {
            for n in menu.all({ ["AXMenuItem", "AXMenuItemRadio", "AXMenuItemCheckbox"].contains($0.role) || $0.roleDescription == "option" }) {
                let label = n.label.isEmpty ? n.text : n.label
                if label.isEmpty || !listed.insert(number(n)).inserted { continue }
                options.append(["k": navigate(n, label), "l": label, "on": n.isOn, "off": !n.enabled])
            }
        }
        if !options.isEmpty { json["menu"] = options }

        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data()
        return State(json: json, version: String(String(decoding: data, as: UTF8.self).stableHash, radix: 36), pid: pid,
                     windowID: InputController.windowID(of: window), composer: composer?.element, draft: draft,
                     feedStart: rows.first { $0.role != "AXButton" }?.element, feedEnd: rows.last { $0.role != "AXButton" }?.element,
                     pressable: found)
    }

    /// The conversation's rows: messages, tool rows, the "Load …" buttons between them, and whatever sits beside them (the task list).
    private func feedRows(_ feed: Node) -> [Node] {
        func isRow(_ n: Node) -> Bool {
            n.roleDescription == "article" || n.isMessageRow || (n.role == "AXButton" && n.label.hasPrefix("Load "))
        }
        var rows: [Node] = []
        func collect(_ n: Node) {
            if isRow(n) { rows.append(n) } else if n.first(isRow) != nil { n.kids.forEach(collect) } else if n.role == "AXGroup" { rows.append(n) }
        }
        feed.kids.forEach(collect)
        return rows
    }

    /// Files attached to the message box sit where questions do, as "image.png" beside "Remove image.png". They belong to
    /// the message being written, so they are taken out of the question and only named.
    static func splitAttachments(_ blocks: [[String: Any]]) -> (rest: [[String: Any]], names: [String]) {
        let labels = blocks.compactMap { $0["t"] as? String == "btn" ? $0["l"] as? String : nil }
        var names: [String] = []
        for label in labels where label.hasPrefix("Remove ") {
            let name = String(label.dropFirst(7))
            let isFile = name.range(of: #"\.[A-Za-z0-9]{1,8}$"#, options: .regularExpression) != nil
            if labels.contains(name) || isFile { names.append(name) }
        }
        if names.isEmpty { return (blocks, []) }
        let known = Set(names)
        let rest = blocks.filter { b in
            let runs = (b["r"] as? [[String: Any]] ?? []).compactMap { $0["x"] as? String }.joined()
            let text = (b["l"] as? String ?? b["x"] as? String ?? runs).trimmingCharacters(in: .whitespacesAndNewlines)
            return !known.contains(text) && !(text.hasPrefix("Remove ") && known.contains(String(text.dropFirst(7))))
        }
        return (rest, names)
    }

    /// Buttons that belong to the app's own furniture rather than to the conversation.
    static func isChrome(_ label: String) -> Bool {
        let exact: Set<String> = ["Copy", "Fork from here", "Read aloud", "Ask in side chat", "Pin as chapter", "Edit", "Retry",
                                  "Scroll to bottom", "Jump to bottom", "Jump to latest", "Hide sidebar", "Back", "Forward"]
        return exact.contains(label) || ["Load ", "Show message actions", "Move ", "Run in background", "Copy ", "Resize "]
            .contains { label.hasPrefix($0) }
    }

    // MARK: - Acting

    /// Check that `key` is still the control the phone showed, and return a point on the Mac's screen that hits it.
    func target(key: Int, label: String, context: String) throws -> (pid: pid_t, windowID: CGWindowID, element: AXUIElement) {
        let state = try readSync()
        guard state.pid != 0 else { throw RemoteError("Claude isn't open on your Mac.", 409) }
        if let item = state.pressable[key], item.matches(label, context) { return (state.pid, state.windowID, item.element) }
        let named = state.pressable.values.filter { $0.byName && $0.matches(label, context) }
        if named.count == 1 { return (state.pid, state.windowID, named[0].element) }
        if state.hasDialog { throw RemoteError("A dialog is open in Claude on your Mac. Answer or close it first.", 409) }
        throw RemoteError("That changed on the Mac. Check it and tap again.", 409)
    }

    /// A point inside `element` where a click reaches that element and nothing on top of it.
    func clickPoint(_ element: AXUIElement, pid: pid_t, windowID: CGWindowID) throws -> CGPoint {
        guard let window = Windows.info(windowID)?.bounds else { throw RemoteError("Claude's window was closed.", 409) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        for attempt in 0..<2 {
            if attempt == 1 || !(AX.frame(element).map { window.contains($0) } ?? false) {
                AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
                usleep(350_000)
            }
            guard let f = AX.frame(element), f.width >= 2, f.height >= 2 else { continue }
            for (dx, dy) in [(0.5, 0.5), (0.25, 0.5), (0.75, 0.5), (0.1, 0.5), (0.5, 0.25), (0.5, 0.75)] {
                let p = CGPoint(x: f.minX + f.width * dx, y: f.minY + f.height * dy)
                guard window.contains(p) else { continue }
                var hit: AXUIElement?
                guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &hit) == .success, var at = hit else { continue }
                for _ in 0..<10 { // the hit may be a label or icon inside the control
                    if CFEqual(at, element) { return p }
                    guard let up = AX.element(at, kAXParentAttribute) else { break }
                    at = up
                }
            }
        }
        throw RemoteError("Something is covering that on the Mac. Use the screen view for this one.", 409)
    }

    /// Put the keyboard in the message box. Throws unless it really is there.
    func focusComposer(_ box: AXUIElement, pid: pid_t, windowID: CGWindowID, click: (CGPoint) -> Void) throws {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        func hasFocus() -> Bool { AX.element(app, kAXFocusedUIElementAttribute).map { CFEqual($0, box) } ?? false }
        if hasFocus() { return }
        AXUIElementSetAttributeValue(box, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<12 { usleep(25_000); if hasFocus() { return } }
        click(try clickPoint(box, pid: pid, windowID: windowID))
        for _ in 0..<20 { usleep(25_000); if hasFocus() { return } }
        throw RemoteError("Couldn't reach Claude's message box. Use the screen view for this one.", 409)
    }

    func draft(of box: AXUIElement) -> String { (AX.value(box, kAXValueAttribute) as? String ?? "").trimmed }

    /// Bring earlier (or the newest) messages into view, so the app loads them.
    func scroll(toStart: Bool) throws {
        let state = try readSync()
        guard let row = toStart ? state.feedStart : state.feedEnd else { return }
        AXUIElementPerformAction(row, "AXScrollToVisible" as CFString)
    }
}

// MARK: - A copy of the accessibility tree

private final class Node {
    let element: AXUIElement
    let role: String, subrole: String, roleDescription: String, label: String, value: String, domID: String
    let url: String, level: Int, enabled: Bool, isOn: Bool
    /// Text only screen readers get, such as "Claude is responding".
    let isHidden: Bool
    /// Rows with a ready-made one-line summary, such as "Ran 2 commands".
    let isSummaryRow: Bool
    private let isInsidePage: Bool
    private(set) var kids: [Node] = []
    private(set) weak var parent: Node?

    private static let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXRoleDescriptionAttribute, kAXDescriptionAttribute,
                                     kAXTitleAttribute, kAXValueAttribute, "AXDOMIdentifier", kAXURLAttribute, kAXEnabledAttribute,
                                     kAXSelectedAttribute, kAXChildrenAttribute, "AXMenuItemMarkChar", "AXDOMClassList"] as CFArray

    init(_ element: AXUIElement, depth: Int, parent: Node? = nil) {
        self.element = element
        self.parent = parent
        var raw: CFArray?
        AXUIElementCopyMultipleAttributeValues(element, Self.attributes, AXCopyMultipleAttributeOptions(), &raw)
        let v = (raw as? [AnyObject]) ?? []
        func s(_ i: Int) -> String { i < v.count ? (v[i] as? String ?? "") : "" }
        role = s(0); subrole = s(1); roleDescription = s(2)
        label = (s(3).isEmpty ? s(4) : s(3)).trimmed
        value = s(5); domID = s(6)
        url = 7 < v.count ? ((v[7] as? URL)?.absoluteString ?? "") : ""
        let number = 5 < v.count ? (v[5] as? NSNumber)?.intValue : nil
        level = role == "AXHeading" ? (number ?? 3) : 0
        enabled = 8 < v.count ? ((v[8] as? Bool) ?? true) : true
        isOn = (number ?? 0) == 1 || (9 < v.count && (v[9] as? Bool) == true) || !s(11).isEmpty
        let classes = 12 < v.count ? (v[12] as? [String] ?? []) : []
        isHidden = classes.contains("sr-only")
        isSummaryRow = classes.contains("cds-row-line")
        let isEmbeddedPage = role == "AXWebArea" && parent?.isInsidePage == true // a website in the app's browser pane
        isInsidePage = role == "AXWebArea" || parent?.isInsidePage == true
        if depth < 70, !isEmbeddedPage, role != "AXMenuBar", 10 < v.count, let children = v[10] as? [AXUIElement] {
            kids = children.map { Node($0, depth: depth + 1, parent: self) }
        }
    }

    var isMessageRow: Bool { domID.contains("msg_") }
    /// The app's own side areas, such as "Session details" (environment, connectors, outputs, changes).
    var isSideArea: Bool { subrole == "AXLandmarkComplementary" }
    /// Side areas, and Plan, Files, Terminal…: panes beside the conversation, each with its own "… controls" toolbar.
    var isSidePane: Bool {
        isSideArea || subrole == "AXLandmarkRegion" && first { $0.role == "AXToolbar" && $0.label.hasSuffix(" controls") } != nil
    }

    /// All text inside, in reading order.
    var text: String {
        if role == "AXStaticText" { return value }
        return kids.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Visit in reading order. Return false to skip a node's children.
    func walk(_ visit: (Node) -> Bool) { if visit(self) { kids.forEach { $0.walk(visit) } } }
    func first(_ test: (Node) -> Bool) -> Node? {
        if test(self) { return self }
        for k in kids { if let hit = k.first(test) { return hit } }
        return nil
    }
    func all(_ test: (Node) -> Bool) -> [Node] {
        var out: [Node] = []
        walk { if test($0) { out.append($0) }; return true }
        return out
    }
    func ancestor(_ test: (Node) -> Bool) -> Node? {
        var n = parent
        while let node = n { if test(node) { return node }; n = node.parent }
        return nil
    }
    func isIn(_ other: Node?) -> Bool {
        guard let other else { return false }
        var n: Node? = self
        while let node = n { if node === other { return true }; n = node.parent }
        return false
    }
    func contains(_ other: Node?) -> Bool { other?.isIn(self) ?? false }

    /// Everything inside this node that sits next to `inner` on the way down, without `inner` itself.
    func siblings(alongside inner: Node) -> [Node] {
        if self === inner { return [] }
        return kids.flatMap { $0.contains(inner) ? $0.siblings(alongside: inner) : [$0] }
    }
}

// MARK: - Turning rows into blocks of text

/// Blocks are small dictionaries: paragraphs, headings, lists, code, tables, to-dos, tool rows and buttons.
private struct BlockBuilder {
    typealias Block = [String: Any]
    let inFeed: Bool
    var quiet = false
    let press: (Node, String) -> Int

    private static let inlineStyles: [String: String] = [
        "AXCodeStyleGroup": "c", "AXStrongStyleGroup": "b", "AXEmphasisStyleGroup": "i", "AXDeleteStyleGroup": "d",
        "AXInsertStyleGroup": "", "AXSubscriptStyleGroup": "", "AXSuperscriptStyleGroup": "",
    ]

    private func isInline(_ n: Node) -> Bool {
        n.role == "AXStaticText" || n.role == "AXListMarker" || n.role == "AXLink"
            || (Self.inlineStyles[n.subrole] != nil && !(n.subrole == "AXCodeStyleGroup" && n.text.contains("\n")))
    }

    private func isIgnored(_ n: Node) -> Bool {
        if n.isHidden || n.subrole == "AXApplicationStatus" || n.role == "AXPopUpButton" || n.role == "AXSplitter" || n.role == "AXTextArea" { return true }
        if n.role == "AXToolbar" || (!inFeed && n.isSideArea) { return true }
        if inFeed && n.role == "AXButton" && n.label == "Undo" { return true } // reverts files: too easy to hit by accident on a phone
        // "Back" is the window's own button, except in a question with several steps.
        if n.role == "AXButton" && ClaudeApp.isChrome(n.label) && (inFeed || n.label != "Back") { return true }
        if inFeed && n.role == "AXHeading" && (n.text.hasPrefix("You said:") || n.text.hasPrefix("Claude responded:")) { return true }
        return n.role == "AXGroup" && n.kids.isEmpty
    }

    func blocks(_ n: Node) -> [Block] {
        if isIgnored(n) { return [] }
        if isInline(n) { return paragraph([n]) }
        switch n.role {
        case "AXHeading":
            return [["t": "h", "n": min(max(n.level, 1), 6), "r": runs(n.kids.isEmpty ? [n] : n.kids)]]
        case "AXButton":
            let label = n.label.isEmpty ? n.text.trimmed : n.label
            guard !label.isEmpty, n.enabled else { return [] }
            // "index.html 55 added, 20 removed" opens a diff on the Mac, "Attached image 1" a picture: shown quietly, like a tool row.
            let opens = quiet || inFeed && label.range(of: #"\d+ (added|removed)( View changes)?$|^Attached "#, options: .regularExpression) != nil
            let short = opens && label.hasSuffix(" View changes") ? String(label.dropLast(13)) : label
            return [["t": opens ? "tool" : "btn", "k": press(n, n.label), "l": short, "v": n.label]]
        case "AXRadioButton", "AXCheckBox":
            let label = n.label.isEmpty ? n.text.trimmed : n.label
            guard !label.isEmpty else { return [] }
            return [["t": "choice", "k": press(n, n.label), "l": label, "v": n.label, "on": n.isOn]]
        case "AXList":
            return list(n)
        case "AXTable", "AXGrid":
            let rows = n.all { $0.role == "AXRow" }.map { row in
                row.all { ["AXCell", "AXColumnHeader", "AXRowHeader"].contains($0.role) }.map { runs($0.kids) }
            }.filter { !$0.isEmpty }
            return rows.isEmpty ? [] : [["t": "table", "rows": rows]]
        case "AXImage":
            return [["t": "img", "x": n.label]]
        case "AXLink":
            return paragraph([n])
        default:
            break
        }
        if n.subrole == "AXCodeStyleGroup" { return [["t": "code", "x": raw(n)]] }
        // A tool row: its last button names all of it, the parts before that repeat pieces of the name.
        if inFeed, n.isSummaryRow, let b = n.kids.last(where: { $0.role == "AXButton" && !$0.label.isEmpty && !ClaudeApp.isChrome($0.label) }) {
            let detail = n.kids.filter { $0.role == "AXStaticText" }.map { $0.value.trimmed }.joined(separator: " ")
            return [["t": "tool", "k": press(b, b.label), "l": b.label.replacingOccurrences(of: " , ", with: ", "), "v": b.label, "x": detail]]
        }
        // A changed file: its name, then "261 added, 157 removed".
        let parts = inFeed ? n.kids.filter { !isIgnored($0) } : []
        if parts.count == 2, parts[0].role == "AXButton", !parts[0].label.isEmpty, parts[1].role == "AXStaticText",
           parts[1].value.trimmed.range(of: #"^[\d,]+ (added|removed)(, [\d,]+ removed)?$"#, options: .regularExpression) != nil {
            return [["t": "tool", "k": press(parts[0], parts[0].label), "l": parts[0].label, "v": parts[0].label, "x": parts[1].value.trimmed]]
        }
        return container(n)
    }

    /// Runs of inline text become paragraphs; everything else becomes its own block.
    private func container(_ n: Node) -> [Block] {
        let kids = n.kids.filter { !isIgnored($0) }
        // In a message row each plain text is a paragraph of its own; elsewhere neighbours belong together.
        let separate = n.isMessageRow || n.roleDescription == "article"
        var out: [Block] = [], pending: [Node] = []
        func flush() {
            if pending.isEmpty { return }
            if separate, pending.allSatisfy({ $0.role == "AXStaticText" }) { pending.forEach { out += paragraph([$0]) } } else { out += paragraph(pending) }
            pending = []
        }
        for k in kids { if isInline(k) { pending.append(k) } else { flush(); out += blocks(k) } }
        flush()
        return out
    }

    private func list(_ n: Node) -> [Block] {
        let states: Set<String> = ["done", "in progress", "not done"]
        let items = n.kids.filter { !isIgnored($0) }
        // The app's task list: "done" / "in progress" / "not done", then the step.
        let todos = items.compactMap { item -> Block? in
            let texts = item.all { $0.role == "AXStaticText" }.map(\.value)
            guard texts.count >= 2, states.contains(texts[0]) else { return nil }
            return ["s": texts[0], "x": texts.dropFirst().joined(separator: " ")]
        }
        if !todos.isEmpty, todos.count == items.count { return [["t": "todo", "items": todos]] }
        let hasMarkers = items.contains { $0.first { $0.role == "AXListMarker" } != nil }
        if !hasMarkers { return items.flatMap(blocks) }
        return [["t": "list", "items": items.map { item -> Block in
            let marker = item.kids.first { $0.role == "AXListMarker" }?.value.trimmed ?? "•"
            return ["m": marker, "b": blocks(item)]
        }]]
    }

    /// The words in some blocks, without button numbers or which choice is ticked.
    static func signature(_ value: Any) -> String {
        if let list = value as? [Any] { return list.map(signature).joined(separator: "|") }
        guard let block = value as? Block else { return "\(value)" }
        return block.keys.sorted().filter { $0 != "k" && $0 != "on" }.map { "\($0)=\(signature(block[$0]!))" }.joined(separator: ";")
    }

    private func paragraph(_ nodes: [Node]) -> [Block] {
        let r = runs(nodes)
        return r.contains { !(($0["x"] as? String) ?? "").trimmed.isEmpty } ? [["t": "p", "r": r]] : []
    }

    private func raw(_ n: Node) -> String {
        n.role == "AXStaticText" ? n.value : n.kids.map(raw).joined()
    }

    /// Styled text: x = text, s = style (b, i, c, d), u = link.
    private func runs(_ nodes: [Node], style: String = "") -> [Block] {
        var out: [Block] = []
        func add(_ text: String, _ style: String, url: String = "") {
            if text.isEmpty { return }
            // Neighbouring labels ("Allow" + "once") arrive without the gap that is drawn between them.
            if let last = out.last?["x"] as? String, let a = last.last, let b = text.first,
               a.isLetter || a.isNumber, b.isLetter || b.isNumber, (out.last?["s"] as? String ?? "") == style { add(" ", style) }
            var run: Block = ["x": text]
            if !style.isEmpty { run["s"] = style }
            if !url.isEmpty { run["u"] = url }
            out.append(run)
        }
        for n in nodes where n.role != "AXListMarker" {
            if n.role == "AXStaticText" { add(n.value, style) } else if n.role == "AXLink" {
                let text = n.text.trimmed
                add(text.isEmpty ? n.label : text, style, url: n.url.hasPrefix("http") ? n.url : "")
            } else if n.subrole == "AXCodeStyleGroup" { add(raw(n), "c") } else {
                out += runs(n.kids, style: Self.inlineStyles[n.subrole].flatMap { $0.isEmpty ? nil : $0 } ?? style)
            }
        }
        return out
    }
}

// MARK: - Helpers

enum AX {
    static func value(_ e: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success ? v : nil
    }
    static func string(_ e: AXUIElement, _ attribute: String) -> String { value(e, attribute) as? String ?? "" }
    static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let v = value(e, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func frame(_ e: AXUIElement) -> CGRect? {
        guard let pos = value(e, kAXPositionAttribute), let size = value(e, kAXSizeAttribute),
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Same text, same number, for as long as MacRemote runs and across restarts (unlike hashValue).
    var stableHash: UInt64 { utf8.reduce(14_695_981_039_346_656_037) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 } }
}
