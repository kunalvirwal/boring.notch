// SPDX-License-Identifier: GPL-3.0-only
//
// The three tiles (stat, gauge, graph) and their shared card styling.

import Charts
import SwiftUI

enum Theme {
    static let dim = Color.white.opacity(0.55)
    static let faint = Color.white.opacity(0.32)
    static let hairline = Color.white.opacity(0.08)
    static let fill = Color.white.opacity(0.06)
    static let fillStrong = Color.white.opacity(0.12)
    /// Minimal's flat console look; Cards keeps the original glossy one.
    static var console: Bool { Palette.console }

    static var live: Color { console ? Accent.green.color : Color(red: 0.30, green: 0.85, blue: 0.48) }
    static var warn: Color { console ? Accent.orange.color : Color(red: 1.00, green: 0.62, blue: 0.22) }
    static var bad: Color { console ? Accent.red.color : Color(red: 1.00, green: 0.36, blue: 0.38) }
    /// Panel surface and rim for the console look.
    static let surface = Color(white: 0.075)
    static var rim: Color { console ? Color.white.opacity(0.085) : hairline }

    /// Tile corners: tight panels in the console look, soft cards otherwise.
    static func radius(_ dense: Bool) -> CGFloat { console ? (dense ? 5 : 6) : (dense ? 10 : 12) }
    /// The empty cells drawn while editing.
    static func cellRadius(_ dense: Bool) -> CGFloat { console ? radius(dense) : (dense ? 9 : 11) }
    /// Small chrome: pills, buttons, fields, tooltips.
    static func chrome(_ classic: CGFloat) -> CGFloat { console ? min(classic, 5) : classic }
    /// Glow under a line or arc; the console look has none.
    static func glow(_ radius: CGFloat) -> CGFloat { console ? 0 : radius }

    /// Figures: plain SF in the console look, rounded SF in Cards.
    static func number(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        console ? .system(size: size, weight: weight) : .system(size: size, weight: weight, design: .rounded)
    }

    static func rounded(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

/// A rounded rectangle in the console look, a capsule in Cards.
struct PillShape: Shape {
    func path(in rect: CGRect) -> Path {
        let radius = Theme.console ? min(4, rect.height / 2) : rect.height / 2
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
}

private struct TileStyleKey: EnvironmentKey { static let defaultValue = TileStyle.cards }

extension EnvironmentValues {
    var tileStyle: TileStyle {
        get { self[TileStyleKey.self] }
        set { self[TileStyleKey.self] = newValue }
    }
}

extension Tile {
    /// The colour for a figure: in Minimal, white unless it's past a threshold.
    func valueColor(for value: Double?, style: TileStyle) -> Color {
        style == .minimal && level(of: value) == 0 ? Color.white.opacity(0.92) : color(for: value)
    }
}

// MARK: - Card

/// Cards: black glass, a soft top-lit gradient, a hairline rim brighter at the
/// top and a faint glow of the tile's accent in one corner. Minimal: no card.
struct TileCard<Content: View>: View {
    let accent: Color
    var radius: CGFloat = 12
    var style: TileStyle = .cards
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background {
                if style == .cards {
                    ZStack {
                        shape.fill(LinearGradient(colors: [Color(white: 0.115), Color(white: 0.06)], startPoint: .top, endPoint: .bottom))
                        shape.fill(RadialGradient(colors: [accent.opacity(0.16), .clear], center: .topLeading,
                                                  startRadius: 0, endRadius: 140))
                    }
                }
            }
            .overlay {
                if style == .cards {
                    shape.strokeBorder(LinearGradient(colors: [Color.white.opacity(0.16), Color.white.opacity(0.04)],
                                                      startPoint: .top, endPoint: .bottom), lineWidth: 0.75)
                }
            }
            .clipShape(shape)
    }
}

struct TileTitle: View {
    let text: String
    var size: CGFloat = 10
    var body: some View {
        Text(text.isEmpty ? "Untitled" : text)
            .font(.system(size: size, weight: Theme.console ? .medium : .semibold))
            .tracking(Theme.console ? 0 : 0.2)
            .foregroundStyle(Theme.console ? Color.white.opacity(0.6) : Theme.dim)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// "42.1" big and "%" small, on one baseline.
struct ValueText: View {
    let text: String
    let size: CGFloat
    let color: Color

    var body: some View {
        let (number, unit) = Self.split(text)
        HStack(alignment: .firstTextBaseline, spacing: unit.hasPrefix("%") || unit.hasPrefix("°") ? 0.5 : 2) {
            Text(number)
                .font(Theme.number(size, Theme.console ? .medium : .semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            if !unit.isEmpty {
                Text(unit)
                    .font(Theme.number(max(9, size * (Theme.console ? 0.42 : 0.48)), Theme.console ? .regular : .medium))
                    .foregroundStyle(Theme.console ? Theme.dim : color.opacity(0.7))
            }
        }
        .foregroundStyle(color)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }

    static func split(_ text: String) -> (String, String) {
        let numeric = Set("0123456789.,−-+∞ ")
        var end = text.startIndex
        for index in text.indices {
            if numeric.contains(text[index]) { end = text.index(after: index) } else { break }
        }
        if text.hasSuffix("s"), text.contains("h ") || text.contains("m ") || text.contains("d ") { return (text, "") }
        let number = text[..<end].trimmingCharacters(in: .whitespaces)
        let unit = text[end...].trimmingCharacters(in: .whitespaces)
        return number.isEmpty ? (text, "") : (number, unit)
    }
}

/// Shown in place of a value when there's nothing to draw.
struct TileNote: View {
    let symbol: String
    let text: String
    var color: Color = Theme.faint
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
            Text(text).font(.system(size: 9.5, weight: .medium)).lineLimit(2)
        }
        .foregroundStyle(color)
        .help(text)
    }
}

// MARK: - Tile dispatcher

struct TileView: View {
    let tile: Tile
    @ObservedObject var feed: TileFeed
    let stale: Bool
    var dense = false
    @Environment(\.tileStyle) private var style

    var body: some View {
        TileCard(accent: tile.color(for: feed.value), radius: Theme.radius(dense), style: style) {
            Group {
                switch tile.kind {
                case .stat: StatTile(tile: tile, feed: feed, dense: dense)
                case .gauge: GaugeTile(tile: tile, feed: feed, dense: dense)
                case .series: SeriesTile(tile: tile, feed: feed, dense: dense)
                }
            }
            .opacity(stale ? 0.45 : 1)
            .saturation(stale ? 0.3 : 1)
        }
        .animation(.easeOut(duration: 0.35), value: feed.value)
    }
}

/// Error, empty query or no data, else nil.
@MainActor
private func problem(_ tile: Tile, _ feed: TileFeed) -> TileNote? {
    if tile.query.trimmingCharacters(in: .whitespaces).isEmpty {
        return TileNote(symbol: "pencil", text: "Add a query")
    }
    if let error = feed.error { return TileNote(symbol: "exclamationmark.triangle.fill", text: error, color: Theme.bad) }
    if feed.updated != nil, feed.value == nil, feed.series.isEmpty {
        return TileNote(symbol: "circle.dashed", text: "No data")
    }
    return nil
}

// MARK: - Stat

struct StatTile: View {
    let tile: Tile
    @ObservedObject var feed: TileFeed
    let dense: Bool

    @Environment(\.tileStyle) private var style

    var body: some View {
        GeometryReader { geo in
            let color = tile.color(for: feed.value)
            let valueSize = Theme.console ? min(geo.size.height * (dense ? 0.34 : 0.3), geo.size.width * 0.22, 34)
                                            : min(geo.size.height * (dense ? 0.36 : 0.34), geo.size.width * 0.24, 44)
            ZStack(alignment: .topLeading) {
                if tile.sparkline, let points = feed.series.first?.points, points.count > 1 {
                    Sparkline(points: points, color: color)
                        .frame(height: geo.size.height * (Theme.console ? 0.42 : 0.5))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                VStack(alignment: .leading, spacing: dense ? 1 : 3) {
                    HStack(spacing: 4) {
                        TileTitle(text: tile.title, size: dense ? 9.5 : 10.5)
                        Spacer(minLength: 0)
                        if tile.level(of: feed.value) > 0 {
                            Circle().fill(color).frame(width: 5, height: 5).shadow(color: color, radius: Theme.glow(3))
                        }
                    }
                    if let note = problem(tile, feed) {
                        note.padding(.top, 2)
                    } else {
                        ValueText(text: Format.value(feed.value, unit: tile.unit, decimals: tile.decimals, suffix: tile.suffix),
                                  size: max(13, valueSize), color: tile.valueColor(for: feed.value, style: style))
                        if feed.seriesCount > 1, !dense {
                            Text("1 of \(feed.seriesCount) series").font(.system(size: 9)).foregroundStyle(Theme.faint)
                        }
                    }
                }
                .padding(.horizontal, dense ? 8 : 11)
                .padding(.top, dense ? 6 : 9)
            }
        }
    }
}

struct Sparkline: View {
    let points: [SeriesPoint]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let path = Self.path(points, in: geo.size)
            ZStack {
                path.closed(height: geo.size.height)
                    .fill(LinearGradient(colors: [color.opacity(Theme.console ? 0.26 : 0.32), color.opacity(Theme.console ? 0.02 : 0)],
                                         startPoint: .top, endPoint: .bottom))
                path.line
                    .stroke(color.opacity(Theme.console ? 1 : 0.9),
                            style: StrokeStyle(lineWidth: Theme.console ? 1.25 : 1.4, lineCap: .round, lineJoin: .round))
                    .shadow(color: color.opacity(0.6), radius: Theme.glow(3))
            }
        }
        .allowsHitTesting(false)
    }

    struct Paths {
        let line: Path
        let first: CGPoint
        let last: CGPoint
        func closed(height: CGFloat) -> Path {
            var path = line
            path.addLine(to: CGPoint(x: last.x, y: height))
            path.addLine(to: CGPoint(x: first.x, y: height))
            path.closeSubpath()
            return path
        }
    }

    static func path(_ points: [SeriesPoint], in size: CGSize) -> Paths {
        let values = points.map(\.value)
        let low = values.min() ?? 0
        let high = values.max() ?? 1
        let span = high - low == 0 ? 1 : high - low
        let t0 = points.first?.time.timeIntervalSince1970 ?? 0
        let t1 = points.last?.time.timeIntervalSince1970 ?? 1
        let tspan = t1 - t0 == 0 ? 1 : t1 - t0
        let inset = size.height * 0.12
        let mapped = points.map { p in
            CGPoint(x: (p.time.timeIntervalSince1970 - t0) / tspan * size.width,
                    y: inset + (1 - (p.value - low) / span) * (size.height - inset * 1.4))
        }
        var line = Path()
        guard let first = mapped.first, let last = mapped.last else { return Paths(line: line, first: .zero, last: .zero) }
        line.move(to: first)
        // Smooth with midpoint quad curves.
        for i in 1..<mapped.count {
            let previous = mapped[i - 1], point = mapped[i]
            let mid = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
            line.addQuadCurve(to: mid, control: previous)
            if i == mapped.count - 1 { line.addQuadCurve(to: point, control: point) }
        }
        return Paths(line: line, first: first, last: last)
    }
}

// MARK: - Gauge

struct GaugeTile: View {
    let tile: Tile
    @ObservedObject var feed: TileFeed
    let dense: Bool

    private var bounds: (Double, Double) {
        let low = tile.min ?? 0
        var high = tile.max ?? ([.percent].contains(tile.unit) ? 100 : tile.unit == .percentUnit ? 1 : max(1, (feed.value ?? 1) * 1.25))
        if high <= low { high = low + 1 }
        return (low, high)
    }

    var body: some View {
        GeometryReader { geo in
            let color = tile.color(for: feed.value)
            let titleBlock: CGFloat = dense ? 18 : 24
            // A 270° arc is 0.854 of its diameter tall; size it to fit whole.
            let side = max(24, min(geo.size.width - (dense ? 14 : 22), (geo.size.height - titleBlock - (dense ? 3 : 8)) / 0.86))
            VStack(spacing: 0) {
                TileTitle(text: tile.title, size: dense ? 9.5 : 10.5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, dense ? 8 : 11)
                    .padding(.top, dense ? 6 : 9)
                    .frame(height: titleBlock, alignment: .top)
                Spacer(minLength: 0)
                if let note = problem(tile, feed) {
                    note
                    Spacer(minLength: 0)
                } else {
                    ZStack {
                        Arc(fraction: fraction, thresholds: thresholdBands, color: color,
                            lineWidth: Theme.console ? max(3, side * 0.07) : max(3.5, side * 0.085))
                        ValueText(text: Format.value(feed.value, unit: tile.unit, decimals: tile.decimals, suffix: tile.suffix),
                                  size: max(10, side * 0.21), color: .white)
                            .frame(width: side * 0.64)
                        if side > 74 {
                            Text(Format.axis(bounds.0, unit: tile.unit, suffix: tile.suffix) + " – "
                                 + Format.axis(bounds.1, unit: tile.unit, suffix: tile.suffix))
                                .font(.system(size: 8.5, weight: .medium)).foregroundStyle(Theme.faint)
                                .offset(y: side * 0.36)
                        }
                    }
                    .frame(width: side, height: side)
                    .frame(width: side, height: side * 0.86, alignment: .top)
                    .padding(.bottom, dense ? 3 : 8)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var fraction: Double {
        guard let value = feed.value, value.isFinite else { return 0 }
        return ((value - bounds.0) / (bounds.1 - bounds.0)).clamped(to: 0...1)
    }

    private var thresholdBands: [(Double, Double, Color)] {
        let (low, high) = bounds
        func f(_ v: Double) -> Double { ((v - low) / (high - low)).clamped(to: 0...1) }
        var bands: [(Double, Double, Color)] = []
        if tile.lowerIsWorse {
            if let c = tile.critical { bands.append((0, f(c), Theme.bad)) }
            if let w = tile.warn { bands.append((tile.critical.map(f) ?? 0, f(w), Theme.warn)) }
        } else {
            if let w = tile.warn { bands.append((f(w), tile.critical.map(f) ?? 1, Theme.warn)) }
            if let c = tile.critical { bands.append((f(c), 1, Theme.bad)) }
        }
        return bands
    }
}

/// A 270° gauge arc: a dim track, threshold bands outside it, and the value as
/// a glowing gradient stroke (Cards) or a flat, square-ended one (Minimal).
struct Arc: View {
    let fraction: Double
    let thresholds: [(Double, Double, Color)]
    let color: Color
    let lineWidth: CGFloat
    private let sweep = 0.75
    /// Square ends in the console look, round in Cards.
    private var cap: CGLineCap { Theme.console ? .butt : .round }

    var body: some View {
        ZStack {
            ring(0, 1).stroke(Color.white.opacity(Theme.console ? 0.07 : 0.08), style: StrokeStyle(lineWidth: lineWidth, lineCap: cap))
            ForEach(Array(thresholds.enumerated()), id: \.offset) { _, band in
                ring(band.0, band.1, inset: -lineWidth * 0.95)
                    .stroke(band.2.opacity(0.55), style: StrokeStyle(lineWidth: max(1.5, lineWidth * 0.22), lineCap: .butt))
            }
            if fraction > 0.001 {
                if Theme.console {
                    ring(0, fraction).stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: cap))
                } else {
                    ring(0, fraction)
                        .stroke(AngularGradient(colors: [color.opacity(0.45), color],
                                                center: .center,
                                                startAngle: .degrees(135), endAngle: .degrees(135 + 270 * max(fraction, 0.05))),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: cap))
                        .shadow(color: color.opacity(0.55), radius: lineWidth * 0.8)
                }
            }
        }
        .animation(.spring(response: 0.6, dampingFraction: 0.85), value: fraction)
    }

    private func ring(_ from: Double, _ to: Double, inset: CGFloat = 0) -> some Shape {
        RingShape(from: from, to: to, sweep: sweep, inset: lineWidth / 2 + inset)
    }
}

struct RingShape: Shape {
    var from: Double
    var to: Double
    let sweep: Double
    let inset: CGFloat

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(from, to) }
        set { from = newValue.first; to = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height) / 2 - inset
        let start = 135 + 360 * sweep * from
        let end = 135 + 360 * sweep * to
        var path = Path()
        path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: max(1, radius),
                    startAngle: .degrees(start), endAngle: .degrees(end), clockwise: false)
        return path
    }
}

// MARK: - Graph

struct SeriesTile: View {
    let tile: Tile
    @ObservedObject var feed: TileFeed
    let dense: Bool
    @Environment(\.tileStyle) private var style
    @State private var pointer: Date?
    @ObservedObject private var pinned = PinnedHover.shared
    /// The hovered time: the pointer's, or one the smoke test pins.
    private var hover: Date? {
        if let pointer { return pointer }
        guard let fraction = pinned.fraction, let points = feed.series.first?.points,
              let start = points.first?.time, let end = points.last?.time else { return nil }
        return start.addingTimeInterval(end.timeIntervalSince(start) * fraction)
    }
    /// Where the pointer is across the plot (0 = left edge), to keep the tooltip out of its way.
    @State private var hoverX: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let roomy = geo.size.height >= 120
            let showLegend = geo.size.height >= 150 && feed.series.count > 1
            // Short tiles with several lines get a one-line legend instead of the full one.
            let compact = !showLegend && feed.series.count > 1
            VStack(alignment: .leading, spacing: roomy ? 6 : 2) {
                header(compact: compact)
                if let note = problem(tile, feed) {
                    note.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if feed.series.isEmpty {
                    Color.clear
                } else {
                    chart(roomy: roomy, width: geo.size.width, height: geo.size.height)
                    if showLegend { legend(width: geo.size.width - (dense ? 16 : 22), height: geo.size.height) }
                    if compact { compactLegend }
                }
            }
            .padding(.horizontal, dense ? 8 : 11)
            .padding(.top, dense ? 6 : 9)
            .padding(.bottom, dense ? 4 : 8)
        }
    }

    private func header(compact: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            TileTitle(text: tile.title, size: dense ? 9.5 : 10.5)
            Spacer(minLength: 4)
            if let first = feed.series.first, problem(tile, feed) == nil, !compact {
                let value = hoverValue(first) ?? first.latest
                Text(Format.value(value, unit: tile.unit, decimals: tile.decimals, suffix: tile.suffix))
                    .font(Theme.number(dense ? 11 : 13, Theme.console ? .medium : .semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(style == .minimal ? tile.valueColor(for: value, style: style)
                                     : feed.series.count == 1 ? tile.color(for: value) : tile.accent.series(0))
                if feed.series.count > 1 {
                    Text("+\(feed.series.count - 1)").font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.faint)
                }
            }
        }
    }

    private func hoverValue(_ series: Series) -> Double? {
        guard let hover else { return nil }
        return series.points.min(by: { abs($0.time.timeIntervalSince(hover)) < abs($1.time.timeIntervalSince(hover)) })?.value
    }

    private var single: Bool { feed.series.count == 1 }

    @ViewBuilder
    private func chart(roomy: Bool, width: CGFloat, height: CGFloat) -> some View {
        let series = feed.series
        Chart {
            ForEach(Array(series.enumerated()), id: \.element.id) { index, item in
                let color = single ? tile.color(for: item.latest) : tile.accent.series(index)
                ForEach(item.points, id: \.time) { point in
                    if single || series.count <= 3 {
                        AreaMark(x: .value("Time", point.time), yStart: .value("Base", baseline),
                                 yEnd: .value("Value", point.value), series: .value("Series", item.id))
                            .interpolationMethod(.monotone)
                            .foregroundStyle(LinearGradient(colors: Theme.console
                                                            ? [color.opacity(single ? 0.26 : 0.12), color.opacity(0.01)]
                                                            : [color.opacity(single ? 0.34 : 0.16), color.opacity(0)],
                                                            startPoint: .top, endPoint: .bottom))
                    }
                    LineMark(x: .value("Time", point.time), y: .value("Value", point.value), series: .value("Series", item.id))
                        .interpolationMethod(.monotone)
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: Theme.console ? (single ? 1.4 : 1.2) : (single ? 1.6 : 1.3),
                                               lineCap: .round, lineJoin: .round))
                }
            }
            if let hover {
                RuleMark(x: .value("Time", hover))
                    .foregroundStyle(Color.white.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 0.75, dash: [2, 3]))
                ForEach(Array(series.prefix(6).enumerated()), id: \.element.id) { index, item in
                    if let point = item.points.min(by: { abs($0.time.timeIntervalSince(hover)) < abs($1.time.timeIntervalSince(hover)) }) {
                        PointMark(x: .value("Time", point.time), y: .value("Value", point.value))
                            .symbolSize(22)
                            .foregroundStyle(single ? tile.color(for: point.value) : tile.accent.series(index))
                    }
                }
            }
            if let warn = tile.warn, roomy {
                RuleMark(y: .value("Warn", warn))
                    .foregroundStyle(Theme.warn.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
            }
        }
        .chartLegend(.hidden)
        .chartYScale(domain: yDomain)
        .chartXScale(domain: xDomain)
        .chartXAxis {
            if roomy {
                AxisMarks(values: .automatic(desiredCount: max(2, Int(width / 110)))) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: Theme.console ? [] : [2, 3]))
                        .foregroundStyle(Color.white.opacity(Theme.console ? 0.05 : 0.06))
                    AxisValueLabel(format: xFormat).font(.system(size: 8.5)).foregroundStyle(Theme.faint)
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: roomy ? 4 : 2)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: Theme.console ? [] : [2, 3]))
                    .foregroundStyle(Color.white.opacity(Theme.console ? 0.06 : 0.07))
                if roomy, let v = value.as(Double.self) {
                    AxisValueLabel { Text(Format.axis(v, unit: tile.unit, suffix: tile.suffix)) }
                        .font(.system(size: 8.5)).foregroundStyle(Theme.faint)
                }
            }
        }
        .chartPlotStyle { $0.clipped() }
        .chartOverlay { proxy in
            GeometryReader { plot in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            // Clamp to the data: a time past the last point would stretch the axis.
                            pointer = proxy.value(atX: location.x, as: Date.self).map {
                                min(max($0, xDomain.lowerBound), xDomain.upperBound)
                            }
                            hoverX = location.x / max(1, plot.size.width)
                        case .ended: pointer = nil
                        }
                    }
            }
        }
        .overlay {
            // Sized to the chart, never past it: the legend below would draw over it.
            if let hover, roomy, series.count > 1 {
                GeometryReader { plot in
                    let x = pointer == nil ? CGFloat(pinned.fraction ?? 0) : hoverX
                    tooltip(at: hover, rows: max(2, Int((plot.size.height - 37) / 15)))
                        .padding(.trailing, x < 0.5 ? 34 : 0)
                        .frame(width: plot.size.width, height: plot.size.height,
                               alignment: x < 0.5 ? .topTrailing : .topLeading)
                }
                .clipped()
            }
        }
        .transaction { $0.animation = nil }
    }

    /// The time axis spans exactly the data, so nothing drawn can widen it.
    private var xDomain: ClosedRange<Date> {
        let times = feed.series.flatMap { [$0.points.first?.time, $0.points.last?.time] }.compactMap { $0 }
        guard let start = times.min(), let end = times.max(), end > start else {
            let now = Date()
            return now.addingTimeInterval(-tile.range.seconds)...now
        }
        return start...end
    }

    private var xFormat: Date.FormatStyle {
        tile.range.seconds > 86_400 ? .dateTime.weekday(.abbreviated).hour() : .dateTime.hour().minute()
    }

    private var baseline: Double {
        if let min = tile.min { return min }
        let low = feed.series.flatMap { $0.points.map(\.value) }.min() ?? 0
        return low >= 0 && autoIncludesZero ? 0 : low
    }

    private var autoIncludesZero: Bool {
        [.bytes, .bytesPerSecond, .bitsPerSecond, .percent, .percentUnit, .short].contains(tile.unit)
    }

    private var yDomain: ClosedRange<Double> {
        let values = feed.series.flatMap { $0.points.map(\.value) }
        var low = tile.min ?? (values.min() ?? 0)
        var high = tile.max ?? (values.max() ?? 1)
        if tile.min == nil, autoIncludesZero, low >= 0 { low = 0 }
        if high <= low { high = low + (low == 0 ? 1 : abs(low) * 0.1) }
        if tile.max == nil { high += (high - low) * 0.08 }
        if tile.min == nil, !(autoIncludesZero && low == 0) { low -= (high - low) * 0.05 }
        return low...high
    }

    /// Every line at the hovered time, highest first; what doesn't fit is counted.
    private func tooltip(at time: Date, rows: Int) -> some View {
        let ranked = feed.series.enumerated()
            .map { (index: $0.offset, item: $0.element, value: hoverValue($0.element)) }
            .sorted { ($0.value ?? -.infinity) > ($1.value ?? -.infinity) }
        let shown = ranked.count > rows ? rows - 1 : ranked.count
        return VStack(alignment: .leading, spacing: 3) {
            Text(time, format: .dateTime.hour().minute()).font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.dim)
            ForEach(ranked.prefix(shown), id: \.item.id) { row in
                HStack(spacing: 5) {
                    Circle().fill(tile.accent.series(row.index)).frame(width: 5, height: 5)
                    Text(row.item.name).font(.system(size: 9.5)).foregroundStyle(Color.white.opacity(0.8)).lineLimit(1)
                    Spacer(minLength: 6)
                    Text(Format.value(row.value, unit: tile.unit, decimals: tile.decimals, suffix: tile.suffix))
                        .font(.system(size: 9.5, weight: .semibold)).monospacedDigit().foregroundStyle(.white)
                }
            }
            if shown < ranked.count {
                Text("+\(ranked.count - shown) more, see the legend").font(.system(size: 9)).foregroundStyle(Theme.faint)
            }
        }
        .padding(7)
        .frame(width: 200)
        .background(RoundedRectangle(cornerRadius: Theme.chrome(8), style: .continuous)
            .fill(Color(white: Theme.console ? 0.07 : 0.08).opacity(0.97)))
        .overlay(RoundedRectangle(cornerRadius: Theme.chrome(8), style: .continuous).strokeBorder(Theme.rim))
        .padding(4)
        .allowsHitTesting(false)
    }

    /// Name and value of each line on one row, following the hover crosshair.
    private var compactLegend: some View {
        HStack(spacing: 8) {
            ForEach(Array(feed.series.prefix(4).enumerated()), id: \.element.id) { index, item in
                HStack(spacing: 3) {
                    Circle().fill(tile.accent.series(index)).frame(width: 5, height: 5)
                    Text(item.name).foregroundStyle(Theme.dim)
                    Text(Format.value(hoverValue(item) ?? item.latest, unit: tile.unit, decimals: tile.decimals, suffix: tile.suffix))
                        .fontWeight(.semibold).monospacedDigit().foregroundStyle(Color.white.opacity(0.88))
                }
                .lineLimit(1)
                .layoutPriority(Double(4 - index))
            }
            if feed.series.count > 4 {
                Text("+\(feed.series.count - 4)").foregroundStyle(Theme.faint)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: dense ? 8.5 : 9.5))
        .minimumScaleFactor(0.75)
        .frame(height: dense ? 11 : 13)
    }

    /// Every line in columns; scrolls up and down when there are more rows than fit.
    private func legend(width: CGFloat, height: CGFloat) -> some View {
        let columns = max(1, min(feed.series.count, Int(width / 165)))
        let rows = Int((Double(feed.series.count) / Double(columns)).rounded(.up))
        let visible = min(rows, height >= 300 ? 6 : height >= 180 ? 4 : 2)
        let rowHeight: CGFloat = 14, spacing: CGFloat = 2
        return ScrollView(.vertical) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .leading), count: columns),
                      alignment: .leading, spacing: spacing) {
                ForEach(Array(feed.series.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 1.5).fill(tile.accent.series(index)).frame(width: 8, height: 3)
                        Text(item.name).foregroundStyle(Theme.dim).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(Format.value(hoverValue(item) ?? item.latest, unit: tile.unit, decimals: tile.decimals, suffix: tile.suffix))
                            .fontWeight(.semibold).monospacedDigit().foregroundStyle(Color.white.opacity(0.85))
                            .layoutPriority(1)
                    }
                    .font(.system(size: 9.5))
                    .frame(height: rowHeight)
                }
            }
        }
        .scrollIndicators(rows > visible ? .visible : .never)
        .frame(height: CGFloat(visible) * rowHeight + CGFloat(visible - 1) * spacing)
        .overlay(alignment: .bottomTrailing) {
            // Overlay scrollbars stay hidden until you scroll, so say there's more.
            if rows > visible {
                Text("\((rows - visible) * columns)+ more ⌄")
                    .font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Theme.dim)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(PillShape().fill(Color(white: 0.1).opacity(0.95)))
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Test-only: pins every graph's hover point (0 = left edge), since an offscreen
/// window gets no pointer. Nil in normal use.
@MainActor final class PinnedHover: ObservableObject {
    static let shared = PinnedHover()
    @Published var fraction: Double?
}
