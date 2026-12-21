import Cocoa
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var server: HTTPServer?
    private var serverError: String?
    private let router = Router()

    private let menu = NSMenu()
    private let addressItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let accessibilityItem = NSMenuItem(title: "", action: #selector(openAccessibility), keyEquivalent: "")
    private let screenItem = NSMenuItem(title: "", action: #selector(openScreenRecording), keyEquivalent: "")
    private let terminalsItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let shellItem = NSMenuItem(title: "Connect New Terminals Automatically", action: #selector(toggleShellIntegration),
                                       keyEquivalent: "")
    private let awakeItem = NSMenuItem(title: "Keep Display Awake", action: #selector(toggleDisplayAwake), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleOpenAtLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("MacRemote starting (pid \(getpid()))")
        AccessKey.loadOrCreate()
        setUpStatusItem()
        Permissions.requestIfNeeded()
        Power.preventSystemSleep()
        Power.setDisplayAwake(Settings.keepDisplayAwake)
        startServer()
        TerminalHub.shared.start()
        // `open MacRemote.app --args -setOpenAtLogin YES|NO` (argument-domain default, not persisted)
        if UserDefaults.standard.object(forKey: "setOpenAtLogin") != nil {
            let on = UserDefaults.standard.bool(forKey: "setOpenAtLogin")
            do { try setOpenAtLogin(on) } catch { Log.info("Open at Login change failed: \(error.localizedDescription)") }
        }
    }

    private func setOpenAtLogin(_ on: Bool) throws {
        if on {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
        } else if SMAppService.mainApp.status == .enabled {
            try SMAppService.mainApp.unregister()
        }
        Log.info("Open at Login: \(Self.describe(SMAppService.mainApp.status))")
    }

    private static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled: "on"
        case .notRegistered: "off"
        case .requiresApproval: "needs approval in System Settings → General → Login Items"
        case .notFound: "not found"
        @unknown default: "unknown"
        }
    }

    private func startServer() {
        let router = self.router
        do {
            let server = try HTTPServer(host: Settings.host, port: Settings.port) { await router.handle($0) }
            server.start { [weak self] error in
                DispatchQueue.main.async { self?.serverError = "\(error)" }
            }
            self.server = server
            Log.info("Listening on http://\(Settings.host):\(Settings.port)")
        } catch {
            serverError = "\(error)"
            Log.info("Could not start server: \(error)")
        }
    }

    // MARK: - Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let image = NSImage(systemSymbolName: "iphone.radiowaves.left.and.right", accessibilityDescription: "MacRemote")
            image?.isTemplate = true
            button.image = image
            button.toolTip = "MacRemote"
        }
        menu.delegate = self
        menu.autoenablesItems = false
        addressItem.isEnabled = false

        func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.target = self
            return i
        }
        for i in [accessibilityItem, screenItem, awakeItem, loginItem, shellItem] { i.target = self }
        terminalsItem.isEnabled = false

        menu.addItem(item("About MacRemote", #selector(showAbout)))
        menu.addItem(.separator())
        menu.addItem(addressItem)
        menu.addItem(.separator())
        menu.addItem(accessibilityItem)
        menu.addItem(screenItem)
        menu.addItem(.separator())
        menu.addItem(item("Copy Access Key", #selector(copyKey)))
        menu.addItem(item("Open Remote Page on This Mac", #selector(openLocalPage)))
        menu.addItem(item("Show Activity Log", #selector(showLog)))
        menu.addItem(.separator())
        menu.addItem(terminalsItem)
        menu.addItem(shellItem)
        menu.addItem(.separator())
        menu.addItem(awakeItem)
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(item("Quit MacRemote", #selector(quit), key: "q"))
        statusItem.menu = menu
        refreshMenu()
    }

    func menuWillOpen(_ menu: NSMenu) { refreshMenu() }

    private func refreshMenu() {
        if let serverError {
            addressItem.title = "Server error: \(serverError)"
        } else {
            addressItem.title = "Serving on http://\(Settings.host):\(Settings.port)"
        }
        let ax = Permissions.accessibility, screen = Permissions.screenRecording
        accessibilityItem.title = ax ? "✓ Accessibility allowed (typing, clicks)" : "⚠︎ Allow Accessibility… (needed to type)"
        screenItem.title = screen ? "✓ Screen Recording allowed (live view)" : "⚠︎ Allow Screen Recording… (needed for live view)"
        accessibilityItem.isEnabled = !ax
        screenItem.isEnabled = !screen
        let count = TerminalHub.shared.list().count
        terminalsItem.title = count == 0 ? "No terminals connected"
            : count == 1 ? "1 terminal connected" : "\(count) terminals connected"
        shellItem.state = ShellIntegration.isInstalled ? .on : .off
        awakeItem.state = Settings.keepDisplayAwake ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    // MARK: - Actions

    @objc private func openAccessibility() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    @objc private func openScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    @objc private func copyKey() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(AccessKey.current, forType: .string)
    }

    @objc private func openLocalPage() {
        let host = Settings.host == "0.0.0.0" ? "127.0.0.1" : Settings.host
        // The key rides in the #fragment, which browsers never send to the server.
        open("http://\(host):\(Settings.port)/#k=\(AccessKey.current)")
    }

    @objc private func showLog() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacRemote.log")
        NSWorkspace.shared.open(url)
    }

    @objc private func toggleShellIntegration() {
        let result = ShellIntegration.set(!ShellIntegration.isInstalled)
        if !result.ok {
            let alert = NSAlert()
            alert.messageText = "Couldn't change terminal connection"
            alert.informativeText = result.message
            NSApp.activate()
            alert.runModal()
        }
        refreshMenu()
    }

    @objc private func toggleDisplayAwake() {
        Settings.keepDisplayAwake.toggle()
        Power.setDisplayAwake(Settings.keepDisplayAwake)
        refreshMenu()
    }

    @objc private func toggleOpenAtLogin() {
        do {
            try setOpenAtLogin(SMAppService.mainApp.status != .enabled)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at Login"
            alert.informativeText = error.localizedDescription
            NSApp.activate()
            alert.runModal()
        }
        refreshMenu()
    }

    @objc private func showAbout() {
        let credits = NSMutableAttributedString(
            string: "Pick an app on your Mac from your iPhone, see it live, and type into it.\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(string: "github.com/vollh4rD/MacRemote", attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .link: URL(string: "https://github.com/vollh4rD/MacRemote")!,
        ]))
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        credits.addAttribute(.paragraphStyle, value: centred, range: NSRange(location: 0, length: credits.length))
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func open(_ string: String) {
        if let url = URL(string: string) { NSWorkspace.shared.open(url) }
    }
}
