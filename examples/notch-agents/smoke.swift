// Loads the built bundle through the host's real ExtensionRuntime, drives it
// with the real notch-agents-hook script the way Claude Code would, presses
// the notch's buttons through test events, and renders images for review.

import AppKit
import Foundation
import SwiftUI

private enum SmokeFailure: Error { case failed(String) }

private let smokePort: UInt16 = 47_992
private let smokeToken = String(repeating: "f00dcafe", count: 8)
private let defaultsPrefix = "dev.kunalvirwal.notch-agents."
private let test = "dev.kunalvirwal.notch-agents.test."

@main
struct AgentsSmoke {
    @MainActor
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        guard CommandLine.arguments.count == 4 else { throw SmokeFailure.failed("usage: smoke <bundle> <hook> <render-dir>") }
        let bundle = URL(fileURLWithPath: CommandLine.arguments[1])
        let hook = CommandLine.arguments[2]
        let renders = URL(fileURLWithPath: CommandLine.arguments[3])
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("agents-smoke-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)

        let defaults = UserDefaults.standard
        let keys = ["port", "token", "enabled", "waitSeconds", "showWorking", "notifyOnFinish"]
        keys.forEach { defaults.removeObject(forKey: defaultsPrefix + $0) }
        defaults.set(Int(smokePort), forKey: defaultsPrefix + "port")
        defaults.set(smokeToken, forKey: defaultsPrefix + "token")
        defer {
            keys.forEach { defaults.removeObject(forKey: defaultsPrefix + $0) }
            try? FileManager.default.removeItem(at: scratch)
        }

        let runtime = try ExtensionRuntime(url: bundle) { _, name, value in
            guard let name else { return }
            let text = String(cString: name)
            MainActor.assumeIsolated { SmokeLog.commands.append(value > 0 ? text + "=1" : text) }
        }
        try require(runtime.manifest.capabilities == ["liveActivities", "tabs"], "manifest capabilities")
        runtime.send(snapshot: Data("{}".utf8))
        try require(waitFor { (try? http("GET", "/health").status) == 200 }, "server starts listening on its own port")

        // Request hygiene.
        try require(try http("POST", "/event", body: "{}", token: nil).status == 401, "no token rejected")
        try require(try http("POST", "/event", body: "{}", token: "nope").status == 401, "wrong token rejected")
        try require(try http("POST", "/event", body: "{}", extra: "Origin: https://evil.example\r\n").status == 403, "browser rejected")
        try require(try http("POST", "/event", body: "{}", host: "evil.example").status == 403, "foreign Host rejected")
        try require(try http("GET", "/event").status == 405, "GET rejected")
        try require(try http("POST", "/event", body: "[]").status == 400, "non-object rejected")
        try require(try http("POST", "/event", body: #"{"event":"Stop","session_id":"bad id!"}"#).status == 400, "bad session id")
        try require(try http("POST", "/request", body: #"{"session_id":"s1","kind":"other"}"#).status == 400, "bad request kind")
        try require(try http("POST", "/wait", body: #"{"id":"r-none"}"#).status == 404, "unknown wait id")

        // Tabs: regular, compact and the drop-down; ⌘E opens it.
        let tabs = try runtime.tabSnapshot()
        try require(tabs.tabs.first?.supports(.expanded) == true && tabs.tabs.first?.supports(.compact) == true, "tab offers expanded")
        try require(tabs.tabs.first?.shortcuts.map(\.displayString) == ["⌘E", "⌘1", "⌘2", "↑", "↓", "←", "→", "⇥", "↩"], "tab declares ⌘E, ⌘1, ⌘2, arrows, Tab and Return")
        runtime.send(event: "tab.shortcut:agents:expand")
        try settleRunLoop()
        try require(SmokeLog.commands.contains("tab.expand:agents=1"), "⌘E asks the host to expand")

        // A transcript like Claude Code's, read by the real hook.
        let session = "5e55-1on"
        let transcript = scratch.appendingPathComponent("t.jsonl")
        let lines: [[String: Any]] = [
            ["type": "custom-title", "customTitle": "Fix the login bug", "sessionId": session],
            ["type": "user", "uuid": "u1", "timestamp": "2026-12-17T10:00:00.000Z",
             "message": ["role": "user", "content": "The login button does nothing on Safari"]],
            ["type": "user", "uuid": "u0", "timestamp": "2026-12-17T10:00:00.500Z", "isMeta": true,
             "message": ["role": "user", "content": "<system-reminder>hidden</system-reminder>"]],
            ["type": "assistant", "uuid": "a1", "timestamp": "2026-12-17T10:00:05.000Z",
             "message": ["role": "assistant", "content": [["type": "text", "text": "Looking at **LoginForm.tsx** first."],
                                                           ["type": "tool_use", "id": "t1", "name": "Read",
                                                            "input": ["file_path": "/repo/src/LoginForm.tsx"]]]]],
            ["type": "assistant", "uuid": "a2", "timestamp": "2026-12-17T10:00:09.000Z", "isSidechain": true,
             "message": ["role": "assistant", "content": [["type": "text", "text": "subagent chatter"]]]],
        ]
        try lines.map { String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! }
            .joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)
        func event(_ name: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            ["hook_event_name": name, "session_id": session, "cwd": "/Users/me/code/webapp",
             "transcript_path": transcript.path].merging(extra) { $1 }
        }

        try require(try runHook(hook, event("SessionStart", ["source": "startup"])).status == 0, "hook reports SessionStart")
        try settleRunLoop()
        try require(try runHook(hook, event("UserPromptSubmit", ["prompt": "Fix it please"])).output.isEmpty,
                    "reporting hooks print nothing")
        try require(waitFor { (try? runtime.activitySnapshot().activities.map(\.id)) == ["working"] }, "working alert while Claude works")
        try render(runtime, id: "working", to: renders.appendingPathComponent("1-working.png"))

        // Messages typed in the drop-down while Claude works reach it after its next tool call.
        try require(try runHook(hook, event("PostToolUse", ["tool_name": "Read"]), flag: "--inbox").output.isEmpty,
                    "no message: the inbox hook prints nothing")
        runtime.send(event: test + "message:\(session):Use the existing auth helper instead")
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("15-expanded-message-queued.png"))
        var steered = json(try runHook(hook, event("PostToolUse", ["tool_name": "Read"]), flag: "--inbox").output)?["hookSpecificOutput"] as? [String: Any]
        try require(steered?["hookEventName"] as? String == "PostToolUse"
                    && (steered?["additionalContext"] as? String)?.hasSuffix("Use the existing auth helper instead") == true,
                    "a queued message reaches Claude after its next tool call")
        try require(try runHook(hook, event("PostToolUse", ["tool_name": "Read"]), flag: "--inbox").output.isEmpty,
                    "a message is delivered once")
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("16-expanded-message-sent.png"))
        // One that's still queued when Claude stops keeps the turn going.
        runtime.send(event: test + "message:\(session):Also add a test")
        let stopped = json(try runHook(hook, event("Stop", ["last_assistant_message": "Done."]), wait: true).output)
        try require(stopped?["decision"] as? String == "block" && (stopped?["reason"] as? String)?.hasSuffix("Also add a test") == true,
                    "a message queued at the end of a turn continues it")
        // A prompt typed in Claude picks up anything left over.
        runtime.send(event: test + "message:\(session):And keep it short")
        steered = json(try runHook(hook, event("UserPromptSubmit", ["prompt": "go on"]), flag: "--inbox").output)?["hookSpecificOutput"] as? [String: Any]
        try require((steered?["additionalContext"] as? String)?.hasSuffix("And keep it short") == true,
                    "your next prompt carries a leftover message")

        // A permission request, answered Allow in the notch.
        let bash: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": "npm test -- --watch=false",
                                                                     "description": "Run the test suite"]]
        var process = try startHook(hook, event("PermissionRequest", bash), wait: true)
        guard let allowID = waitForPending(runtime) else { throw SmokeFailure.failed("permission shows in the notch") }
        print("ok  permission request shows in the notch")
        try require(try runtime.activitySnapshot().activities.first(where: { $0.id == "act-" + allowID })?.relevance == .timeSensitive,
                    "needs-you alert is time-sensitive")
        try render(runtime, id: "act-" + allowID, to: renders.appendingPathComponent("2-approve.png"))
        try renderTab(runtime, .regular, CGSize(width: 578, height: 184), renders.appendingPathComponent("3-tab-approve.png"))
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("4-expanded-approve.png"))
        runtime.send(event: test + "decide:\(allowID):allow")
        var result = try finish(process)
        try require(json(result)?["hookSpecificOutput"].flatMap { ($0 as? [String: Any])?["decision"] as? [String: Any] }?["behavior"] as? String == "allow",
                    "Allow returns behavior allow to Claude")

        // Deny.
        process = try startHook(hook, event("PermissionRequest", bash), wait: true)
        guard let denyID = waitForPending(runtime) else { throw SmokeFailure.failed("second request") }
        runtime.send(event: test + "decide:\(denyID):deny")
        result = try finish(process)
        let denied = json(result)?["hookSpecificOutput"].flatMap { ($0 as? [String: Any])?["decision"] as? [String: Any] }
        try require(denied?["behavior"] as? String == "deny" && (denied?["message"] as? String)?.isEmpty == false,
                    "Deny returns behavior deny with a message")

        // "Answer in terminal" prints nothing, so Claude asks as usual.
        process = try startHook(hook, event("PermissionRequest", bash), wait: true)
        guard let terminalID = waitForPending(runtime) else { throw SmokeFailure.failed("third request") }
        runtime.send(event: test + "decide:\(terminalID):terminal")
        result = try finish(process)
        try require(result.isEmpty, "Answer in terminal leaves the decision to Claude")

        // A question, answered in the notch.
        let questions: [[String: Any]] = [["question": "Which fix should I apply?", "header": "Approach", "multiSelect": false,
                                           "options": [["label": "Patch the handler", "description": "Smallest change"],
                                                       ["label": "Rewrite the form", "description": "Cleaner, bigger diff"]]]]
        let ask = event("PreToolUse", ["tool_name": "AskUserQuestion", "tool_input": ["questions": questions]])
        process = try startHook(hook, ask, wait: true)
        guard let questionID = waitForPending(runtime) else { throw SmokeFailure.failed("question shows in the notch") }
        print("ok  question shows in the notch")
        try render(runtime, id: "act-" + questionID, to: renders.appendingPathComponent("5-question.png"))
        try renderTab(runtime, .regular, CGSize(width: 578, height: 184), renders.appendingPathComponent("6-tab-question.png"))
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("7-expanded-question.png"))
        // Two choices sit side by side in the tab: → reaches the first and ↩ answers with it.
        runtime.send(event: "tab.shortcut:agents:right")
        runtime.send(event: "tab.shortcut:agents:open")
        result = try finish(process)
        let output = json(result)?["hookSpecificOutput"] as? [String: Any]
        let answers = (output?["updatedInput"] as? [String: Any])?["answers"] as? [String: String]
        try require(output?["permissionDecision"] as? String == "allow" && answers == ["Which fix should I apply?": "Patch the handler"],
                    "answer returns updatedInput with answers")
        try require(((output?["updatedInput"] as? [String: Any])?["questions"] as? [Any])?.count == 1, "original questions kept")

        // The hook giving up (Claude cancelled it) withdraws the request.
        process = try startHook(hook, event("PermissionRequest", bash), wait: true)
        guard waitForPending(runtime) != nil else { throw SmokeFailure.failed("fourth request") }
        process.terminate()
        _ = try? finish(process)
        try require(waitFor { (try? runtime.activitySnapshot().activities.contains { $0.id.hasPrefix("act-") }) == false },
                    "a cancelled hook withdraws its request")

        // Asking-the-user questions never go through PermissionRequest.
        result = try runHook(hook, event("PermissionRequest", ["tool_name": "AskUserQuestion", "tool_input": [:]]), wait: true).output
        try require(result.isEmpty, "PermissionRequest for AskUserQuestion is left alone")

        // Claude finishes: a short Done alert, and its reply in the conversation.
        try require(try runHook(hook, event("Stop", ["last_assistant_message": "Fixed: the handler was never bound on Safari."])).status == 0,
                    "hook reports Stop")
        try require(waitFor { (try? runtime.activitySnapshot().activities.map(\.id)) == ["done-" + session] }, "Done alert after Stop")
        try require(try runtime.activitySnapshot().activities.first?.expiresAt != nil, "Done alert expires")
        try render(runtime, id: "done-" + session, to: renders.appendingPathComponent("8-done.png"))

        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("12-expanded-decisions.png"))

        // Arrow keys move through the sessions; Return opens the highlighted one.
        SmokeLog.commands.removeAll()
        runtime.send(event: "tab.shortcut:agents:sessions")
        runtime.send(event: "tab.shortcut:agents:down")
        runtime.send(event: "tab.shortcut:agents:open")
        try settleRunLoop()
        try require(SmokeLog.commands.contains("tab.expand:agents=1"), "↓ then ↩ opens the highlighted session")
        try renderTab(runtime, .compact, CGSize(width: 336, height: 132), renders.appendingPathComponent("9-tab-compact.png"))
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("10-expanded-done.png"))

        // A turn that ends on a question is held, and a reply from the notch continues it.
        let wrapLine: [String: Any] = ["type": "assistant", "uuid": "w1", "timestamp": "2026-12-17T10:01:00.000Z",
            "message": ["role": "assistant", "content": [["type": "tool_use", "id": "t9", "name": "mcp__ccd_turn__wrap_up",
                "input": ["recap": "Fixed it.", "ask": "Push the fix to GitHub?",
                          "actions": [["label": "Yes, push it"], ["label": "Not yet"], ["action": "commit", "label": "Commit"]]]]]]]
        let handle = try FileHandle(forWritingTo: transcript)
        handle.seekToEndOfFile()
        handle.write(Data(("\n" + String(data: try JSONSerialization.data(withJSONObject: wrapLine), encoding: .utf8)!).utf8))
        try handle.close()
        process = try startHook(hook, event("Stop", ["last_assistant_message": "Fixed it. Push the fix to GitHub?"]), wait: true)
        guard let replyID = waitForPending(runtime) else { throw SmokeFailure.failed("end-of-turn question shows in the notch") }
        print("ok  end-of-turn question shows in the notch")
        try require(try runtime.activitySnapshot().activities.first { $0.id == "act-" + replyID }?.label
                        == "Needs input · claude · webapp", "alert names the state, agent and project")
        try renderTab(runtime, .regular, CGSize(width: 578, height: 184), renders.appendingPathComponent("13-tab-reply.png"))
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("14-expanded-reply.png"))
        runtime.send(event: "tab.shortcut:agents:down")
        runtime.send(event: "tab.shortcut:agents:open")
        result = try finish(process)
        let replied = json(result)
        try require(replied?["decision"] as? String == "block"
                     && replied?["reason"] as? String == "The user replied from the notch: Yes, push it",
                    "↓↩ replies with the first button and Claude continues")

        // A turn without a question is never held.
        let quiet = Date()
        // Claude finishes again after your reply: the answered question isn't held again.
        result = try runHook(hook, event("Stop", ["last_assistant_message": "Pushed."]), wait: true).output
        try require(result.isEmpty && Date().timeIntervalSince(quiet) < 5, "an answered question is not held twice")
        let plainFile = scratch.appendingPathComponent("plain.jsonl")
        try "".write(to: plainFile, atomically: true, encoding: .utf8)
        var plain = event("Stop", ["last_assistant_message": "All done."])
        plain["transcript_path"] = plainFile.path
        result = try runHook(hook, plain, wait: true).output
        try require(result.isEmpty && Date().timeIntervalSince(quiet) < 5, "a turn that asks nothing ends normally")

        // A final reply ending in a question counts, with no buttons.
        var asked = event("Stop", ["last_assistant_message": "I changed two files.\n\nShould I also update the docs?"])
        asked["transcript_path"] = plainFile.path
        process = try startHook(hook, asked, wait: true)
        guard let plainID = waitForPending(runtime) else { throw SmokeFailure.failed("question mark turn held") }
        runtime.send(event: test + "decide:\(plainID):terminal")
        result = try finish(process)
        try require(result.isEmpty, "Reply in Claude instead lets the session stop")

        // Replying in the Claude app during a hold lets go at once and clears the notch.
        let appFile = scratch.appendingPathComponent("app.jsonl")
        try "".write(to: appFile, atomically: true, encoding: .utf8)
        var held = event("Stop", ["last_assistant_message": "Ready. Want me to run the tests?"])
        held["transcript_path"] = appFile.path
        process = try startHook(hook, held, wait: true)
        guard waitForPending(runtime) != nil else { throw SmokeFailure.failed("held turn shows") }
        let queued = Date()
        try #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-12-17T10:05:00.000Z","sessionId":"x","content":"yes"}"#
            .write(to: appFile, atomically: false, encoding: .utf8)
        result = try finish(process)
        try require(result.isEmpty && Date().timeIntervalSince(queued) < 4, "replying in Claude releases the hold")

        // Typing in the message field while a turn is held replies to its question.
        var typed = event("Stop", ["last_assistant_message": "Shall I deploy it too?"])
        typed["transcript_path"] = plainFile.path
        process = try startHook(hook, typed, wait: true)
        guard waitForPending(runtime) != nil else { throw SmokeFailure.failed("held turn for a typed reply") }
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("17-expanded-message-reply.png"))
        runtime.send(event: test + "message:\(session):Not yet, wait for review")
        let typedReply = json(try finish(process))
        try require(typedReply?["reason"] as? String == "The user replied from the notch: Not yet, wait for review",
                    "the message field answers a held question")
        // Once the turn has ended, the field takes nothing more.
        try require(try runHook(hook, event("Stop", ["last_assistant_message": "Holding off."])).status == 0, "turn ends")
        try require(waitFor { (try? runtime.activitySnapshot().activities.contains { $0.id == "done-" + session }) == true },
                    "Done after the reply")
        runtime.send(event: test + "message:\(session):too late")
        try require((try http("POST", "/inbox", body: #"{"session_id":"\#(session)"}"#).json["messages"] as? [Any])?.isEmpty == true,
                    "an idle session queues no messages")
        try renderTab(runtime, .expanded, CGSize(width: 836, height: 520), renders.appendingPathComponent("18-expanded-message-idle.png"))
        try require(waitFor { (try? runtime.activitySnapshot().activities.contains { $0.id.hasPrefix("act-") }) == false },
                    "the notch withdraws the question")

        // Answering a permission in Claude: once Claude uses the tool, the notch clears it.
        process = try startHook(hook, event("PermissionRequest", bash), wait: true)
        guard waitForPending(runtime) != nil else { throw SmokeFailure.failed("permission for app answer") }
        try require(try runHook(hook, event("PostToolUse", bash)).status == 0, "hook reports the tool ran")
        try require(waitFor { (try? runtime.activitySnapshot().activities.contains { $0.id.hasPrefix("act-") }) == false },
                    "a permission answered in Claude leaves the notch")
        process.terminate()
        _ = try? finish(process)

        // Without Boring Notch, the hook steps aside at once.
        let started = Date()
        let offline = try runHook(hook, event("PermissionRequest", bash), wait: true, port: 1)
        try require(offline.output.isEmpty && offline.status == 0 && Date().timeIntervalSince(started) < 5,
                    "unreachable notch leaves Claude to ask as usual")

        // Turning Agents off stops the server and hands decisions back.
        runtime.send(event: test + "server-off")
        try require(waitFor { (try? http("GET", "/health")) == nil }, "switch off closes the port")
        runtime.send(event: test + "server-on")
        try require(waitFor { (try? http("GET", "/health").status) == 200 }, "switch on reopens the port")

        // Stopping the extension closes the port.
        try require(runtime.settingsController() != nil, "settings controller")
        if let settings = runtime.settingsController() {
            try capture(settings.view, size: CGSize(width: 460, height: 640), to: renders.appendingPathComponent("11-settings.png"),
                        background: NSColor(calibratedWhite: 0.17, alpha: 1))
        }
        print("Notch agents smoke test passed. Renders: \(renders.path)")
    }

    // MARK: Hook processes

    @MainActor
    static func startHook(_ hook: String, _ event: [String: Any], wait: Bool, flag: String? = nil,
                          port: UInt16 = smokePort) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", hook] + (wait ? ["--wait"] : []) + (flag.map { [$0] } ?? [])
        process.environment = ["NOTCH_AGENTS_TOKEN": smokeToken, "NOTCH_AGENTS_PORT": String(port),
                               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                               "NOTCH_AGENTS_LOG": FileManager.default.temporaryDirectory.appendingPathComponent("agents-smoke-hook.log").path]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: event))
        try input.fileHandleForWriting.close()
        return process
    }

    @MainActor
    static func finish(_ process: Process) throws -> String {
        let deadline = Date(timeIntervalSinceNow: 20)
        while process.isRunning, Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        guard !process.isRunning else { process.terminate(); throw SmokeFailure.failed("hook did not finish") }
        let data = (process.standardOutput as? Pipe)?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    @MainActor
    static func runHook(_ hook: String, _ event: [String: Any], wait: Bool = false, flag: String? = nil,
                        port: UInt16 = smokePort) throws -> (status: Int32, output: String) {
        let process = try startHook(hook, event, wait: wait, flag: flag, port: port)
        let output = try finish(process)
        return (process.terminationStatus, output)
    }

    @MainActor
    static func waitForPending(_ runtime: ExtensionRuntime) -> String? {
        var found: String?
        _ = waitFor {
            found = (try? runtime.activitySnapshot().activities.first { $0.id.hasPrefix("act-") })?.map { String($0.id.dropFirst(4)) }
            return found != nil
        }
        return found
    }

    static func json(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    @MainActor
    static func renderTab(_ runtime: ExtensionRuntime, _ presentation: ExtensionTabPresentation, _ size: CGSize, _ url: URL) throws {
        guard let tab = runtime.tabController(id: "agents", context: ExtensionTabLayoutContext(
            presentation: presentation, displayID: nil, contentSize: size)) else {
            throw SmokeFailure.failed("\(presentation) tab controller")
        }
        // The drop-down sits on dark frosted glass; approximate it.
        try capture(tab.view, size: size, to: url,
                    background: presentation == .expanded ? NSColor(calibratedWhite: 0.11, alpha: 1) : .black)
    }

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
