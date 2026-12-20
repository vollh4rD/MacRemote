import Cocoa

struct WindowInfo {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let bounds: CGRect // global display coordinates, top-left origin (same space as CGEvent locations)
    let onscreen: Bool
}

enum Windows {
    private static func parse(_ w: [String: Any]) -> WindowInfo? {
        guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let boundsDict = w[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
        else { return nil }
        return WindowInfo(id: id, pid: pid,
                          title: w[kCGWindowName as String] as? String ?? "",
                          bounds: bounds,
                          onscreen: (w[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false)
    }

    /// Normal app windows (layer 0) that a person would want to control, front to back.
    static func all() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let me = getpid()
        return list.compactMap { w -> WindowInfo? in
            guard (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let info = parse(w), info.pid != me,
                  info.bounds.width >= 100, info.bounds.height >= 60 else { return nil }
            if let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0.01 { return nil }
            // Off-screen windows without a title are almost always invisible helper windows.
            if !info.onscreen && info.title.isEmpty { return nil }
            return info
        }
    }

    static func info(_ id: CGWindowID) -> WindowInfo? {
        guard id != 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let first = list.first, let info = parse(first), info.id == id else { return nil }
        return info
    }

    static func appsJSON() -> [[String: Any]] {
        var order: [pid_t] = []
        var grouped: [pid_t: [WindowInfo]] = [:]
        for w in all() {
            if grouped[w.pid] == nil { order.append(w.pid) }
            grouped[w.pid, default: []].append(w)
        }
        var apps: [[String: Any]] = []
        for pid in order {
            guard let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular,
                  let windows = grouped[pid] else { continue }
            // On-screen windows first, keeping front-to-back order within each group.
            let sorted = windows.enumerated().sorted { a, b in
                if a.element.onscreen != b.element.onscreen { return a.element.onscreen }
                return a.offset < b.offset
            }.map(\.element)
            apps.append([
                "pid": pid,
                "name": app.localizedName ?? "App",
                "bundleId": app.bundleIdentifier ?? "",
                "active": app.isActive,
                "windows": sorted.map { w in
                    ["id": w.id, "title": w.title, "w": Int(w.bounds.width), "h": Int(w.bounds.height),
                     "onscreen": w.onscreen] as [String: Any]
                },
            ])
        }
        return apps.sorted {
            ($0["name"] as? String ?? "").localizedCaseInsensitiveCompare($1["name"] as? String ?? "") == .orderedAscending
        }
    }
}
