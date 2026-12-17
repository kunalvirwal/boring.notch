// Shared by the Notch Webhook and Notch Agents extensions: a small HTTP/1.1
// server bound to 127.0.0.1, with token checks. Compiled into each extension.

import Foundation
import Network

// MARK: - HTTP server

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

struct HTTPResponse: Sendable {
    let status: Int
    let body: Data

    init(status: Int, json: [String: Any]) {
        self.status = status
        body = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    static func ok(_ json: [String: Any] = [:]) -> Self { .init(status: 200, json: ["ok": true].merging(json) { $1 }) }
    static func error(_ status: Int, _ message: String) -> Self { .init(status: status, json: ["ok": false, "error": message]) }

    var data: Data {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found",
                      405: "Method Not Allowed", 408: "Request Timeout", 409: "Conflict", 413: "Payload Too Large",
                      503: "Service Unavailable"][status] ?? "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json\r\nContent-Length: \(body.count + 1)\r\n"
        head += "Connection: close\r\nCache-Control: no-store\r\n\r\n"
        return Data(head.utf8) + body + Data("\n".utf8)
    }
}

enum HTTPParser {
    static let maximumHeaderBytes = 16 * 1024
    static let maximumBodyBytes = 512 * 1024

    enum Result {
        case needMore
        case request(HTTPRequest)
        case failure(HTTPResponse)
    }

    static func parse(_ buffer: Data) -> Result {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else {
            return buffer.count > maximumHeaderBytes ? .failure(.error(413, "headers too large")) : .needMore
        }
        guard headerEnd.lowerBound <= maximumHeaderBytes,
              let head = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) else {
            return .failure(.error(400, "malformed headers"))
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else {
            return .failure(.error(400, "malformed request line"))
        }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .failure(.error(400, "malformed header")) }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, headers[name] == nil else { return .failure(.error(400, "duplicate or empty header")) }
            headers[name] = value
        }
        if headers["transfer-encoding"] != nil { return .failure(.error(400, "chunked bodies are not supported")) }
        let length = headers["content-length"].map { Int($0) } ?? 0
        guard let length, length >= 0 else { return .failure(.error(400, "invalid content-length")) }
        guard length <= maximumBodyBytes else { return .failure(.error(413, "body too large")) }
        let bodyStart = headerEnd.upperBound
        guard buffer.count - bodyStart >= length else { return .needMore }
        let body = buffer.subdata(in: bodyStart..<(bodyStart + length))
        var path = String(requestLine[1])
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        return .request(HTTPRequest(method: String(requestLine[0]), path: path, headers: headers, body: body))
    }
}

/// Listens only on 127.0.0.1. Network callbacks run on `queue`; requests are
/// handed to the main actor through `handler`, which may answer later (long
/// polls). Clients must finish sending a request within 5 seconds.
final class LocalHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest, @escaping @Sendable (HTTPResponse) -> Void) -> Void

    private let queue: DispatchQueue
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let handler: Handler
    private let statusChanged: @Sendable (Bool, String) -> Void
    private static let maximumConnections = 32

    init(label: String, handler: @escaping Handler, statusChanged: @escaping @Sendable (Bool, String) -> Void) {
        queue = DispatchQueue(label: label)
        self.handler = handler
        self.statusChanged = statusChanged
    }

    func start(port: UInt16) {
        queue.async { [self] in
            stopLocked()
            guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
                statusChanged(false, "Invalid port \(port)")
                return
            }
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: endpointPort)
            parameters.allowLocalEndpointReuse = true
            parameters.acceptLocalOnly = true
            do {
                let listener = try NWListener(using: parameters)
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.statusChanged(true, "Listening on 127.0.0.1:\(port)")
                    case .failed(let error):
                        self.statusChanged(false, Self.describe(error, port: port))
                        self.stopLocked()
                    case .cancelled:
                        break
                    default:
                        break
                    }
                }
                self.listener = listener
                listener.start(queue: queue)
            } catch {
                statusChanged(false, Self.describe(error, port: port))
            }
        }
    }

    func stop() {
        queue.async { [self] in
            stopLocked()
            statusChanged(false, "Stopped")
        }
    }

    private func stopLocked() {
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
    }

    private static func describe(_ error: Error, port: UInt16) -> String {
        if case NWError.posix(let code) = error, code == .EADDRINUSE {
            return "Port \(port) is already in use. Pick another port."
        }
        return "Could not listen on port \(port): \(error.localizedDescription)"
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < Self.maximumConnections else {
            connection.cancel()
            return
        }
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.connections.removeValue(forKey: key)
            default: break
            }
        }
        connection.start(queue: queue)
        // Drop clients that never finish sending a request. A request that has
        // arrived may wait longer for its answer.
        let received = ReceivedFlag()
        queue.asyncAfter(deadline: .now() + 5) { [weak connection] in
            guard let connection, connection.state != .cancelled, !received.value else { return }
            Self.send(.error(408, "request timed out"), on: connection)
        }
        receive(on: connection, buffer: Data(), received: received)
    }

    private final class ReceivedFlag: @unchecked Sendable { var value = false }

    private func receive(on connection: NWConnection, buffer: Data, received: ReceivedFlag) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch HTTPParser.parse(buffer) {
            case .needMore:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(on: connection, buffer: buffer, received: received)
                }
            case .failure(let response):
                Self.send(response, on: connection)
            case .request(let request):
                received.value = true
                self.handler(request) { response in
                    self.queue.async { Self.send(response, on: connection) }
                }
            }
        }
    }

    private static func send(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.data, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

// MARK: - Access checks

enum LocalHTTPAuth {
    /// Constant-time comparison so response timing does not reveal the token.
    static func tokensMatch(_ supplied: String, _ expected: String) -> Bool {
        let lhs = Array(supplied.utf8), rhs = Array(expected.utf8)
        var difference = UInt8(lhs.count == rhs.count ? 0 : 1)
        for index in 0..<max(lhs.count, rhs.count) {
            difference |= (index < lhs.count ? lhs[index] : 0) ^ (index < rhs.count ? rhs[index] : 0)
        }
        return difference == 0 && !expected.isEmpty
    }

    static func suppliedToken(_ headers: [String: String]) -> String? {
        if let header = headers["authorization"], header.lowercased().hasPrefix("bearer ") {
            return String(header.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        }
        return headers["x-notch-token"]
    }

    /// Browsers send Origin; refusing it stops web pages reaching the server.
    /// The Host check defeats DNS rebinding of a public name to 127.0.0.1.
    static func refuseNonLocal(_ request: HTTPRequest, port: UInt16) -> HTTPResponse? {
        if request.headers["origin"] != nil { return .error(403, "browser requests are not accepted") }
        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)", "127.0.0.1", "localhost"]
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return .error(403, "Host must be 127.0.0.1 or localhost")
        }
        return nil
    }

    static func isAuthorized(_ request: HTTPRequest, token: String) -> Bool {
        guard let supplied = suppliedToken(request.headers) else { return false }
        return tokensMatch(supplied, token)
    }
}

// MARK: - Connection file

/// Publishes how to reach an extension's server in a plain file that any of
/// the user's own programs can read: ~/.config/boring-notch/<name>.json, mode
/// 600. Scripts, hooks and other apps read the port and token from it, so they
/// never reach into Boring Notch's sandbox container (macOS asks before one
/// app reads another's data) or the Keychain. BN_CONNECTION_DIR overrides the
/// folder, for tests.
enum ConnectionFile {
    static var folder: URL {
        if let override = ProcessInfo.processInfo.environment["BN_CONNECTION_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        // In the sandbox NSHomeDirectory() is the container: use the real home.
        let home = getpwuid(getuid()).flatMap { String(validatingUTF8: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home).appendingPathComponent(".config/boring-notch", isDirectory: true)
    }

    static func url(for name: String) -> URL {
        folder.appendingPathComponent(name + ".json")
    }

    static func write(name: String, port: UInt16, token: String) {
        let url = url(for: name)
        let payload: [String: Any] = [
            "service": name,
            "url": "http://127.0.0.1:\(port)",
            "port": Int(port),
            "token": token,
        ]
        do {
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // The folder is private too, so the file is never readable by others,
            // even in the moment before its own mode is set.
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            NSLog("Boring Notch: couldn't write \(url.path): \(error)")
        }
    }
}
