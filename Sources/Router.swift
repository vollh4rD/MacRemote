import Cocoa

final class Router {
    private let input = InputController()
    private let capture = CaptureController()
    private let page: Data

    init() {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html"), let data = try? Data(contentsOf: url) {
            page = data
        } else {
            page = Data("<h1>MacRemote: index.html is missing from the app bundle.</h1>".utf8)
        }
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        do {
            return try await route(request)
        } catch let error as RemoteError {
            if error.status >= 500 { Log.info("\(request.method) \(request.path) failed: \(error.message)") }
            return .error(error.message, status: error.status)
        } catch {
            Log.info("\(request.method) \(request.path) failed: \(error)")
            return .error(error.localizedDescription, status: 500)
        }
    }

    private func route(_ r: HTTPRequest) async throws -> HTTPResponse {
        // Public: the page itself and its home-screen assets. Everything under /api needs the access key.
        switch (r.method, r.path) {
        case ("GET", "/"), ("GET", "/index.html"):
            return HTTPResponse(status: 200, headers: [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Security-Policy": "default-src 'self'; img-src 'self' blob: data:; style-src 'self' 'unsafe-inline'; "
                    + "script-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
                "X-Content-Type-Options": "nosniff",
                "Referrer-Policy": "no-referrer",
            ], body: page)
        case ("GET", "/manifest.webmanifest"):
            let manifest: [String: Any] = [
                "name": "MacRemote", "short_name": "MacRemote", "start_url": "/", "display": "standalone",
                "background_color": "#121317", "theme_color": "#121317",
                "icons": [["src": "/apple-touch-icon.png", "sizes": "180x180", "type": "image/png"]],
            ]
            var response = HTTPResponse.json(manifest)
            response.headers["Content-Type"] = "application/manifest+json"
            return response
        case ("GET", "/apple-touch-icon.png"), ("GET", "/apple-touch-icon-precomposed.png"), ("GET", "/favicon.ico"):
            guard let png = Imaging.touchIconPNG() else { throw RemoteError("Not found", 404) }
            return HTTPResponse(status: 200, headers: ["Content-Type": "image/png", "Cache-Control": "max-age=86400"], body: png)
        case ("GET", "/vendor/xterm.js"), ("GET", "/vendor/addon-fit.js"), ("GET", "/vendor/xterm.css"):
            // Bundled open-source libraries (xterm.js, MIT). Public: they contain nothing about this Mac.
            let name = (r.path as NSString).lastPathComponent
            guard let url = Bundle.main.url(forResource: (name as NSString).deletingPathExtension,
                                            withExtension: (name as NSString).pathExtension, subdirectory: "vendor"),
                  let data = try? Data(contentsOf: url) else { throw RemoteError("Not found", 404) }
            let type = name.hasSuffix(".css") ? "text/css; charset=utf-8" : "text/javascript; charset=utf-8"
            return HTTPResponse(status: 200, headers: ["Content-Type": type, "Cache-Control": "max-age=86400",
                                                       "X-Content-Type-Options": "nosniff"], body: data)
        default:
            break
        }

        guard r.path.hasPrefix("/api/") else { throw RemoteError("Not found", 404) }
        guard AccessKey.matches(r.headers["x-key"]) else { throw RemoteError("Unauthorized", 401) }

        let body = r.json()
        switch (r.method, r.path) {
        case ("GET", "/api/status"):
            return .json([
                "name": Session.computerName,
                "locked": Session.isLocked,
                "accessibility": Permissions.accessibility,
                "screenRecording": Permissions.screenRecording,
                "displayAwake": Power.displayAwake,
            ])

        case ("GET", "/api/apps"):
            return .json(["apps": Windows.appsJSON()])

        // MARK: Terminals (sessions run through the `macremote` agent)

        case ("GET", "/api/terminals"):
            return .json(["sessions": TerminalHub.shared.list(), "shellIntegration": ShellIntegration.isInstalled])

        case ("GET", "/api/terminals/stream"):
            guard let id = r.query["id"], TerminalHub.shared.exists(id) else {
                throw RemoteError("That terminal session has ended.", 404)
            }
            let from = Int(r.query["from"] ?? "") ?? -1
            var response = HTTPResponse(status: 200, headers: [
                "Content-Type": "text/event-stream; charset=utf-8",
                "Cache-Control": "no-cache, no-store",
                "X-Accel-Buffering": "no",
            ])
            response.stream = { TerminalHub.shared.subscribe(id: id, from: from, stream: $0) }
            return response

        case ("POST", "/api/terminals/input"):
            guard let id = body["id"] as? String, let text = body["data"] as? String else {
                throw RemoteError("Missing terminal id or data.", 400)
            }
            guard text.utf8.count <= 1_000_000 else { throw RemoteError("That's too much to send at once.", 413) }
            guard TerminalHub.shared.input(id: id, data: Data(text.utf8)) else {
                throw RemoteError("That terminal session has ended.", 404)
            }
            return .ok

        case ("POST", "/api/terminals/resize"):
            guard let id = body["id"] as? String else { throw RemoteError("Missing terminal id.", 400) }
            let ok: Bool
            if (body["restore"] as? Bool) == true {
                ok = TerminalHub.shared.restore(id: id)
            } else {
                guard let cols = (body["cols"] as? NSNumber)?.intValue, let rows = (body["rows"] as? NSNumber)?.intValue,
                      (10...1000).contains(cols), (3...500).contains(rows) else {
                    throw RemoteError("Invalid terminal size.", 400)
                }
                ok = TerminalHub.shared.resize(id: id, cols: cols, rows: rows)
            }
            guard ok else { throw RemoteError("That terminal session has ended.", 404) }
            return .ok

        case ("GET", "/api/icon"):
            guard let pid = pid_t(r.query["pid"] ?? ""), let png = Imaging.appIcon(pid: pid) else {
                throw RemoteError("No icon", 404)
            }
            return HTTPResponse(status: 200, headers: ["Content-Type": "image/png", "Cache-Control": "private, max-age=3600"],
                                body: png)

        case ("GET", "/api/frame"):
            let windowID = CGWindowID(r.query["wid"] ?? "") ?? 0
            guard let info = Windows.info(windowID) else {
                throw RemoteError("That window was closed. Pick the app again.", 404)
            }
            let maxWidth = min(max(Int(r.query["maxw"] ?? "") ?? 1200, 100), 3000)
            let maxHeight = min(max(Int(r.query["maxh"] ?? "") ?? 2400, 100), 4000)
            let quality = min(max(Double(r.query["q"] ?? "") ?? 0.6, 0.2), 0.95)

            // Which part of the window to send: around the text cursor, a region the phone chose, or all of it.
            var region = CGRect(x: 0, y: 0, width: 1, height: 1)
            var focusHeader = "-"
            if r.query["follow"] == "1" {
                let width = CGFloat(Double(r.query["fw"] ?? "") ?? 0) // 0 = fit the focused field
                let follow = Focus.followRegion(window: info.bounds, windowID: info.id, pid: info.pid, width: width,
                                                aspect: CGFloat(maxWidth) / CGFloat(maxHeight))
                region = follow.region
                func describe(_ rect: CGRect?) -> String {
                    rect.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" } ?? "none"
                }
                focusHeader = "element=\(describe(follow.element)); caret=\(describe(follow.caret))"
            } else if let rx = Double(r.query["rx"] ?? ""), let ry = Double(r.query["ry"] ?? ""),
                      let rw = Double(r.query["rw"] ?? ""), let rh = Double(r.query["rh"] ?? "") {
                let w = min(max(rw, 0.01), 1), h = min(max(rh, 0.01), 1)
                region = CGRect(x: min(max(rx, 0), 1 - w), y: min(max(ry, 0), 1 - h), width: w, height: h)
            }

            let jpeg = try await capture.frame(window: info, region: region, maxWidth: maxWidth, maxHeight: maxHeight,
                                               quality: quality)
            return HTTPResponse(status: 200, headers: [
                "Content-Type": "image/jpeg",
                "X-Region": String(format: "%.5f,%.5f,%.5f,%.5f", region.minX, region.minY, region.width, region.height),
                "X-Window": "\(Int(info.bounds.width)),\(Int(info.bounds.height))",
                "X-Focus": focusHeader,
            ], body: jpeg)

        case ("POST", "/api/focus"):
            let (pid, wid) = try target(body)
            try await input.run { [input] in
                try input.ensureReady()
                try input.focus(pid: pid, windowID: wid)
            }
            Log.info("focus → \(appName(pid))")
            return .ok

        case ("POST", "/api/text"):
            let (pid, wid) = try target(body)
            let text = body["text"] as? String ?? ""
            guard text.count <= 20_000 else { throw RemoteError("That text is too long (20,000 characters max).", 413) }
            let typeMode = (body["mode"] as? String) == "type"
            let pressEnter = body["enter"] as? Bool ?? false
            try await input.run { [input] in
                try input.ensureReady()
                try input.focus(pid: pid, windowID: wid)
                if !text.isEmpty {
                    if typeMode { input.type(text) } else { input.paste(text) }
                }
                if pressEnter {
                    usleep(60_000)
                    input.chord(36)
                }
            }
            // Log what happened, never the text itself.
            Log.info("text (\(text.count) chars, \(typeMode ? "typed" : "pasted")\(pressEnter ? ", +return" : "")) → \(appName(pid))")
            return .ok

        case ("POST", "/api/key"):
            let (pid, wid) = try target(body)
            let name = (body["key"] as? String ?? "").lowercased()
            guard let code = InputController.keyCodes[name] else { throw RemoteError("Unknown key “\(name)”.", 400) }
            let modifiers = InputController.flags(body["mods"] as? [String] ?? [])
            let times = min(max((body["repeat"] as? NSNumber)?.intValue ?? 1, 1), 50)
            try await input.run { [input] in
                try input.ensureReady()
                try input.focus(pid: pid, windowID: wid)
                for _ in 0..<times { input.chord(code, modifiers) }
            }
            return .ok

        case ("POST", "/api/click"):
            let (pid, wid) = try target(body)
            guard wid != 0 else { throw RemoteError("Pick a window first.", 400) }
            let nx = (body["x"] as? NSNumber)?.doubleValue ?? 0.5
            let ny = (body["y"] as? NSNumber)?.doubleValue ?? 0.5
            let right = (body["button"] as? String) == "right"
            let count = (body["count"] as? NSNumber)?.intValue ?? 1
            try await input.run { [input] in
                try input.ensureReady()
                try input.focus(pid: pid, windowID: wid)
                let point = try input.point(windowID: wid, nx: nx, ny: ny)
                input.click(at: point, right: right, count: count)
            }
            return .ok

        case ("POST", "/api/scroll"):
            let (pid, wid) = try target(body)
            guard wid != 0 else { throw RemoteError("Pick a window first.", 400) }
            let nx = (body["x"] as? NSNumber)?.doubleValue ?? 0.5
            let ny = (body["y"] as? NSNumber)?.doubleValue ?? 0.5
            let dxNorm = (body["dx"] as? NSNumber)?.doubleValue ?? 0
            let dyNorm = (body["dy"] as? NSNumber)?.doubleValue ?? 0
            try await input.run { [input] in
                try input.ensureReady()
                try input.focus(pid: pid, windowID: wid)
                guard let info = Windows.info(wid) else { throw RemoteError("That window was closed. Pick the app again.", 404) }
                let point = try input.point(windowID: wid, nx: nx, ny: ny)
                let dx = Int32(max(-5000, min(5000, (dxNorm * info.bounds.width).rounded())))
                let dy = Int32(max(-5000, min(5000, (dyNorm * info.bounds.height).rounded())))
                input.scroll(at: point, dx: dx, dy: dy)
            }
            return .ok

        default:
            throw RemoteError("Not found", 404)
        }
    }

    /// Validate the pid / window pair the phone sent.
    private func target(_ body: [String: Any]) throws -> (pid_t, CGWindowID) {
        guard let pid = (body["pid"] as? NSNumber)?.int32Value, pid > 0 else { throw RemoteError("Pick an app first.", 400) }
        let wid = (body["wid"] as? NSNumber)?.uint32Value ?? 0
        if wid != 0 {
            guard let info = Windows.info(wid) else { throw RemoteError("That window was closed. Pick the app again.", 404) }
            guard info.pid == pid else { throw RemoteError("That window belongs to a different app.", 400) }
        }
        return (pid, wid)
    }

    private func appName(_ pid: pid_t) -> String {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
    }
}
