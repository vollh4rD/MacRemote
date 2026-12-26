import Cocoa
import Darwin

/// Accepts connections from `macremote` terminal agents over a Unix socket, keeps a replay buffer per session,
/// and streams sessions to the phone (Server-Sent Events) while relaying phone input back to the agent.
final class TerminalHub {
    static let shared = TerminalHub()

    static var socketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacRemote/terminals.sock").path
    }

    private enum Kind: UInt8 {
        case hello = 1, out = 2, meta = 3, gap = 4
        case input = 0x11, resize = 0x12, restore = 0x13
    }

    private final class Session {
        let id: String
        let fd: Int32
        var hello: [String: Any] = [:]
        var meta: [String: Any] = [:]
        var buffer = Data()
        var startOffset = 0
        var endOffset: Int { startOffset + buffer.count }
        /// Where in the output the terminal size changed, so a replay can be drawn at the size it was written for.
        var sizes: [(offset: Int, cols: Int, rows: Int)] = []
        var subscribers: [ObjectIdentifier: HTTPStream] = [:]
        var lastSubscriberLeft = Date()
        var takeover = false
        var app: (pid: pid_t, name: String, bundleId: String)?
        let connectedAt = Date()
        init(id: String, fd: Int32) { self.id = id; self.fd = fd }
    }

    private final class Client {
        let fd: Int32
        let source: DispatchSourceRead
        var inbox = Data()
        var sessionID: String?
        init(fd: Int32, source: DispatchSourceRead) { self.fd = fd; self.source = source }
    }

    private let queue = DispatchQueue(label: "macremote.terminals")
    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var clients: [Int32: Client] = [:]
    private var sessions: [String: Session] = [:]
    private let bufferLimit = 1_048_576
    private let replayLimit = 262_144

    // MARK: - Lifecycle

    func start() {
        queue.async { self.listen() }
    }

    private func listen() {
        let path = Self.socketPath
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { Log.info("Terminal socket failed: \(errno)"); return }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { Log.info("Terminal socket path too long"); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in raw.copyBytes(from: bytes); raw[bytes.count] = 0 }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 32) == 0 else {
            Log.info("Terminal socket bind/listen failed: \(errno)")
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClients() }
        source.resume()
        listenSource = source

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
        Log.info("Terminal hub listening")
    }

    private func acceptClients() {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            // Only our own user's processes may connect (the socket is 0600 too).
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); continue }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let client = Client(fd: fd, source: source)
            source.setEventHandler { [weak self, weak client] in
                guard let self, let client else { return }
                self.readClient(client)
            }
            source.setCancelHandler { close(fd) }
            clients[fd] = client
            source.resume()
        }
    }

    private func readClient(_ client: Client) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(client.fd, &buf, buf.count)
            if n > 0 { client.inbox.append(contentsOf: buf[0..<n]); continue }
            if n < 0 && (errno == EAGAIN || errno == EINTR) { break }
            drop(client)
            return
        }
        while client.inbox.count >= 5 {
            let start = client.inbox.startIndex
            let kind = client.inbox[start]
            let len = client.inbox[(start + 1)..<(start + 5)].reduce(0) { ($0 << 8) | Int($1) }
            guard len <= 16_000_000 else { drop(client); return }
            guard client.inbox.count >= 5 + len else { break }
            let payload = client.inbox.subdata(in: (start + 5)..<(start + 5 + len))
            client.inbox.removeSubrange(start..<(start + 5 + len))
            handle(Kind(rawValue: kind), payload, from: client)
        }
    }

    private func drop(_ client: Client) {
        clients[client.fd] = nil
        client.source.cancel()
        if let id = client.sessionID, let session = sessions.removeValue(forKey: id) {
            for stream in session.subscribers.values {
                stream.write("event: end\ndata: {}\n\n")
                stream.close()
            }
            Log.info("Terminal closed: \(describe(session))")
        }
    }

    // MARK: - Agent messages

    private func handle(_ kind: Kind?, _ payload: Data, from client: Client) {
        guard let kind else { return }
        switch kind {
        case .hello:
            guard let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
                  let id = obj["id"] as? String, !id.isEmpty, sessions[id] == nil else { return }
            let session = Session(id: id, fd: client.fd)
            session.hello = obj
            if let pid = (obj["pid"] as? NSNumber)?.int32Value { session.app = Self.owningApp(of: pid) }
            sessions[id] = session
            client.sessionID = id
            Log.info("Terminal connected: \(describe(session))")
        case .out:
            guard let session = client.sessionID.flatMap({ sessions[$0] }) else { return }
            session.buffer.append(payload)
            if session.buffer.count > bufferLimit {
                let excess = session.buffer.count - bufferLimit + bufferLimit / 4
                session.buffer.removeFirst(excess)
                session.startOffset += excess
                while session.sizes.count > 1, session.sizes[1].offset <= session.startOffset { session.sizes.removeFirst() }
            }
            guard !session.subscribers.isEmpty else { return }
            let event = "event: out\nid: \(session.endOffset)\ndata: \(payload.base64EncodedString())\n\n"
            for stream in session.subscribers.values { stream.write(event) }
        case .meta:
            guard let session = client.sessionID.flatMap({ sessions[$0] }),
                  let obj = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { return }
            session.meta = obj
            session.takeover = (obj["takeover"] as? Bool) ?? false
            let cols = (obj["cols"] as? NSNumber)?.intValue ?? 0, rows = (obj["rows"] as? NSNumber)?.intValue ?? 0
            if cols > 0, rows > 0, session.sizes.last.map({ $0.cols != cols || $0.rows != rows }) ?? true {
                session.sizes.append((session.endOffset, cols, rows))
                if session.sizes.count > 4096 { session.sizes.removeFirst(session.sizes.count - 4096) }
            }
            broadcastMeta(session)
        case .gap:
            guard let session = client.sessionID.flatMap({ sessions[$0] }) else { return }
            for stream in session.subscribers.values { stream.write("event: gap\ndata: {}\n\n") }
        default:
            break
        }
    }

    private func broadcastMeta(_ session: Session) {
        guard !session.subscribers.isEmpty, let data = try? JSONSerialization.data(withJSONObject: json(session)),
              let text = String(data: data, encoding: .utf8) else { return }
        for stream in session.subscribers.values { stream.write("event: meta\ndata: \(text)\n\n") }
    }

    private func send(_ kind: Kind, _ payload: Data = Data(), to session: Session) {
        var d = Data([kind.rawValue])
        var len = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
        d.append(payload)
        var offset = 0
        d.withUnsafeBytes { raw in
            while offset < raw.count {
                let n = write(session.fd, raw.baseAddress! + offset, raw.count - offset)
                if n > 0 { offset += n; continue }
                if n < 0 && (errno == EAGAIN || errno == EINTR) {
                    var p = pollfd(fd: session.fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&p, 1, 500) <= 0 { return }
                    continue
                }
                return
            }
        }
    }

    private func tick() {
        let now = Date()
        for session in sessions.values {
            // Heartbeat keeps proxies from timing the stream out.
            for stream in session.subscribers.values { stream.write(": ping\n\n") }
            // Nobody has been watching for a minute: give the terminal its desktop size back.
            if session.takeover, session.subscribers.isEmpty, now.timeIntervalSince(session.lastSubscriberLeft) > 60 {
                session.takeover = false
                send(.restore, to: session)
            }
            for (key, stream) in session.subscribers where stream.isClosed { session.subscribers[key] = nil }
        }
    }

    // MARK: - API for the router

    func list() -> [[String: Any]] {
        queue.sync {
            sessions.values.sorted { $0.connectedAt > $1.connectedAt }.map(json)
        }
    }

    func exists(_ id: String) -> Bool { queue.sync { sessions[id] != nil } }

    /// Stream a session: metadata, a replay of recent output (from `from` if the phone already has up to there),
    /// then live output until either side goes away.
    func subscribe(id: String, from: Int, stream: HTTPStream) {
        queue.async {
            guard let session = self.sessions[id] else {
                stream.write("event: end\ndata: {}\n\n")
                stream.close()
                return
            }
            if let data = try? JSONSerialization.data(withJSONObject: self.json(session)),
               let text = String(data: data, encoding: .utf8) {
                stream.write("event: meta\ndata: \(text)\n\n")
            }
            var start = max(session.startOffset, session.endOffset - self.replayLimit)
            if from >= session.startOffset && from <= session.endOffset { start = from }
            // Replay at the sizes the output was written for, switching size where the terminal was resized.
            let marks = session.sizes
            func writeSize(_ m: (offset: Int, cols: Int, rows: Int)) {
                stream.write("event: size\ndata: {\"cols\":\(m.cols),\"rows\":\(m.rows)}\n\n")
            }
            if let current = marks.last(where: { $0.offset <= start }) { writeSize(current) }
            var next = marks.firstIndex(where: { $0.offset > start }) ?? marks.count
            var position = start
            while position < session.endOffset {
                var chunkEnd = min(position + 65536, session.endOffset)
                if next < marks.count, marks[next].offset < chunkEnd { chunkEnd = marks[next].offset }
                let lo = session.buffer.startIndex + (position - session.startOffset)
                let hi = session.buffer.startIndex + (chunkEnd - session.startOffset)
                let chunk = session.buffer.subdata(in: lo..<hi)
                stream.write("event: out\nid: \(chunkEnd)\ndata: \(chunk.base64EncodedString())\n\n")
                position = chunkEnd
                while next < marks.count, marks[next].offset <= position { writeSize(marks[next]); next += 1 }
            }
            stream.write("event: live\ndata: {\"offset\":\(session.endOffset),\"replayedFrom\":\(start)}\n\n")
            let key = ObjectIdentifier(stream)
            session.subscribers[key] = stream
            stream.onClose { [weak session] in
                TerminalHub.shared.queue.async {
                    guard let session else { return }
                    session.subscribers[key] = nil
                    if session.subscribers.isEmpty { session.lastSubscriberLeft = Date() }
                }
            }
        }
    }

    func input(id: String, data: Data) -> Bool {
        queue.sync {
            guard let session = sessions[id] else { return false }
            send(.input, data, to: session)
            return true
        }
    }

    func resize(id: String, cols: Int, rows: Int) -> Bool {
        queue.sync {
            guard let session = sessions[id] else { return false }
            session.takeover = true
            let payload = (try? JSONSerialization.data(withJSONObject: ["cols": cols, "rows": rows])) ?? Data()
            send(.resize, payload, to: session)
            return true
        }
    }

    func restore(id: String) -> Bool {
        queue.sync {
            guard let session = sessions[id] else { return false }
            session.takeover = false
            send(.restore, to: session)
            return true
        }
    }

    // MARK: - Description

    private static let agents: [String: String] = [
        "claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "aider": "Aider", "opencode": "opencode",
        "goose": "Goose", "amp": "Amp", "cursor-agent": "Cursor Agent", "qwen": "Qwen Code", "crush": "Crush",
        "copilot": "Copilot CLI",
    ]

    private func json(_ s: Session) -> [String: Any] {
        let fg = (s.meta["fg"] as? String) ?? ""
        var out: [String: Any] = [
            "id": s.id,
            "command": s.hello["command"] ?? "",
            "termProgram": s.hello["termProgram"] ?? "",
            "tty": s.hello["tty"] ?? "",
            "fg": fg,
            "fgArgs": s.meta["fgArgs"] ?? [],
            "cwd": (s.meta["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (s.hello["cwd"] ?? ""),
            "title": s.meta["title"] ?? "",
            "cols": s.meta["cols"] ?? s.hello["cols"] ?? 80,
            "rows": s.meta["rows"] ?? s.hello["rows"] ?? 24,
            "takeover": s.takeover,
            "watching": s.subscribers.count,
            "connectedAt": Int(s.connectedAt.timeIntervalSince1970),
            "offset": s.endOffset,
        ]
        if let agent = Self.agents[fg.lowercased()] { out["agent"] = agent }
        if let app = s.app {
            out["appPid"] = app.pid
            out["app"] = app.name
            out["bundleId"] = app.bundleId
        }
        return out
    }

    private func describe(_ s: Session) -> String {
        "\(s.app?.name ?? (s.hello["termProgram"] as? String) ?? "terminal") (\(s.hello["tty"] ?? "?"))"
    }

    /// Walk up the process tree from the agent to the terminal app that hosts it.
    private static func owningApp(of pid: pid_t) -> (pid: pid_t, name: String, bundleId: String)? {
        var current = pid
        for _ in 0..<12 {
            guard let parent = parent(of: current), parent > 1 else { return nil }
            if let app = NSRunningApplication(processIdentifier: parent), app.activationPolicy == .regular {
                return (parent, app.localizedName ?? "Terminal", app.bundleIdentifier ?? "")
            }
            current = parent
        }
        return nil
    }

    /// sysctl rather than proc_pidinfo: a tab's shell is started by `login`, which runs as root, and proc_pidinfo may not
    /// look at other users' processes.
    private static func parent(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }
}
