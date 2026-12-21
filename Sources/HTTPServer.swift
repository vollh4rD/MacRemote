import Foundation
import Network

struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String] // lowercased names
    let body: Data

    func json() -> [String: Any] {
        guard !body.isEmpty, let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return [:] }
        return obj
    }
}

/// A response body that stays open (Server-Sent Events). Writes never block; closes when the client goes away.
final class HTTPStream {
    private let connection: NWConnection
    private let lock = NSLock()
    private var closed = false
    private var closeHandlers: [() -> Void] = []

    init(connection: NWConnection) {
        self.connection = connection
        // The client never sends anything more on this connection, so any completion here means it went away.
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, _, _ in self?.close() }
    }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    func onClose(_ handler: @escaping () -> Void) {
        lock.lock()
        if closed { lock.unlock(); handler(); return }
        closeHandlers.append(handler)
        lock.unlock()
    }

    func write(_ text: String) { write(Data(text.utf8)) }

    func write(_ data: Data) {
        guard !isClosed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.close() }
        })
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let handlers = closeHandlers
        closeHandlers.removeAll()
        lock.unlock()
        connection.cancel()
        handlers.forEach { $0() }
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()
    /// When set, headers are sent without a length and this is handed the open connection to stream into.
    var stream: ((HTTPStream) -> Void)? = nil

    static func json(_ object: Any, status: Int = 200) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json; charset=utf-8"], body: data)
    }

    static func error(_ message: String, status: Int) -> HTTPResponse { json(["error": message], status: status) }

    static var ok: HTTPResponse { json(["ok": true]) }
}

/// Minimal HTTP/1.1 server: one request per connection, then close. Enough for a phone UI behind a proxy.
final class HTTPServer {
    typealias Handler = (HTTPRequest) async -> HTTPResponse

    private let listener: NWListener
    private let handler: Handler
    private let maxHeaderBytes = 32 * 1024
    private let maxBodyBytes = 2 * 1024 * 1024

    init(host: String, port: UInt16, handler: @escaping Handler) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw RemoteError("Invalid port \(port)") }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
        listener = try NWListener(using: params)
        self.handler = handler
    }

    func start(onFailure: @escaping (Error) -> Void) {
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: Log.info("Server ready")
            case .failed(let error):
                Log.info("Server failed: \(error)")
                onFailure(error)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: DispatchQueue(label: "macremote.listener"))
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: DispatchQueue(label: "macremote.connection"))
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch self.parse(buffer) {
            case .complete(let request):
                Task {
                    let response = await self.handler(request)
                    self.send(connection, response)
                }
            case .incomplete:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(connection, buffer: buffer)
                }
            case .invalid(let status):
                self.send(connection, .error("Bad request", status: status))
            }
        }
    }

    private enum ParseResult {
        case complete(HTTPRequest)
        case incomplete
        case invalid(Int)
    }

    private func parse(_ buffer: Data) -> ParseResult {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maxHeaderBytes ? .invalid(431) : .incomplete
        }
        guard let head = String(data: buffer.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8) else {
            return .invalid(400)
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count >= 2 else { return .invalid(400) }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= maxBodyBytes else { return .invalid(413) }
        let bodyStart = headerEnd.upperBound
        guard buffer.count - bodyStart >= length else { return .incomplete }
        let body = buffer.subdata(in: bodyStart..<(bodyStart + length))

        let target = String(requestLine[1])
        let components = URLComponents(string: target)
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] { query[item.name] = item.value ?? "" }

        return .complete(HTTPRequest(method: String(requestLine[0]).uppercased(),
                                     path: components?.path ?? target,
                                     query: query, headers: headers, body: body))
    }

    private func send(_ connection: NWConnection, _ response: HTTPResponse) {
        if let streamer = response.stream {
            var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
            var headers = response.headers
            headers["Connection"] = "close"
            for (name, value) in headers { head += "\(name): \(value)\r\n" }
            head += "\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            streamer(HTTPStream(connection: connection))
            return
        }
        var headers = response.headers
        headers["Content-Length"] = String(response.body.count)
        headers["Connection"] = "close"
        if headers["Cache-Control"] == nil { headers["Cache-Control"] = "no-store" }
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 423: "Locked"
        case 431: "Request Header Fields Too Large"
        default: "Error"
        }
    }
}
