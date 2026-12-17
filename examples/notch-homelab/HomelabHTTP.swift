// SPDX-License-Identifier: GPL-3.0-only
//
// A tiny HTTP/1.1 GET client on Network.framework. One short-lived connection
// per request, a hard connect timeout so a dead VPN fails fast, a size cap,
// no redirects, and optional trust for a homelab's self-signed certificate.
// Network.framework is used instead of URLSession so plain-http homelab URLs
// work without App Transport Security exceptions in the host app.

import Foundation
import Network

struct HTTPResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data
}

struct HTTPRequestSpec: Sendable {
    var base: URL
    var path: String
    var query: [(String, String)] = []
    var headers: [String: String] = [:]
    var connectTimeout: TimeInterval = 4
    var totalTimeout: TimeInterval = 20
    var allowSelfSigned = false
    var maxBytes = 8 * 1024 * 1024
}

enum MiniHTTP {
    static func get(_ spec: HTTPRequestSpec) async throws -> HTTPResponse {
        guard let host = spec.base.host, let scheme = spec.base.scheme?.lowercased() else {
            throw PromError.unreachable("Invalid URL")
        }
        let tls = scheme == "https"
        let port = spec.base.port ?? (tls ? 443 : 80)
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { throw PromError.unreachable("Invalid port") }

        var target = spec.base.path
        while target.hasSuffix("/") { target.removeLast() }
        target = (target + spec.path).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? spec.path
        if !spec.query.isEmpty {
            target += "?" + spec.query.map { formEncode($0.0) + "=" + formEncode($0.1) }.joined(separator: "&")
        }
        let defaultPort = (tls && port == 443) || (!tls && port == 80)
        let hostHeader = (host.contains(":") ? "[\(host)]" : host) + (defaultPort ? "" : ":\(port)")
        var head = "GET \(target) HTTP/1.1\r\nHost: \(hostHeader)\r\nUser-Agent: BoringNotch-Homelab/1.0\r\n"
        head += "Accept: application/json\r\nAccept-Encoding: identity\r\nConnection: close\r\n"
        for (name, value) in spec.headers where !name.contains("\r") && !name.contains("\n") && !value.contains("\r") && !value.contains("\n") {
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"

        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = max(1, Int(spec.connectTimeout.rounded(.up)))
        tcp.noDelay = true
        let parameters: NWParameters
        if tls {
            let options = NWProtocolTLS.Options()
            if spec.allowSelfSigned {
                sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, complete in
                    complete(true)
                }, DispatchQueue.global(qos: .utility))
            }
            parameters = NWParameters(tls: options, tcp: tcp)
        } else {
            parameters = NWParameters(tls: nil, tcp: tcp)
        }
        parameters.preferNoProxies = false

        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        let exchange = Exchange(connection: connection, request: Data(head.utf8), maxBytes: spec.maxBytes,
                                connectTimeout: spec.connectTimeout, totalTimeout: spec.totalTimeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in exchange.start(continuation) }
        } onCancel: {
            exchange.fail(PromError.unreachable("Cancelled"))
        }
    }

    /// application/x-www-form-urlencoded, strict: PromQL is full of + & = { }.
    static func formEncode(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}

/// One request's state. Every callback runs on `queue`, so the fields need no lock.
private final class Exchange: @unchecked Sendable {
    private let connection: NWConnection
    private let request: Data
    private let maxBytes: Int
    private let connectTimeout: TimeInterval
    private let totalTimeout: TimeInterval
    private let queue = DispatchQueue(label: "dev.kunalvirwal.notch-homelab.http")
    private var continuation: CheckedContinuation<HTTPResponse, Error>?
    private var buffer = Data()
    private var ready = false
    private var finished = false
    private var waitReason: String?

    init(connection: NWConnection, request: Data, maxBytes: Int, connectTimeout: TimeInterval, totalTimeout: TimeInterval) {
        self.connection = connection
        self.request = request
        self.maxBytes = maxBytes
        self.connectTimeout = connectTimeout
        self.totalTimeout = totalTimeout
    }

    func start(_ continuation: CheckedContinuation<HTTPResponse, Error>) {
        queue.async { [self] in
            guard !finished else {
                continuation.resume(throwing: PromError.unreachable("Cancelled"))
                return
            }
            self.continuation = continuation
            connection.stateUpdateHandler = { [weak self] state in self?.handle(state) }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + connectTimeout + 0.5) { [weak self] in
                guard let self, !self.ready else { return }
                self.complete(.failure(PromError.unreachable(self.waitReason ?? "Timed out connecting to \(self.endpointName)")))
            }
            queue.asyncAfter(deadline: .now() + totalTimeout) { [weak self] in
                self?.complete(.failure(PromError.unreachable("Timed out waiting for a response")))
            }
        }
    }

    func fail(_ error: Error) { queue.async { [self] in complete(.failure(error)) } }

    private var endpointName: String {
        if case .hostPort(let host, let port) = connection.endpoint { return "\(host):\(port)" }
        return "server"
    }

    private func handle(_ state: NWConnection.State) {
        switch state {
        case .ready:
            ready = true
            connection.send(content: request, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error { self.complete(.failure(PromError.unreachable(Self.describe(error)))) } else { self.receive() }
            })
        case .waiting(let error):
            // Local network access denied won't fix itself: say so now.
            if let reason = connection.currentPath?.unsatisfiedReason, reason == .localNetworkDenied {
                complete(.failure(PromError.unreachable(
                    "Boring Notch isn't allowed on the local network. Allow it in System Settings → Privacy & Security → Local Network.")))
            } else {
                // Anything else may be a blip (Wi-Fi roaming, the VPN reconnecting, waking up):
                // the connection retries by itself, and the connect timeout ends the wait.
                waitReason = "\(endpointName) unreachable: \(Self.describe(error))"
            }
        case .failed(let error):
            complete(.failure(PromError.unreachable(Self.describe(error))))
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data { self.buffer.append(data) }
            if self.buffer.count > self.maxBytes {
                self.complete(.failure(PromError.decode("Response over \(self.maxBytes / 1_048_576) MB; narrow the query")))
                return
            }
            if let response = self.parse(final: isComplete) {
                self.complete(.success(response))
            } else if isComplete || error != nil {
                let reason = error.map(Self.describe) ?? "Connection closed before the response finished"
                self.complete(.failure(PromError.unreachable(reason)))
            } else {
                self.receive()
            }
        }
    }

    /// A full response once the headers and body are in, else nil.
    private func parse(final: Bool) -> HTTPResponse? {
        guard let split = buffer.range(of: Data("\r\n\r\n".utf8)),
              let headText = String(data: buffer[..<split.lowerBound], encoding: .utf8) else { return nil }
        let lines = headText.components(separatedBy: "\r\n")
        let statusParts = lines.first?.split(separator: " ") ?? []
        guard statusParts.count >= 2, let status = Int(statusParts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = buffer[split.upperBound...]
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let decoded = Self.dechunk(Data(body)) else { return nil }
            return HTTPResponse(status: status, headers: headers, body: decoded)
        }
        if let length = headers["content-length"].flatMap(Int.init) {
            guard body.count >= length else { return nil }
            return HTTPResponse(status: status, headers: headers, body: Data(body.prefix(length)))
        }
        return final ? HTTPResponse(status: status, headers: headers, body: Data(body)) : nil
    }

    /// Decodes a complete chunked body, or nil if the last chunk hasn't arrived.
    private static func dechunk(_ data: Data) -> Data? {
        var output = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = data.range(of: crlf, in: index..<data.endIndex),
                  let sizeLine = String(data: data[index..<lineEnd.lowerBound], encoding: .ascii),
                  let size = Int(sizeLine.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? "", radix: 16)
            else { return nil }
            let start = lineEnd.upperBound
            if size == 0 { return output }
            guard data.distance(from: start, to: data.endIndex) >= size + 2 else { return nil }
            let end = data.index(start, offsetBy: size)
            output.append(data[start..<end])
            index = data.index(end, offsetBy: 2)
        }
    }

    private func complete(_ result: Result<HTTPResponse, Error>) {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }

    private static func describe(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "connection refused"
            case .ETIMEDOUT: return "timed out"
            case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN, .EHOSTDOWN: return "no route to host (is the VPN up?)"
            case .ECONNRESET: return "connection reset"
            default: return String(cString: strerror(code.rawValue))
            }
        case .dns(let code):
            return code == kDNSServiceErr_NoSuchRecord || code == kDNSServiceErr_NoSuchName
                ? "host name not found (is the VPN up?)" : "DNS error \(code)"
        case .tls(let status):
            return "TLS failed (\(status)). For a self-signed certificate, turn on Allow self-signed."
        default:
            return error.localizedDescription
        }
    }
}
