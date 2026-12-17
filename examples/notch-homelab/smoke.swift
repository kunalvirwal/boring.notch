// Loads the built Homelab bundle through the host's real ExtensionRuntime,
// points it at a fake Prometheus on 127.0.0.1, and checks that it queries
// only what is on screen, stops querying when the server goes away (only the
// reachability check runs), sends nothing when turned off, and recovers.
// Also unit-checks the model (formatting, PromQL parsing, grid packing) and
// renders the notch tab, the box, edit mode and the offline state.

import AppKit
import Foundation
import Network
import SwiftUI

private enum SmokeFailure: Error { case failed(String) }

private let fakePort: UInt16 = 47_993
private let prefix = "dev.kunalvirwal.notch-homelab."
private let test = "dev.kunalvirwal.notch-homelab.test."

@main
struct HomelabSmoke {
    @MainActor
    static func main() throws {
        setvbuf(stdout, nil, _IONBF, 0)
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard CommandLine.arguments.count == 3 else { throw SmokeFailure.failed("usage: smoke <bundle> <render-dir>") }
        let bundle = URL(fileURLWithPath: CommandLine.arguments[1])
        let renders = URL(fileURLWithPath: CommandLine.arguments[2])
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)

        try unitChecks()

        let fake = FakePrometheus(port: fakePort)
        try fake.start()
        try require(waitFor { fake.listening }, "fake Prometheus listens")

        let defaults = UserDefaults.standard
        let keys = ["enabled", "source", "url", "datasourceUID", "auth", "username", "allowSelfSigned",
                    "checkInterval", "refreshInterval", "timeout", "history", "dashboard"]
        keys.forEach { defaults.removeObject(forKey: prefix + $0) }
        defaults.set("http://127.0.0.1:\(fakePort)", forKey: prefix + "url")
        defaults.set(5, forKey: prefix + "checkInterval")
        defaults.set(5, forKey: prefix + "refreshInterval")
        defaults.set(2, forKey: prefix + "timeout")
        defer { keys.forEach { defaults.removeObject(forKey: prefix + $0) } }

        let runtime = try ExtensionRuntime(url: bundle) { _, name, value in
            guard let name else { return }
            let text = String(cString: name)
            MainActor.assumeIsolated { SmokeLog.commands.append("\(text)=\(Int(value))") }
        }
        try require(runtime.manifest.capabilities == ["tabs"], "manifest declares tabs only")
        runtime.send(snapshot: Data("{}".utf8))
        try settle(0.3)
        try require(SmokeLog.commands.contains("presentation.active=0"), "opts out of media snapshots")

        let tabs = try runtime.tabSnapshot()
        try require(tabs.tabs.first?.supports(.expanded) == true && tabs.tabs.first?.supports(.compact) == true,
                    "tab offers regular, compact and the box")
        try require(tabs.tabs.first?.shortcuts.map(\.displayString) == ["⌘E", "⌘R"], "tab declares ⌘E and ⌘R")
        runtime.send(event: "tab.shortcut:homelab:expand")
        try settle(0.1)
        try require(SmokeLog.commands.contains("tab.expand:homelab=1"), "⌘E opens the box")

        // Nothing on screen: only the reachability check.
        try require(waitFor(seconds: 4) { fake.count(path: "/api/v1/query", query: "1") >= 1 }, "reachability check runs on load")
        try settle(1.5)
        try require(fake.metricRequests == 0, "no metric queries while no tile is on screen")

        // Show the notch tab: its tiles are queried.
        let notch = try Host(runtime, .regular, CGSize(width: 578, height: 184))
        try require(waitFor(seconds: 5) { fake.count(path: "/api/v1/query_range") >= 3 && fake.metricRequests >= 6 },
                    "notch tiles are queried once visible")
        try require(fake.widestRange <= 1_800 && fake.widestRange > 0, "never asks for more than 30 minutes by default (\(Int(fake.widestRange)) s)")
        try require(fake.finestStep >= 15, "steps no finer than 15 s (\(Int(fake.finestStep)) s)")
        let firstRound = fake.metricRequests
        try require(firstRound <= 7, "one request per distinct notch query (\(firstRound))")
        try settle(1.2)
        try notch.capture(to: renders.appendingPathComponent("1-notch.png"))
        try capture(runtime, .compact, CGSize(width: 336, height: 132), to: renders.appendingPathComponent("2-notch-compact.png"))

        // The box.
        let box = try Host(runtime, .expanded, CGSize(width: 836, height: 520), background: NSColor(calibratedWhite: 0.11, alpha: 1))
        try require(waitFor(seconds: 5) { fake.count(path: "/api/v1/query_range") >= 7 }, "box tiles are queried when the box opens")
        try settle(1.2)
        try box.capture(to: renders.appendingPathComponent("3-box.png"))
        runtime.send(event: test + "style:minimal")
        try settle(0.6)
        try box.capture(to: renders.appendingPathComponent("3m-box-minimal.png"))
        try notch.capture(to: renders.appendingPathComponent("1m-notch-minimal.png"))
        runtime.send(event: test + "style:cards")
        try settle(0.3)
        runtime.send(event: test + "hover:0.3")
        try settle(0.5)
        try box.capture(to: renders.appendingPathComponent("3b-box-hover.png"))
        runtime.send(event: test + "hover:1.4")
        try settle(0.5)
        try box.capture(to: renders.appendingPathComponent("3c-box-hover-past-end.png"))
        runtime.send(event: test + "hover:off")
        runtime.send(event: test + "edit")
        try settle(0.8)
        // Click tiles with real mouse events at their grid positions (box: 6 columns of
        // 80.3 × 92 pt with 10 pt gaps beside the 292 pt inspector; notch: 6 × 2 cells of 88 × 70).
        func selected() -> String {
            runtime.send(event: test + "report")
            let value = UserDefaults.standard.string(forKey: test + "selected") ?? ""
            return String(value.split(separator: "@").first ?? "")
        }
        func selectedCell() -> String {
            runtime.send(event: test + "report")
            return String((UserDefaults.standard.string(forKey: test + "selected") ?? "").split(separator: "@").last ?? "")
        }
        defer { UserDefaults.standard.removeObject(forKey: test + "selected") }
        let boxTop: CGFloat = 36, cellW: CGFloat = 80.33, step: CGFloat = 90.33
        for (title, x, y) in [("Targets up", 3 * step + cellW / 2, boxTop + 46),
                              ("Load (1m)", 4 * step + cellW / 2, boxTop + 46),
                              ("Memory by host", 3 * step + 130, boxTop + 102 + 97)] {
            box.click(at: CGPoint(x: x, y: y))
            try require(waitFor(seconds: 2) { selected() == title }, "clicking “\(title)” in the box selects it (got “\(selected())”)")
        }
        notch.click(at: CGPoint(x: 10 + 5 * 94 + 44, y: 30 + 76 + 35))
        try require(waitFor(seconds: 2) { selected() == "Uptime" }, "clicking a tile in the notch selects it (got “\(selected())”)")
        // Drag: free the cell under "Targets up" in the notch, then drag it down into it.
        runtime.send(event: test + "delete:Uptime")
        try settle(0.4)
        let targets = CGPoint(x: 10 + 5 * 94 + 44, y: 30 + 35)
        notch.drag(from: targets, to: CGPoint(x: targets.x, y: targets.y + 76))
        try require(waitFor(seconds: 2) { selected() == "Targets up" && selectedCell() == "5,1" },
                    "dragging a tile moves it to the empty cell (at \(selectedCell()))")
        runtime.send(event: test + "page-notch")
        try settle(0.8)
        try box.capture(to: renders.appendingPathComponent("10-after-drag.png"))
        runtime.send(event: test + "page-box")
        runtime.send(event: test + "select")
        try settle(0.6)
        guard let editor = box.textViews().first(where: { $0.string.contains("node_cpu") }) else {
            throw SmokeFailure.failed("query editor in the inspector")
        }
        try require(!editor.isAutomaticQuoteSubstitutionEnabled && !editor.isAutomaticDashSubstitutionEnabled,
                    "query editor has smart quotes and dashes off")
        editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        editor.insertText("\"x\" -- 'y'", replacementRange: editor.selectedRange())
        try require(editor.string.hasSuffix("\"x\" -- 'y'"), "typed quotes stay straight")
        editor.undoManager?.undo()
        editor.string = editor.string.replacingOccurrences(of: "\"x\" -- 'y'", with: "")
        editor.didChangeText()
        try settle(0.8)
        try box.capture(to: renders.appendingPathComponent("4-box-edit.png"))
        runtime.send(event: test + "page-notch")
        try settle(1.0)
        try box.capture(to: renders.appendingPathComponent("5-box-notch-layout.png"))
        try notch.capture(to: renders.appendingPathComponent("6-notch-edit.png"))
        runtime.send(event: test + "done")
        runtime.send(event: test + "page-box")
        box.close()
        try settle(0.3)

        // Steady refresh: about one round per refresh interval, not more.
        fake.reset()
        try settle(5.6)
        let perRound = fake.metricRequests
        try require((5...14).contains(perRound), "one refresh round per 5 s interval (\(perRound) requests)")

        // History is configurable: 5 minutes caps every range at 300 s.
        runtime.send(event: test + "history:5m")
        fake.reset()
        try require(waitFor(seconds: 4) { fake.count(path: "/api/v1/query_range") >= 3 }, "History change refetches at once")
        try require(fake.widestRange <= 300, "History 5m caps ranges at 300 s (\(Int(fake.widestRange)) s)")
        runtime.send(event: test + "history:30m")
        try settle(1.5)

        // A blip: one dropped connection is double-checked and never shows Offline.
        func status() -> String {
            runtime.send(event: test + "report")
            return UserDefaults.standard.string(forKey: test + "status") ?? ""
        }
        try require(waitFor(seconds: 3) { status() == "Live" }, "live before the blip (\(status()))")
        fake.dropNext = 1
        runtime.send(event: test + "check")
        var sawOffline = false
        let blipEnd = Date().addingTimeInterval(4)
        while Date() < blipEnd {
            if status() != "Live" { sawOffline = true }
            try settle(0.1)
        }
        try require(!sawOffline && status() == "Live", "one dropped connection stays Live (now \(status()))")
        try require(fake.dropNext == 0, "the blip happened")

        // VPN down: the server drops every connection.
        fake.mode = .drop
        runtime.send(event: test + "check")
        try settle(1.0)
        fake.reset()
        try settle(11)
        let offlineTotal = fake.total
        print("    offline window saw: \(fake.log)")
        try require(fake.metricRequests == 0, "no metric queries while unreachable")
        try require((1...3).contains(offlineTotal), "only the 5 s reachability check while unreachable (\(offlineTotal) in 11 s)")
        try require(status() == "Offline", "a real outage shows Offline (\(status()))")
        try notch.capture(to: renders.appendingPathComponent("7-notch-offline.png"))

        // VPN back: the next check brings it back and tiles refresh.
        fake.mode = .up
        fake.reset()
        try require(waitFor(seconds: 7) { fake.metricRequests > 0 }, "queries resume when the server is reachable again")

        // Power off: nothing at all.
        runtime.send(event: test + "off")
        try settle(0.5)
        fake.reset()
        try settle(6)
        try require(fake.total == 0, "turned off: no requests at all")
        try notch.capture(to: renders.appendingPathComponent("8-notch-off.png"))

        // On again but hidden: reachability checks only.
        notch.close()
        try settle(0.3)
        runtime.send(event: test + "on")
        fake.reset()
        try settle(6)
        try require(fake.total >= 1 && fake.metricRequests == 0, "hidden: reachability check only (\(fake.total))")

        try capture(settings: runtime, to: renders.appendingPathComponent("9-settings.png"))

        fake.stop()
        print("renders in \(renders.path)")
        print("PASS")
    }

    // MARK: Unit checks against the model source

    @MainActor
    static func unitChecks() throws {
        try require(Format.value(42.123, unit: .percent, decimals: nil) == "42%", "percent formatting")
        try require(Format.value(0.5, unit: .percentUnit, decimals: 1) == "50.0%", "0–1 percent formatting")
        try require(Format.value(3_145_728, unit: .bytesPerSecond, decimals: nil) == "3.00 MiB/s", "bytes/s formatting")
        try require(Format.value(1_123_200, unit: .seconds, decimals: nil) == "13d 0h", "duration formatting")
        try require(Format.value(nil, unit: .bytes, decimals: nil) == "—", "missing value is a dash, never zero")
        try require(Format.value(1500, unit: .short, decimals: nil) == "1.50k", "short formatting")

        let vector = Data(#"{"status":"success","data":{"resultType":"vector","result":[{"metric":{"instance":"nas:9100","job":"node"},"value":[1,"12.5"]}]}}"#.utf8)
        guard case .instant(let rows) = try PromParser.parse(vector, status: 200) else { throw SmokeFailure.failed("vector") }
        try require(rows.first?.value == 12.5, "parses a vector")
        try require(PromParser.name(rows[0].labels, template: "{{instance}} ({{job}})") == "nas:9100 (node)", "legend template")
        let matrix = Data(#"{"status":"success","data":{"resultType":"matrix","result":[{"metric":{},"values":[[1,"1"],[2,"NaN"],[3,"3"]]}]}}"#.utf8)
        guard case .range(let series) = try PromParser.parse(matrix, status: 200) else { throw SmokeFailure.failed("matrix") }
        try require(series.first?.points.count == 2, "drops NaN points from a range")
        let bad = Data(#"{"status":"error","errorType":"bad_data","error":"parse error at char 4"}"#.utf8)
        do { _ = try PromParser.parse(bad, status: 400); throw SmokeFailure.failed("no error") } catch PromError.query(let text) {
            try require(text.contains("parse error"), "surfaces PromQL errors")
        }

        var board = Board(columns: 6, rows: 2, tiles: [])
        var a = Tile(kind: .series, title: "a", query: "x"); (a.x, a.y, a.w, a.h) = (0, 0, 3, 1)
        var b = Tile(kind: .stat, title: "b", query: "y"); (b.x, b.y, b.w, b.h) = (4, 1, 1, 1)
        board.tiles = [a, b]
        try require(!board.fits(GridRect(x: 2, y: 0, w: 2, h: 1)), "overlap is refused")
        try require(!board.fits(GridRect(x: 5, y: 1, w: 2, h: 1)), "outside the notch is refused")
        try require(board.fits(GridRect(x: 3, y: 0, w: 3, h: 1)), "free space fits")
        board.pack()
        try require(board.tiles.map { [$0.x, $0.y] } == [[0, 0], [3, 0]], "pack moves tiles up and left")
        let sample = Dashboard.sample
        var repaired = sample
        repaired.repair()
        try require(repaired == sample, "the sample dashboard has no overlaps")
        try require(HomelabDefaults.validatedURL("http://10.0.0.5:9090/") != nil, "accepts a plain-http homelab URL")
        try require(HomelabDefaults.validatedURL("ftp://x") == nil && HomelabDefaults.validatedURL("http://u:p@x") == nil,
                    "refuses other schemes and inline credentials")
        let oldTile = Data(#"{"kind":"series","title":"t","query":"q","range":"90d"}"#.utf8)
        try require((try? JSONDecoder().decode(Tile.self, from: oldTile))?.range == .m30, "unknown saved range loads as 30 minutes")
        try require(TimeRange.h6.capped(to: .m30) == .m30 && TimeRange.m5.capped(to: .m30) == .m5, "ranges cap to History")
        try require(TimeRange.upTo(.m30) == [.m5, .m10, .m15, .m30], "inspector offers ranges up to History")
        try require(ConnectionSettings().history == .m30, "History defaults to 30 minutes")
        try require(PromQLText.straighten("rate(x{mode=\u{201C}idle\u{201D}}[5m])") == #"rate(x{mode="idle"}[5m])"#,
                    "straightens smart quotes in PromQL")
        let exported = HomelabDefaults.exportJSON(sample)
        try require(HomelabDefaults.importJSON(exported)?.box.tiles.count == sample.box.tiles.count, "export and import round-trip")
    }

    // MARK: Helpers

    @MainActor
    final class Host {
        let window: NSWindow
        let controller: NSViewController
        let size: CGSize

        init(_ runtime: ExtensionRuntime, _ presentation: ExtensionTabPresentation, _ size: CGSize,
             background: NSColor = .black) throws {
            guard let controller = runtime.tabController(id: "homelab", context: ExtensionTabLayoutContext(
                presentation: presentation, displayID: nil, contentSize: size)) else {
                throw SmokeFailure.failed("\(presentation) tab controller")
            }
            self.controller = controller
            self.size = size
            let container = NSView(frame: NSRect(origin: .zero, size: size))
            container.wantsLayer = true
            container.layer?.backgroundColor = background.cgColor
            container.appearance = NSAppearance(named: .darkAqua)
            controller.view.frame = container.bounds
            controller.view.autoresizingMask = [.width, .height]
            container.addSubview(controller.view)
            window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = background
            window.contentView = container
            window.orderBack(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
        }

        func capture(to url: URL) throws {
            guard let view = window.contentView else { return }
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw SmokeFailure.failed("bitmap") }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw SmokeFailure.failed("png") }
            try data.write(to: url)
            print("    rendered \(url.lastPathComponent)")
        }

        /// A press, a drag in small steps, and a release, from the top-left of the content.
        func drag(from start: CGPoint, to end: CGPoint) {
            func send(_ type: NSEvent.EventType, _ point: CGPoint) {
                guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: point.x, y: size.height - point.y),
                                                     modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                     clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
                window.sendEvent(event)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            }
            send(.leftMouseDown, start)
            for i in 1...12 {
                let t = CGFloat(i) / 12
                send(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            }
            send(.leftMouseUp, end)
        }

        func textViews() -> [NSTextView] {
            var found: [NSTextView] = []
            func walk(_ view: NSView) {
                if let text = view as? NSTextView { found.append(text) }
                view.subviews.forEach(walk)
            }
            if let view = window.contentView { walk(view) }
            return found
        }

        /// A left click at a point measured from the top-left of the content.
        func click(at point: CGPoint) {
            let location = NSPoint(x: point.x, y: size.height - point.y)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil,
                                                     eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)
                else { continue }
                window.sendEvent(event)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }

        func close() {
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
    }

    @MainActor
    static func capture(_ runtime: ExtensionRuntime, _ presentation: ExtensionTabPresentation, _ size: CGSize, to url: URL) throws {
        let host = try Host(runtime, presentation, size)
        try settle(1.5)
        try host.capture(to: url)
        host.close()
    }

    @MainActor
    static func capture(settings runtime: ExtensionRuntime, to url: URL) throws {
        guard let controller = runtime.settingsController() else { throw SmokeFailure.failed("settings controller") }
        let size = CGSize(width: 480, height: 1_120)
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 1)
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(calibratedWhite: 0.16, alpha: 1).cgColor
        view.appearance = NSAppearance(named: .darkAqua)
        controller.view.frame = view.bounds
        view.addSubview(controller.view)
        window.contentView = view
        window.orderBack(nil)
        try settle(0.6)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw SmokeFailure.failed("bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: url)
        print("    rendered \(url.lastPathComponent)")
        window.contentView = nil
        window.close()
    }

    static func settle(_ seconds: TimeInterval) throws { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    @MainActor
    static func waitFor(seconds: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: seconds)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        return condition()
    }

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw SmokeFailure.failed(message) }
        print("ok  \(message)")
    }
}

private enum SmokeLog {
    @MainActor static var commands: [String] = []
}

// MARK: - Fake Prometheus

private final class FakePrometheus: @unchecked Sendable {
    enum Mode { case up, drop }
    private let port: UInt16
    private let queue = DispatchQueue(label: "fake-prometheus")
    private let lock = NSLock()
    private var listener: NWListener?
    private var requests: [(path: String, query: String)] = []
    private var _mode = Mode.up
    private var _dropNext = 0
    private var _listening = false

    init(port: UInt16) { self.port = port }

    var mode: Mode {
        get { lock.withLock { _mode } }
        set { lock.withLock { _mode = newValue } }
    }
    /// Drop just the next n connections, like a network blip.
    var dropNext: Int {
        get { lock.withLock { _dropNext } }
        set { lock.withLock { _dropNext = newValue } }
    }
    var listening: Bool { lock.withLock { _listening } }
    var total: Int { lock.withLock { requests.count } }
    var metricRequests: Int { lock.withLock { requests.filter { !($0.path == "/api/v1/query" && $0.query == "1") }.count } }
    func count(path: String, query: String? = nil) -> Int {
        lock.withLock { requests.filter { $0.path == path && (query == nil || $0.query == query) }.count }
    }
    func reset() { lock.withLock { requests = []; ranges = [] } }
    private var ranges: [(span: Double, step: Double)] = []
    var widestRange: Double { lock.withLock { ranges.map(\.span).max() ?? 0 } }
    var finestStep: Double { lock.withLock { ranges.map(\.step).min() ?? .infinity } }
    var log: String { lock.withLock { requests.map { "\($0.path) \($0.query.prefix(30))" }.joined(separator: " | ") } }

    func start() throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.lock.withLock { self?._listening = true } }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() { listener?.cancel() }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        var buffer = Data()
        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
                guard let self else { return }
                if let data { buffer.append(data) }
                if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.respond(buffer, on: connection)
                } else if done || error != nil {
                    connection.cancel()
                } else {
                    read()
                }
            }
        }
        read()
    }

    private func respond(_ request: Data, on connection: NWConnection) {
        let line = String(data: request, encoding: .utf8)?.components(separatedBy: "\r\n").first ?? ""
        let target = line.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        let path = String(target.split(separator: "?").first ?? "")
        var params: [String: String] = [:]
        if let query = target.split(separator: "?", maxSplits: 1).dropFirst().first {
            for pair in query.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map {
                    String($0).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String($0)
                }
                if kv.count == 2 { params[kv[0]] = kv[1] }
            }
        }
        lock.withLock {
            requests.append((path, params["query"] ?? ""))
            if path == "/api/v1/query_range", let start = Double(params["start"] ?? ""), let end = Double(params["end"] ?? ""),
               let step = Double(params["step"] ?? "") {
                ranges.append((end - start, step))
            }
        }
        let blip = lock.withLock { () -> Bool in
            guard _dropNext > 0 else { return false }
            _dropNext -= 1
            return true
        }
        if mode == .drop || blip {
            connection.cancel()
            return
        }
        let body = Self.body(path: path, params: params)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// Plausible homelab numbers, stable from run to run.
    private static func body(path: String, params: [String: String]) -> String {
        let query = params["query"] ?? ""
        let now = Date().timeIntervalSince1970
        switch path {
        case "/api/v1/status/buildinfo":
            return #"{"status":"success","data":{"version":"3.1.0"}}"#
        case "/api/v1/query":
            if query == "1" { return #"{"status":"success","data":{"resultType":"scalar","result":[\#(now),"1"]}}"# }
            return #"{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[\#(now),"\#(base(query))"]}]}}"#
        case "/api/v1/query_range":
            let start = Double(params["start"] ?? "") ?? now - 3600
            let end = Double(params["end"] ?? "") ?? now
            let step = max(1, Double(params["step"] ?? "") ?? 60)
            // Memory by host gets seven long-named lines, to exercise the legend and tooltip.
            let hosts = query.hasPrefix("100 * (1 - node_memory")
                ? ["nas", "pve-1", "pi-hole", "n8n-worker-7cd97476bd-xfbmj", "postgres-postgresql-0", "redis-master-0", "coredns-8459d6cf54-lrqdt"]
                : query.contains("by (instance)") ? ["nas", "pve-1", "pi-hole"] : [""]
            let rows = hosts.enumerated().map { index, host -> String in
                var values: [String] = []
                var t = start
                var i = 0
                while t <= end {
                    values.append("[\(t),\"\(wave(query, i, index, Int((end - start) / step)))\"]")
                    t += step
                    i += 1
                }
                let metric = host.isEmpty ? "{}" : #"{"instance":"\#(host)"}"#
                return #"{"metric":\#(metric),"values":[\#(values.joined(separator: ","))]}"#
            }
            return #"{"status":"success","data":{"resultType":"matrix","result":[\#(rows.joined(separator: ","))]}}"#
        default:
            return #"{"status":"error","errorType":"not_found","error":"unknown path"}"#
        }
    }

    private static func base(_ query: String) -> Double {
        if query.contains("node_cpu") { return 37.4 }
        if query.contains("MemAvailable") { return 63.8 }
        if query.contains("filesystem") { return 82.6 }
        if query.hasPrefix("sum(up)") { return 14 }
        if query.contains("up == 0") { return 0 }
        if query.contains("node_load1") { return 1.37 }
        if query.contains("boot_time") { return 1_123_200 }
        if query.contains("hwmon") { return 58 }
        if query.contains("receive_bytes") { return 3_400_000 }
        if query.contains("transmit_bytes") { return 1_100_000 }
        return 42
    }

    private static func wave(_ query: String, _ i: Int, _ series: Int, _ count: Int) -> Double {
        let x = Double(i)
        let seed = Double(abs(query.hashValue % 97) + series * 13)
        let slow = sin(x / 11 + seed) * 0.6 + sin(x / 4.3 + seed * 1.7) * 0.3 + sin(x * 1.3 + seed) * 0.08
        let b = base(query) * (1 - Double(series) * 0.28)
        if query.contains("_bytes_total") {
            let spike = i % 37 == 9 ? 2.3 : i % 53 == 20 ? 1.8 : 1
            return max(0, b * (0.8 + 0.25 * slow) * spike)
        }
        if query.hasPrefix("100 *") { return max(0, min(100, b + slow * 8)) }
        return max(0, b * (1 + 0.12 * slow))
    }
}
