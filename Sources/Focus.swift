import Cocoa
import ApplicationServices

/// Finds where the user is typing in an app (focused element and text caret) so the live view can follow it.
enum Focus {
    private static let lock = NSLock()
    private static var primed = Set<pid_t>()

    private static func appElement(_ pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        lock.lock()
        let isNew = primed.insert(pid).inserted
        lock.unlock()
        if isNew {
            // Electron / Chromium apps (Slack, Obsidian, VS Code, Teams...) only build their accessibility tree when asked.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        return app
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size,
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &p), AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// Focused element frame and caret rect, in global top-left coordinates (same space as window bounds).
    static func rects(pid: pid_t) -> (element: CGRect?, caret: CGRect?) {
        let app = appElement(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return (nil, nil) }
        let element = value as! AXUIElement
        let elementFrame = frame(of: element)

        var caret: CGRect?
        var range: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success, let range {
            var bounds: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString,
                                                          range, &bounds) == .success,
               let bounds, CFGetTypeID(bounds) == AXValueGetTypeID() {
                var r = CGRect.zero
                if AXValueGetValue(bounds as! AXValue, .cgRect, &r), r.height > 0, r.width >= 0, r.width < 2000 {
                    caret = r
                }
            }
        }
        return (elementFrame, caret)
    }

    /// A region of the window (normalized 0...1) around where the user is typing.
    /// `width` is how many points wide to show (the phone's zoom level; 0 = fit the focused field);
    /// `aspect` is the phone view's width / height.
    struct Follow {
        let region: CGRect   // normalized 0...1 of the window
        let element: CGRect? // focused element, window-relative points (for debugging)
        let caret: CGRect?   // caret, window-relative points (for debugging)
    }

    /// Last useful focus per window, stored relative to the window's top-left. Chromium/Electron apps (Slack,
    /// Teams, Obsidian...) only report focus while they're the frontmost app, so we reuse what we saw last.
    private static var remembered: [CGWindowID: (element: CGRect?, caret: CGRect?)] = [:]

    private static func isUseful(_ element: CGRect?, _ caret: CGRect?, in b: CGRect) -> Bool {
        if caret != nil { return true }
        guard let e = element else { return false }
        return e.width * e.height <= 0.5 * b.width * b.height
    }

    static func followRegion(window b: CGRect, windowID: CGWindowID, pid: pid_t, width requested: CGFloat,
                             aspect: CGFloat) -> Follow {
        let (elementRect, caretRect) = rects(pid: pid)
        let inside = b.insetBy(dx: -4, dy: -4)
        var element = elementRect.flatMap { r -> CGRect? in
            let clipped = r.intersection(b)
            return clipped.isNull || clipped.width < 8 || clipped.height < 8 ? nil : clipped
        }
        var caret = caretRect.flatMap { inside.contains(CGPoint(x: $0.midX, y: $0.midY)) ? $0 : nil }

        lock.lock()
        if isUseful(element, caret, in: b) {
            remembered[windowID] = (element?.offsetBy(dx: -b.minX, dy: -b.minY), caret?.offsetBy(dx: -b.minX, dy: -b.minY))
        } else if let saved = remembered[windowID] {
            element = saved.element?.offsetBy(dx: b.minX, dy: b.minY).intersection(b)
            caret = saved.caret?.offsetBy(dx: b.minX, dy: b.minY)
            if element?.isNull == true { element = nil }
        }
        lock.unlock()
        let debugElement = element.map { $0.offsetBy(dx: -b.minX, dy: -b.minY) }
        let debugCaret = caret.map { $0.offsetBy(dx: -b.minX, dy: -b.minY) }

        // Some apps (web views, Electron) report their whole content area as focused. Without a caret that says
        // nothing about where typing happens, so fall back to the bottom-centre, where chat inputs usually live.
        var centreBottom = false
        if caret == nil, let e = element, e.width * e.height > 0.5 * b.width * b.height {
            element = nil
            centreBottom = true
        }

        var width = requested
        if width <= 0 {
            // Auto: wide enough for the field being typed in (plus a margin), within a phone-readable range.
            width = element.map { min(max($0.width + 32, 360), 520) } ?? 520
        }
        let w = min(b.width, max(120, width))
        let h = min(b.height, w / max(aspect, 0.2))

        // Vertical: keep the caret (or the focused field) near the bottom, so recent content above it shows.
        let bottom: CGFloat
        if let caret {
            bottom = caret.maxY + max(40, h * 0.12)
        } else if let element {
            bottom = element.maxY + 12
        } else {
            bottom = b.maxY
        }
        let y = min(max(bottom - h, b.minY), b.maxY - h)

        // Horizontal: centre on the caret; else start at the field's left edge where text begins.
        let centerX: CGFloat
        if let caret {
            centerX = caret.midX
        } else if let element {
            // Centre a narrow field; for a wide one, start just left of it (text grows from the left).
            centerX = element.minX - 16 + min(element.width + 32, w) / 2
        } else {
            _ = centreBottom // no usable field or caret: bottom-centre, where chat inputs usually are
            centerX = b.midX
        }
        let x = min(max(centerX - w / 2, b.minX), b.maxX - w)

        let region = CGRect(x: (x - b.minX) / b.width, y: (y - b.minY) / b.height, width: w / b.width, height: h / b.height)
        return Follow(region: region, element: debugElement, caret: debugCaret)
    }
}
