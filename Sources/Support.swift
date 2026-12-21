import Cocoa
import IOKit.pwr_mgt
import Security
import UniformTypeIdentifiers

struct RemoteError: Error, LocalizedError {
    let message: String
    let status: Int
    init(_ message: String, _ status: Int = 500) {
        self.message = message
        self.status = status
    }
    var errorDescription: String? { message }
}

enum Settings {
    private static var defaults: UserDefaults { .standard }

    /// Interface to listen on. Default is loopback only; reach it remotely through `tailscale serve`.
    static var host: String { defaults.string(forKey: "host") ?? "127.0.0.1" }

    static var port: UInt16 {
        let p = defaults.integer(forKey: "port")
        return (1...65535).contains(p) ? UInt16(p) : 8765
    }

    static var keepDisplayAwake: Bool {
        get { defaults.bool(forKey: "keepDisplayAwake") }
        set { defaults.set(newValue, forKey: "keepDisplayAwake") }
    }
}

enum Log {
    private static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("MacRemote.log")
    }()
    private static let queue = DispatchQueue(label: "macremote.log")

    static func info(_ message: String) {
        let line = Data("\(Date().ISO8601Format()) \(message)\n".utf8)
        queue.async {
            FileHandle.standardError.write(line)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: url)
            }
        }
    }
}

/// The shared secret the phone must send with every API call.
enum AccessKey {
    private(set) static var current = ""

    private static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacRemote/access-key")
    }

    @discardableResult
    static func loadOrCreate() -> String {
        let fm = FileManager.default
        try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        if let saved = try? String(contentsOf: fileURL, encoding: .utf8) {
            let trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 16 {
                current = trimmed
                return trimmed
            }
        }
        let key = generate()
        fm.createFile(atPath: fileURL.path, contents: Data(key.utf8), attributes: [.posixPermissions: 0o600])
        current = key
        return key
    }

    /// 25 characters from a 32-symbol alphabet (125 bits), grouped for easy reading: xxxxx-xxxxx-...
    private static func generate() -> String {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789") // 32 symbols, no l/o/0/1
        var bytes = [UInt8](repeating: 0, count: 25)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        var out = ""
        for (i, b) in bytes.enumerated() {
            if i > 0 && i % 5 == 0 { out.append("-") }
            out.append(alphabet[Int(b & 31)])
        }
        return out
    }

    static func matches(_ candidate: String?) -> Bool {
        guard let candidate = candidate?.trimmingCharacters(in: .whitespaces), !current.isEmpty else { return false }
        let a = Array(candidate.utf8), b = Array(current.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

enum Permissions {
    static var accessibility: Bool { AXIsProcessTrusted() }
    static var screenRecording: Bool { CGPreflightScreenCaptureAccess() }

    static func requestIfNeeded() {
        if !accessibility {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        if !screenRecording {
            _ = CGRequestScreenCaptureAccess()
        }
    }
}

enum Power {
    private static var systemID: IOPMAssertionID = 0
    private static var displayID: IOPMAssertionID = 0

    /// Keep the Mac itself from idle-sleeping so it stays reachable. The display may still sleep.
    static func preventSystemSleep() {
        guard systemID == 0 else { return }
        IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                    "MacRemote is waiting for remote input" as CFString, &systemID)
    }

    static func setDisplayAwake(_ on: Bool) {
        if on, displayID == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "MacRemote: keep display awake for remote use" as CFString, &displayID)
        } else if !on, displayID != 0 {
            IOPMAssertionRelease(displayID)
            displayID = 0
        }
    }

    static var displayAwake: Bool { displayID != 0 }
}

/// The `macremote` terminal agent's ~/.zshrc hook (see Agent/main.swift).
enum ShellIntegration {
    static var isInstalled: Bool {
        let path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc").path
        return (try? String(contentsOfFile: path, encoding: .utf8))?.contains("# >>> macremote >>>") ?? false
    }

    /// Run `macremote install-shell` / `uninstall-shell`. Returns the helper's message.
    static func set(_ on: Bool) -> (ok: Bool, message: String) {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/macremote")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            return (false, "The macremote helper is missing from the app.")
        }
        let process = Process()
        process.executableURL = helper
        process.arguments = [on ? "install-shell" : "uninstall-shell"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (false, error.localizedDescription) }
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus == 0, output.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

enum Session {
    /// True when the screen is locked or another user has the console; input can't reach apps then.
    static var isLocked: Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let onConsole = dict[kCGSessionOnConsoleKey as String] as? Bool, !onConsole { return true }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool { return locked }
        return false
    }

    static let computerName: String = Host.current().localizedName ?? "Mac"
}

enum Imaging {
    static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Draw into a square bitmap and return PNG data. Call on the main thread.
    private static func render(size: Int, _ draw: (NSRect) -> Void) -> Data? {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = NSSize(width: size, height: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.current?.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    private static var iconCache: [String: Data] = [:] // main thread only

    static func appIcon(pid: pid_t) -> Data? {
        DispatchQueue.main.sync {
            guard let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon else { return nil }
            let key = app.bundleIdentifier ?? "pid-\(pid)"
            if let cached = iconCache[key] { return cached }
            let data = render(size: 96) { icon.draw(in: $0) }
            iconCache[key] = data
            return data
        }
    }

    private static var touchIcon: Data?

    static func touchIconPNG() -> Data? {
        DispatchQueue.main.sync {
            if let touchIcon { return touchIcon }
            if let url = Bundle.main.url(forResource: "TouchIcon", withExtension: "png"), let data = try? Data(contentsOf: url) {
                touchIcon = data
                return data
            }
            touchIcon = render(size: 180) { rect in
                NSColor(srgbRed: 0.07, green: 0.08, blue: 0.10, alpha: 1).setFill()
                rect.fill()
                let config = NSImage.SymbolConfiguration(pointSize: 80, weight: .semibold)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
                let symbol = (NSImage(systemSymbolName: "macbook.and.iphone", accessibilityDescription: nil)
                    ?? NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil))?
                    .withSymbolConfiguration(config)
                if let symbol {
                    let s = symbol.size
                    symbol.draw(in: NSRect(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2,
                                           width: s.width, height: s.height))
                }
            }
            return touchIcon
        }
    }
}
