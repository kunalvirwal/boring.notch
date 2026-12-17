// SPDX-License-Identifier: GPL-3.0-only
//
// The Homelab dashboard model: tiles, boards, units, PromQL result parsing
// and the saved settings. No networking or views here.

import Foundation
import SwiftUI

// MARK: - Dashboard

enum TileKind: String, Codable, CaseIterable, Identifiable {
    case stat, gauge, series
    var id: String { rawValue }
    var title: String {
        switch self {
        case .stat: "Stat"
        case .gauge: "Gauge"
        case .series: "Graph"
        }
    }
    var symbol: String {
        switch self {
        case .stat: "number"
        case .gauge: "gauge.with.dots.needle.67percent"
        case .series: "chart.xyaxis.line"
        }
    }
    /// Size a new tile starts at, in grid cells.
    var defaultSize: (w: Int, h: Int) {
        switch self {
        case .stat, .gauge: (1, 1)
        case .series: (2, 1)
        }
    }
}

enum MetricUnit: String, Codable, CaseIterable, Identifiable {
    case none, short, percent, percentUnit, bytes, bytesPerSecond, bitsPerSecond, seconds, milliseconds, celsius, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: "None"
        case .short: "Short (1.2k, 3.4M)"
        case .percent: "Percent (0–100)"
        case .percentUnit: "Percent (0–1)"
        case .bytes: "Bytes"
        case .bytesPerSecond: "Bytes/sec"
        case .bitsPerSecond: "Bits/sec"
        case .seconds: "Duration (s)"
        case .milliseconds: "Duration (ms)"
        case .celsius: "Temperature (°C)"
        case .custom: "Custom suffix"
        }
    }
}

enum TimeRange: String, Codable, CaseIterable, Identifiable {
    case m5 = "5m", m10 = "10m", m15 = "15m", m30 = "30m", h1 = "1h", h3 = "3h", h6 = "6h", h12 = "12h", h24 = "24h", d2 = "2d", d7 = "7d"
    var id: String { rawValue }

    /// Unknown values from older or hand-edited dashboards become 30 minutes.
    init(from decoder: Decoder) throws {
        self = TimeRange(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .m30
    }

    /// Ranges that fit inside the History setting.
    static func upTo(_ limit: TimeRange) -> [TimeRange] { allCases.filter { $0.seconds <= limit.seconds } }

    /// This range, cut down to the History setting.
    func capped(to limit: TimeRange) -> TimeRange { seconds <= limit.seconds ? self : limit }

    var title: String {
        switch self {
        case .m5: "5 minutes"
        case .m10: "10 minutes"
        case .m15: "15 minutes"
        case .m30: "30 minutes"
        case .h1: "1 hour"
        case .h3: "3 hours"
        case .h6: "6 hours"
        case .h12: "12 hours"
        case .h24: "24 hours"
        case .d2: "2 days"
        case .d7: "7 days"
        }
    }

    var seconds: Double {
        switch self {
        case .m5: 300
        case .m10: 600
        case .m15: 900
        case .m30: 1_800
        case .h1: 3_600
        case .h3: 10_800
        case .h6: 21_600
        case .h12: 43_200
        case .h24: 86_400
        case .d2: 172_800
        case .d7: 604_800
        }
    }
}

/// Which look is active. Cards is the original glossy look; Minimal is the flat
/// console look. Set by the store whenever the style changes.
enum Palette {
    nonisolated(unsafe) static var console = false
}

/// How tiles are drawn. Minimal drops the card: only the data carries colour.
enum TileStyle: String, CaseIterable, Identifiable {
    case cards, minimal
    var id: String { rawValue }
}

enum Accent: String, Codable, CaseIterable, Identifiable {
    case blue, cyan, teal, green, lime, yellow, orange, red, pink, purple, indigo, white
    var id: String { rawValue }
    var color: Color { Palette.console ? consoleColor : classicColor }

    /// The original palette, used by Cards.
    private var classicColor: Color {
        switch self {
        case .blue: Color(red: 0.30, green: 0.56, blue: 1.00)
        case .cyan: Color(red: 0.25, green: 0.80, blue: 0.95)
        case .teal: Color(red: 0.20, green: 0.78, blue: 0.70)
        case .green: Color(red: 0.30, green: 0.85, blue: 0.48)
        case .lime: Color(red: 0.68, green: 0.90, blue: 0.30)
        case .yellow: Color(red: 1.00, green: 0.82, blue: 0.25)
        case .orange: Color(red: 1.00, green: 0.58, blue: 0.22)
        case .red: Color(red: 1.00, green: 0.33, blue: 0.36)
        case .pink: Color(red: 1.00, green: 0.42, blue: 0.70)
        case .purple: Color(red: 0.70, green: 0.45, blue: 1.00)
        case .indigo: Color(red: 0.45, green: 0.45, blue: 1.00)
        case .white: Color(white: 0.92)
        }
    }

    private var consoleColor: Color {
        switch self {
        // A muted console palette (close to Grafana's): readable on black, never neon.
        case .blue: Color(red: 0.34, green: 0.58, blue: 0.95)
        case .cyan: Color(red: 0.34, green: 0.77, blue: 0.90)
        case .teal: Color(red: 0.25, green: 0.71, blue: 0.66)
        case .green: Color(red: 0.45, green: 0.75, blue: 0.41)
        case .lime: Color(red: 0.71, green: 0.83, blue: 0.42)
        case .yellow: Color(red: 0.92, green: 0.77, blue: 0.31)
        case .orange: Color(red: 1.00, green: 0.60, blue: 0.19)
        case .red: Color(red: 0.95, green: 0.29, blue: 0.36)
        case .pink: Color(red: 0.88, green: 0.42, blue: 0.66)
        case .purple: Color(red: 0.72, green: 0.47, blue: 0.85)
        case .indigo: Color(red: 0.56, green: 0.50, blue: 0.92)
        case .white: Color(white: 0.86)
        }
    }
    /// Series beyond the first take the next colours round the wheel.
    func series(_ index: Int) -> Color {
        let wheel: [Accent] = [.blue, .cyan, .green, .yellow, .orange, .pink, .purple, .teal, .lime, .red, .indigo]
        let start = wheel.firstIndex(of: self) ?? 0
        return wheel[(start + index) % wheel.count].color
    }
}

struct Tile: Codable, Identifiable, Equatable {
    var id = UUID()
    var kind: TileKind
    var title: String
    var query: String
    var legend = ""
    var unit: MetricUnit = .none
    var suffix = ""
    var decimals: Int?
    var accent: Accent = .blue
    var range: TimeRange = .m30
    var min: Double?
    var max: Double?
    var warn: Double?
    var critical: Double?
    var lowerIsWorse = false
    var sparkline = true
    var x = 0
    var y = 0
    var w = 1
    var h = 1

    init(kind: TileKind, title: String, query: String, unit: MetricUnit = .none, accent: Accent = .blue) {
        self.kind = kind
        self.title = title
        self.query = query
        self.unit = unit
        self.accent = accent
        (w, h) = kind.defaultSize
        if kind == .gauge, unit == .percent { min = 0; max = 100 }
    }

    // Missing keys fall back to defaults, so older saved dashboards keep loading.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decodeIfPresent(TileKind.self, forKey: .kind) ?? .stat
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        query = try c.decodeIfPresent(String.self, forKey: .query) ?? ""
        legend = try c.decodeIfPresent(String.self, forKey: .legend) ?? ""
        unit = try c.decodeIfPresent(MetricUnit.self, forKey: .unit) ?? .none
        suffix = try c.decodeIfPresent(String.self, forKey: .suffix) ?? ""
        decimals = try c.decodeIfPresent(Int.self, forKey: .decimals)
        accent = try c.decodeIfPresent(Accent.self, forKey: .accent) ?? .blue
        range = try c.decodeIfPresent(TimeRange.self, forKey: .range) ?? .m30
        min = try c.decodeIfPresent(Double.self, forKey: .min)
        max = try c.decodeIfPresent(Double.self, forKey: .max)
        warn = try c.decodeIfPresent(Double.self, forKey: .warn)
        critical = try c.decodeIfPresent(Double.self, forKey: .critical)
        lowerIsWorse = try c.decodeIfPresent(Bool.self, forKey: .lowerIsWorse) ?? false
        sparkline = try c.decodeIfPresent(Bool.self, forKey: .sparkline) ?? true
        x = Swift.max(0, try c.decodeIfPresent(Int.self, forKey: .x) ?? 0)
        y = Swift.max(0, try c.decodeIfPresent(Int.self, forKey: .y) ?? 0)
        w = Swift.max(1, try c.decodeIfPresent(Int.self, forKey: .w) ?? 1)
        h = Swift.max(1, try c.decodeIfPresent(Int.self, forKey: .h) ?? 1)
    }

    var frame: GridRect { GridRect(x: x, y: y, w: w, h: h) }

    /// Whether this tile asks Prometheus for a range (graph or sparkline).
    var wantsRange: Bool { kind == .series || (kind == .stat && sparkline) }

    /// Threshold state of a value: 0 normal, 1 warning, 2 critical.
    func level(of value: Double?) -> Int {
        guard let value else { return 0 }
        func past(_ limit: Double?) -> Bool {
            guard let limit else { return false }
            return lowerIsWorse ? value <= limit : value >= limit
        }
        if past(critical) { return 2 }
        if past(warn) { return 1 }
        return 0
    }

    func color(for value: Double?) -> Color {
        switch level(of: value) {
        case 2: Accent.red.color
        case 1: Accent.orange.color
        default: accent.color
        }
    }
}

struct GridRect: Equatable {
    var x, y, w, h: Int
    func intersects(_ other: GridRect) -> Bool {
        x < other.x + other.w && other.x < x + w && y < other.y + other.h && other.y < y + h
    }
}

enum BoardID: String, Codable, CaseIterable, Identifiable {
    case notch, box
    var id: String { rawValue }
    var title: String { self == .notch ? "Notch" : "Box" }
    var other: BoardID { self == .notch ? .box : .notch }
}

struct Board: Codable, Equatable {
    var columns: Int
    /// The notch has a fixed number of rows; the box grows and scrolls.
    var rows: Int?
    var tiles: [Tile]

    static let maxTiles = 64

    /// Whether `rect` lies inside the board and clear of every tile except `ignoring`.
    func fits(_ rect: GridRect, ignoring: UUID? = nil) -> Bool {
        guard rect.x >= 0, rect.y >= 0, rect.w >= 1, rect.h >= 1, rect.x + rect.w <= columns else { return false }
        if let rows, rect.y + rect.h > rows { return false }
        return !tiles.contains { $0.id != ignoring && $0.frame.intersects(rect) }
    }

    /// First free slot for a tile of this size, scanning rows top to bottom.
    func firstSlot(w: Int, h: Int, ignoring: UUID? = nil) -> (x: Int, y: Int)? {
        let w = Swift.min(w, columns)
        let limit = rows.map { $0 - h } ?? (usedRows + 1)
        guard limit >= 0 else { return nil }
        for y in 0...limit {
            for x in 0...(columns - w) where fits(GridRect(x: x, y: y, w: w, h: h), ignoring: ignoring) {
                return (x, y)
            }
        }
        return nil
    }

    var usedRows: Int { tiles.map { $0.y + $0.h }.max() ?? 0 }

    /// Moves tiles up and left into gaps, keeping their reading order.
    mutating func pack() {
        let order = tiles.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
        var packed = Board(columns: columns, rows: rows, tiles: [])
        for var tile in order {
            tile.w = Swift.min(tile.w, columns)
            if let rows { tile.h = Swift.min(tile.h, rows) }
            if let slot = packed.firstSlot(w: tile.w, h: tile.h) {
                tile.x = slot.x
                tile.y = slot.y
                packed.tiles.append(tile)
            }
        }
        tiles = packed.tiles
    }

    /// Fixes tiles that overlap or fall outside after a column/row change or an import.
    mutating func repair() {
        var valid = Board(columns: columns, rows: rows, tiles: [])
        var homeless: [Tile] = []
        for var tile in tiles.prefix(Board.maxTiles) {
            tile.w = Swift.min(Swift.max(tile.w, 1), columns)
            if let rows { tile.h = Swift.min(Swift.max(tile.h, 1), rows) }
            if valid.fits(tile.frame) { valid.tiles.append(tile) } else { homeless.append(tile) }
        }
        for var tile in homeless {
            if let slot = valid.firstSlot(w: tile.w, h: tile.h) {
                tile.x = slot.x
                tile.y = slot.y
                valid.tiles.append(tile)
            }
        }
        tiles = valid.tiles
    }
}

struct Dashboard: Codable, Equatable {
    var version = 1
    var notch: Board
    var box: Board

    static let notchColumnRange = 3...8
    static let notchRowRange = 1...3
    static let boxColumns = 6

    subscript(board: BoardID) -> Board {
        get { board == .notch ? notch : box }
        set { if board == .notch { notch = newValue } else { box = newValue } }
    }

    func locate(_ id: UUID) -> (board: BoardID, index: Int)? {
        for board in BoardID.allCases {
            if let index = self[board].tiles.firstIndex(where: { $0.id == id }) { return (board, index) }
        }
        return nil
    }

    mutating func repair() {
        notch.columns = notch.columns.clamped(to: Dashboard.notchColumnRange)
        notch.rows = (notch.rows ?? 2).clamped(to: Dashboard.notchRowRange)
        box.columns = Dashboard.boxColumns
        box.rows = nil
        notch.repair()
        box.repair()
    }

    static var sample: Dashboard {
        func place(_ tile: Tile, _ x: Int, _ y: Int, _ w: Int, _ h: Int) -> Tile {
            var tile = tile
            (tile.x, tile.y, tile.w, tile.h) = (x, y, w, h)
            return tile
        }
        let t = QueryTemplate.all
        func make(_ name: String) -> Tile { t.first { $0.name == name }!.tile }
        let notch = [
            place(make("CPU usage"), 0, 0, 1, 1),
            place(make("Memory used"), 1, 0, 1, 1),
            place(make("Network in"), 2, 0, 3, 1),
            place(make("Targets up"), 5, 0, 1, 1),
            place(make("Root disk used"), 0, 1, 2, 1),
            place(make("CPU by host"), 2, 1, 3, 1),
            place(make("Uptime"), 5, 1, 1, 1),
        ]
        let box = [
            place(make("CPU usage"), 0, 0, 1, 1),
            place(make("Memory used"), 1, 0, 1, 1),
            place(make("Root disk used"), 2, 0, 1, 1),
            place(make("Targets up"), 3, 0, 1, 1),
            place(make("Load (1m)"), 4, 0, 1, 1),
            place(make("Uptime"), 5, 0, 1, 1),
            place(make("CPU by host"), 0, 1, 3, 2),
            place(make("Memory by host"), 3, 1, 3, 2),
            place(make("Network in"), 0, 3, 3, 2),
            place(make("Network out"), 3, 3, 3, 2),
        ]
        // Fresh IDs per board, so a tile is never in both.
        return Dashboard(notch: Board(columns: 6, rows: 2, tiles: notch.map { var c = $0; c.id = UUID(); return c }),
                         box: Board(columns: boxColumns, rows: nil, tiles: box.map { var c = $0; c.id = UUID(); return c }))
    }
}

// MARK: - Templates

struct QueryTemplate: Identifiable {
    let name: String
    let tile: Tile
    var id: String { name }

    static let all: [QueryTemplate] = {
        func t(_ kind: TileKind, _ title: String, _ query: String, _ unit: MetricUnit, _ accent: Accent,
               legend: String = "", warn: Double? = nil, critical: Double? = nil, decimals: Int? = nil,
               range: TimeRange = .m30) -> QueryTemplate {
            var tile = Tile(kind: kind, title: title, query: query, unit: unit, accent: accent)
            tile.legend = legend
            tile.warn = warn
            tile.critical = critical
            tile.decimals = decimals
            tile.range = range
            return QueryTemplate(name: title, tile: tile)
        }
        let nic = #"device!~"lo|veth.*|docker.*|br-.*|cni.*|flannel.*|cali.*|virbr.*|tailscale.*""#
        return [
            t(.gauge, "CPU usage", #"100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m])))"#,
              .percent, .blue, warn: 70, critical: 90, decimals: 0),
            t(.gauge, "Memory used", "100 * (1 - sum(node_memory_MemAvailable_bytes) / sum(node_memory_MemTotal_bytes))",
              .percent, .purple, warn: 80, critical: 92, decimals: 0),
            t(.stat, "Root disk used",
              #"100 * (1 - sum(node_filesystem_avail_bytes{mountpoint="/",fstype!="rootfs"}) / sum(node_filesystem_size_bytes{mountpoint="/",fstype!="rootfs"}))"#,
              .percent, .teal, warn: 80, critical: 90, decimals: 1),
            t(.stat, "Targets up", "sum(up)", .none, .green, decimals: 0),
            t(.stat, "Targets down", "count(up == 0) or vector(0)", .none, .red, warn: 1, critical: 1, decimals: 0),
            t(.stat, "Load (1m)", "avg(node_load1)", .none, .orange, decimals: 2),
            {
                var uptime = t(.stat, "Uptime", "time() - max(node_boot_time_seconds)", .seconds, .cyan).tile
                uptime.sparkline = false
                return QueryTemplate(name: "Uptime", tile: uptime)
            }(),
            t(.series, "CPU by host", #"100 * (1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[5m])))"#,
              .percent, .blue, legend: "{{instance}}"),
            t(.series, "Memory by host",
              "100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes)", .percent, .purple,
              legend: "{{instance}}"),
            t(.series, "Network in", "sum(rate(node_network_receive_bytes_total{\(nic)}[5m]))",
              .bytesPerSecond, .cyan, legend: "in"),
            t(.series, "Network out", "sum(rate(node_network_transmit_bytes_total{\(nic)}[5m]))",
              .bytesPerSecond, .pink, legend: "out"),
            t(.series, "Disk I/O", "sum by (instance) (rate(node_disk_read_bytes_total[5m]) + rate(node_disk_written_bytes_total[5m]))",
              .bytesPerSecond, .orange, legend: "{{instance}}"),
            t(.stat, "Containers running", "count(container_last_seen{name!=\"\"})", .none, .indigo, decimals: 0),
            t(.gauge, "CPU temperature", "max(node_hwmon_temp_celsius)", .celsius, .orange, warn: 70, critical: 85, decimals: 0),
            t(.series, "HTTP requests/s", "sum(rate(prometheus_http_requests_total[5m]))", .short, .green, legend: "req/s"),
        ]
    }()
}

// MARK: - PromQL text

enum PromQLText {
    /// macOS turns typed quotes and dashes into curly quotes and en/em dashes,
    /// which PromQL rejects. Straighten them back.
    static func straighten(_ text: String) -> String {
        var result = text
        for (from, to) in [("\u{201C}", "\""), ("\u{201D}", "\""), ("\u{201E}", "\""), ("\u{2033}", "\""),
                           ("\u{2018}", "'"), ("\u{2019}", "'"), ("\u{201A}", "'"), ("\u{2032}", "'"),
                           ("\u{2013}", "-"), ("\u{2014}", "--")] where result.contains(from) {
            result = result.replacingOccurrences(of: from, with: to)
        }
        return result
    }
}

// MARK: - Formatting

enum Format {
    static func value(_ value: Double?, unit: MetricUnit, decimals: Int?, suffix: String = "") -> String {
        guard let value, value.isFinite else {
            if let value, value.isInfinite { return value > 0 ? "∞" : "−∞" }
            return "—"
        }
        switch unit {
        case .none: return number(value, decimals)
        case .short: return scaled(value, decimals, base: 1000, units: ["", "k", "M", "B", "T"], separator: "")
        case .percent: return number(value, decimals ?? (abs(value) < 10 ? 1 : 0)) + "%"
        case .percentUnit: return number(value * 100, decimals ?? (abs(value) < 0.1 ? 1 : 0)) + "%"
        case .bytes: return scaled(value, decimals, base: 1024, units: ["B", "KiB", "MiB", "GiB", "TiB", "PiB"])
        case .bytesPerSecond:
            return scaled(value, decimals, base: 1024, units: ["B/s", "KiB/s", "MiB/s", "GiB/s", "TiB/s"])
        case .bitsPerSecond:
            return scaled(value, decimals, base: 1000, units: ["b/s", "kb/s", "Mb/s", "Gb/s", "Tb/s"])
        case .seconds: return duration(value)
        case .milliseconds: return abs(value) < 1000 ? number(value, decimals ?? (abs(value) < 10 ? 1 : 0)) + " ms" : duration(value / 1000)
        case .celsius: return number(value, decimals ?? 1) + "°C"
        case .custom: return number(value, decimals) + (suffix.isEmpty ? "" : " " + suffix)
        }
    }

    /// Short form for chart axes.
    static func axis(_ value: Double, unit: MetricUnit, suffix: String) -> String {
        switch unit {
        case .percent: return number(value, 0) + "%"
        case .percentUnit: return number(value * 100, 0) + "%"
        case .none, .custom: return scaled(value, nil, base: 1000, units: ["", "k", "M", "B", "T"], separator: "")
        default: return self.value(value, unit: unit, decimals: abs(value) < 10 && value != 0 ? 1 : 0, suffix: suffix)
        }
    }

    static func number(_ value: Double, _ decimals: Int?) -> String {
        let places = decimals ?? autoDecimals(value)
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = places
        formatter.maximumFractionDigits = places
        formatter.usesGroupingSeparator = abs(value) >= 10_000
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    private static func autoDecimals(_ value: Double) -> Int {
        let magnitude = abs(value)
        if magnitude == 0 || magnitude >= 100 { return 0 }
        if magnitude >= 10 { return 1 }
        if magnitude >= 1 { return 2 }
        return 3
    }

    private static func scaled(_ value: Double, _ decimals: Int?, base: Double, units: [String], separator: String = " ") -> String {
        var scaled = value
        var index = 0
        while abs(scaled) >= base, index < units.count - 1 {
            scaled /= base
            index += 1
        }
        let places = decimals ?? (abs(scaled) >= 100 || index == 0 && scaled == scaled.rounded() ? 0 : abs(scaled) >= 10 ? 1 : 2)
        let unit = units[index]
        return number(scaled, places) + (unit.isEmpty ? "" : separator + unit)
    }

    static func duration(_ seconds: Double) -> String {
        let s = abs(seconds)
        let sign = seconds < 0 ? "−" : ""
        if s < 1 { return sign + number(s * 1000, 0) + " ms" }
        if s < 60 { return sign + number(s, s < 10 ? 1 : 0) + " s" }
        if s < 3_600 { return sign + "\(Int(s / 60))m \(Int(s) % 60)s" }
        if s < 86_400 { return sign + "\(Int(s / 3_600))h \(Int(s / 60) % 60)m" }
        if s < 86_400 * 365 { return sign + "\(Int(s / 86_400))d \(Int(s / 3_600) % 24)h" }
        return sign + number(s / (86_400 * 365.25), 1) + " y"
    }

    static func ago(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "never" }
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 5 { return "just now" }
        if seconds < 60 { return "\(seconds)s ago" }
        if seconds < 3_600 { return "\(seconds / 60)m ago" }
        if seconds < 86_400 { return "\(seconds / 3_600)h ago" }
        return "\(seconds / 86_400)d ago"
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}

// MARK: - Prometheus results

struct SeriesPoint: Equatable {
    let time: Date
    let value: Double
}

struct Series: Identifiable, Equatable {
    let id: String
    let name: String
    let points: [SeriesPoint]
    var latest: Double? { points.last?.value }
}

enum PromResult {
    case instant([(labels: [String: String], value: Double)])
    case range([(labels: [String: String], points: [SeriesPoint])])
}

enum PromError: Error, Equatable {
    /// The server could not be reached (VPN down, refused, timed out).
    case unreachable(String)
    /// The server answered but refused or failed the request.
    case http(Int, String)
    /// Prometheus rejected the query (bad PromQL, timeout on its side).
    case query(String)
    case decode(String)

    var message: String {
        switch self {
        case .unreachable(let text): text
        case .http(let status, let text): text.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(text)"
        case .query(let text): text
        case .decode(let text): text
        }
    }

    var isUnreachable: Bool { if case .unreachable = self { true } else { false } }
}

enum PromParser {
    static let maxSeries = 12

    /// Parses a Prometheus /api/v1/query or /query_range body. Grafana's
    /// datasource proxy returns the same shape.
    static func parse(_ data: Data, status: Int) throws -> PromResult {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let object, object["status"] as? String == "error" {
            throw PromError.query((object["error"] as? String) ?? "query failed")
        }
        guard (200..<300).contains(status) else {
            let text = (object?["message"] as? String) ?? (object?["error"] as? String)
                ?? String(data: data.prefix(160), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw PromError.http(status, text)
        }
        guard let object, let body = object["data"] as? [String: Any], let type = body["resultType"] as? String else {
            throw PromError.decode("Not a Prometheus API response. Check the URL.")
        }
        switch type {
        case "scalar", "string":
            guard let pair = body["result"] as? [Any], let value = number(pair.last) else { return .instant([]) }
            return .instant([([:], value)])
        case "vector":
            let rows = (body["result"] as? [[String: Any]]) ?? []
            return .instant(rows.prefix(maxSeries).compactMap { row in
                guard let pair = row["value"] as? [Any], let value = number(pair.last) else { return nil }
                return (labels(row), value)
            })
        case "matrix":
            let rows = (body["result"] as? [[String: Any]]) ?? []
            return .range(rows.prefix(maxSeries).map { row in
                let values = (row["values"] as? [[Any]]) ?? []
                let points = values.compactMap { pair -> SeriesPoint? in
                    guard let time = number(pair.first), let value = number(pair.last), value.isFinite else { return nil }
                    return SeriesPoint(time: Date(timeIntervalSince1970: time), value: value)
                }
                return (labels(row), points)
            })
        default:
            throw PromError.decode("Unsupported result type \(type)")
        }
    }

    private static func labels(_ row: [String: Any]) -> [String: String] {
        (row["metric"] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    }

    private static func number(_ value: Any?) -> Double? {
        if let text = value as? String {
            switch text {
            case "NaN": return .nan
            case "+Inf", "Inf": return .infinity
            case "-Inf": return -.infinity
            default: return Double(text)
            }
        }
        return (value as? NSNumber)?.doubleValue
    }

    /// Renders a legend like Grafana: `{{instance}}` takes the label value.
    static func name(_ labels: [String: String], template: String) -> String {
        if !template.isEmpty {
            var result = ""
            var rest = Substring(template)
            while let open = rest.range(of: "{{") {
                result += rest[..<open.lowerBound]
                guard let close = rest[open.upperBound...].range(of: "}}") else {
                    rest = rest[open.lowerBound...]
                    break
                }
                let key = rest[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces)
                result += labels[key] ?? ""
                rest = rest[close.upperBound...]
            }
            result += rest
            if !result.trimmingCharacters(in: .whitespaces).isEmpty { return result }
        }
        let shown = labels.filter { $0.key != "__name__" }
        if shown.isEmpty { return labels["__name__"] ?? "value" }
        if shown.count == 1 { return shown.first!.value }
        return "{" + shown.sorted { $0.key < $1.key }.map { "\($0.key)=\"\($0.value)\"" }.joined(separator: ", ") + "}"
    }
}

// MARK: - Saved settings

enum SourceKind: String, Codable, CaseIterable, Identifiable {
    case prometheus, grafana
    var id: String { rawValue }
    var title: String { self == .prometheus ? "Prometheus" : "Grafana" }
}

enum AuthKind: String, Codable, CaseIterable, Identifiable {
    case none, bearer, basic
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: "None"
        case .bearer: "Bearer token"
        case .basic: "Username & password"
        }
    }
}

/// Everything the connection needs, saved in the host's UserDefaults under
/// our prefix. Secrets (token, password) live in the Keychain.
struct ConnectionSettings: Equatable {
    var enabled = true
    var source: SourceKind = .prometheus
    var url = ""
    var datasourceUID = ""
    var auth: AuthKind = .none
    var username = ""
    var allowSelfSigned = false
    var checkInterval = 30
    var refreshInterval = 15
    var timeout = 4
    /// The most history any graph or sparkline asks for and keeps in memory.
    var history: TimeRange = .m30

    static let checkRange = 5...3_600
    static let refreshRange = 5...3_600
    static let timeoutRange = 1...30

    var isConfigured: Bool { HomelabDefaults.validatedURL(url) != nil && (source == .prometheus || !datasourceUID.isEmpty) }
}

enum HomelabDefaults {
    static let prefix = "dev.kunalvirwal.notch-homelab."
    nonisolated(unsafe) static var store: UserDefaults = .standard

    private static func key(_ name: String) -> String { prefix + name }

    static func loadStyle() -> TileStyle { TileStyle(rawValue: store.string(forKey: key("tileStyle")) ?? "") ?? .cards }
    static func saveStyle(_ style: TileStyle) { store.set(style.rawValue, forKey: key("tileStyle")) }

    static func load() -> ConnectionSettings {
        let d = store
        var s = ConnectionSettings()
        s.enabled = d.object(forKey: key("enabled")) as? Bool ?? true
        s.source = SourceKind(rawValue: d.string(forKey: key("source")) ?? "") ?? .prometheus
        s.url = d.string(forKey: key("url")) ?? ""
        s.datasourceUID = d.string(forKey: key("datasourceUID")) ?? ""
        s.auth = AuthKind(rawValue: d.string(forKey: key("auth")) ?? "") ?? .none
        s.username = d.string(forKey: key("username")) ?? ""
        s.allowSelfSigned = d.bool(forKey: key("allowSelfSigned"))
        if let v = d.object(forKey: key("checkInterval")) as? Int { s.checkInterval = v.clamped(to: ConnectionSettings.checkRange) }
        if let v = d.object(forKey: key("refreshInterval")) as? Int { s.refreshInterval = v.clamped(to: ConnectionSettings.refreshRange) }
        if let v = d.object(forKey: key("timeout")) as? Int { s.timeout = v.clamped(to: ConnectionSettings.timeoutRange) }
        s.history = TimeRange(rawValue: d.string(forKey: key("history")) ?? "") ?? .m30
        return s
    }

    static func save(_ s: ConnectionSettings) {
        let d = store
        d.set(s.enabled, forKey: key("enabled"))
        d.set(s.source.rawValue, forKey: key("source"))
        d.set(s.url, forKey: key("url"))
        d.set(s.datasourceUID, forKey: key("datasourceUID"))
        d.set(s.auth.rawValue, forKey: key("auth"))
        d.set(s.username, forKey: key("username"))
        d.set(s.allowSelfSigned, forKey: key("allowSelfSigned"))
        d.set(s.checkInterval, forKey: key("checkInterval"))
        d.set(s.refreshInterval, forKey: key("refreshInterval"))
        d.set(s.timeout, forKey: key("timeout"))
        d.set(s.history.rawValue, forKey: key("history"))
    }

    static func loadDashboard() -> Dashboard {
        guard let data = store.data(forKey: key("dashboard")),
              var dashboard = try? JSONDecoder().decode(Dashboard.self, from: data) else { return .sample }
        dashboard.repair()
        return dashboard
    }

    static func saveDashboard(_ dashboard: Dashboard) {
        guard let data = try? JSONEncoder().encode(dashboard) else { return }
        store.set(data, forKey: key("dashboard"))
    }

    static func exportJSON(_ dashboard: Dashboard) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(dashboard)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func importJSON(_ text: String) -> Dashboard? {
        guard let data = text.data(using: .utf8), var dashboard = try? JSONDecoder().decode(Dashboard.self, from: data) else {
            return nil
        }
        // Imported tiles get fresh IDs so a pasted dashboard never collides.
        for board in BoardID.allCases {
            dashboard[board].tiles = dashboard[board].tiles.map { var t = $0; t.id = UUID(); return t }
        }
        dashboard.repair()
        return dashboard
    }

    /// http(s) origin with an optional path prefix (for a reverse proxy).
    static func validatedURL(_ input: String) -> URL? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        return parts.url
    }
}

// MARK: - Keychain

enum Secrets {
    static let service = "dev.kunalvirwal.notch-homelab"
    /// Replaced by the smoke test so it never touches the login keychain.
    nonisolated(unsafe) static var memory: [String: String]?

    static func get(_ account: String) -> String {
        if let memory { return memory[account] ?? "" }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        if memory != nil { memory?[account] = value; return true }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrLabel as String] = "Boring Notch Homelab"
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}
