// SPDX-License-Identifier: GPL-3.0-only
//
// Homelab: a Boring Notch extension that shows Prometheus metrics (directly,
// or through Grafana's datasource proxy) as stat, gauge and graph tiles in the
// notch and in the drop-down box.
//
// Lightweight by design: Prometheus does all the maths (PromQL, rate(),
// downsampling through `step`); this only asks for what is on screen, only
// while it is on screen, and stops querying the moment the server goes away,
// checking back on a fixed interval instead.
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

// MARK: - Live data for one tile

@MainActor
final class TileFeed: ObservableObject {
    @Published private(set) var value: Double?
    @Published private(set) var series: [Series] = []
    @Published private(set) var seriesCount = 0
    @Published private(set) var error: String?
    @Published private(set) var updated: Date?
    @Published fileprivate(set) var loading = false
    fileprivate var key = ""

    fileprivate func apply(_ result: PromResult, tile: Tile, key: String) {
        self.key = key
        error = nil
        updated = Date()
        switch result {
        case .instant(let rows):
            value = rows.first?.value
            seriesCount = rows.count
            series = []
        case .range(let rows):
            var seen: [String: Int] = [:]
            series = rows.enumerated().map { index, row in
                let name = PromParser.name(row.labels, template: tile.legend)
                seen[name, default: 0] += 1
                return Series(id: "\(index)-\(name)", name: name, points: row.points)
            }
            seriesCount = rows.count
            value = series.first?.latest
        }
    }

    fileprivate func trim(before cutoff: Date) {
        series = series.map { Series(id: $0.id, name: $0.name, points: $0.points.filter { $0.time >= cutoff }) }
    }

    fileprivate func fail(_ message: String, key: String) {
        self.key = key
        error = message
        updated = Date()
    }

    fileprivate func reset() {
        value = nil
        series = []
        seriesCount = 0
        error = nil
        updated = nil
        key = ""
    }
}

// MARK: - Connection state

enum LinkStatus: Equatable {
    /// Turned off with the power button: no network at all.
    case off
    /// No URL (or no Grafana datasource) yet.
    case unconfigured
    case checking
    case online
    /// Not reachable (VPN down, host down). Only the reachability check runs.
    case offline(String)
    /// Reachable, but every query would fail (bad token, wrong datasource).
    case failing(String)

    var label: String {
        switch self {
        case .off: "Off"
        case .unconfigured: "Not set up"
        case .checking: "Checking…"
        case .online: "Live"
        case .offline: "Offline"
        case .failing: "Error"
        }
    }

    var detail: String? {
        switch self {
        case .offline(let message), .failing(let message): message
        default: nil
        }
    }
}

private struct FetchSpec: Hashable {
    let query: String
    let range: Double?
    let step: Double

    var key: String { range.map { "r|\($0)|\(step)|\(query)" } ?? "i|\(query)" }

    /// Smallest step: Prometheus's default scrape interval. Finer adds points, not detail.
    static let minimumStep: Double = 15

    init(_ tile: Tile, history: TimeRange) {
        query = PromQLText.straighten(tile.query).trimmingCharacters(in: .whitespacesAndNewlines)
        if tile.wantsRange {
            // Never more than History; Prometheus downsamples to about as many points as
            // the tile can show, so a series holds at most 180 points.
            let seconds = tile.range.capped(to: history).seconds
            let points = tile.kind == .series ? (60 * tile.w).clamped(to: 60...180) : 40
            step = max(Self.minimumStep, (seconds / Double(points)).rounded(.up))
            range = seconds
        } else {
            step = 0
            range = nil
        }
    }
}

// MARK: - Store

@MainActor
final class HomelabStore: ObservableObject {
    @Published private(set) var settings: ConnectionSettings
    @Published private(set) var dashboard: Dashboard
    @Published private(set) var status: LinkStatus = .checking
    @Published private(set) var lastCheck: Date?
    @Published private(set) var nextCheck: Date?
    @Published private(set) var lastSuccess: Date?
    @Published private(set) var serverVersion: String?
    @Published private(set) var isAvailable = true
    @Published var editing = false {
        didSet { if !editing { selection = nil } }
    }
    @Published var selection: UUID?
    @Published var boxPage: BoardID = .box
    @Published var tileStyle = HomelabDefaults.loadStyle() {
        willSet { Palette.console = newValue == .minimal }
        didSet { if tileStyle != oldValue { HomelabDefaults.saveStyle(tileStyle) } }
    }

    /// Requests sent since load, for the settings panel and the smoke test.
    @Published private(set) var requestCount = 0
    private(set) var probeCount = 0
    /// Times a failure while online was double-checked before showing Offline.
    private(set) var confirmCount = 0
    private var confirming = false

    private var feeds: [UUID: TileFeed] = [:]
    private var mounts: [BoardID: Int] = [:]
    private var paused = false
    private var generation = 0
    private var token = ""
    private var password = ""
    private var probeTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var pendingRefresh: [UUID: Task<Void, Never>] = [:]
    private var pathMonitor: NWPathMonitor?
    private var pathDebounce: Task<Void, Never>?
    private var sawFirstPath = false

    init() {
        settings = HomelabDefaults.load()
        dashboard = HomelabDefaults.loadDashboard()
        Palette.console = tileStyle == .minimal
        loadSecrets()
        status = Self.initialStatus(settings)
        startPathMonitor()
        restartProbe()
    }

    private static func initialStatus(_ settings: ConnectionSettings) -> LinkStatus {
        if !settings.enabled { return .off }
        return settings.isConfigured ? .checking : .unconfigured
    }

    private func loadSecrets() {
        token = settings.auth == .bearer ? Secrets.get("token") : ""
        password = settings.auth == .basic ? Secrets.get("password") : ""
    }

    private var running: Bool { isAvailable && settings.enabled && settings.isConfigured && !paused }
    private var visibleBoards: Set<BoardID> { Set(mounts.filter { $0.value > 0 }.keys) }

    func feed(for id: UUID) -> TileFeed {
        if let feed = feeds[id] { return feed }
        let feed = TileFeed()
        feeds[id] = feed
        return feed
    }

    // MARK: Settings

    func apply(_ new: ConnectionSettings, token newToken: String?, password newPassword: String?) {
        var new = new
        new.url = new.url.trimmingCharacters(in: .whitespacesAndNewlines)
        new.datasourceUID = new.datasourceUID.trimmingCharacters(in: .whitespacesAndNewlines)
        let connectionChanged = new.url != settings.url || new.source != settings.source
            || new.datasourceUID != settings.datasourceUID || new.auth != settings.auth
            || new.username != settings.username || new.allowSelfSigned != settings.allowSelfSigned
            || newToken != nil || newPassword != nil
        if let newToken { Secrets.set(newToken, for: "token") }
        if let newPassword { Secrets.set(newPassword, for: "password") }
        let intervalsChanged = new.checkInterval != settings.checkInterval || new.refreshInterval != settings.refreshInterval
        let historyChanged = new.history != settings.history
        let enabledChanged = new.enabled != settings.enabled
        settings = new
        HomelabDefaults.save(new)
        loadSecrets()
        if historyChanged {
            // Drop what's now outside History at once, then fetch at the new length.
            let cutoff = Date().addingTimeInterval(-new.history.seconds)
            feeds.values.forEach { $0.trim(before: cutoff) }
            if !(connectionChanged || enabledChanged), status == .online { restartRefresh() }
        }
        guard connectionChanged || enabledChanged || intervalsChanged else { return }
        if connectionChanged || enabledChanged {
            generation += 1
            serverVersion = nil
            if connectionChanged { feeds.values.forEach { $0.reset() } }
            status = Self.initialStatus(new)
            restartProbe()
            restartRefresh()
        } else {
            restartProbe(immediately: false)
            if status == .online { restartRefresh(immediately: false) }
        }
    }

    func setEnabled(_ enabled: Bool) {
        var new = settings
        new.enabled = enabled
        apply(new, token: nil, password: nil)
    }

    /// The Retry button: check now instead of waiting out the interval.
    func checkNow() {
        guard running else { return }
        restartProbe(immediately: true)
    }

    // MARK: Lifecycle

    func setPaused(_ value: Bool) {
        guard paused != value else { return }
        paused = value
        if value {
            probeTask?.cancel()
            refreshTask?.cancel()
            probeTask = nil
            refreshTask = nil
            nextCheck = nil
        } else {
            restartProbe()
        }
    }

    func mount(_ board: BoardID) {
        let wasVisible = visibleBoards.contains(board)
        mounts[board, default: 0] += 1
        if !wasVisible { restartRefresh() }
    }

    func unmount(_ board: BoardID) {
        mounts[board] = max(0, (mounts[board] ?? 1) - 1)
        if visibleBoards.isEmpty {
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    func shutdown() {
        isAvailable = false
        generation += 1
        probeTask?.cancel()
        refreshTask?.cancel()
        pendingRefresh.values.forEach { $0.cancel() }
        pendingRefresh = [:]
        pathDebounce?.cancel()
        pathMonitor?.cancel()
        pathMonitor = nil
        probeTask = nil
        refreshTask = nil
    }

    // MARK: Reachability

    /// The reachability check: one tiny query every `checkInterval` seconds.
    /// Skipped while successful metric queries already prove the link.
    private func restartProbe(immediately: Bool = true) {
        probeTask?.cancel()
        probeTask = nil
        nextCheck = nil
        guard running else { return }
        probeTask = Task { [weak self] in
            var first = immediately
            while !Task.isCancelled {
                guard let interval = self.map({ Double($0.settings.checkInterval) }) else { return }
                if !first {
                    self?.nextCheck = Date().addingTimeInterval(interval)
                    do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                }
                let forced = first
                first = false
                guard let self, !Task.isCancelled else { return }
                if !forced, self.status == .online, let success = self.lastSuccess,
                   Date().timeIntervalSince(success) < interval - 0.5 { continue }
                await self.probe()
            }
        }
    }

    private func probe() async {
        guard running else { return }
        let generation = self.generation
        if case .online = status {} else { status = .checking }
        lastCheck = Date()
        probeCount += 1
        do {
            let response = try await send(path: "api/v1/query", query: [("query", "1")])
            guard generation == self.generation else { return }
            _ = try PromParser.parse(response.body, status: response.status)
            markOnline()
        } catch let error as PromError {
            // A check cut short by our own cancel says nothing about the link.
            guard generation == self.generation, !Task.isCancelled else { return }
            if error.isUnreachable { linkFailed(error.message, fromProbe: true) } else { markFailing(error.message) }
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            linkFailed(error.localizedDescription, fromProbe: true)
        }
    }

    private func markOnline() {
        lastSuccess = Date()
        confirming = false
        if status != .online { status = .online; restartRefresh() } else if refreshTask == nil { restartRefresh() }
    }

    /// One failed request while online may be a blip: check once more 2 s later,
    /// and show Offline only if that fails too. Tiles keep their data meanwhile.
    private func linkFailed(_ message: String, fromProbe: Bool = false) {
        if confirming {
            // Only the confirming check decides; other requests failing in the same burst don't.
            if fromProbe { markOffline(message) }
            return
        }
        guard status == .online else { return markOffline(message) }
        confirming = true
        confirmCount += 1
        refreshTask?.cancel()
        refreshTask = nil
        probeTask?.cancel()
        nextCheck = nil
        probeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.probe()
            guard !Task.isCancelled else { return }
            self.confirming = false
            self.restartProbe(immediately: false)
        }
    }

    private func markOffline(_ message: String) {
        confirming = false
        refreshTask?.cancel()
        refreshTask = nil
        if case .offline = status {} else { status = .offline(message) }
        if probeTask == nil { restartProbe(immediately: false) }
    }

    private func markFailing(_ message: String) {
        refreshTask?.cancel()
        refreshTask = nil
        status = .failing(message)
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.networkChanged() }
        }
        monitor.start(queue: DispatchQueue(label: "dev.kunalvirwal.notch-homelab.path", qos: .utility))
        pathMonitor = monitor
    }

    /// A VPN coming up or going down changes the network path: check once,
    /// soon, rather than waiting for the next interval.
    private func networkChanged() {
        guard sawFirstPath else { sawFirstPath = true; return }
        pathDebounce?.cancel()
        pathDebounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.running else { return }
            self.restartProbe(immediately: true)
        }
    }

    // MARK: Queries

    private func restartRefresh(immediately: Bool = true) {
        refreshTask?.cancel()
        refreshTask = nil
        guard running, status == .online, !visibleBoards.isEmpty else { return }
        refreshTask = Task { [weak self] in
            var first = immediately
            while !Task.isCancelled {
                if !first {
                    guard let interval = self.map({ Double($0.settings.refreshInterval) }) else { return }
                    do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                }
                first = false
                guard let self, !Task.isCancelled else { return }
                await self.refreshVisible()
            }
        }
    }

    /// Queries every tile on a visible board. Tiles asking the same question
    /// share one request; at most four requests run at once.
    private func refreshVisible() async {
        var tiles: [Tile] = []
        for board in visibleBoards.sorted(by: { $0.rawValue < $1.rawValue }) { tiles += dashboard[board].tiles }
        await fetch(tiles)
    }

    func refresh(_ id: UUID) {
        guard let tile = tile(id) else { return }
        Task { await fetch([tile]) }
    }

    func refreshNow() {
        guard running else { return }
        if status == .online { restartRefresh() } else { restartProbe() }
    }

    private func fetch(_ tiles: [Tile]) async {
        var groups: [FetchSpec: [Tile]] = [:]
        var order: [FetchSpec] = []
        for tile in tiles where !tile.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let spec = FetchSpec(tile, history: settings.history)
            if groups[spec] == nil { order.append(spec) }
            groups[spec, default: []].append(tile)
        }
        guard let canary = order.first else { return }
        // One request first: if the VPN just went down, that's all it costs.
        await fetch(canary, for: groups[canary] ?? [])
        guard running, status == .online else { return }
        await withTaskGroup(of: Void.self) { group in
            var index = 1
            func next() -> Bool {
                guard index < order.count else { return false }
                let spec = order[index]
                let members = groups[spec] ?? []
                index += 1
                group.addTask { await self.fetch(spec, for: members) }
                return true
            }
            for _ in 0..<4 { if !next() { break } }
            while await group.next() != nil { _ = next() }
        }
    }

    private func fetch(_ spec: FetchSpec, for tiles: [Tile]) async {
        guard running, status == .online else { return }
        let generation = self.generation
        let feeds = tiles.map { feed(for: $0.id) }
        feeds.forEach { $0.loading = true }
        defer { feeds.forEach { $0.loading = false } }
        do {
            let response: HTTPResponse
            if let range = spec.range {
                let end = Date().timeIntervalSince1970.rounded(.down)
                let start = end - range
                response = try await send(path: "api/v1/query_range", query: [
                    ("query", spec.query), ("start", String(Int(start))), ("end", String(Int(end))),
                    ("step", String(Int(spec.step))),
                ])
            } else {
                response = try await send(path: "api/v1/query", query: [("query", spec.query)])
            }
            guard generation == self.generation else { return }
            let result = try PromParser.parse(response.body, status: response.status)
            lastSuccess = Date()
            for (tile, feed) in zip(tiles, feeds) {
                // The tile may have changed while the request was out.
                guard let current = self.tile(tile.id), FetchSpec(current, history: settings.history) == spec else { continue }
                feed.apply(result, tile: current, key: spec.key)
            }
        } catch let error as PromError {
            guard generation == self.generation, !Task.isCancelled else { return }
            if error.isUnreachable {
                linkFailed(error.message)
            } else {
                feeds.forEach { $0.fail(error.message, key: spec.key) }
                if case .http(let code, let text) = error, code == 401 || code == 403 { markFailing("HTTP \(code): \(text)") }
            }
        } catch {
            feeds.forEach { $0.fail(error.localizedDescription, key: spec.key) }
        }
    }

    // MARK: HTTP

    private func send(path: String, query: [(String, String)], settings: ConnectionSettings? = nil,
                      token: String? = nil, password: String? = nil) async throws -> HTTPResponse {
        let settings = settings ?? self.settings
        guard let base = HomelabDefaults.validatedURL(settings.url) else { throw PromError.unreachable("Set a URL first") }
        var prefix = "/"
        if settings.source == .grafana {
            let uid = settings.datasourceUID
            guard !uid.isEmpty, uid.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
                throw PromError.query("Set the Grafana datasource UID")
            }
            prefix = "/api/datasources/proxy/uid/\(uid)/"
        }
        var spec = HTTPRequestSpec(base: base, path: prefix + path, query: query)
        spec.headers = authHeaders(settings, token: token ?? self.token, password: password ?? self.password)
        spec.connectTimeout = Double(settings.timeout)
        spec.totalTimeout = Double(settings.timeout) + 15
        spec.allowSelfSigned = settings.allowSelfSigned
        requestCount += 1
        return try await MiniHTTP.get(spec)
    }

    private func authHeaders(_ settings: ConnectionSettings, token: String, password: String) -> [String: String] {
        switch settings.auth {
        case .none: return [:]
        case .bearer: return token.isEmpty ? [:] : ["Authorization": "Bearer \(token)"]
        case .basic: return ["Authorization": "Basic " + Data("\(settings.username):\(password)".utf8).base64EncodedString()]
        }
    }

    /// Tries unsaved settings from the settings panel.
    func test(_ draft: ConnectionSettings, token: String, password: String) async -> (ok: Bool, message: String) {
        guard HomelabDefaults.validatedURL(draft.url) != nil else { return (false, "Enter an http:// or https:// URL") }
        if draft.source == .grafana, draft.datasourceUID.isEmpty { return (false, "Choose a Prometheus datasource") }
        let started = Date()
        do {
            let response = try await send(path: "api/v1/query", query: [("query", "1")], settings: draft,
                                          token: token, password: password)
            _ = try PromParser.parse(response.body, status: response.status)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            var version = ""
            if let info = try? await send(path: "api/v1/status/buildinfo", query: [], settings: draft, token: token, password: password),
               info.status == 200,
               let object = try? JSONSerialization.jsonObject(with: info.body) as? [String: Any],
               let data = object["data"] as? [String: Any], let v = data["version"] as? String {
                version = " · Prometheus \(v)"
                if draft == settings { serverVersion = v }
            }
            return (true, "Connected\(version) · \(ms) ms")
        } catch let error as PromError {
            return (false, error.message)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Lists Grafana's Prometheus datasources (needs a token that can read them).
    func grafanaDatasources(_ draft: ConnectionSettings, token: String, password: String) async throws -> [(uid: String, name: String)] {
        guard let base = HomelabDefaults.validatedURL(draft.url) else { throw PromError.unreachable("Enter Grafana's URL first") }
        var spec = HTTPRequestSpec(base: base, path: "/api/datasources")
        spec.headers = authHeaders(draft, token: token, password: password)
        spec.connectTimeout = Double(draft.timeout)
        spec.allowSelfSigned = draft.allowSelfSigned
        requestCount += 1
        let response = try await MiniHTTP.get(spec)
        guard response.status == 200, let list = try? JSONSerialization.jsonObject(with: response.body) as? [[String: Any]] else {
            let text = String(data: response.body.prefix(160), encoding: .utf8) ?? ""
            throw PromError.http(response.status, text)
        }
        return list.compactMap { item in
            guard (item["type"] as? String)?.contains("prometheus") == true, let uid = item["uid"] as? String else { return nil }
            return (uid, item["name"] as? String ?? uid)
        }
    }

    // MARK: Dashboard editing

    func tile(_ id: UUID) -> Tile? {
        guard let (board, index) = dashboard.locate(id) else { return nil }
        return dashboard[board].tiles[index]
    }

    func board(of id: UUID) -> BoardID? { dashboard.locate(id)?.board }

    func binding(_ id: UUID) -> Binding<Tile>? {
        guard let tile = tile(id) else { return nil }
        return Binding(get: { [weak self] in self?.tile(id) ?? tile }, set: { [weak self] in self?.update($0) })
    }

    func update(_ tile: Tile) {
        guard let (board, index) = dashboard.locate(tile.id) else { return }
        let old = dashboard[board].tiles[index]
        var tile = tile
        tile.query = PromQLText.straighten(tile.query)
        tile.legend = PromQLText.straighten(tile.legend)
        if tile.frame != old.frame, !dashboard[board].fits(tile.frame, ignoring: tile.id) {
            tile.x = old.x; tile.y = old.y; tile.w = old.w; tile.h = old.h
        }
        guard tile != old else { return }
        dashboard[board].tiles[index] = tile
        save()
        if FetchSpec(tile, history: settings.history) != FetchSpec(old, history: settings.history) || tile.legend != old.legend {
            // Wait for typing to pause before asking Prometheus.
            pendingRefresh[tile.id]?.cancel()
            pendingRefresh[tile.id] = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
                self?.pendingRefresh[tile.id] = nil
                self?.refresh(tile.id)
            }
        }
    }

    /// Adds a tile in the first free slot. Nil when the board is full.
    @discardableResult
    func add(_ kind: TileKind, to board: BoardID, template: QueryTemplate? = nil) -> UUID? {
        var tile = template?.tile ?? Tile(kind: kind, title: "New \(kind.title.lowercased())", query: "")
        tile.id = UUID()
        if template != nil, kind != tile.kind {
            tile.kind = kind
            (tile.w, tile.h) = kind.defaultSize
        }
        if template == nil { (tile.w, tile.h) = kind.defaultSize }
        if board == .box, tile.kind == .series { tile.w = 3; tile.h = 2 }
        guard dashboard[board].tiles.count < Board.maxTiles else { return nil }
        if dashboard[board].firstSlot(w: tile.w, h: tile.h) == nil { tile.w = 1; tile.h = 1 }
        guard let slot = dashboard[board].firstSlot(w: tile.w, h: tile.h) else { return nil }
        tile.x = slot.x
        tile.y = slot.y
        dashboard[board].tiles.append(tile)
        save()
        refresh(tile.id)
        return tile.id
    }

    func apply(template: QueryTemplate, to id: UUID) {
        guard var tile = tile(id) else { return }
        let keep = (tile.id, tile.x, tile.y, tile.w, tile.h, tile.kind)
        tile = template.tile
        (tile.id, tile.x, tile.y, tile.w, tile.h, tile.kind) = keep
        update(tile)
    }

    func delete(_ id: UUID) {
        guard let (board, index) = dashboard.locate(id) else { return }
        dashboard[board].tiles.remove(at: index)
        feeds[id] = nil
        if selection == id { selection = nil }
        save()
    }

    @discardableResult
    func duplicate(_ id: UUID) -> UUID? {
        guard let (board, index) = dashboard.locate(id) else { return nil }
        var copy = dashboard[board].tiles[index]
        copy.id = UUID()
        guard let slot = dashboard[board].firstSlot(w: copy.w, h: copy.h)
                ?? dashboard[board].firstSlot(w: 1, h: 1).map({ ($0.x, $0.y) }) else { return nil }
        if !dashboard[board].fits(GridRect(x: slot.0, y: slot.1, w: copy.w, h: copy.h)) { copy.w = 1; copy.h = 1 }
        copy.x = slot.0
        copy.y = slot.1
        dashboard[board].tiles.append(copy)
        save()
        refresh(copy.id)
        return copy.id
    }

    /// Copies a tile to the other board. Returns false when there's no room.
    @discardableResult
    func copy(_ id: UUID, to target: BoardID) -> Bool {
        guard var tile = tile(id) else { return false }
        tile.id = UUID()
        if let rows = dashboard[target].rows { tile.h = min(tile.h, rows) }
        tile.w = min(tile.w, dashboard[target].columns)
        let slot = dashboard[target].firstSlot(w: tile.w, h: tile.h)
            ?? dashboard[target].firstSlot(w: 1, h: 1).map { s -> (x: Int, y: Int) in tile.w = 1; tile.h = 1; return s }
        guard let slot, dashboard[target].tiles.count < Board.maxTiles else { return false }
        tile.x = slot.x
        tile.y = slot.y
        dashboard[target].tiles.append(tile)
        save()
        return true
    }

    @discardableResult
    func setFrame(_ id: UUID, _ rect: GridRect) -> Bool {
        guard let (board, index) = dashboard.locate(id), dashboard[board].fits(rect, ignoring: id) else { return false }
        var tile = dashboard[board].tiles[index]
        let resized = tile.w != rect.w
        (tile.x, tile.y, tile.w, tile.h) = (rect.x, rect.y, rect.w, rect.h)
        dashboard[board].tiles[index] = tile
        save()
        if resized, tile.kind == .series { refresh(id) }
        return true
    }

    func pack(_ board: BoardID) {
        dashboard[board].pack()
        save()
    }

    func setNotchGrid(columns: Int, rows: Int) {
        dashboard.notch.columns = columns.clamped(to: Dashboard.notchColumnRange)
        dashboard.notch.rows = rows.clamped(to: Dashboard.notchRowRange)
        dashboard.notch.repair()
        save()
    }

    func replace(with new: Dashboard) {
        dashboard = new
        feeds = [:]
        selection = nil
        save()
        if status == .online { restartRefresh() }
    }

    private func save() { HomelabDefaults.saveDashboard(dashboard) }
}

// MARK: - Plugin

struct TabLayoutContext: Decodable {
    enum Presentation: String, Decodable { case regular, compact, expanded }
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

@MainActor
final class HomelabPlugin {
    let store = HomelabStore()
    private let context: UnsafeMutableRawPointer?
    private let command: BNExtensionCommand
    private var jsonBuffer: UnsafeMutablePointer<CChar>?
    private var settings: NSHostingController<HomelabSettings>?
    private var receivedInitialSnapshot = false
    private var locked = false
    private var asleep = false
    private var inactive = false

    init(context: UnsafeMutableRawPointer?, command: @escaping BNExtensionCommand) {
        self.context = context
        self.command = command
    }

    private func send(_ name: String, _ value: Double = 0) {
        name.withCString { command(context, $0, value) }
    }

    func expand(page: BoardID? = nil, select: UUID? = nil, edit: Bool = false) {
        if let page { store.boxPage = page }
        if edit { store.editing = true }
        if let select { store.selection = select }
        send("tab.expand:homelab", 1)
    }

    func tabSnapshot() -> UnsafePointer<CChar>? {
        encode(["tabs": [["id": "homelab", "title": "Homelab", "symbol": "server.rack",
                          "presentations": ["regular", "compact", "expanded"],
                          "shortcuts": [["id": "expand", "key": "e", "modifiers": ["command"], "title": "Open the box"],
                                        ["id": "refresh", "key": "r", "modifiers": ["command"], "title": "Refresh now"]]]]])
    }

    private func encode(_ value: [String: Any]) -> UnsafePointer<CChar>? {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
              let json = String(data: data, encoding: .utf8) else { return nil }
        free(jsonBuffer)
        jsonBuffer = strdup(json)
        return jsonBuffer.map { UnsafePointer($0) }
    }

    func tabController(id: String, context: TabLayoutContext) -> NSViewController? {
        guard store.isAvailable, id == "homelab" else { return nil }
        let size = CGSize(width: context.contentSize.width, height: context.contentSize.height)
        let controller: NSViewController
        switch context.presentation {
        case .expanded:
            controller = NSHostingController(rootView: BoxView(store: store, close: { [weak self] in
                self?.send("tab.expand:homelab", 0)
            }).environment(\.colorScheme, .dark))
        case .regular, .compact:
            controller = NSHostingController(rootView: NotchView(store: store, compact: context.presentation == .compact,
                                                                 expand: { [weak self] page, tile, edit in
                self?.expand(page: page, select: tile, edit: edit)
            }).environment(\.colorScheme, .dark))
        }
        controller.preferredContentSize = size
        return controller
    }

    var settingsController: NSViewController {
        if let settings { return settings }
        let controller = NSHostingController(rootView: HomelabSettings(store: store))
        controller.preferredContentSize = NSSize(width: 480, height: 980)
        settings = controller
        return controller
    }

    func event(_ name: String) {
        let test = "dev.kunalvirwal.notch-homelab.test."
        switch name {
        case "sleep": asleep = true
        case "wake": asleep = false
        case "lock": locked = true
        case "unlock": locked = false
        case "session-inactive": inactive = true
        case "session-active": inactive = false
        case "tab.shortcut:homelab:expand": expand()
        case "tab.shortcut:homelab:refresh": store.refreshNow()
        case test + "off": store.setEnabled(false)
        case test + "on": store.setEnabled(true)
        case test + "check": store.checkNow()
        case _ where name.hasPrefix(test + "style:"):
            store.tileStyle = TileStyle(rawValue: String(name.dropFirst((test + "style:").count))) ?? .cards
        case _ where name.hasPrefix(test + "hover:"):
            PinnedHover.shared.fraction = Double(name.dropFirst((test + "hover:").count))
        case test + "report":
            // For the smoke test: which tile a click selected.
            let tile = store.selection.flatMap { store.tile($0) }
            UserDefaults.standard.set(tile.map { "\($0.title)@\($0.x),\($0.y)" } ?? "", forKey: test + "selected")
            UserDefaults.standard.set(store.status.label, forKey: test + "status")
        case _ where name.hasPrefix(test + "delete:"):
            let title = String(name.dropFirst((test + "delete:").count))
            if let tile = store.dashboard.notch.tiles.first(where: { $0.title == title }) { store.delete(tile.id) }
        case _ where name.hasPrefix(test + "history:"):
            guard let range = TimeRange(rawValue: String(name.dropFirst((test + "history:").count))) else { return }
            var settings = store.settings
            settings.history = range
            store.apply(settings, token: nil, password: nil)
        case test + "edit": store.editing = true
        case test + "done": store.editing = false
        case test + "page-box": store.boxPage = .box
        case test + "page-notch": store.boxPage = .notch
        case test + "select":
            store.selection = store.dashboard[store.boxPage].tiles.first { $0.kind == .gauge }?.id
                ?? store.dashboard[store.boxPage].tiles.first?.id
        default: return
        }
        store.setPaused(asleep || locked || inactive)
    }

    func receiveSnapshot() {
        guard store.isAvailable, !receivedInitialSnapshot else { return }
        receivedInitialSnapshot = true
        // No use for media snapshots: opt out of them entirely.
        send("presentation.artwork", 0)
        send("presentation.active", 0)
    }

    func stop() {
        store.shutdown()
        settings = nil
        free(jsonBuffer)
        jsonBuffer = nil
    }
}

// MARK: - C ABI

@_cdecl("bn_extension_create_v1")
@MainActor
public func createHomelabPlugin(_ context: UnsafeMutableRawPointer?, _ command: @escaping BNExtensionCommand) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged.passRetained(HomelabPlugin(context: context, command: command)).toOpaque()
}

@_cdecl("bn_extension_destroy_v1")
@MainActor
public func destroyHomelabPlugin(_ pointer: UnsafeMutableRawPointer) {
    guard Thread.isMainThread else { return }
    Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeRetainedValue().stop()
}

@_cdecl("bn_extension_update_v1")
@MainActor
public func updateHomelabPlugin(_ pointer: UnsafeMutableRawPointer, _ bytes: UnsafePointer<UInt8>, _ count: Int) {
    guard Thread.isMainThread, count >= 0 else { return }
    Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue().receiveSnapshot()
}

@_cdecl("bn_extension_event_v1")
@MainActor
public func eventHomelabPlugin(_ pointer: UnsafeMutableRawPointer, _ event: UnsafePointer<CChar>) {
    guard Thread.isMainThread else { return }
    Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue().event(String(cString: event))
}

@_cdecl("bn_extension_settings_v1")
@MainActor
public func settingsHomelabPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    let controller = Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue().settingsController
    return Unmanaged.passUnretained(controller).toOpaque()
}

@_cdecl("bn_extension_tabs_v1")
@MainActor
public func tabsHomelabPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue().tabSnapshot()
}

@_cdecl("bn_extension_tab_view_v1")
@MainActor
public func tabViewHomelabPlugin(
    _ pointer: UnsafeMutableRawPointer, _ tabID: UnsafePointer<CChar>, _ displayID: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread,
          let controller = Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .tabController(id: String(cString: tabID), context: TabLayoutContext(
                presentation: .regular, contentSize: .init(width: 578, height: 150))) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}

@_cdecl("bn_extension_tab_view_v2")
@MainActor
public func tabViewHomelabPluginV2(
    _ pointer: UnsafeMutableRawPointer, _ tabID: UnsafePointer<CChar>, _ contextJSON: UnsafePointer<CChar>
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let layout = TabLayoutContext.decode(contextJSON),
          let controller = Unmanaged<HomelabPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .tabController(id: String(cString: tabID), context: layout) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}
