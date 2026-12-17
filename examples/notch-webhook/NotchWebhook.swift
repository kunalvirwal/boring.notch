// SPDX-License-Identifier: GPL-3.0-only
//
// Notch Webhook: a standalone Boring Notch extension that lets local scripts
// show notifications in the notch over HTTP on 127.0.0.1.
//
// Imports system frameworks only, never the host app module. Built separately
// by build.sh against the public C ABI in docs/extension-api.h.

import AppKit
import Combine
import Network
import SwiftUI

public typealias BNExtensionCommand = @convention(c) (
    UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Double
) -> Void

// MARK: - Settings

enum WebhookDefaults {
    static let defaultPort: UInt16 = 47474
    private static let prefix = "dev.kunalvirwal.notch-webhook."
    private static let portKey = prefix + "port"
    private static let tokenKey = prefix + "token"
    private static let enabledKey = prefix + "enabled"
    private static let durationKey = prefix + "defaultDuration"
    static let fallbackDuration: Double = 6
    static let durationRange: ClosedRange<Double> = 0...86_400

    static var port: UInt16 {
        get {
            let stored = UserDefaults.standard.integer(forKey: portKey)
            return (1024...65535).contains(stored) ? UInt16(stored) : defaultPort
        }
        set { UserDefaults.standard.set(Int(newValue), forKey: portKey) }
    }

    /// Seconds a notification shows when the request gives no duration.
    /// 0 keeps it until dismissed.
    static var defaultDuration: Double {
        get {
            guard let stored = UserDefaults.standard.object(forKey: durationKey) as? Double,
                  stored.isFinite, durationRange.contains(stored) else { return fallbackDuration }
            return stored
        }
        set { UserDefaults.standard.set(newValue, forKey: durationKey) }
    }

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// Created on first use: 32 random bytes as hex.
    static var token: String {
        if let stored = UserDefaults.standard.string(forKey: tokenKey), isValidToken(stored) { return stored }
        return regenerateToken()
    }

    @discardableResult
    static func regenerateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max) }
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(token, forKey: tokenKey)
        return token
    }

    static func isValidToken(_ value: String) -> Bool {
        value.count >= 32 && value.count <= 128 && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}

// MARK: - Notification model

enum NoticeIcon: Equatable {
    case symbol(String)
    case image(NSImage)
}

struct Notice: Identifiable, Equatable {
    let id: String
    var title: String
    var body: String
    var icon: NoticeIcon
    var color: Color
    var titleColor: Color
    var bodyColor: Color
    var progress: Double?
    var relevance: String
    var createdAt: Date
    var expiresAt: Date?

    static func == (lhs: Notice, rhs: Notice) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.body == rhs.body && lhs.icon == rhs.icon
            && lhs.color == rhs.color && lhs.titleColor == rhs.titleColor && lhs.bodyColor == rhs.bodyColor
            && lhs.progress == rhs.progress && lhs.relevance == rhs.relevance
            && lhs.createdAt == rhs.createdAt && lhs.expiresAt == rhs.expiresAt
    }
}

/// What a client may send to POST /notify.
struct NoticeRequest: Decodable {
    var id: String?
    var title: String?
    var body: String?
    var icon: String?
    var app: String?
    var image: String?
    var color: String?
    var titleColor: String?
    var bodyColor: String?
    var duration: Double?
    var progress: Double?
    var priority: String?
}

enum RequestError: Error {
    case badRequest(String)
    var message: String {
        switch self { case .badRequest(let text): return text }
    }
}

enum NoticeParser {
    static let maximumTitleBytes = 120
    static let maximumBodyBytes = 500
    static let maximumImageBytes = 256 * 1024

    static func isValidID(_ id: String) -> Bool {
        id.utf8.count <= 64 && id.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil
    }

    static func parseColor(_ text: String) -> Color? {
        var hex = text.trimmingCharacters(in: .whitespaces)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else {
            return namedColors[text.lowercased()]
        }
        let hasAlpha = hex.count == 8
        let red = Double((value >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let green = Double((value >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let blue = Double((value >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let alpha = hasAlpha ? Double(value & 0xFF) / 255 : 1
        return Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    static let namedColors: [String: Color] = [
        "red": .red, "orange": .orange, "yellow": .yellow, "green": .green, "mint": .mint,
        "teal": .teal, "cyan": .cyan, "blue": .blue, "indigo": .indigo, "purple": .purple,
        "pink": .pink, "gray": .gray, "white": .white,
    ]

    static func truncated(_ text: String, bytes: Int) -> String {
        let clean = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.utf8.count > bytes else { return clean }
        var result = ""
        for character in clean {
            if result.utf8.count + String(character).utf8.count > bytes - 3 { break }
            result.append(character)
        }
        return result + "…"
    }

    @MainActor
    static func notice(from request: NoticeRequest, existing: Notice?, now: Date = Date(),
                       defaultDuration: Double = WebhookDefaults.defaultDuration) throws -> Notice {
        let title = truncated(request.title ?? existing?.title ?? "", bytes: maximumTitleBytes)
        let body = truncated(request.body ?? existing?.body ?? "", bytes: maximumBodyBytes)
        guard !title.isEmpty || !body.isEmpty else { throw RequestError.badRequest("title or body is required") }

        let id: String
        if let requested = request.id {
            guard isValidID(requested) else {
                throw RequestError.badRequest("id must be 1-64 letters, digits, dots, underscores or hyphens")
            }
            id = requested
        } else {
            id = "n-" + UUID().uuidString.prefix(8).lowercased()
        }

        let icon = try resolveIcon(request) ?? existing?.icon ?? .symbol("bell.fill")
        let color: Color
        if let text = request.color {
            guard let parsed = parseColor(text) else { throw RequestError.badRequest("color must be #RRGGBB or a name") }
            color = parsed
        } else {
            color = existing?.color ?? .blue
        }

        func textColor(_ text: String?, _ current: Color?, _ fallback: Color, field: String) throws -> Color {
            guard let text else { return current ?? fallback }
            guard let parsed = parseColor(text) else { throw RequestError.badRequest("\(field) must be #RRGGBB or a name") }
            return parsed
        }
        let titleColor = try textColor(request.titleColor, existing?.titleColor, .white, field: "titleColor")
        let bodyColor = try textColor(request.bodyColor, existing?.bodyColor, .white.opacity(0.85), field: "bodyColor")

        var progress = request.progress ?? existing?.progress
        if let value = progress {
            guard value.isFinite else { throw RequestError.badRequest("progress must be a number from 0 to 1") }
            progress = min(1, max(0, value))
        }

        let relevance = request.priority ?? existing?.relevance ?? "active"
        guard ["passive", "active", "timeSensitive"].contains(relevance) else {
            throw RequestError.badRequest("priority must be passive, active or timeSensitive")
        }

        let duration = request.duration ?? (existing == nil ? defaultDuration : nil)
        var expiresAt = existing?.expiresAt
        if let duration {
            guard duration.isFinite, duration >= 0, duration <= 86_400 else {
                throw RequestError.badRequest("duration must be 0 (until dismissed) to 86400 seconds")
            }
            expiresAt = duration == 0 ? nil : now.addingTimeInterval(duration)
        }

        return Notice(id: id, title: title, body: body, icon: icon, color: color,
                      titleColor: titleColor, bodyColor: bodyColor, progress: progress,
                      relevance: relevance, createdAt: existing?.createdAt ?? now, expiresAt: expiresAt)
    }

    @MainActor
    private static func resolveIcon(_ request: NoticeRequest) throws -> NoticeIcon? {
        if let encoded = request.image {
            let payload = encoded.split(separator: ",", maxSplits: 1).last.map(String.init) ?? encoded
            guard payload.utf8.count <= maximumImageBytes * 4 / 3 + 4,
                  let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters),
                  data.count <= maximumImageBytes, let image = NSImage(data: data), image.isValid else {
                throw RequestError.badRequest("image must be base64 PNG or JPEG up to 256 KB")
            }
            return .image(image)
        }
        if let bundleID = request.app {
            guard bundleID.utf8.count <= 255,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                throw RequestError.badRequest("no installed app has bundle id \(bundleID)")
            }
            return .image(NSWorkspace.shared.icon(forFile: url.path))
        }
        if let symbol = request.icon {
            guard symbol.utf8.count <= 128, NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil else {
                throw RequestError.badRequest("icon must be an SF Symbol name, such as message.fill")
            }
            return .symbol(symbol)
        }
        return nil
    }
}

// MARK: - State

@MainActor
final class WebhookState: ObservableObject {
    static let maximumActive = 8
    static let maximumHistory = 50

    @Published private(set) var active: [Notice] = []
    @Published private(set) var history: [Notice] = []
    @Published var serverStatus = "Starting…"
    @Published var isListening = false
    /// The user's on/off choice, shared by the notch tab and the settings page.
    @Published private(set) var serverEnabled = WebhookDefaults.enabled
    var serverEnabledChanged: ((Bool) -> Void)?

    func setServerEnabled(_ enabled: Bool) {
        guard isAvailable, enabled != serverEnabled else { return }
        serverEnabled = enabled
        WebhookDefaults.enabled = enabled
        serverEnabledChanged?(enabled)
    }
    @Published private(set) var isAvailable = true
    var activitiesChanged: (() -> Void)?

    func upsert(_ request: NoticeRequest, now: Date = Date()) throws -> Notice {
        // Only a notification still showing is updated in place. Reusing the id of
        // one that has gone starts a new notification with fresh defaults.
        let existing = request.id.flatMap { id in active.first { $0.id == id } }
        let notice = try NoticeParser.notice(from: request, existing: existing, now: now)
        active.removeAll { $0.id == notice.id }
        active.insert(notice, at: 0)
        if active.count > Self.maximumActive { active.removeLast(active.count - Self.maximumActive) }
        history.removeAll { $0.id == notice.id }
        history.insert(notice, at: 0)
        if history.count > Self.maximumHistory { history.removeLast(history.count - Self.maximumHistory) }
        activitiesChanged?()
        return notice
    }

    @discardableResult
    func dismiss(_ id: String) -> Bool {
        let before = active.count
        active.removeAll { $0.id == id }
        guard active.count != before else { return false }
        activitiesChanged?()
        return true
    }

    func clear() {
        let hadActive = !active.isEmpty
        active.removeAll()
        if hadActive { activitiesChanged?() }
    }

    func clearHistory() {
        history.removeAll()
        clear()
    }

    func expire(now: Date = Date()) {
        let before = active.count
        active.removeAll { notice in notice.expiresAt.map { $0 <= now } ?? false }
        if active.count != before { activitiesChanged?() }
    }

    func notice(id: String) -> Notice? { active.first { $0.id == id } }

    func shutdown() {
        activitiesChanged = nil
        serverEnabledChanged = nil
        isAvailable = false
        active.removeAll()
    }
}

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
                      405: "Method Not Allowed", 408: "Request Timeout", 413: "Payload Too Large",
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
/// handed to the main actor through `handler`.
final class WebhookServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest, @escaping @Sendable (HTTPResponse) -> Void) -> Void

    private let queue = DispatchQueue(label: "dev.kunalvirwal.notch-webhook.server")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let handler: Handler
    private let statusChanged: @Sendable (Bool, String) -> Void
    private static let maximumConnections = 32

    init(handler: @escaping Handler, statusChanged: @escaping @Sendable (Bool, String) -> Void) {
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
        // Drop clients that never finish a request.
        queue.asyncAfter(deadline: .now() + 5) { [weak connection] in
            guard let connection, connection.state != .cancelled else { return }
            Self.send(.error(408, "request timed out"), on: connection)
        }
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch HTTPParser.parse(buffer) {
            case .needMore:
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(on: connection, buffer: buffer)
                }
            case .failure(let response):
                Self.send(response, on: connection)
            case .request(let request):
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

// MARK: - Request routing

enum WebhookRouter {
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

    @MainActor
    static func route(_ request: HTTPRequest, state: WebhookState, token: String, port: UInt16) -> HTTPResponse {
        // Browsers send Origin; refusing it stops web pages from reaching the server.
        if request.headers["origin"] != nil { return .error(403, "browser requests are not accepted") }
        // A Host check defeats DNS rebinding of a public name to 127.0.0.1.
        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)", "127.0.0.1", "localhost"]
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            return .error(403, "Host must be 127.0.0.1 or localhost")
        }
        if request.method == "GET", request.path == "/health" {
            return .ok(["service": "notch-webhook", "version": "1.0.0"])
        }
        guard let supplied = suppliedToken(request.headers), tokensMatch(supplied, token) else {
            return .error(401, "missing or wrong token: send Authorization: Bearer <token>")
        }
        guard state.isAvailable else { return .error(503, "extension is shutting down") }

        switch (request.method, request.path) {
        case ("POST", "/notify"):
            do {
                let notice = try state.upsert(JSONDecoder().decode(NoticeRequest.self, from: request.body))
                var json: [String: Any] = ["id": notice.id]
                if let expiresAt = notice.expiresAt { json["expiresAt"] = Int(expiresAt.timeIntervalSince1970) }
                return .ok(json)
            } catch let error as RequestError {
                return .error(400, error.message)
            } catch {
                return .error(400, "body must be a JSON object")
            }
        case ("POST", "/dismiss"):
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let id = object["id"] as? String else { return .error(400, "send {\"id\": \"...\"}") }
            return state.dismiss(id) ? .ok(["id": id]) : .error(404, "no active notification with that id")
        case ("POST", "/clear"):
            state.clear()
            return .ok()
        case (_, "/notify"), (_, "/dismiss"), (_, "/clear"):
            return .error(405, "use POST")
        default:
            return .error(404, "unknown path; use /notify, /dismiss, /clear or /health")
        }
    }
}

// MARK: - Views

private struct NoticeIconView: View {
    let icon: NoticeIcon
    let color: Color
    let size: CGFloat

    var body: some View {
        switch icon {
        case .symbol(let name):
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(color)
                .frame(width: size, height: size)
                .overlay(
                    Image(systemName: name)
                        .font(.system(size: size * 0.55, weight: .semibold))
                        .foregroundStyle(.white)
                )
        case .image(let image):
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        }
    }
}

private struct ProgressRing: View {
    let value: Double
    let color: Color

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.2), lineWidth: 2.5)
            Circle().trim(from: 0, to: value)
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 16, height: 16)
        .animation(.easeOut(duration: 0.25), value: value)
    }
}

/// Leading region: icon and title. Trailing region: body or progress.
private struct NoticeRegion: View {
    @ObservedObject var state: WebhookState
    let noticeID: String
    let region: Int32
    @State private var lastNotice: Notice?

    var body: some View {
        // Keep rendering the last known notice through the removal transition.
        let notice = state.notice(id: noticeID) ?? lastNotice
        Group {
            if let notice {
                if region == 0 { leading(notice) } else { trailing(notice) }
            }
        }
        .foregroundStyle(.white)
        .onAppear { lastNotice = state.notice(id: noticeID) }
        .onReceive(state.$active) { list in
            if let current = list.first(where: { $0.id == noticeID }) { lastNotice = current }
        }
    }

    private func leading(_ notice: Notice) -> some View {
        HStack(spacing: 6) {
            NoticeIconView(icon: notice.icon, color: notice.color, size: 18)
            if !notice.title.isEmpty {
                Text(notice.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(notice.titleColor)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: 150, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func trailing(_ notice: Notice) -> some View {
        HStack(spacing: 6) {
            if !notice.body.isEmpty {
                Text(notice.body)
                    .font(.system(size: 12))
                    .foregroundStyle(notice.bodyColor)
                    .lineLimit(1)
            }
            if let progress = notice.progress {
                ProgressRing(value: progress, color: notice.color)
            }
        }
        .frame(maxWidth: 160, alignment: .trailing)
    }
}

@MainActor
private final class NoticeRegionController: NSHostingController<NoticeRegion> {
    init(state: WebhookState, notice: Notice, region: Int32) {
        super.init(rootView: NoticeRegion(state: state, noticeID: notice.id, region: region))
        preferredContentSize = NSSize(width: Self.width(for: notice, region: region), height: 24)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    /// Rough text width so the notch widens to fit, capped at 150-160 points.
    static func width(for notice: Notice, region: Int32) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12, weight: region == 0 ? .semibold : .regular)
        if region == 0 {
            let title = notice.title.isEmpty ? 0 : (notice.title as NSString).size(withAttributes: [.font: font]).width + 6
            return min(150, ceil(18 + title))
        }
        let text = notice.body.isEmpty ? 0 : (notice.body as NSString).size(withAttributes: [.font: font]).width
        let ring: CGFloat = notice.progress == nil ? 0 : 26
        return min(160, max(18, ceil(text + ring)))
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.55))
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.white.opacity(0.18)))
    }
}

private struct InboxTab: View {
    @ObservedObject var state: WebhookState
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            header
            if !state.serverEnabled {
                banner("pause.circle", "Server off. Scripts can't send notifications until you turn it on.", .white.opacity(0.5))
            } else if hasError {
                banner("exclamationmark.triangle.fill", state.serverStatus, .orange)
            }
            if state.history.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(state.history) { notice in row(notice) }
                    }
                }
                .scrollIndicators(.never)
            }
        }
        .padding(compact ? 10 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(!state.isAvailable)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white.opacity(0.1)))
            Text("Webhook").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            if !state.history.isEmpty {
                Text("\(state.history.count)")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(.white.opacity(0.08)))
            }
            Spacer(minLength: 6)
            statusPill
            if !state.history.isEmpty {
                Button { state.clearHistory() } label: {
                    HStack(spacing: 5) {
                        Text("Clear").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.85))
                        if !compact { KeyCap(text: "⌘C") }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(.white.opacity(0.08)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Clear all notifications (⌘C)")
            }
            Toggle("Server", isOn: Binding(get: { state.serverEnabled }, set: { state.setServerEnabled($0) }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help(state.serverEnabled ? "Turn the webhook server off" : "Turn the webhook server on")
                .accessibilityLabel("Webhook server")
        }
    }

    private var hasError: Bool {
        state.serverEnabled && !state.isListening && state.serverStatus != "Starting…"
    }

    private var statusPill: some View {
        let (label, color): (String, Color) = {
            if !state.serverEnabled { return ("Off", .gray) }
            if state.isListening { return ("Live", .green) }
            return hasError ? ("Error", .orange) : ("Starting", .yellow)
        }()
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
                .shadow(color: color.opacity(state.isListening ? 0.7 : 0), radius: 3)
            Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.85))
            if state.isListening, !compact {
                Text(verbatim: ":\(WebhookDefaults.port)")
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(.white.opacity(0.06)))
        .help(state.serverStatus)
    }

    private func banner(_ symbol: String, _ text: String, _ tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).foregroundStyle(.white.opacity(0.6)).lineLimit(2)
        }
        .font(.system(size: 11))
    }

    private var emptyState: some View {
        VStack(spacing: 4) {
            Image(systemName: "tray").font(.system(size: 20, weight: .light)).foregroundStyle(.white.opacity(0.3))
            Text("No notifications yet").font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.6))
            if !compact {
                Text("Send one with the notch command or curl.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Rows

    private func row(_ notice: Notice) -> some View {
        HStack(alignment: .top, spacing: 8) {
            NoticeIconView(icon: notice.icon, color: notice.color, size: compact ? 20 : 24)
            VStack(alignment: .leading, spacing: 1) {
                HStack {
                    Text(notice.title.isEmpty ? notice.body : notice.title)
                        .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(notice.title.isEmpty ? notice.bodyColor : notice.titleColor)
                    Spacer(minLength: 4)
                    Text(notice.createdAt, style: .time).font(.system(size: 10)).foregroundStyle(.white.opacity(0.4))
                }
                if !notice.title.isEmpty, !notice.body.isEmpty {
                    Text(notice.body).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                        .lineLimit(compact ? 1 : 2)
                }
            }
            if state.active.contains(where: { $0.id == notice.id }) {
                Button { state.dismiss(notice.id) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.white.opacity(0.4))
                    .help("Dismiss from the notch")
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}

private struct WebhookSettings: View {
    @ObservedObject var state: WebhookState
    @State private var portText = String(WebhookDefaults.port)
    @State private var savedPort = WebhookDefaults.port
    @State private var durationText = WebhookSettings.format(WebhookDefaults.defaultDuration)
    @State private var savedDuration = WebhookDefaults.defaultDuration
    @State private var token = WebhookDefaults.token
    @State private var showToken = false
    @State private var confirmRegenerate = false
    @State private var portError: String?
    @State private var durationError: String?
    @State private var copied: String?
    let restart: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Notch Webhook").font(.title3.weight(.semibold))
                Text("Lets scripts on this Mac show notifications in the notch. Only programs on this Mac can connect.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            section("Server") {
                row("Status") {
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                        Text(state.serverStatus).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Divider()
                row("Enabled") {
                    Toggle("Enabled", isOn: Binding(get: { state.serverEnabled }, set: { state.setServerEnabled($0) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                Divider()
                row("Port", error: portError) {
                    numberField($portText, prompt: "47474", width: 72, submit: applyPort)
                    Button("Apply", action: applyPort)
                        .disabled(UInt16(portText.trimmingCharacters(in: .whitespaces)) == savedPort)
                }
                Divider()
                row("Default duration", error: durationError,
                    note: "Used when a script doesn't set one. 0 keeps notifications until dismissed.") {
                    numberField($durationText, prompt: "6", width: 56, submit: applyDuration)
                    Text("sec").foregroundStyle(.secondary)
                    Button("Apply", action: applyDuration)
                        .disabled(Double(durationText.trimmingCharacters(in: .whitespaces)) == savedDuration)
                }
            }

            section("Access token") {
                HStack(spacing: 8) {
                    Text(showToken ? token : String(repeating: "•", count: 20))
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    iconButton(showToken ? "eye.slash" : "eye", help: showToken ? "Hide token" : "Show token") {
                        showToken.toggle()
                    }
                    iconButton(copied == "token" ? "checkmark" : "doc.on.doc", help: "Copy token") {
                        copy(token, as: "token")
                    }
                    iconButton("arrow.clockwise", help: "Regenerate token") { confirmRegenerate = true }
                }
                .padding(.vertical, 6)
                Text("Scripts send it as Authorization: Bearer <token>.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button {
                    copy("export NOTCH_TOKEN=\(token)\nexport NOTCH_PORT=\(WebhookDefaults.port)", as: "shell")
                } label: {
                    Label(copied == "shell" ? "Copied" : "Copy Shell Setup",
                          systemImage: copied == "shell" ? "checkmark" : "terminal")
                }
                Button {
                    _ = try? state.upsert(NoticeRequest(title: "Notch webhook", body: "It works",
                                                        icon: "checkmark", color: "#22C55E"))
                } label: {
                    Label("Send Test", systemImage: "paperplane")
                }
                .disabled(!state.isListening)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!state.isAvailable)
        .confirmationDialog("Regenerate the token?", isPresented: $confirmRegenerate) {
            Button("Regenerate", role: .destructive) { token = WebhookDefaults.regenerateToken() }
        } message: {
            Text("Scripts using the old token will stop working until they use the new one.")
        }
    }

    // MARK: Building blocks

    private var statusColor: Color {
        if !state.serverEnabled { return .gray }
        return state.isListening ? .green : .orange
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) { content() }
        }
    }

    private func row<Content: View>(_ label: String, error: String? = nil, note: String? = nil,
                                    @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(label)
                Spacer(minLength: 12)
                content()
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if let note {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 7)
    }

    private func numberField(_ text: Binding<String>, prompt: String, width: CGFloat,
                             submit: @escaping () -> Void) -> some View {
        TextField("", text: text, prompt: Text(prompt))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            .frame(width: width)
            .onSubmit(submit)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 16, height: 16) }
            .buttonStyle(.borderless)
            .help(help)
            .accessibilityLabel(help)
    }

    private func applyPort() {
        guard let value = Int(portText.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(value) else {
            portError = "Use a port from 1024 to 65535"
            return
        }
        portError = nil
        portText = String(value)
        guard UInt16(value) != savedPort else { return }
        WebhookDefaults.port = UInt16(value)
        savedPort = UInt16(value)
        restart()
    }

    private func applyDuration() {
        let text = durationText.trimmingCharacters(in: .whitespaces)
        guard let value = Double(text), value.isFinite, WebhookDefaults.durationRange.contains(value) else {
            durationError = "Use 0 to 86400 seconds"
            return
        }
        durationError = nil
        WebhookDefaults.defaultDuration = value
        savedDuration = value
        durationText = Self.format(value)
    }

    static func format(_ seconds: Double) -> String {
        seconds.rounded() == seconds ? String(Int(seconds)) : String(seconds)
    }

    private func copy(_ text: String, as kind: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = kind
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if copied == kind { copied = nil }
        }
    }
}

private struct TabLayoutContext: Decodable {
    enum Presentation: String, Decodable { case regular, compact }
    struct ContentSize: Decodable {
        let width: CGFloat
        let height: CGFloat
        var isValid: Bool { width.isFinite && height.isFinite && width > 0 && height > 0 }
    }

    let presentation: Presentation
    let contentSize: ContentSize

    static func decode(_ json: UnsafePointer<CChar>) -> Self? {
        let count = strnlen(json, 65_537)
        guard count <= 65_536,
              let context = try? JSONDecoder().decode(Self.self, from: Data(bytes: json, count: count)),
              context.contentSize.isValid else { return nil }
        return context
    }
}

// MARK: - Plugin

@MainActor
final class WebhookPlugin {
    let state = WebhookState()
    private let context: UnsafeMutableRawPointer?
    private let command: BNExtensionCommand
    private var server: WebhookServer?
    private var expiryTimer: Task<Void, Never>?
    private var jsonBuffer: UnsafeMutablePointer<CChar>?
    private var settings: NSHostingController<WebhookSettings>?
    private var receivedInitialSnapshot = false

    init(context: UnsafeMutableRawPointer?, command: @escaping BNExtensionCommand) {
        self.context = context
        self.command = command
        state.activitiesChanged = { [weak self] in self?.send("activities.changed") }
        state.serverEnabledChanged = { [weak self] _ in self?.startServer() }
        expiryTimer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.state.expire()
            }
        }
        startServer()
    }

    private func send(_ name: String) {
        name.withCString { command(context, $0, 0) }
    }

    func startServer() {
        server?.stop()
        server = nil
        guard state.isAvailable, state.serverEnabled else {
            state.isListening = false
            state.serverStatus = "Server is off"
            return
        }
        let port = WebhookDefaults.port
        _ = WebhookDefaults.token  // create the token on first start
        let state = self.state
        let server = WebhookServer(
            handler: { request, reply in
                Task { @MainActor in
                    reply(WebhookRouter.route(request, state: state, token: WebhookDefaults.token, port: port))
                }
            },
            statusChanged: { listening, message in
                Task { @MainActor in
                    state.isListening = listening
                    state.serverStatus = message
                }
            }
        )
        server.start(port: port)
        self.server = server
    }

    func snapshot() -> UnsafePointer<CChar>? {
        let activities: [[String: Any]] = state.active.map { notice in
            var activity: [String: Any] = [
                "id": notice.id,
                "label": notice.title.isEmpty ? notice.body : notice.title,
                "relevance": notice.relevance,
            ]
            if let expiresAt = notice.expiresAt { activity["expiresAt"] = expiresAt.timeIntervalSince1970 }
            return activity
        }
        return encode(["activities": activities])
    }

    func tabSnapshot() -> UnsafePointer<CChar>? {
        encode(["tabs": [["id": "inbox", "title": "Webhook", "symbol": "bell.badge",
                          "presentations": ["regular", "compact"],
                          "shortcuts": [["id": "clear", "key": "c", "modifiers": ["command"],
                                         "title": "Clear notifications"]]]]])
    }

    private func encode(_ value: [String: Any]) -> UnsafePointer<CChar>? {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
              let json = String(data: data, encoding: .utf8) else { return nil }
        free(jsonBuffer)
        jsonBuffer = strdup(json)
        return jsonBuffer.map { UnsafePointer($0) }
    }

    func activityController(id: String, region: Int32) -> NSViewController? {
        guard state.isAvailable, region == 0 || region == 1, let notice = state.notice(id: id) else { return nil }
        return NoticeRegionController(state: state, notice: notice, region: region)
    }

    func tabController(id: String, compact: Bool) -> NSViewController? {
        guard state.isAvailable, id == "inbox" else { return nil }
        return NSHostingController(rootView: InboxTab(state: state, compact: compact))
    }

    var settingsController: NSViewController {
        if let settings { return settings }
        let controller = NSHostingController(rootView: WebhookSettings(state: state) { [weak self] in
            self?.startServer()
        })
        controller.preferredContentSize = NSSize(width: 460, height: 470)
        settings = controller
        return controller
    }

    func event(_ name: String) {
        switch name {
        case "wake", "session-active": state.expire()
        case "tab.shortcut:inbox:clear": state.clearHistory()
        // Same as the switch in the Webhook tab; used by the smoke test.
        case "dev.kunalvirwal.notch-webhook.server-off": state.setServerEnabled(false)
        case "dev.kunalvirwal.notch-webhook.server-on": state.setServerEnabled(true)
        default: break
        }
    }

    func receiveSnapshot() {
        guard state.isAvailable, !receivedInitialSnapshot else { return }
        receivedInitialSnapshot = true
        // No media data is needed; keep activities and the tab registered.
        send("presentation.active")
    }

    func stop() {
        expiryTimer?.cancel()
        expiryTimer = nil
        server?.stop()
        server = nil
        state.shutdown()
        settings = nil
        free(jsonBuffer)
        jsonBuffer = nil
    }
}

// MARK: - C ABI

@_cdecl("bn_extension_create_v1")
@MainActor
public func createWebhookPlugin(_ context: UnsafeMutableRawPointer?, _ command: @escaping BNExtensionCommand) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged.passRetained(WebhookPlugin(context: context, command: command)).toOpaque()
}

@_cdecl("bn_extension_destroy_v1")
@MainActor
public func destroyWebhookPlugin(_ pointer: UnsafeMutableRawPointer) {
    guard Thread.isMainThread else { return }
    Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeRetainedValue().stop()
}

@_cdecl("bn_extension_update_v1")
@MainActor
public func updateWebhookPlugin(_ pointer: UnsafeMutableRawPointer, _ bytes: UnsafePointer<UInt8>, _ count: Int) {
    guard Thread.isMainThread, count >= 0 else { return }
    Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue().receiveSnapshot()
}

@_cdecl("bn_extension_event_v1")
@MainActor
public func eventWebhookPlugin(_ pointer: UnsafeMutableRawPointer, _ event: UnsafePointer<CChar>) {
    guard Thread.isMainThread else { return }
    Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue().event(String(cString: event))
}

@_cdecl("bn_extension_settings_v1")
@MainActor
public func settingsWebhookPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    let controller = Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue().settingsController
    return Unmanaged.passUnretained(controller).toOpaque()
}

@_cdecl("bn_extension_activities_v1")
@MainActor
public func activitiesWebhookPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue().snapshot()
}

@_cdecl("bn_extension_activity_view_v1")
@MainActor
public func activityViewWebhookPlugin(
    _ pointer: UnsafeMutableRawPointer, _ activityID: UnsafePointer<CChar>,
    _ region: Int32, _ displayID: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread,
          let controller = Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .activityController(id: String(cString: activityID), region: region) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}

@_cdecl("bn_extension_tabs_v1")
@MainActor
public func tabsWebhookPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue().tabSnapshot()
}

@_cdecl("bn_extension_tab_view_v1")
@MainActor
public func tabViewWebhookPlugin(
    _ pointer: UnsafeMutableRawPointer, _ tabID: UnsafePointer<CChar>, _ displayID: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread,
          let controller = Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .tabController(id: String(cString: tabID), compact: false) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}

@_cdecl("bn_extension_tab_view_v2")
@MainActor
public func tabViewWebhookPluginV2(
    _ pointer: UnsafeMutableRawPointer, _ tabID: UnsafePointer<CChar>, _ contextJSON: UnsafePointer<CChar>
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let layout = TabLayoutContext.decode(contextJSON),
          let controller = Unmanaged<WebhookPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .tabController(id: String(cString: tabID), compact: layout.presentation == .compact) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}
