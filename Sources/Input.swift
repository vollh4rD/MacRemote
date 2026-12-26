import Cocoa
import ApplicationServices

// Long-standing private call that maps an AX window to its CGWindowID (used by Rectangle, AltTab, yabai...).
@_silgen_name("_AXUIElementGetWindow") @discardableResult
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Brings the chosen window forward and posts synthetic keyboard / mouse events to it.
/// Everything runs on one serial queue so inputs never interleave.
final class InputController {
    private let queue = DispatchQueue(label: "macremote.input")

    func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    // MARK: - Preconditions and focus

    func ensureReady() throws {
        if Session.isLocked {
            throw RemoteError("Your Mac is locked. Unlock it to send input.", 423)
        }
        if !Permissions.accessibility {
            throw RemoteError("MacRemote needs Accessibility permission on the Mac "
                              + "(System Settings → Privacy & Security → Accessibility).", 403)
        }
    }

    /// Make `pid` the frontmost app and `windowID` its main window. Throws rather than typing into the wrong app.
    func focus(pid: pid_t, windowID: CGWindowID) throws {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            throw RemoteError("That app is no longer running. Pick it again.", 404)
        }
        let axApp = AXUIElementCreateApplication(pid)
        if frontmostPID() == pid && (windowID == 0 || focusedWindowID(axApp) == windowID) { return }

        if windowID != 0, let window = axWindow(axApp, windowID) {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        }
        AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if frontmostPID() != pid {
            DispatchQueue.main.sync { _ = app.activate(options: []) }
        }
        for _ in 0..<40 where frontmostPID() != pid { usleep(25_000) }
        guard frontmostPID() == pid else {
            throw RemoteError("Couldn't bring \(app.localizedName ?? "that app") to the front on the Mac.", 409)
        }
        usleep(120_000) // let window ordering and key focus settle before input arrives
    }

    private func frontmostPID() -> pid_t? {
        let systemWide = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &value) == .success,
           let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
            var pid: pid_t = 0
            if AXUIElementGetPid(value as! AXUIElement, &pid) == .success { return pid }
        }
        return DispatchQueue.main.sync { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    }

    static func windowID(of window: AXUIElement) -> CGWindowID {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(window, &id) == .success ? id : 0
    }

    private func focusedWindowID(_ axApp: AXUIElement) -> CGWindowID? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(value as! AXUIElement, &id) == .success ? id : nil
    }

    private func axWindow(_ axApp: AXUIElement, _ id: CGWindowID) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        for w in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(w, &wid) == .success, wid == id { return w }
        }
        // Fallback: match by frame.
        guard let info = Windows.info(id) else { return nil }
        return windows.first { w in
            guard let f = axFrame(w) else { return false }
            return abs(f.minX - info.bounds.minX) < 2 && abs(f.minY - info.bounds.minY) < 2
                && abs(f.width - info.bounds.width) < 2 && abs(f.height - info.bounds.height) < 2
        }
    }

    private func axFrame(_ w: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &p)
        AXValueGetValue(size as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }

    func point(windowID: CGWindowID, nx: Double, ny: Double) throws -> CGPoint {
        guard let w = Windows.info(windowID) else { throw RemoteError("That window was closed. Pick the app again.", 404) }
        let x = w.bounds.minX + CGFloat(min(max(nx, 0), 1)) * w.bounds.width
        let y = w.bounds.minY + CGFloat(min(max(ny, 0), 1)) * w.bounds.height
        return CGPoint(x: min(x, w.bounds.maxX - 1), y: min(y, w.bounds.maxY - 1))
    }

    // MARK: - Keyboard

    static let keyCodes: [String: CGKeyCode] = {
        var map: [String: CGKeyCode] = [
            "return": 36, "enter": 36, "tab": 48, "space": 49, "backspace": 51, "escape": 53, "esc": 53,
            "delete": 117, "left": 123, "right": 124, "down": 125, "up": 126,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        ]
        let ansi: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
            "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
            "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
            ".": 47, "`": 50,
        ]
        map.merge(ansi) { a, _ in a }
        return map
    }()

    private static let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
        (.maskCommand, 55), (.maskShift, 56), (.maskAlternate, 58), (.maskControl, 59),
    ]

    static func flags(_ names: [String]) -> CGEventFlags {
        var f: CGEventFlags = []
        for n in names {
            switch n.lowercased() {
            case "cmd", "command": f.insert(.maskCommand)
            case "shift": f.insert(.maskShift)
            case "alt", "option", "opt": f.insert(.maskAlternate)
            case "ctrl", "control": f.insert(.maskControl)
            default: break
            }
        }
        return f
    }

    private func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, _ source: CGEventSource?) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    /// Press a key with modifiers held, the way a real keyboard would send it.
    func chord(_ code: CGKeyCode, _ modifiers: CGEventFlags = []) {
        let source = CGEventSource(stateID: .hidSystemState)
        var held: CGEventFlags = []
        for (flag, key) in Self.modifierKeys where modifiers.contains(flag) {
            held.insert(flag)
            postKey(key, down: true, flags: held, source)
            usleep(4_000)
        }
        var keyFlags = held
        if (123...126).contains(code) { keyFlags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
        if [115, 116, 117, 119, 121].contains(code) { keyFlags.insert(.maskSecondaryFn) }
        postKey(code, down: true, flags: keyFlags, source)
        usleep(4_000)
        postKey(code, down: false, flags: keyFlags, source)
        usleep(4_000)
        for (flag, key) in Self.modifierKeys.reversed() where modifiers.contains(flag) {
            held.remove(flag)
            postKey(key, down: false, flags: held, source)
            usleep(4_000)
        }
    }

    /// Type text character by character as Unicode key events. Newlines become Return.
    func type(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        for ch in text {
            switch ch {
            case "\n", "\r", "\r\n":
                chord(36)
            case "\t":
                chord(48)
            default:
                let units = Array(String(ch).utf16)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { continue }
                down.flags = []
                up.flags = []
                units.withUnsafeBufferPointer { buf in
                    down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                    up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            usleep(6_000)
        }
    }

    /// Paste text via the clipboard (fast, keeps line breaks), then put the previous clipboard back.
    func paste(_ text: String) {
        let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        var saved: [[(NSPasteboard.PasteboardType, Data)]] = []
        var ourChangeCount = 0
        DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            saved = (pb.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
            }
            pb.clearContents()
            pb.declareTypes([.string, transient], owner: nil)
            pb.setString(text, forType: .string)
            pb.setData(Data(), forType: transient) // tells clipboard managers to ignore this entry
            ourChangeCount = pb.changeCount
        }
        chord(9, .maskCommand) // ⌘V
        usleep(450_000)
        DispatchQueue.main.sync {
            let pb = NSPasteboard.general
            guard pb.changeCount == ourChangeCount else { return } // someone else changed it; leave it alone
            pb.clearContents()
            let items = saved.map { pairs -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in pairs { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
    }

    // MARK: - Mouse

    func click(at point: CGPoint, right: Bool, count: Int) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(40_000)
        let (downType, upType, button): (CGEventType, CGEventType, CGMouseButton) =
            right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
        guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button),
              let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: point, mouseButton: button)
        else { return }
        let clicks = Int64(max(1, min(count, 3)))
        down.setIntegerValueField(.mouseEventClickState, value: clicks)
        up.setIntegerValueField(.mouseEventClickState, value: clicks)
        down.post(tap: .cghidEventTap)
        usleep(30_000)
        up.post(tap: .cghidEventTap)
    }

    func scroll(at point: CGPoint, dx: Int32, dy: Int32) {
        let source = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: dy, wheel2: dx, wheel3: 0) else { return }
        event.location = point
        event.post(tap: .cghidEventTap)
    }
}
