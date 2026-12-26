// macremote: terminal agent for MacRemote.
//
// Runs your shell (or a command) inside a pseudo-terminal it owns and relays every byte unchanged, so the terminal app
// looks and behaves exactly as before. A copy of the output goes to MacRemote over a local Unix socket, and input from
// the phone is written back into the same pseudo-terminal. If MacRemote isn't running it simply relays.
//
//   macremote                  wrap your shell
//   macremote claude …         wrap a command
//   macremote install-shell    connect every new zsh automatically (edits ~/.zshrc, with a backup)
//   macremote uninstall-shell  undo that

import Darwin
import Foundation
import Security

let version = "1.2.0"
let helperPath = "/Applications/MacRemote.app/Contents/Helpers/macremote"
let supportDir = NSHomeDirectory() + "/Library/Application Support/MacRemote"
let socketPath = supportDir + "/terminals.sock"

// MARK: - Shell setup

let blockStart = "# >>> macremote >>>"
let blockEnd = "# <<< macremote <<<"
let zshBlock = """
\(blockStart)
# Connects each new terminal to MacRemote so you can use it from your phone.
# Skip it for one shell with MACREMOTE_DISABLE=1, or remove this block with: macremote uninstall-shell
# Left out: Warp, VS Code/Cursor, JetBrains and the Claude app's terminals. They set up the shell themselves in a way
# the wrapper can't pass on; use MacRemote's screen view for those (or run `macremote` in them by hand).
if [[ -o interactive && -t 0 && -t 1 && -z "$MACREMOTE_SESSION" && -z "$MACREMOTE_DISABLE" && "$TERM_PROGRAM" != (WarpTerminal|vscode|claude-desktop) && "$TERMINAL_EMULATOR" != JetBrains-JediTerm && -x \(helperPath) ]]; then
  \(helperPath)
  __macremote_status=$?
  (( __macremote_status < 128 )) && exit $__macremote_status
  print -u2 "macremote stopped unexpectedly ($__macremote_status); continuing with a plain shell."
  unset __macremote_status
elif [[ -n "$MACREMOTE_SESSION" ]]; then
  # Inside the wrapper: load the terminal's shell integration, which it normally injects at startup.
  if [[ -n "$GHOSTTY_RESOURCES_DIR" && -r "$GHOSTTY_RESOURCES_DIR/shell-integration/zsh/ghostty-integration" ]]; then
    builtin source "$GHOSTTY_RESOURCES_DIR/shell-integration/zsh/ghostty-integration"
  fi
  if [[ -n "$KITTY_INSTALLATION_DIR" && -r "$KITTY_INSTALLATION_DIR/shell-integration/zsh/kitty-integration" ]]; then
    export KITTY_SHELL_INTEGRATION="${KITTY_SHELL_INTEGRATION:-enabled}"
    autoload -Uz -- "$KITTY_INSTALLATION_DIR/shell-integration/zsh/kitty-integration" && kitty-integration && unfunction kitty-integration
  fi
fi
\(blockEnd)

"""

func zshrcPath() -> String {
    // Respect a personal ZDOTDIR, but not one a terminal app points into its own bundle for shell integration.
    let zdotdir = ProcessInfo.processInfo.environment["ZDOTDIR"].flatMap { dir -> String? in
        dir.isEmpty || dir.hasPrefix("/Applications/") || dir.contains(".app/") ? nil : dir
    }
    return (zdotdir ?? NSHomeDirectory()) + "/.zshrc"
}

func removingBlock(_ text: String) -> String {
    guard let start = text.range(of: blockStart), let end = text.range(of: blockEnd, range: start.upperBound..<text.endIndex)
    else { return text }
    var after = end.upperBound
    if after < text.endIndex, text[after] == "\n" { after = text.index(after: after) }
    if after < text.endIndex, text[after] == "\n" { after = text.index(after: after) }
    return String(text[..<start.lowerBound]) + String(text[after...])
}

func installShell() -> Int32 {
    let path = zshrcPath()
    let current = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    if current.contains(blockStart) {
        print("Already set up in \(path).")
        return 0
    }
    // Keep a copy of the original next to the file being edited (only the first time, so it stays the original).
    let backup = path + ".macremote-backup"
    if FileManager.default.fileExists(atPath: path), !FileManager.default.fileExists(atPath: backup) {
        do {
            try FileManager.default.copyItem(atPath: path, toPath: backup)
        } catch {
            fputs("Couldn't back up \(path), so nothing was changed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }
    do {
        try (zshBlock + current).write(toFile: path, atomically: true, encoding: .utf8)
    } catch {
        fputs("Couldn't update \(path): \(error.localizedDescription)\n", stderr)
        return 1
    }
    print("Done. New terminal tabs will connect to MacRemote. (Backup of your original: \(backup))")
    return 0
}

func uninstallShell() -> Int32 {
    let path = zshrcPath()
    guard let current = try? String(contentsOfFile: path, encoding: .utf8), current.contains(blockStart) else {
        print("Nothing to remove in \(path).")
        return 0
    }
    do {
        try removingBlock(current).write(toFile: path, atomically: true, encoding: .utf8)
    } catch {
        fputs("Couldn't update \(path): \(error.localizedDescription)\n", stderr)
        return 1
    }
    print("Removed. New terminals won't connect to MacRemote.")
    return 0
}

// MARK: - Helpers

func resolveExecutable(_ name: String) -> String? {
    if name.contains("/") { return access(name, X_OK) == 0 ? name : nil }
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
    for dir in path.split(separator: ":") where !dir.isEmpty {
        let candidate = "\(dir)/\(name)"
        var isDir: ObjCBool = false
        if access(candidate, X_OK) == 0, FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue {
            return candidate
        }
    }
    return nil
}

/// Replace this process with `argv` (used when we shouldn't or can't wrap).
func execDirect(_ argv: [String]) -> Never {
    guard let path = resolveExecutable(argv[0]) else {
        fputs("macremote: \(argv[0]): command not found\n", stderr)
        exit(127)
    }
    var cArgs = argv.map { strdup($0) }
    cArgs.append(nil)
    execv(path, cArgs)
    fputs("macremote: couldn't run \(argv[0]): \(String(cString: strerror(errno)))\n", stderr)
    exit(126)
}

func setNonBlocking(_ fd: Int32) { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
func setCloseOnExec(_ fd: Int32) { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

/// Write everything to a blocking fd (stdout), retrying on EINTR.
@discardableResult
func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    var offset = 0
    return data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return true }
        while offset < raw.count {
            let n = write(fd, base + offset, raw.count - offset)
            if n > 0 { offset += n; continue }
            if n < 0 && (errno == EINTR) { continue }
            if n < 0 && (errno == EAGAIN) { var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0); _ = poll(&p, 1, 100); continue }
            return false
        }
        return true
    }
}

func processArgs(_ pid: pid_t) -> [String] {
    var argmax: Int32 = 0
    var size = MemoryLayout<Int32>.size
    var mibMax: [Int32] = [CTL_KERN, KERN_ARGMAX]
    guard sysctl(&mibMax, 2, &argmax, &size, nil, 0) == 0, argmax > 0 else { return [] }
    var buffer = [UInt8](repeating: 0, count: Int(argmax))
    var length = buffer.count
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    guard sysctl(&mib, 3, &buffer, &length, nil, 0) == 0, length > MemoryLayout<Int32>.size else { return [] }
    let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
    var i = MemoryLayout<Int32>.size
    while i < length && buffer[i] != 0 { i += 1 } // executable path
    while i < length && buffer[i] == 0 { i += 1 } // padding
    var args: [String] = []
    while args.count < Int(argc) && i < length {
        let start = i
        while i < length && buffer[i] != 0 { i += 1 }
        args.append(String(decoding: buffer[start..<i], as: UTF8.self))
        i += 1
    }
    return args
}

func processName(_ pid: pid_t) -> String {
    var info = proc_bsdinfo()
    let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
    guard n == Int32(MemoryLayout<proc_bsdinfo>.size) else { return "" }
    return withUnsafePointer(to: &info.pbi_name) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) * 2) { String(cString: $0) }
    }
}

func processCwd(_ pid: pid_t) -> String {
    var info = proc_vnodepathinfo()
    let n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size))
    guard n == Int32(MemoryLayout<proc_vnodepathinfo>.size) else { return "" }
    return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
    }
}

/// A friendly name for what's running: "claude" for `node …/claude`, "zsh" for "-zsh", etc.
func displayName(args: [String], fallback: String) -> String {
    guard var first = args.first.map({ ($0 as NSString).lastPathComponent }), !first.isEmpty else { return fallback }
    if first.hasPrefix("-") { first.removeFirst() }
    let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "ruby", "npx", "bunx"]
    if interpreters.contains(first), let script = args.dropFirst().first(where: { !$0.hasPrefix("-") }) {
        var name = (script as NSString).lastPathComponent
        for ext in [".js", ".mjs", ".cjs", ".ts", ".py", ".rb"] where name.hasSuffix(ext) { name.removeLast(ext.count) }
        if name == "cli" || name == "index" || name == "main" {
            // e.g. node …/node_modules/@openai/codex/bin/codex.js or …/claude-code/cli.js
            let parts = script.split(separator: "/")
            if let pkg = parts.dropLast().last(where: { $0 != "bin" && $0 != "dist" && $0 != "lib" }) { name = String(pkg) }
        }
        return name
    }
    return first
}

// MARK: - Framing (shared with MacRemote's TerminalHub)

enum Kind: UInt8 {
    case hello = 1, out = 2, meta = 3, gap = 4      // agent → app
    case input = 0x11, resize = 0x12, restore = 0x13 // app → agent
}

func frame(_ kind: Kind, _ payload: Data = Data()) -> Data {
    var d = Data([kind.rawValue])
    var len = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
    d.append(payload)
    return d
}

func json(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8) }

// MARK: - Link to MacRemote

final class AppLink {
    private(set) var fd: Int32 = -1
    private var queue: [Data] = []
    private var headOffset = 0
    private var queued = 0
    private var gapPending = false
    private var inbox = Data()
    private var lastAttempt = Date.distantPast
    private let maxQueued = 4 * 1024 * 1024

    var connected: Bool { fd >= 0 }
    var wantsWrite: Bool { connected && !queue.isEmpty }

    /// Try to connect (at most every 3 s). Returns true when a new connection was made.
    func connectIfDue() -> Bool {
        guard !connected, Date().timeIntervalSince(lastAttempt) > 3 else { return false }
        lastAttempt = Date()
        guard access(socketPath, F_OK) == 0 else { return false }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        setCloseOnExec(s)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8)
        guard path.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: path)
            raw[path.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { close(s); return false }
        setNonBlocking(s)
        fd = s
        queue.removeAll(); headOffset = 0; queued = 0; gapPending = false; inbox.removeAll()
        return true
    }

    func disconnect() {
        if fd >= 0 { close(fd) }
        fd = -1
        queue.removeAll(); headOffset = 0; queued = 0; inbox.removeAll()
    }

    func send(_ kind: Kind, _ payload: Data = Data()) {
        guard connected else { return }
        if kind == .out && queued + payload.count > maxQueued {
            // MacRemote is too slow: drop queued output (never block the terminal) and say so once.
            if queue.count > 1 {
                let head = queue[0]
                queue = [head]
                queued = head.count - headOffset
            }
            gapPending = true
            return
        }
        if gapPending { gapPending = false; enqueue(frame(.gap)) }
        enqueue(frame(kind, payload))
    }

    private func enqueue(_ data: Data) { queue.append(data); queued += data.count }

    func flush() {
        while connected, let head = queue.first {
            let n = head.withUnsafeBytes { raw in write(fd, raw.baseAddress! + headOffset, head.count - headOffset) }
            if n > 0 {
                headOffset += n
                queued -= n
                if headOffset == head.count { queue.removeFirst(); headOffset = 0 }
            } else if n < 0 && (errno == EAGAIN || errno == EINTR) {
                return
            } else {
                disconnect()
                return
            }
        }
    }

    /// Read whatever arrived and return complete frames. Returns nil when the connection closed.
    func receive() -> [(Kind, Data)]? {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buf, buf.count)
            if n > 0 { inbox.append(contentsOf: buf[0..<n]); continue }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { break }
            disconnect()
            return nil
        }
        var frames: [(Kind, Data)] = []
        while inbox.count >= 5 {
            let kindByte = inbox[inbox.startIndex]
            let len = inbox[(inbox.startIndex + 1)..<(inbox.startIndex + 5)].reduce(0) { ($0 << 8) | Int($1) }
            guard inbox.count >= 5 + len else { break }
            let payload = inbox.subdata(in: (inbox.startIndex + 5)..<(inbox.startIndex + 5 + len))
            inbox.removeSubrange(inbox.startIndex..<(inbox.startIndex + 5 + len))
            if let kind = Kind(rawValue: kindByte) { frames.append((kind, payload)) }
        }
        return frames
    }
}

// MARK: - Window title (OSC 0 / 2) tracking

final class TitleTracker {
    private var carry: [UInt8] = []
    private(set) var title = ""

    func feed(_ bytes: UnsafeRawBufferPointer) {
        // Only scan when there's an escape in this chunk or we're mid-sequence.
        if carry.isEmpty && !bytes.contains(0x1b) { return }
        var data = carry
        data.append(contentsOf: bytes)
        carry.removeAll()
        var i = 0
        while i < data.count {
            if data[i] == 0x1b, i + 1 < data.count, data[i + 1] == 0x5d { // ESC ]
                var j = i + 2
                var code = 0
                while j < data.count, data[j] >= 0x30, data[j] <= 0x39 { code = code * 10 + Int(data[j] - 0x30); j += 1 }
                guard j < data.count else { carry = Array(data[i...]); return }
                if data[j] != 0x3b { i = j; continue } // ';'
                let textStart = j + 1
                var k = textStart
                var end = -1
                while k < data.count {
                    if data[k] == 0x07 { end = k; break }
                    if data[k] == 0x1b, k + 1 < data.count, data[k + 1] == 0x5c { end = k; break }
                    k += 1
                }
                if end < 0 {
                    if data.count - i < 4096 { carry = Array(data[i...]) }
                    return
                }
                if code == 0 || code == 2 {
                    title = String(decoding: data[textStart..<end], as: UTF8.self)
                }
                i = end + 1
                continue
            }
            i += 1
        }
        if let last = data.last, last == 0x1b { carry = [0x1b] }
    }
}

// MARK: - Signals → self-pipe

var signalPipe: [Int32] = [-1, -1]
var signalWriteFD: Int32 = -1 // plain integer: the only thing the signal handler touches

func installSignalHandlers() {
    _ = pipe(&signalPipe)
    setNonBlocking(signalPipe[0]); setNonBlocking(signalPipe[1])
    setCloseOnExec(signalPipe[0]); setCloseOnExec(signalPipe[1])
    signalWriteFD = signalPipe[1]
    let handler: @convention(c) (Int32) -> Void = { sig in
        var b = UInt8(truncatingIfNeeded: sig)
        _ = write(signalWriteFD, &b, 1)
    }
    signal(SIGWINCH, handler)
    signal(SIGCHLD, handler)
    signal(SIGPIPE, SIG_IGN)
}

// MARK: - Main

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "install-shell": exit(installShell())
case "uninstall-shell": exit(uninstallShell())
case "--version", "version": print("macremote \(version)"); exit(0)
case "--help", "-h", "help":
    print("""
    macremote \(version): share terminal sessions with MacRemote on your phone.

      macremote                  wrap your shell
      macremote <command> …      wrap a command (e.g. macremote claude)
      macremote install-shell    connect every new zsh automatically (edits ~/.zshrc, keeps a backup)
      macremote uninstall-shell  stop connecting new shells
    """)
    exit(0)
default: break
}

let environment = ProcessInfo.processInfo.environment
let shell = environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
let command: [String] = arguments.isEmpty ? [shell] : arguments
var childArgv = command
if arguments.isEmpty { childArgv[0] = (shell as NSString).lastPathComponent }

// Already inside a session, or not on a terminal: nothing to wrap.
if environment["MACREMOTE_SESSION"] != nil || isatty(0) == 0 || isatty(1) == 0 {
    if arguments.isEmpty { execDirect([shell]) }
    execDirect(command)
}

guard let executable = resolveExecutable(command[0]) else {
    fputs("macremote: \(command[0]): command not found\n", stderr)
    exit(127)
}

var sessionBytes = [UInt8](repeating: 0, count: 6)
_ = SecRandomCopyBytes(kSecRandomDefault, sessionBytes.count, &sessionBytes)
let sessionID = sessionBytes.map { String(format: "%02x", $0) }.joined()

// Prepare everything the child needs before forking: after fork it may only call execve/_exit.
var envList = environment.filter { $0.key != "MACREMOTE_SESSION" }.map { "\($0.key)=\($0.value)" }
envList.append("MACREMOTE_SESSION=\(sessionID)")
var cEnv = envList.map { strdup($0) }; cEnv.append(nil)
var cArgv = childArgv.map { strdup($0) }; cArgv.append(nil)
let cPath = strdup(executable)!

var originalTermios = termios()
tcgetattr(0, &originalTermios)
var desktopSize = winsize()
if ioctl(0, TIOCGWINSZ, &desktopSize) != 0 || desktopSize.ws_col == 0 || desktopSize.ws_row == 0 {
    desktopSize.ws_col = 80; desktopSize.ws_row = 24
}

var master: Int32 = -1
let child = forkpty(&master, nil, &originalTermios, &desktopSize)
if child == 0 {
    execve(cPath, cArgv, cEnv)
    _exit(127)
}
if child < 0 {
    // Couldn't create a pseudo-terminal: just become the shell so the user always gets one.
    if arguments.isEmpty { execDirect([shell]) }
    execDirect(command)
}

setCloseOnExec(master)
setNonBlocking(master)
installSignalHandlers()

var rawTermios = originalTermios
cfmakeraw(&rawTermios)
tcsetattr(0, TCSANOW, &rawTermios)

func restoreTerminal() { tcsetattr(0, TCSANOW, &originalTermios) }

let link = AppLink()
let titles = TitleTracker()
var takeover = false
var pendingToMaster = Data()
var childStatus: Int32? = nil
var lastMetaSent: [String: AnyHashable] = [:]
var lastMetaCheck = Date.distantPast
var cachedFg: (pid: pid_t, comm: String, name: String, args: [String])? = nil

// Recent output, so the phone still sees history after MacRemote restarts and the link reconnects.
var history = Data()
let historyLimit = 262_144
func remember(_ chunk: Data) {
    history.append(chunk)
    if history.count > historyLimit + 65_536 { history.removeFirst(history.count - historyLimit) }
}

func currentPtySize() -> winsize {
    var ws = winsize()
    _ = ioctl(master, TIOCGWINSZ, &ws)
    return ws
}

func setPtySize(_ ws: winsize) {
    var ws = ws
    _ = ioctl(master, TIOCSWINSZ, &ws)
}

func sendHello() {
    let ws = currentPtySize()
    let tty = ptsname(master).map { String(cString: $0) } ?? ""
    link.send(.hello, json([
        "id": sessionID, "version": 1, "pid": Int(getpid()), "childPid": Int(child), "tty": tty,
        "termProgram": environment["TERM_PROGRAM"] ?? "", "term": environment["TERM"] ?? "",
        "command": command.joined(separator: " "), "cols": Int(ws.ws_col), "rows": Int(ws.ws_row),
        "cwd": FileManager.default.currentDirectoryPath,
    ]))
    lastMetaSent = [:]
    sendMetaIfChanged(force: true)
    var position = history.startIndex
    while position < history.endIndex {
        let end = min(position + 65_536, history.endIndex)
        link.send(.out, history.subdata(in: position..<end))
        position = end
    }
}

func sendMetaIfChanged(force: Bool = false) {
    guard link.connected else { return }
    let ws = currentPtySize()
    var fgPid = tcgetpgrp(master)
    if fgPid <= 0 { fgPid = child }
    // Re-read the arguments when the process changes, or when it exec'd into something else (same pid, new name).
    let comm = processName(fgPid)
    if cachedFg?.pid != fgPid || cachedFg?.comm != comm {
        let args = processArgs(fgPid)
        cachedFg = (fgPid, comm, displayName(args: args, fallback: comm), Array(args.prefix(8)))
    }
    let meta: [String: AnyHashable] = [
        "cols": Int(ws.ws_col), "rows": Int(ws.ws_row), "takeover": takeover,
        "fgPid": Int(fgPid), "fg": cachedFg?.name ?? "", "fgArgs": cachedFg?.args ?? [],
        "cwd": processCwd(fgPid), "title": titles.title,
    ]
    if force || meta != lastMetaSent {
        lastMetaSent = meta
        link.send(.meta, json(meta))
    }
}

func endTakeover() {
    guard takeover else { return }
    takeover = false
    var outer = winsize()
    if ioctl(0, TIOCGWINSZ, &outer) == 0, outer.ws_col > 0 { desktopSize = outer }
    setPtySize(desktopSize)
    sendMetaIfChanged()
}

/// True when bytes from the Mac's terminal are only its automatic reports, not someone at the keyboard:
/// answers to the program's queries (cursor position, device attributes, modes, colours, version),
/// focus in/out, and mouse movement. Programs like Claude Code ask these questions constantly, so treating
/// the answers as typing would hand the session back to the Mac every few seconds.
func isOnlyTerminalReports(_ b: ArraySlice<UInt8>) -> Bool {
    var i = b.startIndex
    let end = b.endIndex
    guard i < end else { return true }
    while i < end {
        guard b[i] == 0x1B, i + 1 < end else { return false } // text, a control key, or a lone Esc
        let kind = b[i + 1]
        if kind == 0x5B { // CSI: parameters, intermediates, final byte
            var j = i + 2
            let paramsStart = j
            while j < end, (0x30...0x3F).contains(b[j]) { j += 1 }
            let prefix = j > paramsStart ? b[paramsStart] : 0
            let paramsEnd = j
            while j < end, (0x20...0x2F).contains(b[j]) { j += 1 }
            let intermediates = b[paramsEnd..<j]
            guard j < end else { return true } // cut off mid-sequence: the rest comes in the next read
            let final = b[j]
            let report: Bool
            switch final {
            case 0x49, 0x4F: report = paramsEnd == paramsStart              // focus in / out: CSI I, CSI O
            case 0x52: report = true                                         // cursor position: CSI row;col R
            case 0x63: report = prefix == 0x3F || prefix == 0x3E || prefix == 0x3D // device attributes: CSI ? … c
            case 0x6E: report = true                                         // status reports: CSI … n
            case 0x75: report = prefix == 0x3F                               // keyboard protocol flags: CSI ? … u
            case 0x79: report = intermediates.contains(0x24)                 // mode reports: CSI ? … $ y
            case 0x74: report = true                                         // window reports: CSI … t
            case 0x4D, 0x6D:                                                 // SGR mouse: CSI < b;x;y M/m
                guard prefix == 0x3C else { report = false; break }
                // Movement and button release don't count as using the Mac; clicks and scrolling do.
                let digits = b[(paramsStart + 1)..<paramsEnd].prefix { $0 >= 0x30 && $0 <= 0x39 }
                let button = Int(String(decoding: digits, as: UTF8.self)) ?? 0
                report = final == 0x6D || (button & 32) != 0
            default: report = false                                          // arrows, function keys, …
            }
            if !report { return false }
            i = j + 1
        } else if kind == 0x5D || kind == 0x50 || kind == 0x5F || kind == 0x5E { // OSC, DCS, APC, PM replies
            var j = i + 2
            while j < end {
                if b[j] == 0x07 { j += 1; break }
                if b[j] == 0x1B, j + 1 < end, b[j + 1] == 0x5C { j += 2; break }
                j += 1
            }
            i = j
        } else {
            return false // Alt/Option + key, or another escape sequence typed at the keyboard
        }
    }
    return true
}

func handleAppFrames(_ frames: [(Kind, Data)]) {
    for (kind, payload) in frames {
        switch kind {
        case .input:
            pendingToMaster.append(payload)
        case .resize:
            guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  let cols = (obj["cols"] as? NSNumber)?.intValue, let rows = (obj["rows"] as? NSNumber)?.intValue,
                  (10...1000).contains(cols), (3...500).contains(rows) else { continue }
            takeover = true
            var ws = winsize()
            ws.ws_col = UInt16(cols); ws.ws_row = UInt16(rows)
            setPtySize(ws)
            sendMetaIfChanged()
        case .restore:
            endTakeover()
        default:
            break
        }
    }
}

func flushToMaster() {
    while !pendingToMaster.isEmpty {
        let n = pendingToMaster.withUnsafeBytes { raw in write(master, raw.baseAddress!, raw.count) }
        if n > 0 { pendingToMaster.removeFirst(n); continue }
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        pendingToMaster.removeAll() // pty gone
        return
    }
}

func reapChild() {
    guard childStatus == nil else { return }
    var status: Int32 = 0
    let r = waitpid(child, &status, WNOHANG)
    if r == child { childStatus = status }
}

if link.connectIfDue() { sendHello() }

var buffer = [UInt8](repeating: 0, count: 65536)
var masterOpen = true
var stdinOpen = true

mainLoop: while true {
    var fds: [pollfd] = [
        pollfd(fd: stdinOpen ? 0 : -1, events: Int16(POLLIN), revents: 0),
        pollfd(fd: masterOpen ? master : -1, events: Int16(POLLIN) | (pendingToMaster.isEmpty ? 0 : Int16(POLLOUT)), revents: 0),
        pollfd(fd: signalPipe[0], events: Int16(POLLIN), revents: 0),
        pollfd(fd: link.connected ? link.fd : -1, events: Int16(POLLIN) | (link.wantsWrite ? Int16(POLLOUT) : 0), revents: 0),
    ]
    let ready = poll(&fds, nfds_t(fds.count), 500)
    if ready < 0 && errno != EINTR { break }

    // Signals: window size changed, or the child changed state.
    if fds[2].revents & Int16(POLLIN) != 0 {
        var sig = [UInt8](repeating: 0, count: 64)
        let n = read(signalPipe[0], &sig, sig.count)
        if n > 0 {
            if sig[0..<n].contains(UInt8(SIGWINCH)) {
                var outer = winsize()
                if ioctl(0, TIOCGWINSZ, &outer) == 0, outer.ws_col > 0 {
                    desktopSize = outer
                    if !takeover { setPtySize(outer) }
                }
            }
            if sig[0..<n].contains(UInt8(SIGCHLD)) { reapChild() }
        }
    }

    // Keyboard on the Mac → pty. Typing locally ends a phone takeover (you're back at the Mac);
    // the terminal's automatic replies to the program don't.
    if fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
        let n = read(0, &buffer, buffer.count)
        if n > 0 {
            if takeover && !isOnlyTerminalReports(buffer[0..<n]) { endTakeover() }
            pendingToMaster.append(contentsOf: buffer[0..<n])
        } else if n == 0 || (errno != EAGAIN && errno != EINTR) {
            stdinOpen = false // the terminal went away
            break mainLoop
        }
    }

    // pty → screen, and a copy to MacRemote.
    if fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
        while true {
            let n = read(master, &buffer, buffer.count)
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                if !writeAll(1, chunk) { break mainLoop }
                buffer.withUnsafeBytes { titles.feed(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
                remember(chunk)
                link.send(.out, chunk)
                if n < buffer.count { break }
                continue
            }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { break }
            masterOpen = false // every process on the pty closed it
            break
        }
    }

    if !pendingToMaster.isEmpty && masterOpen { flushToMaster() }

    // MacRemote link.
    if link.connected {
        let rev = fds[3].revents
        if rev & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
            if let frames = link.receive() { handleAppFrames(frames) } else { endTakeover() }
        }
        if link.connected { link.flush() }
        if !pendingToMaster.isEmpty && masterOpen { flushToMaster() }
    } else if link.connectIfDue() {
        sendHello()
    }

    if Date().timeIntervalSince(lastMetaCheck) >= 1 {
        lastMetaCheck = Date()
        reapChild()
        sendMetaIfChanged()
    }

    if !masterOpen {
        reapChild()
        if childStatus == nil {
            var status: Int32 = 0
            if waitpid(child, &status, 0) == child { childStatus = status }
        }
        break
    }
    if childStatus != nil {
        // The command exited; drain whatever output is left, then stop.
        var drained = 0
        while drained < 1_000_000 {
            let n = read(master, &buffer, buffer.count)
            guard n > 0 else { break }
            _ = writeAll(1, Data(buffer[0..<n]))
            link.send(.out, Data(buffer[0..<n]))
            drained += n
        }
        break
    }
}

link.flush()
restoreTerminal()
if childStatus == nil {
    // The terminal went away while the command was still running: hang it up like a terminal would.
    close(master)
    kill(child, SIGHUP)
    exit(0)
}
let status = childStatus!
// Exit codes stay below 128 so the zshrc block can tell a normal exit from macremote itself crashing.
let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 1
exit(code < 128 ? code : 1)
