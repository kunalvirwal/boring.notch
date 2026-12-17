// SPDX-License-Identifier: GPL-3.0-only
//
// The notch tab, the drop-down box, the tile grid with drag-to-move and
// drag-to-resize, the tile inspector and the settings panel.

import AppKit
import SwiftUI

// MARK: - Status

extension LinkStatus {
    var color: Color {
        switch self {
        case .online: Theme.live
        case .checking: Color(red: 0.45, green: 0.65, blue: 1)
        case .offline: Theme.bad
        case .failing: Theme.warn
        case .off, .unconfigured: Color.white.opacity(0.4)
        }
    }
}

struct StatusPill: View {
    @ObservedObject var store: HomelabStore
    var small = false

    var body: some View {
        let status = store.status
        Button {
            store.checkNow()
        } label: {
            if case .offline = status, let next = store.nextCheck {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = max(0, Int(next.timeIntervalSince(context.date).rounded(.up)))
                    badge(status, detail: seconds > 0 ? "retry \(seconds)s" : "checking")
                }
            } else {
                badge(status, detail: nil)
            }
        }
        .buttonStyle(.plain)
        .help(status.detail.map { $0 + "\nClick to check now." } ?? (status == .online ? "Connected" : "Click to check now"))
    }
}

extension StatusPill {
    /// The shared badge, so Homelab matches Agents and Webhook.
    private func badge(_ status: LinkStatus, detail: String?) -> some View {
        let tone: StatusBadgeTone = switch status {
        case .online: .live
        case .off, .unconfigured: .off
        case .checking: .pending
        case .offline: .warning
        case .failing: .error
        }
        return StatusBadge(label: status.label, tone: tone, detail: detail, compact: small)
    }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var tint: Color = Theme.dim
    var active = false
    var size: CGFloat = 22
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.45, weight: .bold))
                .foregroundStyle(active ? Color.black : tint)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: Theme.console ? max(4, size * 0.22) : size * 0.3, style: .continuous)
                    .fill(active ? Color.white.opacity(0.9) : Theme.fill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

struct AddMenu: View {
    let board: BoardID
    var size: CGFloat = 22
    let add: (TileKind, QueryTemplate?) -> Void

    var body: some View {
        Menu {
            Section("Blank") {
                ForEach(TileKind.allCases) { kind in
                    Button { add(kind, nil) } label: { Label(kind.title, systemImage: kind.symbol) }
                }
            }
            Section("From a template") {
                ForEach(TileKind.allCases) { kind in
                    Menu(kind.title) {
                        ForEach(QueryTemplate.all) { template in
                            Button(template.name) { add(kind, template) }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: size * 0.45, weight: .bold))
                .foregroundStyle(Theme.dim)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: Theme.console ? max(4, size * 0.22) : size * 0.3, style: .continuous).fill(Theme.fill))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Add a tile to the \(board.title.lowercased())")
    }
}

// MARK: - Board grid

struct BoardGrid: View {
    @ObservedObject var store: HomelabStore
    let board: BoardID
    /// A read-only re-flow of the board (the compact notch), instead of the stored one.
    var flow: Board?
    let editing: Bool
    /// Fixed row height (the box scrolls); nil fits the rows into the height (the notch).
    var cellHeight: CGFloat?
    var gap: CGFloat = 6
    var dense = false
    var onEdit: (UUID) -> Void = { _ in }

    @State private var drag: DragState?
    @State private var hovered: UUID?

    private struct DragState {
        let id: UUID
        let resizing: Bool
        let origin: GridRect
        var translation: CGSize
    }

    private var model: Board { flow ?? store.dashboard[board] }
    private var stale: Bool {
        switch store.status {
        case .offline, .failing, .off: true
        default: false
        }
    }

    var body: some View {
        if let cellHeight {
            GeometryReader { geo in grid(width: geo.size.width, height: nil) }
                .frame(height: height(rows: rowCount, cell: cellHeight))
        } else {
            GeometryReader { geo in grid(width: geo.size.width, height: geo.size.height) }
        }
    }

    private var rowCount: Int {
        if let rows = model.rows { return rows }
        let used = max(model.usedRows, drag.map { _ in model.usedRows + 1 } ?? 0)
        return max(used + (editing ? 1 : 0), editing ? 2 : 1)
    }

    private func height(rows: Int, cell: CGFloat) -> CGFloat { CGFloat(rows) * cell + CGFloat(max(0, rows - 1)) * gap }

    private func grid(width: CGFloat, height: CGFloat?) -> some View {
        let columns = model.columns
        let rows = rowCount
        let cellW = max(10, (width - gap * CGFloat(columns - 1)) / CGFloat(columns))
        let cellH = cellHeight ?? max(10, ((height ?? 100) - gap * CGFloat(rows - 1)) / CGFloat(rows))
        let metrics = Metrics(cellW: cellW, cellH: cellH, gap: gap)
        return ZStack(alignment: .topLeading) {
            if editing {
                ForEach(0..<(rows * columns), id: \.self) { index in
                    let rect = metrics.rect(GridRect(x: index % columns, y: index / columns, w: 1, h: 1))
                    RoundedRectangle(cornerRadius: Theme.cellRadius(dense), style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .background(RoundedRectangle(cornerRadius: Theme.cellRadius(dense), style: .continuous).fill(Color.white.opacity(0.015)))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
            if let drag, let candidate = candidate(drag, metrics) {
                let fits = model.fits(candidate, ignoring: drag.id)
                let rect = metrics.rect(candidate)
                RoundedRectangle(cornerRadius: Theme.radius(dense), style: .continuous)
                    .fill((fits ? Theme.live : Theme.bad).opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: Theme.radius(dense), style: .continuous)
                        .strokeBorder((fits ? Theme.live : Theme.bad).opacity(0.6), lineWidth: 1.2))
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
                    .animation(.easeOut(duration: 0.12), value: candidate)
            }
            ForEach(model.tiles) { tile in
                tileView(tile, metrics: metrics)
            }
            if model.tiles.isEmpty, !editing {
                VStack(spacing: 6) {
                    Image(systemName: "square.grid.2x2").font(.system(size: 16, weight: .medium))
                    Text("No tiles yet. Press Edit, then +.").font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(Theme.faint)
                .frame(width: width, height: height ?? metrics.cellH)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .coordinateSpace(name: "board-\(board.rawValue)")
    }

    private struct Metrics {
        let cellW: CGFloat
        let cellH: CGFloat
        let gap: CGFloat
        func rect(_ r: GridRect) -> CGRect {
            CGRect(x: CGFloat(r.x) * (cellW + gap), y: CGFloat(r.y) * (cellH + gap),
                   width: CGFloat(r.w) * cellW + CGFloat(r.w - 1) * gap,
                   height: CGFloat(r.h) * cellH + CGFloat(r.h - 1) * gap)
        }
    }

    private func candidate(_ drag: DragState, _ m: Metrics) -> GridRect? {
        let origin = m.rect(drag.origin)
        var r = drag.origin
        if drag.resizing {
            r.w = Int(((origin.width + drag.translation.width + m.gap) / (m.cellW + m.gap)).rounded())
            r.h = Int(((origin.height + drag.translation.height + m.gap) / (m.cellH + m.gap)).rounded())
            r.w = r.w.clamped(to: 1...(model.columns - r.x))
            r.h = max(1, r.h)
            if let rows = model.rows { r.h = min(r.h, rows - r.y) }
        } else {
            r.x = Int(((origin.minX + drag.translation.width) / (m.cellW + m.gap)).rounded())
            r.y = Int(((origin.minY + drag.translation.height) / (m.cellH + m.gap)).rounded())
            r.x = r.x.clamped(to: 0...(model.columns - r.w))
            r.y = max(0, r.y)
            if let rows = model.rows { r.y = min(r.y, rows - r.h) }
        }
        return r
    }

    private func tileView(_ tile: Tile, metrics: Metrics) -> some View {
        let active = drag?.id == tile.id ? drag : nil
        var rect = metrics.rect(tile.frame)
        if let active {
            if active.resizing {
                rect.size.width = max(metrics.cellW * 0.6, rect.width + active.translation.width)
                rect.size.height = max(metrics.cellH * 0.6, rect.height + active.translation.height)
            } else {
                rect.origin.x += active.translation.width
                rect.origin.y += active.translation.height
            }
        }
        let selected = editing && store.selection == tile.id
        return TileView(tile: tile, feed: store.feed(for: tile.id), stale: stale, dense: dense)
            .environment(\.tileStyle, store.tileStyle)
            .overlay {
                if editing {
                    RoundedRectangle(cornerRadius: Theme.radius(dense), style: .continuous)
                        .strokeBorder(selected ? tile.accent.color : Color.white.opacity(0.28),
                                      style: StrokeStyle(lineWidth: selected ? 1.5 : 1, dash: selected ? [] : [4, 3]))
                }
            }
            .overlay(alignment: .topTrailing) { if editing && (selected || hovered == tile.id) { editButtons(tile) } }
            .overlay(alignment: .bottomTrailing) {
                if editing && flow == nil && (selected || hovered == tile.id || active != nil) { resizeGrip(tile, metrics) }
            }
            .onHover { inside in
                if inside { hovered = tile.id } else if hovered == tile.id { hovered = nil }
            }
            .frame(width: rect.width, height: rect.height)
            // Hit area and gestures go before .offset, so they move with the tile.
            .contentShape(RoundedRectangle(cornerRadius: Theme.radius(dense), style: .continuous))
            .onTapGesture { if editing { store.selection = tile.id } }
            .simultaneousGesture(TapGesture(count: 2).onEnded { onEdit(tile.id) })
            .gesture(editing && flow == nil ? moveGesture(tile, metrics) : nil)
            .contextMenu { menu(tile) }
            .scaleEffect(active != nil && active?.resizing == false ? 1.03 : 1)
            .shadow(color: .black.opacity(active != nil ? (Theme.console ? 0.5 : 0.6) : 0),
                    radius: Theme.console ? 8 : 12, y: Theme.console ? 4 : 6)
            .offset(x: rect.minX, y: rect.minY)
            .zIndex(active != nil ? 10 : 0)
            .animation(active == nil ? .spring(response: 0.32, dampingFraction: 0.82) : nil, value: tile.frame)
    }

    private func moveGesture(_ tile: Tile, _ metrics: Metrics) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("board-\(board.rawValue)"))
            .onChanged { value in
                if drag == nil { store.selection = tile.id }
                drag = DragState(id: tile.id, resizing: false, origin: tile.frame, translation: value.translation)
            }
            .onEnded { _ in commit(metrics) }
    }

    private func resizeGesture(_ tile: Tile, _ metrics: Metrics) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("board-\(board.rawValue)"))
            .onChanged { value in
                if drag == nil { store.selection = tile.id }
                drag = DragState(id: tile.id, resizing: true, origin: tile.frame, translation: value.translation)
            }
            .onEnded { _ in commit(metrics) }
    }

    private func commit(_ metrics: Metrics) {
        guard let drag else { return }
        if let rect = candidate(drag, metrics), rect != drag.origin {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { _ = store.setFrame(drag.id, rect) }
        }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { self.drag = nil }
    }

    private func editButtons(_ tile: Tile) -> some View {
        let size: CGFloat = dense ? 15 : 18
        return HStack(spacing: 3) {
            chip("slider.horizontal.3", size: size, help: "Edit tile") { onEdit(tile.id) }
            chip("trash", size: size, help: "Delete tile", tint: Theme.bad) { store.delete(tile.id) }
        }
        .padding(dense ? 3 : 5)
    }

    private func resizeGrip(_ tile: Tile, _ metrics: Metrics) -> some View {
        let size: CGFloat = dense ? 14 : 17
        return Image(systemName: "arrow.down.right")
            .font(.system(size: size * 0.5, weight: .heavy))
            .foregroundStyle(Color.black)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.white.opacity(0.85)))
            .padding(dense ? 3 : 5)
            .contentShape(Rectangle().inset(by: -6))
            .gesture(resizeGesture(tile, metrics))
            .help("Drag to resize")
    }

    private func chip(_ symbol: String, size: CGFloat, help: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.5, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.black.opacity(0.75)))
                .overlay(Circle().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    @ViewBuilder
    private func menu(_ tile: Tile) -> some View {
        Button("Edit…") { onEdit(tile.id) }
        Button("Duplicate") { store.duplicate(tile.id) }
        Button("Copy to \(board.other.title)") { store.copy(tile.id, to: board.other) }
        Divider()
        Button("Delete", role: .destructive) { store.delete(tile.id) }
    }
}

// MARK: - Notch tab

struct NotchView: View {
    @ObservedObject var store: HomelabStore
    let compact: Bool
    let expand: (BoardID?, UUID?, Bool) -> Void

    // The look is a global SwiftUI can't see change, so rebuild when the style flips.
    var body: some View { content.id(store.tileStyle) }

    private var content: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 6) {
            header
            ZStack {
                if compact {
                    BoardGrid(store: store, board: .notch, flow: compactBoard, editing: false, gap: 5, dense: true,
                              onEdit: { expand(.notch, $0, true) })
                } else {
                    BoardGrid(store: store, board: .notch, editing: store.editing, gap: 6, dense: true,
                              onEdit: { expand(.notch, $0, true) })
                }
                banner
            }
        }
        .padding(.horizontal, compact ? 8 : 10)
        .padding(.top, compact ? 4 : 5)
        .padding(.bottom, compact ? 6 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { store.mount(.notch) }
        .onDisappear { store.unmount(.notch) }
    }

    /// Compact mode re-flows the notch tiles into three columns, in reading order.
    private var compactBoard: Board {
        var board = Board(columns: 3, rows: 2, tiles: store.dashboard.notch.tiles.sorted { ($0.y, $0.x) < ($1.y, $1.x) })
        board.pack()
        return board
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "server.rack").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Theme.dim)
            // Title and badge sized and placed like Agents and Webhook.
            Text("Homelab").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                .padding(.trailing, 2)
            StatusPill(store: store)
            Spacer(minLength: 4)
            if !compact {
                if store.editing {
                    AddMenu(board: .notch, size: 19) { kind, template in
                        if let id = store.add(kind, to: .notch, template: template) { expand(.notch, id, true) }
                    }
                    IconButton(symbol: "rectangle.compress.vertical", help: "Pack tiles", size: 19) { store.pack(.notch) }
                    Button("Done") { store.editing = false }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8).frame(height: 19)
                        .background(PillShape().fill(Color.white.opacity(0.9)))
                } else {
                    IconButton(symbol: "square.and.pencil", help: "Arrange tiles", size: 19) { store.editing = true }
                }
            }
            IconButton(symbol: "arrow.up.left.and.arrow.down.right", help: "Open the box (⌘E)", size: 19) {
                expand(.box, nil, false)
            }
            IconButton(symbol: "power", help: store.settings.enabled ? "Turn off: stop all requests" : "Turn on",
                       tint: store.settings.enabled ? Theme.live : Theme.dim, size: 19) {
                store.setEnabled(!store.settings.enabled)
            }
        }
        .frame(height: 19)
    }

    @ViewBuilder
    private var banner: some View {
        switch store.status {
        case .off:
            Banner(symbol: "power", title: "Homelab is off", message: "No requests are being sent.",
                   action: ("Turn on", { store.setEnabled(true) }))
        case .unconfigured:
            Banner(symbol: "link", title: "Connect your homelab",
                   message: "Add your Prometheus or Grafana URL in Settings → Extensions → Homelab.", action: nil)
        default:
            EmptyView()
        }
    }
}

struct Banner: View {
    let symbol: String
    let title: String
    let message: String
    let action: (String, () -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.dim)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                Text(message).font(.system(size: 10.5)).foregroundStyle(Theme.dim).fixedSize(horizontal: false, vertical: true)
            }
            if let action {
                Button(action.0, action: action.1)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(.black)
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(PillShape().fill(Color.white.opacity(0.9)))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: Theme.console ? 7 : 12, style: .continuous).fill(Color.black.opacity(0.82)))
        .overlay(RoundedRectangle(cornerRadius: Theme.console ? 7 : 12, style: .continuous).strokeBorder(Theme.rim))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.35))
    }
}

// MARK: - The box (drop-down)

struct BoxView: View {
    @ObservedObject var store: HomelabStore
    let close: () -> Void

    // The look is a global SwiftUI can't see change, so rebuild when the style flips.
    var body: some View { content.id(store.tileStyle) }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HStack(alignment: .top, spacing: 12) {
                Group {
                    if store.boxPage == .box {
                        BoxBoardPage(store: store)
                    } else {
                        NotchBoardPage(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                if store.editing {
                    Inspector(store: store)
                        .frame(width: 292)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.86), value: store.editing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "server.rack").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.dim)
            Text("Homelab").font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
            StatusPill(store: store)
            if let host = HomelabDefaults.validatedURL(store.settings.url)?.host {
                Text("\(store.settings.source.title) · \(host)").font(.system(size: 10.5)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer(minLength: 8)
            Picker("", selection: $store.boxPage) {
                Text("Box").tag(BoardID.box)
                Text("Notch").tag(BoardID.notch)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 130)
            .help("Which layout to show and edit")
            Spacer(minLength: 8)
            IconButton(symbol: "arrow.clockwise", help: "Refresh now (⌘R)") { store.refreshNow() }
            if store.editing {
                AddMenu(board: store.boxPage) { kind, template in
                    if let id = store.add(kind, to: store.boxPage, template: template) { store.selection = id }
                }
                IconButton(symbol: "rectangle.compress.vertical", help: "Pack tiles") { store.pack(store.boxPage) }
            }
            IconButton(symbol: store.tileStyle == .minimal ? "square.dashed" : "square",
                       help: store.tileStyle == .minimal ? "Minimal tiles: on. Click for cards." : "Minimal tiles: off. Click to drop tile backgrounds.",
                       active: store.tileStyle == .minimal) {
                store.tileStyle = store.tileStyle == .minimal ? .cards : .minimal
            }
            Button(store.editing ? "Done" : "Edit") { store.editing.toggle() }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(store.editing ? Color.black : .white)
                .padding(.horizontal, 11).frame(height: 22)
                .background(PillShape().fill(store.editing ? Color.white.opacity(0.9) : Theme.fillStrong))
                .keyboardShortcut("e", modifiers: [.command, .shift])
            IconButton(symbol: "power", help: store.settings.enabled ? "Turn off: stop all requests" : "Turn on",
                       tint: store.settings.enabled ? Theme.live : Theme.dim) {
                store.setEnabled(!store.settings.enabled)
            }
        }
    }
}

private struct BoxBoardPage: View {
    @ObservedObject var store: HomelabStore

    var body: some View {
        ZStack {
            ScrollView(.vertical) {
                BoardGrid(store: store, board: .box, editing: store.editing, cellHeight: 92, gap: 10,
                          onEdit: { id in store.editing = true; store.selection = id })
                    .padding(.bottom, 4)
            }
            .scrollIndicators(.automatic)
            switch store.status {
            case .off:
                Banner(symbol: "power", title: "Homelab is off", message: "No requests are being sent.",
                       action: ("Turn on", { store.setEnabled(true) }))
            case .unconfigured:
                Banner(symbol: "link", title: "Connect your homelab",
                       message: "Add your Prometheus or Grafana URL in Settings → Extensions → Homelab.", action: nil)
            default:
                EmptyView()
            }
        }
        .onAppear { store.mount(.box) }
        .onDisappear { store.unmount(.box) }
    }
}

/// The notch layout at its real size, editable from the roomier box.
private struct NotchBoardPage: View {
    @ObservedObject var store: HomelabStore

    var body: some View {
        GeometryReader { geo in page(width: min(578, geo.size.width)) }
            .onAppear { store.mount(.notch) }
            .onDisappear { store.unmount(.notch) }
    }

    private func page(width: CGFloat) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 0) {
                BoardGrid(store: store, board: .notch, editing: store.editing, gap: 6, dense: true,
                          onEdit: { id in store.editing = true; store.selection = id })
                    .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 10)
            }
            // The notch tab's grid area: 558 × 146 points inside a 640-point open notch.
            .frame(width: width, height: 164)
            .background(UnevenRoundedRectangle(bottomLeadingRadius: 22, bottomTrailingRadius: 22, style: .continuous).fill(.black))
            .overlay(UnevenRoundedRectangle(bottomLeadingRadius: 22, bottomTrailingRadius: 22, style: .continuous)
                .strokeBorder(Theme.hairline))
            HStack(spacing: 18) {
                Stepper(value: Binding(get: { store.dashboard.notch.columns },
                                       set: { store.setNotchGrid(columns: $0, rows: store.dashboard.notch.rows ?? 2) }),
                        in: Dashboard.notchColumnRange) {
                    Text("\(store.dashboard.notch.columns) columns").font(.system(size: 11)).foregroundStyle(Theme.dim)
                }
                Stepper(value: Binding(get: { store.dashboard.notch.rows ?? 2 },
                                       set: { store.setNotchGrid(columns: store.dashboard.notch.columns, rows: $0) }),
                        in: Dashboard.notchRowRange) {
                    Text("\(store.dashboard.notch.rows ?? 2) rows").font(.system(size: 11)).foregroundStyle(Theme.dim)
                }
            }
            .controlSize(.small)
            Text(store.editing ? "Drag tiles to move them, pull the corner to resize, double-click to edit."
                               : "This is the Homelab tab in the notch. Press Edit to arrange it.")
                .font(.system(size: 10.5)).foregroundStyle(Theme.faint)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }
}

// MARK: - Inspector

struct Inspector: View {
    @ObservedObject var store: HomelabStore

    var body: some View {
        Group {
            if let id = store.selection, let tile = store.binding(id) {
                TileEditor(store: store, tile: tile, feed: store.feed(for: id)).id(id)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "cursorarrow.click.2").font(.system(size: 22, weight: .light))
                    Text("Select a tile to edit it.\nDrag to move, pull the corner to resize.")
                        .multilineTextAlignment(.center)
                        .font(.system(size: 11.5))
                }
                .foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(RoundedRectangle(cornerRadius: Theme.console ? 7 : 14, style: .continuous).fill(Theme.console ? Theme.surface : Color.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: Theme.console ? 7 : 14, style: .continuous).strokeBorder(Theme.rim))
    }
}

private struct TileEditor: View {
    @ObservedObject var store: HomelabStore
    @Binding var tile: Tile
    @ObservedObject var feed: TileFeed

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                field("Title") {
                    TextField("CPU usage", text: $tile.title).textFieldStyle(.plain).modifier(Boxed())
                }
                Picker("", selection: Binding(get: { tile.kind }, set: { kind in
                    tile.kind = kind
                    if kind == .gauge, tile.max == nil, tile.unit == .percent { tile.min = 0; tile.max = 100 }
                })) {
                    ForEach(TileKind.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()

                field("PromQL") {
                    VStack(alignment: .leading, spacing: 5) {
                        CodeEditor(text: $tile.query)
                            .frame(height: 78)
                            .padding(4)
                            .background(RoundedRectangle(cornerRadius: Theme.console ? 4 : 7, style: .continuous).fill(Color.black.opacity(0.45)))
                            .overlay(RoundedRectangle(cornerRadius: Theme.console ? 4 : 7, style: .continuous).strokeBorder(Theme.rim))
                        HStack(spacing: 6) {
                            Button { store.refresh(tile.id) } label: {
                                Label("Run", systemImage: "play.fill").font(.system(size: 10.5, weight: .semibold))
                            }
                            .buttonStyle(.plain).foregroundStyle(.black)
                            .padding(.horizontal, 8).frame(height: 20)
                            .background(PillShape().fill(tile.accent.color))
                            Menu("Templates") {
                                ForEach(QueryTemplate.all) { template in
                                    Button(template.name) { store.apply(template: template, to: tile.id) }
                                }
                            }
                            .menuStyle(.borderlessButton).fixedSize()
                            .font(.system(size: 10.5))
                            Spacer()
                        }
                        result
                    }
                }

                if tile.kind == .series {
                    field("Legend", note: "Use {{label}}, e.g. {{instance}}") {
                        TextField("{{instance}}", text: $tile.legend).textFieldStyle(.plain)
                            .font(.system(size: 11.5, design: .monospaced)).modifier(Boxed())
                    }
                }

                HStack(spacing: 10) {
                    field("Unit") {
                        Picker("", selection: $tile.unit) {
                            ForEach(MetricUnit.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                    }
                    field("Decimals") {
                        Picker("", selection: $tile.decimals) {
                            Text("Auto").tag(Int?.none)
                            ForEach(0..<5) { Text("\($0)").tag(Int?.some($0)) }
                        }
                        .labelsHidden().frame(width: 72)
                    }
                }
                if tile.unit == .custom {
                    field("Suffix") { TextField("req/s", text: $tile.suffix).textFieldStyle(.plain).modifier(Boxed()) }
                }

                if tile.kind == .stat {
                    Toggle("Sparkline", isOn: $tile.sparkline).toggleStyle(.switch).controlSize(.mini)
                        .font(.system(size: 11))
                }
                if tile.wantsRange {
                    field("Time range", note: "Up to \(store.settings.history.title), the History setting.") {
                        Picker("", selection: Binding(get: { tile.range.capped(to: store.settings.history) },
                                                      set: { tile.range = $0 })) {
                            ForEach(TimeRange.upTo(store.settings.history)) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.menu).labelsHidden()
                    }
                }
                if tile.kind != .stat {
                    HStack(spacing: 10) {
                        field("Min") { NumberField(value: $tile.min, prompt: "auto") }
                        field("Max") { NumberField(value: $tile.max, prompt: "auto") }
                    }
                }
                HStack(spacing: 10) {
                    field("Warning at") { NumberField(value: $tile.warn, prompt: "none") }
                    field("Critical at") { NumberField(value: $tile.critical, prompt: "none") }
                }
                Toggle("Lower values are worse", isOn: $tile.lowerIsWorse).toggleStyle(.switch).controlSize(.mini)
                    .font(.system(size: 11))

                field("Colour") {
                    HStack(spacing: 5) {
                        ForEach(Accent.allCases) { accent in
                            Circle().fill(accent.color).frame(width: 15, height: 15)
                                .overlay(Circle().strokeBorder(.white, lineWidth: tile.accent == accent ? 2 : 0))
                                .shadow(color: accent.color.opacity(tile.accent == accent ? 0.7 : 0), radius: Theme.glow(4))
                                .onTapGesture { tile.accent = accent }
                                .help(accent.rawValue.capitalized)
                        }
                    }
                }

                field("Size", note: "Or drag the tile's corner") {
                    HStack(spacing: 12) {
                        Stepper("\(tile.w) wide", value: sizeBinding(\.w), in: 1...16).font(.system(size: 11))
                        Stepper("\(tile.h) high", value: sizeBinding(\.h), in: 1...8).font(.system(size: 11))
                    }
                    .controlSize(.small)
                }

                Divider().overlay(Theme.hairline)
                HStack(spacing: 8) {
                    smallButton("Duplicate", "plus.square.on.square") { store.selection = store.duplicate(tile.id) }
                    if let board = store.board(of: tile.id) {
                        smallButton("Copy to \(board.other.title)", "arrow.right.square") { store.copy(tile.id, to: board.other) }
                    }
                    Spacer()
                    smallButton("Delete", "trash", tint: Theme.bad) { store.delete(tile.id) }
                }
            }
            .padding(12)
        }
        .scrollIndicators(.never)
    }

    private func sizeBinding(_ key: WritableKeyPath<Tile, Int>) -> Binding<Int> {
        Binding(get: { tile[keyPath: key] }, set: { value in
            var copy = tile
            copy[keyPath: key] = value
            _ = store.setFrame(tile.id, copy.frame)
        })
    }

    @ViewBuilder
    private var result: some View {
        HStack(spacing: 5) {
            if feed.loading {
                ProgressView().controlSize(.mini)
                Text("Querying…")
            } else if let error = feed.error {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.bad)
                Text(error).foregroundStyle(Theme.bad).lineLimit(3)
            } else if let updated = feed.updated {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.live)
                Text("\(feed.seriesCount) series · \(Format.value(feed.value, unit: tile.unit, decimals: tile.decimals, suffix: tile.suffix)) · \(Format.ago(updated))")
            } else if store.status != .online {
                Image(systemName: "wifi.slash")
                Text("Runs when the server is reachable")
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(Theme.dim)
        .textSelection(.enabled)
    }

    private func field<Content: View>(_ label: String, note: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.system(size: 9, weight: .semibold)).tracking(0.5).foregroundStyle(Theme.faint)
            content()
            if let note { Text(note).font(.system(size: 9.5)).foregroundStyle(Theme.faint) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func smallButton(_ title: String, _ symbol: String, tint: Color = Theme.dim, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.system(size: 10.5, weight: .medium)).foregroundStyle(tint)
        }
        .buttonStyle(.plain)
    }
}

/// A plain-text code box: no smart quotes, smart dashes, autocorrect or
/// spelling, which all break PromQL. (SwiftUI's TextEditor can't turn them off.)
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.drawsBackground = false
        view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textColor = .white
        view.insertionPointColor = .white
        view.textContainerInset = NSSize(width: 0, height: 2)
        view.string = text
        view.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        let selection = view.selectedRanges
        view.string = text
        view.selectedRanges = selection.filter { $0.rangeValue.upperBound <= (text as NSString).length }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }
}

private struct Boxed: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 12))
            .padding(.horizontal, 8).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: Theme.console ? 4 : 7, style: .continuous).fill(Color.black.opacity(0.45)))
            .overlay(RoundedRectangle(cornerRadius: Theme.console ? 4 : 7, style: .continuous).strokeBorder(Theme.rim))
    }
}

/// An optional number: empty means nil.
private struct NumberField: View {
    @Binding var value: Double?
    let prompt: String
    @State private var text = ""

    var body: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.plain).monospacedDigit()
            .modifier(Boxed())
            .onAppear { text = value.map { Format.number($0, nil).replacingOccurrences(of: ",", with: "") } ?? "" }
            .onChange(of: text) { _, new in
                let trimmed = new.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { value = nil } else if let number = Double(trimmed) { value = number }
            }
    }
}

// MARK: - Settings

struct HomelabSettings: View {
    @ObservedObject var store: HomelabStore
    @State private var draft = HomelabDefaults.load()
    @State private var token = ""
    @State private var password = ""
    @State private var hasToken = !Secrets.get("token").isEmpty
    @State private var hasPassword = !Secrets.get("password").isEmpty
    @State private var testing = false
    @State private var testResult: (ok: Bool, message: String)?
    @State private var datasources: [(uid: String, name: String)] = []
    @State private var datasourceError: String?
    @State private var check = ""
    @State private var refresh = ""
    @State private var timeout = ""
    @State private var copied = false
    @State private var importError: String?
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Homelab").font(.title3.weight(.semibold))
                Text("Prometheus metrics as stat, gauge and graph tiles in the notch and the box. Prometheus does the maths; this only asks for what's on screen.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            section("Status") {
                row("Enabled", note: "Off sends no requests at all, not even the reachability check.") {
                    Toggle("", isOn: Binding(get: { store.settings.enabled }, set: { store.setEnabled($0); draft.enabled = $0 }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                Divider()
                row("Server") {
                    HStack(spacing: 6) {
                        Circle().fill(store.status.color).frame(width: 7, height: 7)
                        Text(statusText).foregroundStyle(.secondary).lineLimit(2).truncationMode(.tail)
                        Button("Check now") { store.checkNow() }.controlSize(.small)
                            .disabled(store.status == .off || store.status == .unconfigured)
                    }
                }
                Divider()
                row("Last check") {
                    Text("\(Format.ago(store.lastCheck)) · \(store.requestCount) requests since launch").foregroundStyle(.secondary)
                }
            }

            section("Connection") {
                row("Source") {
                    Picker("", selection: $draft.source) {
                        ForEach(SourceKind.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 200)
                }
                Divider()
                row("URL", note: draft.source == .prometheus ? "For example http://10.0.0.5:9090 or https://prometheus.lab"
                                                             : "Grafana's address, for example https://grafana.lab") {
                    TextField("", text: $draft.url, prompt: Text(draft.source == .prometheus ? "http://prometheus:9090" : "https://grafana:3000"))
                        .textFieldStyle(.roundedBorder).frame(width: 260)
                }
                if draft.source == .grafana {
                    Divider()
                    row("Datasource UID", error: datasourceError,
                        note: "Queries go through Grafana's proxy to this Prometheus datasource.") {
                        TextField("", text: $draft.datasourceUID, prompt: Text("prometheus"))
                            .textFieldStyle(.roundedBorder).frame(width: 160)
                        Menu("Find") {
                            if datasources.isEmpty { Text("Press Find to list datasources") }
                            ForEach(datasources, id: \.uid) { item in
                                Button("\(item.name) (\(item.uid))") { draft.datasourceUID = item.uid }
                            }
                        } primaryAction: {
                            Task { await findDatasources() }
                        }
                        .fixedSize()
                    }
                }
                Divider()
                row("Authentication", note: draft.source == .grafana ? "Use a Grafana service account token (Viewer)." : nil) {
                    Picker("", selection: $draft.auth) {
                        ForEach(AuthKind.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().frame(width: 180)
                }
                if draft.auth == .bearer {
                    Divider()
                    row("Token", note: "Saved in your Keychain.") {
                        SecureField("", text: $token, prompt: Text(hasToken ? "•••••• saved" : "token"))
                            .textFieldStyle(.roundedBorder).frame(width: 240)
                    }
                }
                if draft.auth == .basic {
                    Divider()
                    row("Username") {
                        TextField("", text: $draft.username).textFieldStyle(.roundedBorder).frame(width: 200)
                    }
                    Divider()
                    row("Password", note: "Saved in your Keychain.") {
                        SecureField("", text: $password, prompt: Text(hasPassword ? "•••••• saved" : "password"))
                            .textFieldStyle(.roundedBorder).frame(width: 200)
                    }
                }
                Divider()
                row("Allow self-signed certificate", note: "Only for https servers you run yourself.") {
                    Toggle("", isOn: $draft.allowSelfSigned).toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                HStack(spacing: 8) {
                    if let testResult {
                        Image(systemName: testResult.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundStyle(testResult.ok ? .green : .red)
                        Text(testResult.message).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    if testing { ProgressView().controlSize(.small) }
                    Button("Test") { Task { await runTest() } }.disabled(testing)
                    Button("Save") { saveConnection() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!connectionDirty)
                }
                .padding(.top, 8)
            }

            section("Appearance") {
                Toggle(isOn: Binding(get: { store.tileStyle == .minimal },
                                     set: { store.tileStyle = $0 ? .minimal : .cards })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Minimal tiles")
                        Text("No tile backgrounds: only graph lines and the area under them, gauge arcs and warning colours carry colour.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)
            }

            section("Polling") {
                row("Check reachability every", note: "While the server is unreachable (VPN down), only this one small check runs. 5 – 3600 s.") {
                    numberField($check, width: 56) { applyIntervals() }
                    Text("sec").foregroundStyle(.secondary)
                }
                Divider()
                row("Refresh metrics every", note: "Only while the Homelab tab or the box is on screen. 5 – 3600 s.") {
                    numberField($refresh, width: 56) { applyIntervals() }
                    Text("sec").foregroundStyle(.secondary)
                }
                Divider()
                row("Keep history for",
                    note: "Graphs and sparklines never ask for or hold more than this. Less history means smaller responses and less memory.") {
                    Picker("", selection: Binding(get: { store.settings.history }, set: { value in
                        var new = store.settings
                        new.history = value
                        store.apply(new, token: nil, password: nil)
                    })) {
                        ForEach(TimeRange.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().frame(width: 130)
                }
                Divider()
                row("Connect timeout", note: "How long to wait before calling the server unreachable. 1 – 30 s.") {
                    numberField($timeout, width: 56) { applyIntervals() }
                    Text("sec").foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Apply") { applyIntervals() }.disabled(!intervalsDirty)
                }
                .padding(.top, 6)
            }

            section("Dashboard") {
                row("Notch grid") {
                    Stepper("\(store.dashboard.notch.columns) columns", value: Binding(
                        get: { store.dashboard.notch.columns },
                        set: { store.setNotchGrid(columns: $0, rows: store.dashboard.notch.rows ?? 2) }), in: Dashboard.notchColumnRange)
                    Stepper("\(store.dashboard.notch.rows ?? 2) rows", value: Binding(
                        get: { store.dashboard.notch.rows ?? 2 },
                        set: { store.setNotchGrid(columns: store.dashboard.notch.columns, rows: $0) }), in: Dashboard.notchRowRange)
                }
                Divider()
                row("Tiles") {
                    Text("\(store.dashboard.notch.tiles.count) in the notch · \(store.dashboard.box.tiles.count) in the box")
                        .foregroundStyle(.secondary)
                }
                Divider()
                HStack(spacing: 8) {
                    Button(copied ? "Copied" : "Export to Clipboard") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(HomelabDefaults.exportJSON(store.dashboard), forType: .string)
                        copied = true
                        Task { @MainActor in try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    }
                    Button("Import from Clipboard") {
                        guard let text = NSPasteboard.general.string(forType: .string),
                              let dashboard = HomelabDefaults.importJSON(text) else {
                            importError = "The clipboard doesn't hold a Homelab dashboard"
                            return
                        }
                        importError = nil
                        store.replace(with: dashboard)
                    }
                    Spacer()
                    Button("Reset…", role: .destructive) { confirmReset = true }
                }
                .padding(.vertical, 7)
                if let importError { Text(importError).font(.caption).foregroundStyle(.red) }
                Text("Edit tiles from the box: open the notch, choose Homelab, press ⌘E, then Edit.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: loadFields)
        .confirmationDialog("Replace both layouts with the sample dashboard?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { store.replace(with: .sample) }
        }
    }

    private var statusText: String {
        if let detail = store.status.detail { return "\(store.status.label): \(detail)" }
        if store.status == .online, let version = store.serverVersion { return "Live · Prometheus \(version)" }
        return store.status.label
    }

    private var connectionDirty: Bool {
        var current = store.settings
        current.enabled = draft.enabled
        current.checkInterval = draft.checkInterval
        current.refreshInterval = draft.refreshInterval
        current.timeout = draft.timeout
        return current != draft || !token.isEmpty || !password.isEmpty
    }

    private var intervalsDirty: Bool {
        Int(check) != store.settings.checkInterval || Int(refresh) != store.settings.refreshInterval
            || Int(timeout) != store.settings.timeout
    }

    private func loadFields() {
        draft = store.settings
        check = String(store.settings.checkInterval)
        refresh = String(store.settings.refreshInterval)
        timeout = String(store.settings.timeout)
    }

    private func saveConnection() {
        var new = store.settings
        new.source = draft.source
        new.url = draft.url
        new.datasourceUID = draft.datasourceUID
        new.auth = draft.auth
        new.username = draft.username
        new.allowSelfSigned = draft.allowSelfSigned
        store.apply(new, token: token.isEmpty ? nil : token, password: password.isEmpty ? nil : password)
        if !token.isEmpty { hasToken = true }
        if !password.isEmpty { hasPassword = true }
        token = ""
        password = ""
        draft = store.settings
    }

    private func applyIntervals() {
        var new = store.settings
        new.checkInterval = (Int(check.trimmingCharacters(in: .whitespaces)) ?? new.checkInterval).clamped(to: ConnectionSettings.checkRange)
        new.refreshInterval = (Int(refresh.trimmingCharacters(in: .whitespaces)) ?? new.refreshInterval).clamped(to: ConnectionSettings.refreshRange)
        new.timeout = (Int(timeout.trimmingCharacters(in: .whitespaces)) ?? new.timeout).clamped(to: ConnectionSettings.timeoutRange)
        store.apply(new, token: nil, password: nil)
        loadFields()
    }

    private var effectiveToken: String { token.isEmpty ? (draft.auth == .bearer ? Secrets.get("token") : "") : token }
    private var effectivePassword: String { password.isEmpty ? (draft.auth == .basic ? Secrets.get("password") : "") : password }

    private func runTest() async {
        testing = true
        testResult = nil
        testResult = await store.test(draft, token: effectiveToken, password: effectivePassword)
        testing = false
    }

    private func findDatasources() async {
        do {
            datasources = try await store.grafanaDatasources(draft, token: effectiveToken, password: effectivePassword)
            datasourceError = datasources.isEmpty ? "No Prometheus datasources found" : nil
            if datasources.count == 1 { draft.datasourceUID = datasources[0].uid }
        } catch let error as PromError {
            datasourceError = error.message
        } catch {
            datasourceError = error.localizedDescription
        }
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

    private func numberField(_ text: Binding<String>, width: CGFloat, submit: @escaping () -> Void) -> some View {
        TextField("", text: text)
            .labelsHidden().textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing).monospacedDigit()
            .frame(width: width)
            .onSubmit(submit)
    }
}
