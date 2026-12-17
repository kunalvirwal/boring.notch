// Loads the built bundle through the host's real ExtensionRuntime, drives the
// webhook over raw HTTP on 127.0.0.1, and renders notch images for review.

import AppKit
import Foundation
import SwiftUI

private enum SmokeFailure: Error { case failed(String) }

private let smokePort: UInt16 = 47_991
private let smokeToken = String(repeating: "a1b2c3d4", count: 8)
private let defaultsPrefix = "dev.kunalvirwal.notch-webhook."

@main
struct WebhookSmoke {
    @MainActor
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard CommandLine.arguments.count == 3 else { throw SmokeFailure.failed("usage: smoke <bundle> <render-dir>") }
        let bundle = URL(fileURLWithPath: CommandLine.arguments[1])
        let renders = URL(fileURLWithPath: CommandLine.arguments[2])
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)

        let defaults = UserDefaults.standard
        defaults.set(Int(smokePort), forKey: defaultsPrefix + "port")
        defaults.set(smokeToken, forKey: defaultsPrefix + "token")
        defaults.set(true, forKey: defaultsPrefix + "enabled")
        defaults.removeObject(forKey: defaultsPrefix + "defaultDuration")
        defer {
            ["port", "token", "enabled", "defaultDuration"].forEach { defaults.removeObject(forKey: defaultsPrefix + $0) }
        }

        var commands: [String] = []
        let runtime = try ExtensionRuntime(url: bundle) { _, name, _ in
            guard let name else { return }
            let value = String(cString: name)
            MainActor.assumeIsolated { SmokeLog.commands.append(value) }
        }
        try require(runtime.manifest.capabilities == ["liveActivities", "tabs"], "manifest capabilities")
        runtime.send(snapshot: Data("{}".utf8))
        try require(waitFor { (try? http("GET", "/health").status) == 200 }, "server starts listening")
        commands = SmokeLog.commands
        try require(commands.contains("presentation.active"), "opts out of media snapshots")

        // Authentication and request hygiene.
        try require(try http("POST", "/notify", body: #"{"title":"x"}"#, token: nil).status == 401, "no token rejected")
        try require(try http("POST", "/notify", body: #"{"title":"x"}"#, token: "wrong").status == 401, "wrong token rejected")
        try require(try http("POST", "/notify", body: #"{"title":"x"}"#, extra: "Origin: https://evil.example\r\n").status == 403,
                    "browser origin rejected")
        try require(try http("POST", "/notify", body: #"{"title":"x"}"#, host: "evil.example").status == 403,
                    "foreign Host rejected")
        try require(try http("GET", "/notify").status == 405, "GET /notify rejected")
        try require(try http("POST", "/nope", body: "{}").status == 404, "unknown path")
        try require(try http("POST", "/notify", body: "not json").status == 400, "bad JSON")
        try require(try http("POST", "/notify", body: "{}").status == 400, "empty notice")
        try require(try http("POST", "/notify", body: ##"{"title":"x","color":"#zzz"}"##).status == 400, "bad colour")
        try require(try http("POST", "/notify", body: #"{"title":"x","icon":"no.such.symbol.zz"}"#).status == 400, "bad symbol")
        try require(try http("POST", "/notify", body: #"{"title":"x","app":"com.example.not-installed"}"#).status == 400,
                    "unknown app")
        try require(try http("POST", "/notify", body: #"{"title":"x","id":"bad id!"}"#).status == 400, "bad id")
        let oversized = "{\"title\":\"" + String(repeating: "x", count: 600 * 1024) + "\"}"
        try require(try http("POST", "/notify", body: oversized).status == 413, "oversized body")
        try require(try runtime.activitySnapshot().activities.isEmpty, "rejected requests publish nothing")

        // A symbol notification with colours.
        let first = try http("POST", "/notify", body: """
            {"id":"build","title":"Build done","body":"api in 42s","icon":"checkmark","color":"#22C55E",
             "titleColor":"#22C55E","duration":30}
            """)
        try require(first.status == 200 && first.json["id"] as? String == "build", "symbol notice accepted")
        try settleRunLoop()
        var snapshot = try runtime.activitySnapshot()
        try require(snapshot.activities.map(\.id) == ["build"], "activity published")
        try require(snapshot.activities.first?.label == "Build done", "activity label")
        try require(SmokeLog.commands.contains("activities.changed"), "activities.changed sent")
        try require(runtime.activityController(id: "build", region: 0, displayID: nil) != nil
                    && runtime.activityController(id: "build", region: 1, displayID: nil) != nil, "both regions render")
        try require(runtime.activityController(id: "build", region: 7, displayID: nil) == nil, "unknown region")
        try render(runtime, id: "build", to: renders.appendingPathComponent("1-symbol.png"))

        // Updating the same id keeps one activity and adds progress.
        try require(try http("POST", "/notify", body: #"{"id":"build","body":"uploading","progress":0.6}"#).status == 200,
                    "update by id")
        try settleRunLoop()
        snapshot = try runtime.activitySnapshot()
        try require(snapshot.activities.count == 1, "update replaces, not duplicates")
        try render(runtime, id: "build", to: renders.appendingPathComponent("2-progress.png"))

        // Real app logos with brand-coloured titles.
        for (index, app) in [("claude", "com.anthropic.claudefordesktop", "Claude", "needs approval", "#D97757"),
                             ("docker", "com.docker.docker", "Docker", "build finished", "#1D63ED"),
                             ("whatsapp", "net.whatsapp.WhatsApp", "Riya", "lunch?", "#25D366")].enumerated() {
            guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.1) != nil else { continue }
            let response = try http("POST", "/notify", body: """
                {"id":"\(app.0)","title":"\(app.2)","body":"\(app.3)","app":"\(app.1)","titleColor":"\(app.4)"}
                """)
            try require(response.status == 200, "\(app.2) app icon accepted")
            try settleRunLoop()
            try render(runtime, id: app.0, to: renders.appendingPathComponent("\(3 + index)-\(app.0).png"))
        }

        // A custom image icon.
        let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.systemPurple.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
        else { throw SmokeFailure.failed("test PNG") }
        let imageResponse = try http("POST", "/notify", body: """
            {"id":"image","title":"Custom","body":"image icon","image":"\(png.base64EncodedString())"}
            """)
        try require(imageResponse.status == 200, "base64 image accepted")
        try require(try http("POST", "/notify", body: #"{"title":"x","image":"bm90IGFuIGltYWdl"}"#).status == 400,
                    "non-image rejected")
        try settleRunLoop()
        try render(runtime, id: "image", to: renders.appendingPathComponent("6-image.png"))

        // Tab.
        let tabs = try runtime.tabSnapshot()
        try require(tabs.tabs.map(\.title) == ["Webhook"], "inbox tab published")
        try require(tabs.tabs.first?.shortcuts.map(\.displayString) == ["⌘C"], "tab declares ⌘C")
        for presentation in [ExtensionTabPresentation.regular, .compact] {
            let size = presentation == .compact ? CGSize(width: 336, height: 132) : CGSize(width: 578, height: 132)
            guard let tab = runtime.tabController(id: "inbox", context: ExtensionTabLayoutContext(
                presentation: presentation, displayID: nil, contentSize: size)) else {
                throw SmokeFailure.failed("\(presentation) tab controller")
            }
            try capture(tab.view, size: size, to: renders.appendingPathComponent("7-tab-\(presentation).png"))
        }

        // The server switch in the Webhook tab turns the listener off and on.
        runtime.send(event: "dev.kunalvirwal.notch-webhook.server-off")
        try require(waitFor { (try? http("GET", "/health")) == nil }, "switch off closes the port")
        try require(defaults.object(forKey: defaultsPrefix + "enabled") as? Bool == false, "off is remembered")
        for presentation in [ExtensionTabPresentation.regular, .compact] {
            let size = presentation == .compact ? CGSize(width: 336, height: 132) : CGSize(width: 578, height: 132)
            guard let tab = runtime.tabController(id: "inbox", context: ExtensionTabLayoutContext(
                presentation: presentation, displayID: nil, contentSize: size)) else {
                throw SmokeFailure.failed("\(presentation) tab controller while off")
            }
            try capture(tab.view, size: size, to: renders.appendingPathComponent("8-tab-off-\(presentation).png"))
        }
        runtime.send(event: "dev.kunalvirwal.notch-webhook.server-on")
        try require(waitFor { (try? http("GET", "/health").status) == 200 }, "switch on reopens the port")
        try require(defaults.object(forKey: defaultsPrefix + "enabled") as? Bool == true, "on is remembered")

        // Expiry, dismiss and clear.
        try require(try http("POST", "/notify", body: #"{"id":"short","title":"Short","duration":1}"#).status == 200, "short notice")
        try settleRunLoop()
        try require(try runtime.activitySnapshot().activities.contains { $0.id == "short" }, "short notice active")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.2))
        try require(try !runtime.activitySnapshot().activities.contains { $0.id == "short" }, "notice expires")
        try require(try http("POST", "/dismiss", body: #"{"id":"build"}"#).status == 200, "dismiss")
        try require(try http("POST", "/dismiss", body: #"{"id":"build"}"#).status == 404, "dismiss twice")
        try settleRunLoop()
        try require(try !runtime.activitySnapshot().activities.contains { $0.id == "build" }, "dismissed notice removed")
        try require(try http("POST", "/clear", body: "").status == 200, "clear")
        try settleRunLoop()
        try require(try runtime.activitySnapshot().activities.isEmpty, "clear removes all")
        try require(runtime.settingsController() != nil, "settings controller")
        if let settings = runtime.settingsController() {
            try capture(settings.view, size: CGSize(width: 460, height: 470),
                        to: renders.appendingPathComponent("9-settings.png"),
                        background: NSColor(calibratedWhite: 0.17, alpha: 1))
        }

        // ⌘C in the Webhook tab clears everything, shown and listed.
        try require(try http("POST", "/notify", body: #"{"id":"k1","title":"One","duration":0}"#).status == 200, "notice for ⌘C")
        try settleRunLoop()
        try require(try !runtime.activitySnapshot().activities.isEmpty, "notice shown before ⌘C")
        runtime.send(event: "tab.shortcut:inbox:clear")
        try settleRunLoop()
        try require(try runtime.activitySnapshot().activities.isEmpty, "⌘C clears the notch")
        let cleared = try XCTUnwrapTab(runtime)
        try capture(cleared.view, size: CGSize(width: 578, height: 132), to: renders.appendingPathComponent("10-tab-empty.png"))
        runtime.send(event: "tab.shortcut:inbox:unknown")
        try require(try http("GET", "/health").status == 200, "unknown shortcut ignored")

        // The default duration comes from settings when a request gives none.
        var sent = Date()
        try require(try http("POST", "/notify", body: #"{"id":"d6","title":"Default"}"#).status == 200, "no-duration notice")
        var expiry = try http("POST", "/notify", body: #"{"id":"d6","title":"Default"}"#).json["expiresAt"] as? Int
        try require(expiry.map { abs(Double($0) - sent.timeIntervalSince1970 - 6) <= 2 } == true, "built-in default is 6 s")
        defaults.set(20.0, forKey: defaultsPrefix + "defaultDuration")
        sent = Date()
        expiry = try http("POST", "/notify", body: #"{"id":"d20","title":"Default"}"#).json["expiresAt"] as? Int
        try require(expiry.map { abs(Double($0) - sent.timeIntervalSince1970 - 20) <= 2 } == true, "setting changes the default")
        defaults.set(0.0, forKey: defaultsPrefix + "defaultDuration")
        let sticky = try http("POST", "/notify", body: #"{"id":"d0","title":"Sticky"}"#)
        try require(sticky.status == 200 && sticky.json["expiresAt"] == nil, "default 0 keeps until dismissed")
        defaults.set(-5.0, forKey: defaultsPrefix + "defaultDuration")
        sent = Date()
        expiry = try http("POST", "/notify", body: #"{"id":"dbad","title":"Default"}"#).json["expiresAt"] as? Int
        try require(expiry.map { abs(Double($0) - sent.timeIntervalSince1970 - 6) <= 2 } == true, "invalid setting falls back to 6 s")
        defaults.removeObject(forKey: defaultsPrefix + "defaultDuration")
        try require(try http("POST", "/clear", body: "").status == 200, "clear defaults test")

        // Reusing the id of a notification that has gone starts fresh.
        try require(try http("POST", "/notify", body: #"{"id":"reuse","title":"Done","icon":"checkmark","duration":1}"#).status == 200,
                    "short notice to reuse")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 2.2))
        try require(try !runtime.activitySnapshot().activities.contains { $0.id == "reuse" }, "reused id expired")
        let revived = try http("POST", "/notify", body: #"{"id":"reuse","title":"Again","progress":0.8}"#)
        try require(revived.status == 200 && revived.json["expiresAt"] != nil, "revived id gets a fresh expiry")
        try settleRunLoop()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.2))
        try require(try runtime.activitySnapshot().activities.contains { $0.id == "reuse" }, "revived id stays visible")
        try require(try http("POST", "/clear", body: "").status == 200, "clear reuse test")

        // Stopping the extension closes the port.
        runtime.stop()
        try require(waitFor { (try? http("GET", "/health")) == nil }, "port closes on destroy")
        print("Notch webhook smoke test passed. Renders: \(renders.path)")
    }

    // MARK: Helpers

    @MainActor
    static func render(_ runtime: ExtensionRuntime, id: String, to url: URL) throws {
        guard let descriptor = try runtime.activitySnapshot().activities.first(where: { $0.id == id }) else {
            throw SmokeFailure.failed("no activity \(id) to render")
        }
        let activity = ExtensionNotchActivity(value: descriptor, runtime: runtime)
        let view = NSHostingView(rootView: SmokeNotch(activity: activity)
            .frame(width: 640, height: 60).background(Color(white: 0.85)))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 60),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.8))
        try capture(view, size: CGSize(width: 640, height: 60), to: url)
    }

    @MainActor
    static func XCTUnwrapTab(_ runtime: ExtensionRuntime) throws -> NSViewController {
        guard let tab = runtime.tabController(id: "inbox", context: ExtensionTabLayoutContext(
            presentation: .regular, displayID: nil, contentSize: CGSize(width: 578, height: 132))) else {
            throw SmokeFailure.failed("tab controller")
        }
        return tab
    }

    static func capture(_ content: NSView, size: CGSize, to url: URL, background: NSColor = .black) throws {
        var view = content
        if content.window == nil {
            // Tabs draw on the notch's black background in dark mode.
            let container = NSView(frame: NSRect(origin: .zero, size: size))
            container.wantsLayer = true
            container.layer?.backgroundColor = background.cgColor
            container.appearance = NSAppearance(named: .darkAqua)
            content.frame = container.bounds
            content.autoresizingMask = [.width, .height]
            container.addSubview(content)
            view = container
        }
        if view.window == nil {
            let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = .black
            window.contentView = view
            window.orderBack(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.5))
        }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw SmokeFailure.failed("bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw SmokeFailure.failed("png") }
        try data.write(to: url)
    }

    @MainActor
    static func settleRunLoop() throws { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2)) }

    @MainActor
    static func waitFor(_ condition: () -> Bool) -> Bool {
        for _ in 0..<50 {
            if condition() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        return false
    }

    static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw SmokeFailure.failed(message) }
        print("ok  \(message)")
    }

    /// Raw HTTP over a POSIX socket on a background thread while the main run
    /// loop keeps serving the extension. Returns nil-equivalent by throwing.
    @MainActor
    static func http(_ method: String, _ path: String, body: String = "", token: String? = smokeToken,
                     host: String = "127.0.0.1:\(smokePort)", extra: String = "") throws -> (status: Int, json: [String: Any]) {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nContent-Type: application/json\r\n"
        if let token { head += "Authorization: Bearer \(token)\r\n" }
        head += extra + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        let request = Data(head.utf8) + Data(body.utf8)
        let box = ResponseBox()
        Thread.detachNewThread { box.finish(rawExchange(request)) }
        let deadline = Date(timeIntervalSinceNow: 10)
        while !box.isDone, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
        guard let response = box.value, let text = String(data: response, encoding: .utf8),
              let statusText = text.split(separator: " ").dropFirst().first, let status = Int(statusText) else {
            throw SmokeFailure.failed("no response for \(method) \(path)")
        }
        var json: [String: Any] = [:]
        if let range = response.range(of: Data("\r\n\r\n".utf8)),
           let object = try? JSONSerialization.jsonObject(with: response[range.upperBound...]) as? [String: Any] {
            json = object
        }
        return (status, json)
    }
}

private final class ResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var data: Data?
    var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }
    var value: Data? { lock.lock(); defer { lock.unlock() }; return data }
    func finish(_ value: Data?) { lock.lock(); data = value; done = true; lock.unlock() }
}

private func rawExchange(_ request: Data) -> Data? {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { return nil }
    defer { close(descriptor) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = smokePort.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard connected == 0 else { return nil }
    var sent = 0
    request.withUnsafeBytes { buffer in
        while sent < buffer.count {
            let result = send(descriptor, buffer.baseAddress! + sent, buffer.count - sent, 0)
            if result <= 0 { break }
            sent += result
        }
    }
    var response = Data()
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = recv(descriptor, &chunk, chunk.count, 0)
        if count <= 0 { break }
        response.append(chunk, count: count)
    }
    return response.isEmpty ? nil : response
}

@MainActor
private enum SmokeLog {
    static var commands: [String] = []
}

/// The host's real activity layout, centred like a 185-point MacBook notch.
@MainActor
private struct SmokeNotch: View {
    let activity: ExtensionNotchActivity
    @State private var width: CGFloat = 0

    var body: some View {
        let context = LiveActivityViewContext(displayID: nil, height: 32, maximumSideWidth: 219.5)
        NotchActivityHost(contentID: activity.descriptor.id, safeAreaWidth: 185, height: 32, maximumWidth: 640,
                          onWidthChange: { width = $0 }) {
            activity.leading(context: context)
        } trailing: {
            activity.trailing(context: context)
        }
        .background(UnevenRoundedRectangle(bottomLeadingRadius: 12, bottomTrailingRadius: 12)
            .fill(.black).frame(width: width + 24, height: 32))
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
