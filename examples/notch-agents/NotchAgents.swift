// SPDX-License-Identifier: GPL-3.0-only
//
// Notch Agents: a Boring Notch extension that mirrors your Claude Code
// sessions in the notch. Claude Code hooks (notch-agents-hook) report what each
// session is doing over HTTP on 127.0.0.1; the notch shows sessions and their
// conversations, alerts when a session finishes or needs you, and lets you
// approve tool permissions and answer Claude's questions.
//
// Imports system frameworks only, never the host app module. Built separately
// by build.sh against the public C ABI in docs/extension-api.h, with
// ../shared/LocalHTTPServer.swift.

import AppKit
import Combine
import Network
import SwiftUI

public typealias BNExtensionCommand = @convention(c) (
    UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Double
) -> Void

// MARK: - Settings

enum AgentsDefaults {
    static let prefix = "dev.kunalvirwal.notch-agents."
    static let defaultPort: UInt16 = 47475
    static let waitRange: ClosedRange<Int> = 10...570

    private static let portKey = prefix + "port"
    private static let tokenKey = prefix + "token"
    private static let enabledKey = prefix + "enabled"
    private static let waitKey = prefix + "waitSeconds"
    private static let workingKey = prefix + "showWorking"
    private static let finishKey = prefix + "notifyOnFinish"

    static var port: UInt16 {
        get {
            let stored = UserDefaults.standard.integer(forKey: portKey)
            return (1024...65535).contains(stored) ? UInt16(stored) : defaultPort
        }
        set { UserDefaults.standard.set(Int(newValue), forKey: portKey) }
    }

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    /// How long Claude waits for an answer in the notch before asking in the
    /// terminal instead.
    static var waitSeconds: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: waitKey)
            return waitRange.contains(stored) ? stored : 120
        }
        set { UserDefaults.standard.set(min(max(newValue, waitRange.lowerBound), waitRange.upperBound), forKey: waitKey) }
    }

    static var showWorking: Bool {
        get { UserDefaults.standard.object(forKey: workingKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: workingKey) }
    }

    static var notifyOnFinish: Bool {
        get { UserDefaults.standard.object(forKey: finishKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: finishKey) }
    }

    static var token: String {
        if let stored = UserDefaults.standard.string(forKey: tokenKey), stored.count == 64 { return stored }
        return regenerateToken()
    }

    @discardableResult
    static func regenerateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        UserDefaults.standard.set(token, forKey: tokenKey)
        publishConnection(token: token)
        return token
    }

    /// Writes ~/.config/boring-notch/notch-agents.json for hooks and scripts.
    static func publishConnection(token: String? = nil) {
        ConnectionFile.write(name: "notch-agents", port: port, token: token ?? self.token)
    }
}


// MARK: - Model

enum SessionPhase: String {
    case working, waiting, finished, idle, ended

    var label: String {
        switch self {
        case .working: return "Running"
        case .waiting: return "Needs input"
        case .finished: return "Idle"
        case .idle: return "Idle"
        case .ended: return "Ended"
        }
    }

    var color: Color {
        switch self {
        case .working: return Theme.blue
        case .waiting: return Theme.amber
        case .finished, .idle: return Theme.dim
        case .ended: return Theme.faint
        }
    }
}

struct TimelineItem: Identifiable, Equatable {
    /// `message` is one you sent from the notch, with its delivery status.
    enum Kind: String { case user, assistant, tool, decision, message }
    /// Where a message sent from the notch is.
    enum Delivery: Equatable {
        /// Waiting for the agent's next step: after a tool call, or the end of its turn.
        case queued
        case delivered
        /// The session ended first.
        case notDelivered
    }
    let id: String
    let kind: Kind
    let text: String
    let date: Date
    var delivery: Delivery? = nil
}

struct QuestionOption: Equatable {
    let label: String
    let detail: String
}

struct Question: Equatable, Identifiable {
    var id: String { text }
    let text: String
    let header: String
    let options: [QuestionOption]
    let multiSelect: Bool
}

struct PendingAction: Identifiable, Equatable {
    enum Kind: Equatable {
        case permission(tool: String, summary: String, detail: String)
        case question([Question])
        /// The turn ended asking you something; your reply continues it.
        case reply(question: String, choices: [String])
    }

    let id: String
    let sessionID: String
    let kind: Kind
    let createdAt: Date
    let deadline: Date
    /// What the request came from, such as the end-of-turn question's tool call.
    var sourceID: String? = nil
    var agent = "agent"
    var host = ""

    /// One line naming what is asked.
    var title: String {
        switch kind {
        case .permission(let tool, _, _): return "Allow \(tool)?"
        case .question(let questions): return questions.first?.text ?? "Question"
        case .reply(let question, _): return question
        }
    }

    var isQuestion: Bool { if case .question = kind { return true } else { return false } }
}

enum Decision: Equatable {
    case allow
    case deny(String)
    case answer([String: String])
    case reply(String)
    case terminal

    var json: [String: Any] {
        switch self {
        case .allow: return ["status": "decided", "decision": "allow"]
        case .deny(let message): return ["status": "decided", "decision": "deny", "message": message]
        case .answer(let answers): return ["status": "decided", "decision": "answer", "answers": answers]
        case .reply(let text): return ["status": "decided", "decision": "reply", "text": text]
        case .terminal: return ["status": "decided", "decision": "terminal"]
        }
    }
}

struct AgentSession: Identifiable, Equatable {
    let id: String
    var cwd: String
    var agent = "agent"
    var host = ""
    var title: String?
    var phase: SessionPhase = .idle
    var updatedAt: Date
    var timeline: [TimelineItem] = []
    var lastError: String?

    var project: String {
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? "—" : name
    }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let prompt = timeline.last(where: { $0.kind == .user })?.text, !prompt.isEmpty {
            return String(prompt.split(whereSeparator: \.isNewline).first ?? "").prefix(80).description
        }
        return String(id.prefix(8))
    }

    var lastLine: String {
        guard let item = timeline.last else { return "No messages yet" }
        let line = item.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? item.text
        switch item.kind {
        case .user, .message: return "› " + line
        case .tool, .decision: return line
        case .assistant: return line
        }
    }
}

/// A short alert in the closed notch.
struct AgentNotice: Identifiable, Equatable {
    enum Kind: Equatable { case needsYou, finished, failed, working }
    let id: String
    let sessionID: String?
    let kind: Kind
    let label: String
    let detail: String
    let relevance: String
    let expiresAt: Date?
}

struct RequestOption: Equatable {
    let label: String
    let detail: String
    let decision: Decision?
}

/// A request that has been answered: delivered from the notch, or closed
/// because it was answered in the agent, timed out or was handed back.
struct ResolvedRequest: Identifiable, Equatable {
    var id: String { action.id }
    let action: PendingAction
    let delivered: Bool
    let note: String
    let at: Date
}

// MARK: - Requests from the hook

enum RequestError: Error {
    case invalid(String)
    case duplicate
    var message: String {
        switch self {
        case .invalid(let text): return text
        case .duplicate: return "this question was already shown"
        }
    }
}

enum Limits {
    static let maximumSessions = 30
    static let maximumTimeline = 200
    static let maximumText = 6_000
    static let maximumPending = 16
    static let maximumQuestions = 4
    static let maximumOptions = 8
    /// Messages waiting for one session's next step.
    static let maximumQueued = 8
    static let maximumMessage = 4_000
    static let idleAfter: TimeInterval = 30 * 60
    static let forgetEndedAfter: TimeInterval = 60 * 60
    static let finishedNoticeSeconds: TimeInterval = 8
    static let longPollSeconds: TimeInterval = 25

    static func clip(_ text: String, _ count: Int = maximumText) -> String {
        text.count <= count ? text : String(text.prefix(count)) + "…"
    }

    /// A short agent or host name for display.
    static func name(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              text.count <= 40, text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text
    }

    static func validID(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 128,
              value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil else { return nil }
        return value
    }
}

struct EventPayload {
    let event: String
    let sessionID: String
    let cwd: String
    let title: String?
    let prompt: String?
    let toolSummary: String?
    let lastAssistant: String?
    let message: String?
    let notificationType: String?
    let messages: [TimelineItem]
    let agent: String?
    let host: String?

    init(json object: [String: Any]) throws {
        guard let event = object["event"] as? String, event.count <= 64 else { throw RequestError.invalid("missing event") }
        guard let session = Limits.validID(object["session_id"] as? String) else { throw RequestError.invalid("missing session_id") }
        self.event = event
        sessionID = session
        cwd = Limits.clip(object["cwd"] as? String ?? "", 1024)
        title = (object["title"] as? String).map { Limits.clip($0, 200) }
        prompt = (object["prompt"] as? String).map { Limits.clip($0) }
        toolSummary = (object["tool_summary"] as? String).map { Limits.clip($0, 400) }
        lastAssistant = (object["last_assistant_message"] as? String).map { Limits.clip($0) }
        message = (object["message"] as? String).map { Limits.clip($0, 400) }
        notificationType = (object["notification_type"] as? String).map { Limits.clip($0, 64) }
        agent = Limits.name(object["agent"])
        host = Limits.name(object["host"])
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        messages = ((object["messages"] as? [[String: Any]]) ?? []).prefix(60).compactMap { item in
            guard let id = item["id"] as? String, id.count <= 160,
                  let role = (item["role"] as? String).flatMap(TimelineItem.Kind.init(rawValue:)),
                  [.user, .assistant, .tool].contains(role),
                  let text = item["text"] as? String, !text.isEmpty else { return nil }
            let date = (item["ts"] as? String).flatMap { formatter.date(from: $0) } ?? Date()
            return TimelineItem(id: id, kind: role, text: Limits.clip(text), date: date)
        }
    }
}

enum ActionParser {
    static func parse(_ object: [String: Any], now: Date, waitSeconds: Int) throws -> PendingAction {
        guard let session = Limits.validID(object["session_id"] as? String) else { throw RequestError.invalid("missing session_id") }
        let kind: PendingAction.Kind
        switch object["kind"] as? String {
        case "permission":
            let tool = Limits.clip(object["tool_name"] as? String ?? "Tool", 120)
            kind = .permission(tool: tool,
                               summary: Limits.clip(object["tool_summary"] as? String ?? "", 400),
                               detail: Limits.clip(object["tool_detail"] as? String ?? "", 4_000))
        case "question":
            let raw = (object["questions"] as? [[String: Any]]) ?? []
            let questions: [Question] = raw.prefix(Limits.maximumQuestions).compactMap { item in
                guard let text = item["question"] as? String, !text.isEmpty else { return nil }
                let options = ((item["options"] as? [[String: Any]]) ?? []).prefix(Limits.maximumOptions).compactMap { option -> QuestionOption? in
                    guard let label = option["label"] as? String, !label.isEmpty else { return nil }
                    return QuestionOption(label: Limits.clip(label, 200), detail: Limits.clip(option["description"] as? String ?? "", 400))
                }
                return Question(text: Limits.clip(text, 600), header: Limits.clip(item["header"] as? String ?? "", 40),
                                options: options, multiSelect: item["multiSelect"] as? Bool ?? false)
            }
            guard !questions.isEmpty else { throw RequestError.invalid("questions must not be empty") }
            kind = .question(questions)
        case "reply":
            let question = Limits.clip(object["question"] as? String ?? "", 600)
            guard !question.isEmpty else { throw RequestError.invalid("question must not be empty") }
            let choices = ((object["choices"] as? [String]) ?? []).prefix(4).map { Limits.clip($0, 60) }.filter { !$0.isEmpty }
            kind = .reply(question: question, choices: Array(choices))
        default:
            throw RequestError.invalid("kind must be permission, question or reply")
        }
        let id = "r-" + UUID().uuidString.lowercased().prefix(12)
        return PendingAction(id: String(id), sessionID: session, kind: kind, createdAt: now,
                             deadline: now.addingTimeInterval(TimeInterval(waitSeconds)),
                             sourceID: (object["source_id"] as? String).map { Limits.clip($0, 128) },
                             agent: Limits.name(object["agent"]) ?? "agent", host: Limits.name(object["host"]) ?? "")
    }
}

// MARK: - State

@MainActor
final class AgentsState: ObservableObject {
    @Published private(set) var sessions: [AgentSession] = []
    @Published private(set) var pending: [PendingAction] = []
    @Published private(set) var notices: [AgentNotice] = []
    @Published var selectedSessionID: String?

    enum Mode: String { case sessions, needsInput }
    @Published var mode: Mode = .sessions
    @Published var selectedRequestID: String?
    /// The session row the arrow keys are on in the tab's Sessions view.
    @Published var sessionCursor: String?
    /// The option the arrow keys are on in the selected request. Nothing is
    /// highlighted until you press an arrow, so a stray Return can't approve.
    @Published var optionCursor: Int?
    /// Whether the drop-down's reply field has the keyboard. The arrow keys
    /// reach it after the last choice, and picking "Type a reply…" opens the
    /// drop-down with it focused.
    @Published var replyFocused = false
    /// Requests already answered, newest first, for the Needs input list.
    @Published private(set) var resolved: [ResolvedRequest] = []

    @Published var serverStatus = "Starting…"
    @Published var isListening = false
    @Published private(set) var serverEnabled = AgentsDefaults.enabled
    @Published private(set) var lastEventAt: Date?
    @Published var showWorking = AgentsDefaults.showWorking { didSet { AgentsDefaults.showWorking = showWorking; refreshNotices() } }
    @Published var notifyOnFinish = AgentsDefaults.notifyOnFinish { didSet { AgentsDefaults.notifyOnFinish = notifyOnFinish } }
    private(set) var isAvailable = true

    var activitiesChanged: (() -> Void)?
    /// The alerts last announced to the host.
    private var publishedNotices: [AgentNotice] = []
    var serverEnabledChanged: ((Bool) -> Void)?

    /// Decisions waiting to be collected by the hook's long poll.
    private var decisions: [String: Decision] = [:]
    /// End-of-turn questions already shown, so a later stop in the same turn
    /// isn't held for the same question again.
    private var seenSources: [String] = []
    private var waiters: [String: [(Decision?) -> Void]] = [:]
    /// Messages sent from the notch that the session's hook hasn't collected
    /// yet, by session, oldest first: (timeline item id, text).
    private var outbox: [String: [(id: String, text: String)]] = [:]
    /// Whether the drop-down's message field has the keyboard, so the arrow
    /// keys move its cursor instead of the session list.
    @Published var composerFocused = false

    func setServerEnabled(_ enabled: Bool) {
        guard isAvailable, enabled != serverEnabled else { return }
        serverEnabled = enabled
        AgentsDefaults.enabled = enabled
        if !enabled { resolveAll(.terminal) }
        serverEnabledChanged?(enabled)
    }

    // MARK: Sessions

    func session(id: String?) -> AgentSession? {
        guard let id else { return nil }
        return sessions.first { $0.id == id }
    }

    var selectedSession: AgentSession? {
        session(id: selectedSessionID) ?? sessions.first
    }

    func pending(for sessionID: String) -> PendingAction? {
        pending.first { $0.sessionID == sessionID }
    }

    var workingCount: Int { sessions.filter { $0.phase == .working }.count }

    /// Moves `current` through the session list, stopping at either end.
    func step(from current: String?, by offset: Int) -> String? {
        guard !sessions.isEmpty else { return nil }
        guard let current, let index = sessions.firstIndex(where: { $0.id == current }) else {
            return offset > 0 ? sessions.first?.id : sessions.last?.id
        }
        return sessions[min(max(index + offset, 0), sessions.count - 1)].id
    }

    var selectedRequest: PendingAction? {
        pending.first { $0.id == selectedRequestID } ?? pending.first
    }

    /// The choices a request offers, in order. A nil decision opens the
    /// drop-down to type or to answer several questions at once.
    func options(for action: PendingAction) -> [RequestOption] {
        switch action.kind {
        case .permission:
            return [RequestOption(label: "Allow", detail: "", decision: .allow),
                    RequestOption(label: "Deny", detail: "", decision: .deny("Denied from the notch"))]
        case .question(let questions):
            guard questions.count == 1, let question = questions.first, !question.multiSelect else {
                return [RequestOption(label: "Answer in the expanded view", detail: "", decision: nil)]
            }
            return question.options.map {
                RequestOption(label: $0.label, detail: $0.detail, decision: .answer([question.text: $0.label]))
            }
        case .reply(_, let choices):
            return choices.map { RequestOption(label: $0, detail: "", decision: .reply($0)) }
                + [RequestOption(label: "Type a reply…", detail: "", decision: nil)]
        }
    }

    /// ↑ and ↓ in the tab: between waiting requests when their choices sit side
    /// by side (← → picks one), through a list of choices, or the sessions.
    func moveHighlight(_ offset: Int) {
        if mode == .needsInput, let action = selectedRequest, optionsSideBySide(action) {
            moveRequest(offset)
            return
        }
        if mode == .needsInput, let action = selectedRequest {
            let count = options(for: action).count
            guard count > 0 else { return }
            optionCursor = optionCursor.map { min(max($0 + offset, 0), count - 1) } ?? (offset > 0 ? 0 : count - 1)
            return
        }
        sessionCursor = step(from: sessionCursor, by: offset)
    }

    /// Whether the short notch lays a request's options side by side.
    func optionsSideBySide(_ action: PendingAction) -> Bool {
        if case .permission = action.kind { return true }
        return options(for: action).count <= 2
    }

    /// ← and → in the tab: across side-by-side options, in the order shown.
    func moveHighlightAcross(_ offset: Int) {
        guard mode == .needsInput, let action = selectedRequest, optionsSideBySide(action) else { return }
        moveOption(offset)
    }

    /// Moves the highlight through the selected request's choices, in the
    /// order shown. Permission buttons show Deny (option 1) left of Allow (0).
    func moveOption(_ offset: Int) {
        guard mode == .needsInput, let action = selectedRequest else { return }
        if case .permission = action.kind {
            optionCursor = offset < 0 ? 1 : 0
            return
        }
        let count = options(for: action).count
        guard count > 0 else { return }
        optionCursor = optionCursor.map { min(max($0 + offset, 0), count - 1) } ?? (offset > 0 ? 0 : count - 1)
    }

    /// Return in the tab. Answers with the highlighted option, or names the
    /// session to open in the drop-down.
    func activateHighlight() -> String? {
        if mode == .needsInput {
            guard let action = selectedRequest else { return nil }
            guard let index = optionCursor else { return nil }
            let choices = options(for: action)
            guard choices.indices.contains(index) else { return nil }
            if let decision = choices[index].decision {
                decide(action.id, decision)
                return nil
            }
            if case .reply = action.kind { replyFocused = true }
            optionCursor = nil
            return action.sessionID
        }
        return sessionCursor ?? sessions.first?.id
    }

    func setMode(_ mode: Mode) {
        self.mode = mode
        optionCursor = nil
        replyFocused = false
    }

    /// ↑ and ↓ in the drop-down's Needs input view: down through the selected
    /// request's choices, then its reply field, then on to the next request;
    /// up the same way back. Permissions and multi-question forms have no list
    /// to walk, so there the arrows move between requests.
    func moveThroughRequest(_ offset: Int) {
        guard let action = selectedRequest else { return }
        if case .permission = action.kind { moveRequest(offset); return }
        if case .question(let questions) = action.kind, questions.count != 1 || questions.contains(where: \.multiSelect) {
            moveRequest(offset)
            return
        }
        // The drop-down shows the reply field in place of "Type a reply…".
        let count = options(for: action).filter { $0.decision != nil }.count
        if offset > 0 {
            if replyFocused {
                if pending.last?.id != action.id { moveRequest(1) }
            } else if let cursor = optionCursor, cursor < count - 1 {
                optionCursor = cursor + 1
            } else if optionCursor == nil, count > 0 {
                optionCursor = 0
            } else {
                optionCursor = nil
                replyFocused = true
            }
        } else {
            if replyFocused {
                replyFocused = false
                if count > 0 { optionCursor = count - 1 } else { moveRequest(-1) }
            } else if let cursor = optionCursor, cursor > 0 {
                optionCursor = cursor - 1
            } else if pending.first?.id != action.id {
                moveRequest(-1)
            }
        }
    }

    /// Selects the waiting request before or after the current one.
    func moveRequest(_ offset: Int) {
        let ids = pending.map(\.id)
        guard !ids.isEmpty else { return }
        let index = selectedRequest.flatMap { ids.firstIndex(of: $0.id) } ?? (offset > 0 ? -1 : ids.count)
        selectedRequestID = ids[min(max(index + offset, 0), ids.count - 1)]
        optionCursor = nil
        replyFocused = false
    }

    /// Tab: between Sessions and Needs input.
    func toggleMode() { setMode(mode == .sessions ? .needsInput : .sessions) }

    func moveSelection(_ offset: Int) { selectedSessionID = step(from: selectedSession?.id, by: offset) }

    private func withSession(_ id: String, cwd: String, now: Date, _ change: (inout AgentSession) -> Void) {
        if let index = sessions.firstIndex(where: { $0.id == id }) {
            var session = sessions[index]
            if !cwd.isEmpty { session.cwd = cwd }
            change(&session)
            session.updatedAt = now
            sessions[index] = session
        } else {
            var session = AgentSession(id: id, cwd: cwd, updatedAt: now)
            change(&session)
            sessions.append(session)
        }
        sessions.sort { $0.updatedAt > $1.updatedAt }
        if sessions.count > Limits.maximumSessions {
            let keep = Set(pending.map(\.sessionID))
            while sessions.count > Limits.maximumSessions,
                  let index = sessions.lastIndex(where: { !keep.contains($0.id) }) {
                sessions.remove(at: index)
            }
        }
    }

    func apply(_ payload: EventPayload, now: Date = Date()) {
        guard isAvailable else { return }
        lastEventAt = now
        withSession(payload.sessionID, cwd: payload.cwd, now: now) { session in
            if let title = payload.title, !title.isEmpty { session.title = title }
            if let agent = payload.agent { session.agent = agent }
            if let host = payload.host { session.host = host }
            merge(payload.messages, into: &session)
            switch payload.event {
            case "SessionStart":
                if session.phase == .ended { session.phase = .idle }
            case "UserPromptSubmit":
                session.phase = .working
                session.lastError = nil
                if let prompt = payload.prompt, !session.timeline.contains(where: { $0.kind == .user && $0.text == prompt }) {
                    append(TimelineItem(id: "p-\(now.timeIntervalSince1970)", kind: .user, text: prompt, date: now), to: &session)
                }
            case "PreToolUse", "PostToolUse", "SubagentStop":
                if session.phase != .waiting { session.phase = .working }
            case "Stop":
                session.phase = .finished
                if let text = payload.lastAssistant, !text.isEmpty,
                   session.timeline.last(where: { $0.kind == .assistant })?.text != text {
                    append(TimelineItem(id: "s-\(now.timeIntervalSince1970)", kind: .assistant, text: text, date: now), to: &session)
                }
            case "StopFailure":
                session.phase = .finished
                session.lastError = payload.message ?? "Stopped with an error"
            case "Notification":
                if payload.notificationType == "permission_prompt", pending(for: payload.sessionID) == nil {
                    session.phase = .waiting
                }
            case "SessionEnd":
                session.phase = .ended
            default:
                break
            }
        }
        if payload.event == "SessionEnd" {
            resolve(sessionID: payload.sessionID, with: .terminal)
            dropOutbox(payload.sessionID, now: now)
        }
        // Claude used the tool: its permission or question was answered in Claude.
        if payload.event == "PostToolUse", let tool = payload.toolSummary?.components(separatedBy: " · ").first {
            for action in pending where action.sessionID == payload.sessionID {
                switch action.kind {
                case .permission(let name, _, _) where name == tool: cancel(action.id, handoff: .app)
                case .question where tool == "AskUserQuestion": cancel(action.id, handoff: .app)
                default: break
                }
            }
        }
        if payload.event == "UserPromptSubmit" || payload.event == "PostToolUse" {
            // A session that moves on was answered somewhere else.
            if payload.event == "UserPromptSubmit" {
                for action in pending where action.sessionID == payload.sessionID { cancel(action.id, handoff: .app) }
            }
        }
        if payload.event == "Stop", notifyOnFinish, let session = session(id: payload.sessionID) {
            post(AgentNotice(id: "done-\(session.id)", sessionID: session.id, kind: .finished, label: "Done",
                             detail: "\(session.agent) · \(session.project)", relevance: "active",
                             expiresAt: now.addingTimeInterval(Limits.finishedNoticeSeconds)))
        } else if payload.event == "StopFailure", let session = session(id: payload.sessionID) {
            post(AgentNotice(id: "done-\(session.id)", sessionID: session.id, kind: .failed, label: "Failed",
                             detail: "\(session.agent) · \(session.project)", relevance: "active",
                             expiresAt: now.addingTimeInterval(Limits.finishedNoticeSeconds)))
        } else if payload.event == "UserPromptSubmit" {
            dropNotice("done-\(payload.sessionID)")
        }
        refreshNotices(now: now)
    }

    private func merge(_ items: [TimelineItem], into session: inout AgentSession) {
        guard !items.isEmpty else { return }
        let known = Set(session.timeline.map(\.id))
        for item in items where !known.contains(item.id) {
            // A prompt or final reply recorded from the hook fields may arrive
            // again from the transcript under its real id.
            if let index = session.timeline.firstIndex(where: {
                ($0.id.hasPrefix("p-") || $0.id.hasPrefix("s-")) && $0.kind == item.kind && $0.text == item.text
            }) {
                session.timeline[index] = item
                continue
            }
            session.timeline.append(item)
        }
        session.timeline.sort { $0.date < $1.date }
        if session.timeline.count > Limits.maximumTimeline {
            session.timeline.removeFirst(session.timeline.count - Limits.maximumTimeline)
        }
    }

    private func append(_ item: TimelineItem, to session: inout AgentSession) {
        session.timeline.append(item)
        if session.timeline.count > Limits.maximumTimeline { session.timeline.removeFirst() }
    }

    func forget(_ sessionID: String) {
        resolve(sessionID: sessionID, with: .terminal)
        outbox.removeValue(forKey: sessionID)
        sessions.removeAll { $0.id == sessionID }
        notices.removeAll { $0.sessionID == sessionID }
        if selectedSessionID == sessionID { selectedSessionID = nil }
        refreshNotices()
    }

    func clearEnded() {
        sessions.removeAll { $0.phase == .ended }
        refreshNotices()
    }

    // MARK: Messages from the notch

    /// What sending a message to a session does now.
    enum MessageRoute: Equatable {
        /// The turn ended on a question that is being held: the message is the reply.
        case reply
        /// The agent is working: it gets the message after its current step.
        case queue
        /// Nothing is running to take it.
        case unavailable
    }

    func messageRoute(for sessionID: String) -> MessageRoute {
        guard isAvailable, serverEnabled, let session = session(id: sessionID) else { return .unavailable }
        if let action = pending(for: sessionID), case .reply = action.kind { return .reply }
        switch session.phase {
        case .working, .waiting: return .queue
        case .finished, .idle, .ended: return .unavailable
        }
    }

    func queuedCount(for sessionID: String) -> Int { outbox[sessionID]?.count ?? 0 }

    /// Sends a message typed in the drop-down to a session. Returns whether it
    /// was taken.
    @discardableResult
    func sendMessage(_ raw: String, to sessionID: String, now: Date = Date()) -> Bool {
        let text = Limits.clip(raw.trimmingCharacters(in: .whitespacesAndNewlines), Limits.maximumMessage)
        guard !text.isEmpty else { return false }
        switch messageRoute(for: sessionID) {
        case .unavailable:
            return false
        case .reply:
            guard let action = pending(for: sessionID) else { return false }
            decide(action.id, .reply(text))
            return true
        case .queue:
            guard queuedCount(for: sessionID) < Limits.maximumQueued else { return false }
            let id = "m-" + UUID().uuidString.lowercased().prefix(12)
            outbox[sessionID, default: []].append((String(id), text))
            withSession(sessionID, cwd: "", now: now) { session in
                append(TimelineItem(id: String(id), kind: .message, text: text, date: now, delivery: .queued), to: &session)
            }
            return true
        }
    }

    /// The hook collects a session's queued messages to hand to the agent.
    func takeMessages(for sessionID: String, now: Date = Date()) -> [String] {
        guard let queued = outbox.removeValue(forKey: sessionID), !queued.isEmpty else { return [] }
        setDelivery(Set(queued.map { $0.id }), .delivered, in: sessionID, now: now)
        return queued.map { $0.text }
    }

    /// Takes back a message that hasn't been collected yet.
    func withdrawMessage(_ id: String, in sessionID: String) {
        guard var queued = outbox[sessionID], queued.contains(where: { $0.id == id }) else { return }
        queued.removeAll { $0.id == id }
        outbox[sessionID] = queued.isEmpty ? nil : queued
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index].timeline.removeAll { $0.id == id }
    }

    private func dropOutbox(_ sessionID: String, now: Date) {
        guard let queued = outbox.removeValue(forKey: sessionID) else { return }
        setDelivery(Set(queued.map { $0.id }), .notDelivered, in: sessionID, now: now)
    }

    private func setDelivery(_ ids: Set<String>, _ delivery: TimelineItem.Delivery, in sessionID: String, now: Date) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        for item in sessions[index].timeline.indices where ids.contains(sessions[index].timeline[item].id) {
            sessions[index].timeline[item].delivery = delivery
        }
    }

    // MARK: Pending actions

    func add(_ action: PendingAction) throws {
        guard isAvailable else { throw RequestError.invalid("extension is shutting down") }
        guard pending.count < Limits.maximumPending else { throw RequestError.invalid("too many pending requests") }
        if let source = action.sourceID, !source.isEmpty {
            guard !seenSources.contains(source) else { throw RequestError.duplicate }
            seenSources.append(source)
            if seenSources.count > 500 { seenSources.removeFirst(100) }
        }
        pending.append(action)
        // A new request takes the Needs input view, with nothing highlighted.
        if selectedRequest?.id == action.id || pending.count == 1 {
            selectedRequestID = action.id
            optionCursor = nil
        }
        mode = .needsInput
        withSession(action.sessionID, cwd: "", now: action.createdAt) { session in
            session.phase = .waiting
            if session.agent == "agent" { session.agent = action.agent }
            if session.host.isEmpty { session.host = action.host }
        }
        refreshNotices(now: action.createdAt)
    }

    /// How a request ended when it wasn't answered in the notch.
    enum Handoff { case button, timeout, app }

    func decide(_ id: String, _ decision: Decision, handoff: Handoff = .button) {
        guard let action = pending.first(where: { $0.id == id }) else { return }
        pending.removeAll { $0.id == id }
        if selectedRequestID == id || selectedRequestID == nil {
            selectedRequestID = pending.first?.id ?? id
            optionCursor = nil
        }
        // Keep what you decided in the conversation.
        let now = Date()
        let agentName = session(id: action.sessionID)?.agent ?? action.agent
        var record: String
        switch (decision, action.kind) {
        case (.allow, .permission(let tool, let summary, _)):
            record = "You allowed \(tool)" + (summary.isEmpty ? "" : ": \(summary)")
        case (.deny, .permission(let tool, let summary, _)):
            record = "You denied \(tool)" + (summary.isEmpty ? "" : ": \(summary)")
        case (.answer(let answers), .question(let questions)):
            record = "You answered: " + questions.compactMap { answers[$0.text] }.joined(separator: " · ")
        case (.reply(let text), _):
            record = "You replied: " + text
        case (.terminal, .reply):
            switch handoff {
            case .app: record = "Closed: you replied in Claude"
            case .timeout: record = "Closed: no reply in time"
            case .button: record = "Closed: left to reply in Claude"
            }
        case (.terminal, _):
            switch handoff {
            case .app: record = "Closed: answered in Claude"
            case .timeout: record = "Closed: not answered in time, asked in Claude"
            case .button: record = "Closed: handed back to Claude"
            }
        default:
            record = "Answered"
        }
        record = record.replacingOccurrences(of: "Claude", with: agentName)
        withSession(action.sessionID, cwd: "", now: now) { session in
            append(TimelineItem(id: "d-\(action.id)", kind: .decision, text: record, date: now), to: &session)
        }
        let delivered: Bool
        switch decision {
        case .terminal: delivered = false
        default: delivered = true
        }
        resolved.insert(ResolvedRequest(action: action, delivered: delivered, note: record, at: now), at: 0)
        if resolved.count > 30 { resolved.removeLast(resolved.count - 30) }
        decisions[id] = decision
        if let callbacks = waiters.removeValue(forKey: id) { callbacks.forEach { $0(decision) } }
        if pending.isEmpty, mode == .needsInput {
            // Show the result briefly, then go back to Sessions so the arrow
            // keys move through something visible.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1.2))
                guard let self, self.pending.isEmpty, self.mode == .needsInput else { return }
                self.setMode(.sessions)
            }
        }
        if pending(for: action.sessionID) == nil {
            withSession(action.sessionID, cwd: "", now: Date()) { session in
                if session.phase == .waiting { session.phase = decision == .terminal ? .waiting : .working }
                if case .deny = decision { session.phase = .working }
            }
        }
        refreshNotices()
    }

    /// The hook gave up waiting; Claude asks in the terminal now.
    func cancel(_ id: String, handoff: Handoff = .timeout) {
        guard pending.contains(where: { $0.id == id }) else { return }
        decide(id, .terminal, handoff: handoff)
        decisions.removeValue(forKey: id)  // the hook has gone; nobody collects it
    }

    private func resolve(sessionID: String, with decision: Decision) {
        for action in pending where action.sessionID == sessionID { decide(action.id, decision) }
    }

    private func resolveAll(_ decision: Decision) {
        for action in pending { decide(action.id, decision) }
    }

    /// Answers a long poll now if decided, otherwise when decided or after
    /// `Limits.longPollSeconds` with nil (still pending).
    func wait(for id: String, reply: @escaping (Decision?) -> Void) -> Bool {
        if let decision = decisions.removeValue(forKey: id) {
            reply(decision)
            return true
        }
        guard pending.contains(where: { $0.id == id }) else { return false }
        waiters[id, default: []].append(reply)
        return true
    }

    func timeOutWaiter(_ id: String) {
        guard let callbacks = waiters.removeValue(forKey: id) else { return }
        callbacks.forEach { $0(nil) }
    }

    // MARK: Notices

    private func post(_ notice: AgentNotice) {
        notices.removeAll { $0.id == notice.id }
        notices.append(notice)
    }

    private func dropNotice(_ id: String) {
        notices.removeAll { $0.id == id }
    }

    /// Rebuilds the alerts that follow state (needs-you, working) and keeps
    /// timed ones (done, failed) until they expire.
    func refreshNotices(now: Date = Date()) {
        var next = notices.filter { notice in
            (notice.kind == .finished || notice.kind == .failed) && (notice.expiresAt.map { $0 > now } ?? true)
        }
        for action in pending {
            let session = session(id: action.sessionID)
            let detail = [session?.agent ?? action.agent, session?.project].compactMap { $0 }.joined(separator: " · ")
            next.append(AgentNotice(id: "act-\(action.id)", sessionID: action.sessionID, kind: .needsYou,
                                    label: "Needs input", detail: detail, relevance: "timeSensitive", expiresAt: nil))
        }
        // Idle out sessions that stopped reporting, and forget long-ended ones.
        for index in sessions.indices where sessions[index].phase == .working
            && now.timeIntervalSince(sessions[index].updatedAt) > Limits.idleAfter {
            sessions[index].phase = .idle
        }
        sessions.removeAll { $0.phase == .ended && now.timeIntervalSince($0.updatedAt) > Limits.forgetEndedAfter }
        let working = sessions.filter { $0.phase == .working }
        if showWorking, pending.isEmpty, let first = working.first {
            next.append(AgentNotice(id: "working", sessionID: first.id, kind: .working,
                                    label: working.count > 1 ? "\(working.count) running" : "Running",
                                    detail: working.count > 1 ? "agents" : "\(first.agent) · \(first.project)",
                                    relevance: "passive", expiresAt: nil))
        }
        // Compare with what the host last saw: post() and dropNotice() change
        // `notices` directly, so comparing with it would miss a new "Done".
        notices = next
        if next != publishedNotices {
            publishedNotices = next
            activitiesChanged?()
        }
    }

    func notice(id: String) -> AgentNotice? { notices.first { $0.id == id } }

    func shutdown() {
        resolveAll(.terminal)
        outbox.removeAll()
        waiters.values.flatMap { $0 }.forEach { $0(nil) }
        waiters.removeAll()
        isAvailable = false
        activitiesChanged = nil
        serverEnabledChanged = nil
        notices.removeAll()
        publishedNotices.removeAll()
    }
}

// MARK: - Request routing

enum AgentsRouter {
    @MainActor
    static func route(_ request: HTTPRequest, state: AgentsState, token: String, port: UInt16,
                      reply: @escaping @Sendable (HTTPResponse) -> Void) {
        if let refusal = LocalHTTPAuth.refuseNonLocal(request, port: port) { return reply(refusal) }
        if request.method == "GET", request.path == "/health" {
            return reply(.ok(["service": "notch-agents", "version": "1.0.0"]))
        }
        guard LocalHTTPAuth.isAuthorized(request, token: token) else {
            return reply(.error(401, "missing or wrong token: send Authorization: Bearer <token>"))
        }
        guard state.isAvailable else { return reply(.error(503, "extension is shutting down")) }
        guard request.method == "POST" else { return reply(.error(405, "use POST")) }
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            return reply(.error(400, "body must be a JSON object"))
        }
        switch request.path {
        case "/event":
            do {
                state.apply(try EventPayload(json: object))
                reply(.ok())
            } catch let error as RequestError {
                reply(.error(400, error.message))
            } catch {
                reply(.error(400, "invalid event"))
            }
        case "/request":
            guard state.serverEnabled else { return reply(.error(503, "server is off")) }
            do {
                let waitSeconds = AgentsDefaults.waitSeconds
                let action = try ActionParser.parse(object, now: Date(), waitSeconds: waitSeconds)
                try state.add(action)
                reply(.ok(["id": action.id, "waitSeconds": waitSeconds]))
            } catch RequestError.duplicate {
                reply(.error(409, RequestError.duplicate.message))
            } catch let error as RequestError {
                reply(.error(400, error.message))
            } catch {
                reply(.error(400, "invalid request"))
            }
        case "/wait":
            guard let id = object["id"] as? String, id.count <= 64 else { return reply(.error(400, "send {\"id\": \"...\"}")) }
            let waiting = state.wait(for: id) { decision in
                reply(.ok(decision?.json ?? ["status": "pending"]))
            }
            guard waiting else { return reply(.error(404, "no such request")) }
            let seconds = min(max((object["timeout"] as? Double) ?? Limits.longPollSeconds, 1), Limits.longPollSeconds)
            Task { @MainActor [weak state] in
                try? await Task.sleep(for: .seconds(seconds))
                state?.timeOutWaiter(id)
            }
        case "/inbox":
            guard let session = Limits.validID(object["session_id"] as? String) else {
                return reply(.error(400, "send {\"session_id\": \"...\"}"))
            }
            reply(.ok(["messages": state.takeMessages(for: session)]))
        case "/cancel":
            guard let id = object["id"] as? String, id.count <= 64 else { return reply(.error(400, "send {\"id\": \"...\"}")) }
            state.cancel(id, handoff: object["reason"] as? String == "app" ? .app : .timeout)
            reply(.ok())
        default:
            reply(.error(404, "unknown path; use /event, /request, /wait, /inbox, /cancel or /health"))
        }
    }
}

// MARK: - Shared views

/// A native macOS look: San Francisco text, system colours used only for
/// state, and monospaced type only for commands and paths.
enum Theme {
    static let amber = Color(nsColor: .systemOrange)
    static let green = Color(nsColor: .systemGreen)
    static let blue = Color(nsColor: .systemBlue)
    static let red = Color(nsColor: .systemRed)
    static let dim = Color.white.opacity(0.55)
    static let faint = Color.white.opacity(0.32)
    static let hairline = Color.white.opacity(0.08)
    static let fill = Color.white.opacity(0.06)
    static let fillStrong = Color.white.opacity(0.13)

    /// Each agent gets its own colour, so sessions are easy to tell apart.
    static func agentColor(_ name: String) -> Color {
        switch name.lowercased() {
        case "claude": return Color(red: 0.85, green: 0.47, blue: 0.34)
        case "codex", "openai": return Color(red: 0.30, green: 0.75, blue: 0.60)
        case "gemini": return Color(red: 0.36, green: 0.55, blue: 0.98)
        case "cursor": return Color(red: 0.62, green: 0.62, blue: 0.68)
        default:
            let palette: [Color] = [.purple, .pink, .teal, .indigo, .mint]
            return palette[abs(name.hashValue) % palette.count]
        }
    }

    static let card = LinearGradient(colors: [Color.white.opacity(0.08), Color.white.opacity(0.035)],
                                     startPoint: .top, endPoint: .bottom)

    static func ui(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    static func code(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

private struct Dot: View {
    let color: Color
    var pulsing = false
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .opacity(pulsing && dim ? 0.35 : 1)
            .animation(pulsing ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default, value: dim)
            .onAppear { dim = true }
    }
}

private struct StateLabel: View {
    let phase: SessionPhase
    var size: CGFloat = 12

    var body: some View {
        StatePill(text: phase.label, color: phase.color, pulsing: phase == .working)
    }
}

/// The icon of the app an agent comes from, when it is installed.
@MainActor
enum AgentIcon {
    private static var cache: [String: NSImage?] = [:]

    private static func bundleIDs(_ name: String) -> [String] {
        switch name.lowercased() {
        case "claude": return ["com.anthropic.claudefordesktop"]
        case "codex", "openai", "chatgpt": return ["com.openai.codex", "com.openai.chat"]
        case "cursor": return ["com.todesktop.230313mzl4w4u92"]
        case "gemini": return ["com.google.GeminiMacOS", "com.google.gemini"]
        default: return []
        }
    }

    static func image(for name: String) -> NSImage? {
        let key = name.lowercased()
        if let cached = cache[key] { return cached }
        let url = bundleIDs(name).lazy.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.first
        let icon = url.map { NSWorkspace.shared.icon(forFile: $0.path) }
        cache[key] = icon
        return icon
    }
}

/// The agent's app icon, or a rounded tile with its initial in its colour.
private struct AgentAvatar: View {
    let name: String
    var size: CGFloat = 22

    var body: some View {
        if let icon = AgentIcon.image(for: name) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                // App icons have a transparent margin; scale it away.
                .frame(width: size * 1.2, height: size * 1.2)
                .frame(width: size, height: size)
                .help(name)
        } else {
            initial
        }
    }

    private var initial: some View {
        let color = Theme.agentColor(name)
        return Text(String(name.prefix(1)).uppercased())
            .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
            .foregroundStyle(Color.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(LinearGradient(colors: [color, color.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)))
            .overlay(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).strokeBorder(Color.white.opacity(0.15), lineWidth: 0.5))
            .help(name)
    }
}

/// A tinted capsule for a state: Needs input, Running, Idle, Delivered, Closed.
private struct StatePill: View {
    let text: String
    let color: Color
    var pulsing = false

    var body: some View {
        HStack(spacing: 5) {
            Dot(color: color, pulsing: pulsing)
            Text(text)
        }
        .font(Theme.ui(11, .medium))
        .foregroundStyle(color == Theme.dim || color == Theme.faint ? Theme.dim : color)
        .lineLimit(1)
        .fixedSize()
    }
}

private struct KeyCap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.ui(10, .medium))
            .foregroundStyle(Theme.dim)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.white.opacity(0.18)))
    }
}

/// Like macOS push buttons, but always drawn active: the notch is never the
/// key window, where the system style would turn the default button grey.
private struct PillButtonStyle: ButtonStyle {
    var prominent = true
    var large = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: large ? 13 : 12.5, weight: prominent ? .semibold : .medium))
            .foregroundStyle(Color.white.opacity(prominent ? 1 : 0.9))
            .padding(.horizontal, 14).frame(height: large ? 30 : 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(prominent ? Theme.blue : Color.white.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.white.opacity(prominent ? 0.12 : 0.06), lineWidth: 0.5))
            .brightness(configuration.isPressed ? -0.08 : 0)
            .contentShape(Rectangle())
    }
}

private func relativeTime(_ date: Date, now: Date = Date()) -> String {
    let seconds = max(0, now.timeIntervalSince(date))
    if seconds < 45 { return "now" }
    if seconds < 3600 { return "\(Int(seconds / 60))m" }
    if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
    return "\(Int(seconds / 86_400))d"
}

private func markdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(text)
}

/// Sessions | Needs input, as a native segmented control.
private struct ModePicker: View {
    @ObservedObject var state: AgentsState
    var compact = false

    var body: some View {
        let waiting = state.pending.count
        Picker("View", selection: Binding(get: { state.mode }, set: { state.setMode($0) })) {
            Text("Sessions").tag(AgentsState.Mode.sessions)
            Text(waiting > 0 ? "\(compact ? "Input" : "Needs Input") (\(waiting))" : (compact ? "Input" : "Needs Input"))
                .tag(AgentsState.Mode.needsInput)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.small)
        .fixedSize()
    }
}

/// "Live", "Off" or "Error" beside the title; clicking it turns Agents on or off.
private struct LiveLabel: View {
    @ObservedObject var state: AgentsState

    var body: some View {
        let (text, tone): (String, StatusBadgeTone) = !state.serverEnabled ? ("Off", .off)
            : state.isListening ? ("Live", .live) : ("Error", .error)
        Button { state.setServerEnabled(!state.serverEnabled) } label: {
            // The shared badge (examples/shared/StatusBadge.swift), so Agents matches Webhook and Homelab.
            StatusBadge(label: text, tone: tone)
        }
        .buttonStyle(.plain)
        .help(text == "Error" ? state.serverStatus : state.serverEnabled ? "Turn Agents off" : "Turn Agents on")
    }
}

// MARK: - Closed-notch alerts

private struct NoticeRegion: View {
    @ObservedObject var state: AgentsState
    let noticeID: String
    let region: Int32
    @State private var last: AgentNotice?

    var body: some View {
        let notice = state.notice(id: noticeID) ?? last
        Group {
            if let notice {
                if region == 0 {
                    HStack(spacing: 7) {
                        Dot(color: Self.color(notice), pulsing: notice.kind == .working)
                        Text(notice.label).font(Theme.ui(12, .semibold)).foregroundStyle(Self.color(notice))
                    }
                    .frame(maxWidth: 150, alignment: .leading)
                } else {
                    Text(notice.detail)
                        .font(Theme.ui(12))
                        .foregroundStyle(Theme.dim)
                        .frame(maxWidth: 170, alignment: .trailing)
                }
            }
        }
        .lineLimit(1)
        .onAppear { last = state.notice(id: noticeID) }
        .onReceive(state.$notices) { list in
            if let current = list.first(where: { $0.id == noticeID }) { last = current }
        }
    }

    static func color(_ notice: AgentNotice) -> Color {
        switch notice.kind {
        case .needsYou: return Theme.amber
        case .finished: return Theme.green
        case .failed: return Theme.red
        case .working: return Color.white.opacity(0.8)
        }
    }
}

@MainActor
private final class NoticeRegionController: NSHostingController<NoticeRegion> {
    init(state: AgentsState, notice: AgentNotice, region: Int32) {
        super.init(rootView: NoticeRegion(state: state, noticeID: notice.id, region: region))
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: region == 0 ? .semibold : .regular)
        let text = region == 0 ? notice.label : notice.detail
        let width = (text as NSString).size(withAttributes: [.font: font]).width + (region == 0 ? 14 : 0)
        preferredContentSize = NSSize(width: min(region == 0 ? 150 : 170, ceil(width + 4)), height: 24)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
}

// MARK: - Requests

private struct RequestRow: View {
    let agent: String
    let title: String
    let status: String
    let statusColor: Color
    let meta: String
    let selected: Bool
    var pulsing = false
    /// The latest line of the conversation, after the state.
    var detail = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                AgentAvatar(name: agent, size: 18).padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(title).font(Theme.ui(12, .semibold)).foregroundStyle(Color.white)
                        Spacer(minLength: 4)
                        Text(meta).font(Theme.ui(10)).foregroundStyle(Theme.faint)
                    }
                    HStack(spacing: 5) {
                        StatePill(text: status, color: statusColor, pulsing: pulsing)
                        if !detail.isEmpty {
                            Text(detail).font(Theme.ui(11)).foregroundStyle(Theme.dim)
                        }
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(selected ? 0.13 : 0.05)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private func symbol(for action: PendingAction) -> String {
    switch action.kind {
    case .permission: return "hand.raised.fill"
    case .question: return "questionmark.circle.fill"
    case .reply: return "bubble.left.fill"
    }
}

/// Requests still waiting for an answer. Answered ones leave the list; each
/// session's conversation keeps the decision ("You answered: …").
private struct RequestList: View {
    @ObservedObject var state: AgentsState

    var body: some View {
        if state.pending.isEmpty {
            Text("Nothing needs your input")
                .font(Theme.ui(12)).foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 10).padding(.top, 6)
        } else {
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(state.pending) { action in
                        RequestRow(agent: agentName(action), title: action.title, status: "Waiting", statusColor: Theme.amber,
                                   meta: meta(action), selected: state.selectedRequest?.id == action.id) {
                            state.selectedRequestID = action.id
                            state.optionCursor = nil
                        }
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }

    private func meta(_ action: PendingAction) -> String {
        let session = state.session(id: action.sessionID)
        return [session?.project, relativeTime(action.createdAt)].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func agentName(_ action: PendingAction) -> String {
        state.session(id: action.sessionID)?.agent ?? action.agent
    }
}

/// The selected request: what's asked, its options, and how to answer.
private struct RequestDetail: View {
    @ObservedObject var state: AgentsState
    let roomy: Bool
    let expand: (String?) -> Void
    @State private var text = ""
    @FocusState private var fieldFocused: Bool
    @State private var selections: [String: Set<String>] = [:]
    @State private var now = Date()

    var body: some View {
        Group {
            if let action = state.selectedRequest {
                pendingView(action)
            } else {
                Text(state.pending.isEmpty ? "Requests from your agents show up here." : "")
                    .font(Theme.ui(12)).foregroundStyle(Theme.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now = $0 }
    }

    // Pending

    @ViewBuilder
    private func pendingView(_ action: PendingAction) -> some View {
        VStack(alignment: .leading, spacing: roomy ? 12 : 6) {
            HStack(spacing: 8) {
                Label("Waiting · \(remaining(action)) left", systemImage: symbol(for: action)).foregroundStyle(Theme.amber)
                Text(origin(action)).foregroundStyle(Theme.faint)
                Spacer(minLength: 0)
            }
            .font(Theme.ui(11))
            .lineLimit(1)
            if roomy {
                content(action)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.card))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.08)))
                Spacer(minLength: 0)
            } else {
                // The notch is short: scroll the request, keep the hints in view.
                // Pad by the 2 pt highlight ring, which the scroll view would clip.
                // Follow the arrow keys so a highlighted choice below the fold scrolls into view.
                ScrollViewReader { proxy in
                    ScrollView { content(action).padding(2) }
                        .scrollIndicators(.never)
                        .onChange(of: state.optionCursor) { _, cursor in
                            guard let cursor else { return }
                            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(Self.optionID(cursor)) }
                        }
                }
                .padding(-2)
            }
            footer(action)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .id(action.id)
    }

    private func content(_ action: PendingAction) -> some View {
        VStack(alignment: .leading, spacing: roomy ? 12 : 6) {
            heading(action)
            if roomy, case .question(let questions) = action.kind, questions.count > 1 || questions.contains(where: \.multiSelect) {
                multiQuestion(action, questions)
            } else {
                optionRows(action)
                if roomy { freeText(action) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func heading(_ action: PendingAction) -> some View {
        switch action.kind {
        case .permission(let tool, let summary, let detail):
            Text("Allow \(tool)?").font(Theme.ui(roomy ? 17 : 14, .semibold)).foregroundStyle(Color.white)
            let body = roomy ? (detail.isEmpty ? summary : detail) : summary
            if !body.isEmpty {
                let code = Text(body)
                    .font(Theme.code(roomy ? 12 : 11))
                    .foregroundStyle(Color.white.opacity(0.8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Group {
                    if roomy && (body.split(whereSeparator: \.isNewline).count > 8 || body.count > 600) {
                        ScrollView { code }.frame(height: 150)
                    } else {
                        code.lineLimit(roomy ? nil : 2).fixedSize(horizontal: false, vertical: roomy)
                    }
                }
                .padding(roomy ? 10 : 7)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fill))
            }
        case .question(let questions):
            if let first = questions.first {
                Text(first.text).font(Theme.ui(roomy ? 17 : 14, .semibold)).foregroundStyle(Color.white)
                    .lineLimit(roomy ? 4 : 2)
            }
        case .reply(let question, _):
            Text(question).font(Theme.ui(roomy ? 17 : 14, .semibold)).foregroundStyle(Color.white)
                .lineLimit(roomy ? 5 : 2)
        }
    }

    @ViewBuilder
    private func optionRows(_ action: PendingAction) -> some View {
        if case .permission = action.kind {
            permissionButtons(action)
        } else {
            choiceRows(action)
        }
    }

    /// Deny and Allow as native buttons, Allow the default.
    private func permissionButtons(_ action: PendingAction) -> some View {
        HStack(spacing: 8) {
            if roomy { Spacer(minLength: 0) }
            Button { state.decide(action.id, .deny("Denied from the notch")) } label: {
                Text("Deny").frame(minWidth: roomy ? 64 : 0, maxWidth: roomy ? nil : .infinity)
            }
            .buttonStyle(PillButtonStyle(prominent: false, large: roomy))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.blue.opacity(state.optionCursor == 1 ? 1 : 0), lineWidth: 2).padding(-2))
            .keyboardShortcut(roomy ? KeyboardShortcut(.delete, modifiers: .command) : nil)
            .help(roomy ? "Deny (⌘⌫)" : "Deny")
            Button { state.decide(action.id, .allow) } label: {
                Text("Allow").frame(minWidth: roomy ? 64 : 0, maxWidth: roomy ? nil : .infinity)
            }
            .buttonStyle(PillButtonStyle(prominent: true, large: roomy))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(state.optionCursor == 0 ? 0.85 : 0), lineWidth: 2).padding(-2))
            .keyboardShortcut(roomy ? KeyboardShortcut(.return, modifiers: .command) : nil)
            .help(roomy ? "Allow (⌘↩)" : "Allow")
        }
    }

    private func choiceRows(_ action: PendingAction) -> some View {
        // In the drop-down the reply field below replaces "Type a reply…".
        let options = state.options(for: action).filter { !roomy || $0.decision != nil }
        // In the short notch, two options sit side by side.
        let layout = !roomy && options.count <= 2
            ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: roomy ? 6 : 4))
        return layout {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                let lit = state.optionCursor == index
                Button {
                    if let decision = option.decision {
                        state.decide(action.id, decision)
                    } else {
                        if case .reply = action.kind { state.replyFocused = true }
                        expand(action.sessionID)
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1)").font(Theme.ui(11, .semibold)).foregroundStyle(Theme.faint).frame(width: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.label).foregroundStyle(option.decision == nil ? Theme.dim : Color.white)
                            if roomy, !option.detail.isEmpty {
                                Text(option.detail).font(Theme.ui(11)).foregroundStyle(Theme.faint)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .font(Theme.ui(13))
                    .lineLimit(roomy ? 2 : 1)
                    .padding(.horizontal, 12).padding(.vertical, roomy ? 9 : 5)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(lit ? AnyShapeStyle(Theme.blue.opacity(0.85)) : AnyShapeStyle(Theme.card)))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(lit ? 0 : 0.08)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(NumberKey(index: index, enabled: roomy))
                .id(Self.optionID(index))
            }
        }
    }

    @ViewBuilder
    private func freeText(_ action: PendingAction) -> some View {
        switch action.kind {
        case .reply, .question:
            HStack(spacing: 8) {
                TextField("", text: $text, prompt: Text(promptText(action)).foregroundColor(Theme.faint), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Theme.ui(12.5))
                    .lineLimit(1...4)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fill))
                    .onSubmit { send(action) }
                    .focused($fieldFocused)
                    // Keep the field and the arrow-key cursor in step both ways:
                    // arrows move the keyboard in and out, a click moves it in.
                    .onChange(of: state.replyFocused) { _, focused in
                        if fieldFocused != focused { fieldFocused = focused }
                    }
                    .onChange(of: fieldFocused) { _, focused in
                        if focused { state.optionCursor = nil }
                        if state.replyFocused != focused { state.replyFocused = focused }
                    }
                    .onAppear {
                        // Opened with "Type a reply…": focus once the panel has the keyboard.
                        guard state.replyFocused else { return }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fieldFocused = state.replyFocused }
                    }
                Button { send(action) } label: {
                    HStack(spacing: 6) { Text(sendLabel(action)); Text("⌘↩").font(Theme.ui(10, .semibold)).opacity(0.7) }
                }
                .buttonStyle(PillButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(trimmed.isEmpty)
                .opacity(trimmed.isEmpty ? 0.4 : 1)
            }
        case .permission:
            EmptyView()
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func optionID(_ index: Int) -> String { "option-\(index)" }

    private func promptText(_ action: PendingAction) -> String {
        if case .reply = action.kind { return "Reply…" }
        return "Other answer…"
    }

    private func sendLabel(_ action: PendingAction) -> String {
        if case .reply = action.kind { return "Send reply" }
        return "Send"
    }

    private func send(_ action: PendingAction) {
        guard !trimmed.isEmpty else { return }
        switch action.kind {
        case .reply: state.decide(action.id, .reply(trimmed))
        case .question(let questions):
            if let first = questions.first { state.decide(action.id, .answer([first.text: trimmed])) }
        case .permission: break
        }
    }

    /// Several questions, or one allowing several answers.
    private func multiQuestion(_ action: PendingAction, _ questions: [Question]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(questions) { question in
                VStack(alignment: .leading, spacing: 6) {
                    if question.id != questions.first?.id {
                        Text(question.text).font(Theme.ui(13, .semibold)).foregroundStyle(Color.white)
                    }
                    ForEach(question.options, id: \.label) { option in
                        let chosen = selections[question.text]?.contains(option.label) == true
                        Button { toggle(option.label, in: question) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: chosen ? (question.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                                                         : (question.multiSelect ? "square" : "circle"))
                                    .foregroundStyle(chosen ? Theme.blue : Theme.faint)
                                Text(option.label).foregroundStyle(Color.white)
                                Spacer(minLength: 0)
                            }
                            .font(Theme.ui(12.5))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fill))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            HStack {
                Spacer()
                Button {
                    var answers: [String: String] = [:]
                    for question in questions {
                        let chosen = selections[question.text] ?? []
                        answers[question.text] = question.options.map(\.label).filter(chosen.contains).joined(separator: ", ")
                    }
                    state.decide(action.id, .answer(answers))
                } label: {
                    HStack(spacing: 6) { Text("Submit"); Text("⌘↩").font(Theme.ui(10, .semibold)).opacity(0.7) }
                }
                .buttonStyle(PillButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!questions.allSatisfy { !(selections[$0.text] ?? []).isEmpty })
            }
        }
    }

    private func toggle(_ label: String, in question: Question) {
        var set = selections[question.text] ?? []
        if question.multiSelect {
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
        } else {
            set = [label]
        }
        selections[question.text] = set
    }

    private func footer(_ action: PendingAction) -> some View {
        let agent = state.session(id: action.sessionID)?.agent ?? action.agent
        return HStack(spacing: 10) {
            Text(roomy ? (state.optionsSideBySide(action) && isPermission(action) ? "←→ to choose  ·  ↩ to submit  ·  ⌘↩ Allow"
                          : "1–9 to choose  ·  ⌘↩ to send")
                 : state.optionsSideBySide(action) ? (state.pending.count > 1 ? "↑↓ ←→ ↩" : "←→ choose  ·  ↩ submit")
                 : "↑↓ to choose  ·  ↩ to submit").foregroundStyle(Theme.faint)
            Spacer(minLength: 4)
            Button("Answer in \(agent) instead") { state.decide(action.id, .terminal) }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.dim)
                .help("Hand this back; \(agent) asks as usual")
        }
        .font(Theme.ui(11))
        .lineLimit(1)
    }

    private func isPermission(_ action: PendingAction) -> Bool {
        if case .permission = action.kind { return true }
        return false
    }

    private func origin(_ action: PendingAction) -> String {
        let session = state.session(id: action.sessionID)
        return [session?.agent ?? action.agent, session?.project].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func remaining(_ action: PendingAction) -> String {
        let seconds = max(0, Int(action.deadline.timeIntervalSince(now)))
        return seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
    }
}

/// 1–9 pick an option in the drop-down.
private struct NumberKey: ViewModifier {
    let index: Int
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled, index < 9 {
            content.keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [])
        } else {
            content
        }
    }
}

// MARK: - Notch tab

private struct AgentsTab: View {
    @ObservedObject var state: AgentsState
    let compact: Bool
    let expand: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            header
            switch state.mode {
            case .sessions:
                if compact { compactSessions } else { table }
            case .needsInput:
                if compact {
                    RequestDetail(state: state, roomy: false, expand: expand)
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        RequestList(state: state).frame(width: 200)
                        Rectangle().fill(Theme.hairline).frame(width: 1)
                        RequestDetail(state: state, roomy: false, expand: expand)
                    }
                }
            }
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.vertical, compact ? 8 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(!state.isAvailable)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Agents").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.white)
            LiveLabel(state: state)
            Spacer(minLength: 6)
            ModePicker(state: state, compact: compact)
            Button { expand(state.mode == .sessions ? state.sessionCursor : state.selectedRequest?.sessionID) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Theme.dim)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.fill))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Expand (⌘E)")
        }
    }

    // Sessions as a table

    private var table: some View {
        VStack(spacing: 0) {
            row(cells: ["Session", "Project", "Agent", "State", "Updated"]) { text, _ in
                Text(text).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.faint)
            }
            .padding(.bottom, 4)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if state.sessions.isEmpty {
                empty
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(state.sessions) { session in sessionRow(session).id(session.id) }
                        }
                    }
                    .scrollIndicators(.never)
                    .onChange(of: state.sessionCursor) { _, id in
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
    }

    private func phase(of session: AgentSession) -> SessionPhase {
        state.pending(for: session.id) != nil ? .waiting : session.phase
    }

    private func sessionRow(_ session: AgentSession) -> some View {
        Button { expand(session.id) } label: {
            VStack(spacing: 0) {
                row(cells: [session.displayTitle, session.project, session.agent, "", relativeTime(session.updatedAt)]) { text, column in
                    if column == 3 {
                        StateLabel(phase: phase(of: session))
                    } else if column == 2 {
                        HStack(spacing: 6) {
                            AgentAvatar(name: session.agent, size: 16)
                            Text(session.agent).font(Theme.ui(12)).foregroundStyle(Theme.dim)
                        }
                    } else {
                        Text(text)
                            .font(Theme.ui(12.5, column == 0 ? .medium : .regular))
                            .foregroundStyle(column == 0 ? Color.white : Theme.dim)
                    }
                }
                .padding(.vertical, 4)
                Rectangle().fill(Theme.hairline).frame(height: 1)
            }
            .background(state.sessionCursor == session.id ? Theme.fill : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open (↑↓ to choose, ↩ to open)")
    }

    private func row<Cell: View>(cells: [String], @ViewBuilder cell: @escaping (String, Int) -> Cell) -> some View {
        HStack(spacing: 10) {
            cell(cells[0], 0).frame(maxWidth: .infinity, alignment: .leading)
            cell(cells[1], 1).frame(width: 110, alignment: .leading)
            cell(cells[2], 2).frame(width: 84, alignment: .leading)
            cell(cells[3], 3).frame(width: 104, alignment: .leading)
            cell(cells[4], 4).frame(width: 54, alignment: .trailing)
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
    }

    private var compactSessions: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(state.sessions) { session in
                    Button { expand(session.id) } label: {
                        HStack(spacing: 8) {
                            AgentAvatar(name: session.agent, size: 18)
                            Text(session.displayTitle).font(Theme.ui(12, .medium)).foregroundStyle(Color.white)
                            Spacer(minLength: 6)
                            StateLabel(phase: phase(of: session), size: 11)
                        }
                        .lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(state.sessionCursor == session.id ? Theme.fill : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.never)
        .overlay { if state.sessions.isEmpty { empty } }
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(state.lastEventAt == nil ? "Waiting for an agent" : "No Sessions")
                .font(Theme.ui(12)).foregroundStyle(Theme.dim)
            if !compact, state.lastEventAt == nil {
                Text("Add the hooks from Settings → Extensions → Notch Agents.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.faint)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 8).padding(.horizontal, 6)
    }
}

// MARK: - Drop-down view

private struct AgentsExpanded: View {
    @ObservedObject var state: AgentsState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ModePicker(state: state)
                Spacer()
                summary
                LiveLabel(state: state)
            }
            HStack(alignment: .top, spacing: 0) {
                Group {
                    if state.mode == .sessions { sessionList } else { RequestList(state: state) }
                }
                .frame(width: 240)
                Rectangle().fill(Theme.hairline).frame(width: 1).padding(.horizontal, 10)
                Group {
                    if state.mode == .sessions {
                        sessionDetail
                    } else {
                        RequestDetail(state: state, roomy: true) { session in
                            if let session { state.selectedSessionID = session }
                            state.setMode(.sessions)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            // ↑ and ↓ move through the list; the panel holds the keyboard while open.
            Group {
                // While you type a message, the arrows and Tab stay in the field.
                if !(state.mode == .sessions && state.composerFocused) {
                    Button("Previous") { move(-1) }.keyboardShortcut(.upArrow, modifiers: [])
                    Button("Next") { move(1) }.keyboardShortcut(.downArrow, modifiers: [])
                    Button("Switch view") { state.toggleMode() }.keyboardShortcut(.tab, modifiers: [])
                }
                Button("Sessions") { state.setMode(.sessions) }.keyboardShortcut("1", modifiers: .command)
                Button("Needs input") { state.setMode(.needsInput) }.keyboardShortcut("2", modifiers: .command)
                // ← → pick Deny or Allow; ↩ answers with it. Only for permissions,
                // so the arrows still move the cursor in a reply field.
                if state.mode == .needsInput, let action = state.selectedRequest, case .permission = action.kind {
                    Button("Deny") { state.moveOption(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                    Button("Allow") { state.moveOption(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                }
                if state.mode == .needsInput, state.optionCursor != nil {
                    Button("Answer") {
                        if let session = state.activateHighlight() {
                            state.selectedSessionID = session
                            state.setMode(.sessions)
                        }
                    }
                    .keyboardShortcut(.return, modifiers: [])
                }
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func move(_ offset: Int) {
        if state.mode == .sessions {
            state.moveSelection(offset)
            return
        }
        state.moveThroughRequest(offset)
    }

    @ViewBuilder
    private var summary: some View {
        let running = state.workingCount
        let waiting = state.pending.count
        HStack(spacing: 10) {
            if running > 0 { Text("\(running) running").foregroundStyle(Theme.blue) }
            if waiting > 0 { Text("\(waiting) waiting").foregroundStyle(Theme.amber) }
        }
        .font(Theme.ui(11))
    }

    private func phase(of session: AgentSession) -> SessionPhase {
        state.pending(for: session.id) != nil ? .waiting : session.phase
    }

    // Sessions

    private var sessionList: some View {
        Group {
            if state.sessions.isEmpty {
                Text("No sessions yet").font(Theme.ui(12)).foregroundStyle(Theme.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 10).padding(.top, 6)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(state.sessions) { session in
                                RequestRow(agent: session.agent,
                                           title: session.displayTitle, status: phase(of: session).label,
                                           statusColor: phase(of: session) == .waiting ? Theme.amber
                                               : phase(of: session) == .working ? Theme.blue : Theme.dim,
                                           meta: relativeTime(session.updatedAt),
                                           selected: state.selectedSession?.id == session.id,
                                           pulsing: phase(of: session) == .working,
                                           detail: [session.project, session.lastLine]
                                               .filter { !$0.isEmpty }.joined(separator: " · ")) {
                                    state.selectedSessionID = session.id
                                }
                                .id(session.id)
                                .contextMenu {
                                    Button("Copy Session ID") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(session.id, forType: .string)
                                    }
                                    Button("Remove from List") { state.forget(session.id) }
                                    if state.sessions.contains(where: { $0.phase == .ended }) {
                                        Button("Clear Ended Sessions") { state.clearEnded() }
                                    }
                                }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .onChange(of: state.selectedSessionID) { _, id in
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var sessionDetail: some View {
        if let session = state.selectedSession {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    AgentAvatar(name: session.agent, size: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(session.displayTitle).font(Theme.ui(13, .semibold)).foregroundStyle(Color.white).lineLimit(1)
                        Text([session.agent, session.host, session.cwd.isEmpty ? nil
                              : (session.cwd as NSString).abbreviatingWithTildeInPath]
                            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(Theme.ui(11)).foregroundStyle(Theme.faint)
                            .lineLimit(1).truncationMode(.head)
                    }
                    Spacer(minLength: 8)
                    StateLabel(phase: phase(of: session))
                }
                if let action = state.pending(for: session.id) {
                    Button {
                        state.selectedRequestID = action.id
                        state.setMode(.needsInput)
                    } label: {
                        HStack(spacing: 8) {
                            Dot(color: Theme.amber)
                            Label("Needs input", systemImage: "exclamationmark.circle.fill").foregroundStyle(Theme.amber)
                            Text(action.title).foregroundStyle(Color.white).lineLimit(1)
                            Spacer(minLength: 4)
                            Text("Answer").foregroundStyle(Theme.blue)
                        }
                        .font(Theme.ui(12))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.amber.opacity(0.1)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Rectangle().fill(Theme.hairline).frame(height: 1)
                transcript(session)
                MessageComposer(state: state, session: session)
            }
        } else {
            Text("Sessions from your agents show up here.")
                .font(Theme.ui(12)).foregroundStyle(Theme.faint)
        }
    }

    private func transcript(_ session: AgentSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if session.timeline.isEmpty {
                        Text("Messages appear as the agent works.").font(Theme.ui(12)).foregroundStyle(Theme.faint)
                    }
                    ForEach(session.timeline) { item in line(item, in: session).id(item.id) }
                    if let error = session.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill").font(Theme.ui(12)).foregroundStyle(Theme.red)
                    }
                    if session.phase == .working {
                        HStack(spacing: 6) {
                            Dot(color: Theme.blue, pulsing: true)
                            Text("Running…").font(Theme.ui(12)).foregroundStyle(Theme.dim)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.trailing, 8)
                .textSelection(.enabled)
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.timeline.last?.id) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: session.id) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    @ViewBuilder
    private func line(_ item: TimelineItem, in session: AgentSession) -> some View {
        switch item.kind {
        case .message:
            VStack(alignment: .trailing, spacing: 3) {
                HStack {
                    Spacer(minLength: 80)
                    Text(item.text)
                        .font(Theme.ui(12))
                        .foregroundStyle(Color.white)
                        .lineLimit(12)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(item.delivery == .notDelivered ? Color.white.opacity(0.08) : Theme.blue.opacity(0.32)))
                }
                HStack(spacing: 6) {
                    switch item.delivery ?? .delivered {
                    case .queued:
                        Text("Queued · \(session.agent) reads it after its current step")
                        Button("Cancel") { state.withdrawMessage(item.id, in: session.id) }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.blue)
                            .help("Take this message back before \(session.agent) reads it")
                    case .delivered:
                        Label("Sent from the notch", systemImage: "checkmark").labelStyle(.titleAndIcon)
                    case .notDelivered:
                        Label("Not delivered: the session ended", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.red)
                    }
                }
                .font(Theme.ui(10.5))
                .foregroundStyle(Theme.faint)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.top, 2)
        case .user:
            HStack {
                Spacer(minLength: 80)
                Text(item.text)
                    .font(Theme.ui(12))
                    .foregroundStyle(Color.white)
                    .lineLimit(12)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.14)))
            }
            .padding(.top, 2)
        case .assistant:
            Text(markdown(item.text))
                .font(Theme.ui(12))
                .foregroundStyle(Color.white.opacity(0.9))
                .lineSpacing(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .tool:
            Label {
                Text(item.text).font(Theme.code(11)).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(Theme.faint)
        case .decision:
            let tint = item.text.hasPrefix("You denied") ? Theme.red
                : item.text.hasPrefix("You") ? Theme.green : Theme.faint
            HStack {
                Spacer(minLength: 0)
                Label {
                    Text(item.text).lineLimit(2)
                } icon: {
                    Image(systemName: tint == Theme.red ? "xmark.circle.fill"
                          : tint == Theme.green ? "checkmark.circle.fill" : "arrow.uturn.backward.circle")
                        .foregroundStyle(tint)
                }
                .font(Theme.ui(11, .medium))
                .foregroundStyle(Theme.dim)
                Spacer(minLength: 0)
            }
        }
    }
}

/// The drop-down's message field for the open session: steer an agent while
/// it works, or answer the question its turn ended on.
private struct MessageComposer: View {
    @ObservedObject var state: AgentsState
    let session: AgentSession
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        let route = state.messageRoute(for: session.id)
        let available = route != .unavailable
        VStack(alignment: .leading, spacing: 4) {
            if !available {
                // Nothing running to read it: say so instead of a dead field.
                Text(prompt(route))
                    .font(Theme.ui(12.5))
                    .foregroundStyle(Theme.faint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fill.opacity(0.5)))
            } else {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("", text: $text, prompt: Text(prompt(route)).foregroundColor(Theme.faint), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(Theme.ui(12.5))
                    .lineLimit(1...4)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.fill))
                    .focused($focused)
                    .onSubmit { send() }
                    .onChange(of: focused) { _, focused in state.composerFocused = focused }
                    .onDisappear { state.composerFocused = false }
                Button { send() } label: {
                    HStack(spacing: 6) {
                        Text(route == .reply ? "Send reply" : "Send")
                        Text("⌘↩").font(Theme.ui(10, .semibold)).opacity(0.7)
                    }
                }
                .buttonStyle(PillButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(trimmed.isEmpty)
                .opacity(trimmed.isEmpty ? 0.4 : 1)
            }
            }
            Text(note(route)).font(Theme.ui(10.5)).foregroundStyle(Theme.faint).lineLimit(1)
        }
        .padding(.top, 2)
        .onChange(of: session.id) { _, _ in text = "" }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func prompt(_ route: AgentsState.MessageRoute) -> String {
        switch route {
        case .reply: return "Reply to \(session.agent)…"
        case .queue: return "Message \(session.agent)…"
        case .unavailable: return session.phase == .ended ? "This session has ended" : "\(session.agent) is idle"
        }
    }

    private func note(_ route: AgentsState.MessageRoute) -> String {
        switch route {
        case .reply:
            return "Answers the question \(session.agent) ended on, and the turn goes on."
        case .queue:
            let queued = state.queuedCount(for: session.id)
            return "\(session.agent) reads it after its current step, or before it stops."
                + (queued > 0 ? "  ·  \(queued) queued" : "")
        case .unavailable:
            return session.phase == .ended ? "Messages reach a session only while it runs."
                : "Messages reach \(session.agent) while it runs. To start a new turn, type in \(session.agent)."
        }
    }

    private func send() {
        guard !trimmed.isEmpty, state.sendMessage(trimmed, to: session.id) else { return }
        text = ""
    }
}

// MARK: - Settings

private struct AgentsSettings: View {
    @ObservedObject var state: AgentsState
    @State private var portText = String(AgentsDefaults.port)
    @State private var savedPort = AgentsDefaults.port
    @State private var waitText = String(AgentsDefaults.waitSeconds)
    @State private var savedWait = AgentsDefaults.waitSeconds
    @State private var token = AgentsDefaults.token
    @State private var showToken = false
    @State private var confirmRegenerate = false
    @State private var portError: String?
    @State private var waitError: String?
    @State private var copied: String?
    let restart: () -> Void
    let hookSetup: () -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Notch Agents").font(.title3.weight(.semibold))
                Text("Shows your Claude Code sessions in the notch. Approve tools and answer Claude's questions from here. Only programs on this Mac can connect.")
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
                    numberField($portText, prompt: "47475", width: 72, submit: applyPort)
                    Button("Apply", action: applyPort)
                        .disabled(UInt16(portText.trimmingCharacters(in: .whitespaces)) == savedPort)
                }
                Divider()
                row("Last event from Claude") {
                    Text(state.lastEventAt.map { relativeTime($0) == "now" ? "just now" : relativeTime($0) + " ago" } ?? "never")
                        .foregroundStyle(.secondary)
                }
            }

            section("Behaviour") {
                row("Wait for an answer", error: waitError,
                    note: "After this, Claude asks in the terminal instead. 10 to 570 seconds.") {
                    numberField($waitText, prompt: "120", width: 56, submit: applyWait)
                    Text("sec").foregroundStyle(.secondary)
                    Button("Apply", action: applyWait)
                        .disabled(Int(waitText.trimmingCharacters(in: .whitespaces)) == savedWait)
                }
                Divider()
                row("Show while Claude works") {
                    Toggle("Show while Claude works", isOn: $state.showWorking)
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                Divider()
                row("Alert when a session finishes") {
                    Toggle("Alert when a session finishes", isOn: $state.notifyOnFinish)
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
            }

            section("Access token") {
                HStack(spacing: 8) {
                    Text(showToken ? token : String(repeating: "•", count: 20))
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    iconButton(showToken ? "eye.slash" : "eye", help: showToken ? "Hide token" : "Show token") { showToken.toggle() }
                    iconButton(copied == "token" ? "checkmark" : "doc.on.doc", help: "Copy token") { copy(token, as: "token") }
                    iconButton("arrow.clockwise", help: "Regenerate token") { confirmRegenerate = true }
                }
                .padding(.vertical, 6)
                Text("The hook reads it from Boring Notch's settings, so you never paste it anywhere.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                copy(hookSetup(), as: "hooks")
            } label: {
                Label(copied == "hooks" ? "Copied" : "Copy Claude Code Hooks",
                      systemImage: copied == "hooks" ? "checkmark" : "doc.on.clipboard")
            }
            .help("Copies the hooks to add to ~/.claude/settings.json")
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(!state.isAvailable)
        .confirmationDialog("Regenerate the token?", isPresented: $confirmRegenerate) {
            Button("Regenerate", role: .destructive) { token = AgentsDefaults.regenerateToken() }
        } message: {
            Text("Hooks pick up the new token automatically.")
        }
    }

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
        AgentsDefaults.port = UInt16(value)
        savedPort = UInt16(value)
        restart()
    }

    private func applyWait() {
        guard let value = Int(waitText.trimmingCharacters(in: .whitespaces)), AgentsDefaults.waitRange.contains(value) else {
            waitError = "Use 10 to 570 seconds"
            return
        }
        waitError = nil
        AgentsDefaults.waitSeconds = value
        savedWait = value
        waitText = String(value)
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

enum HookSetup {
    static let command = "\"$HOME/.local/bin/notch-agents-hook\""

    /// The hooks block for ~/.claude/settings.json. Reporting hooks run in the
    /// background; the three that wait for you block, up to the wait setting;
    /// the inbox hooks only collect messages sent from the notch, at once.
    static var json: String {
        func entry(_ args: String = "", async: Bool, matcher: String? = nil, timeout: Int = 600) -> [String: Any] {
            var hook: [String: Any] = ["type": "command", "command": command + args]
            if async { hook["async"] = true } else { hook["timeout"] = timeout }
            var item: [String: Any] = ["hooks": [hook]]
            if let matcher { item["matcher"] = matcher }
            return item
        }
        let report = [entry(async: true)]
        let inbox = entry(" --inbox", async: false, timeout: 10)
        let hooks: [String: Any] = [
            "SessionStart": report, "UserPromptSubmit": report + [inbox], "PostToolUse": report + [inbox],
            "Stop": report + [entry(" --wait", async: false)],
            "StopFailure": report, "Notification": report, "SessionEnd": report,
            "PreToolUse": [entry(async: true), entry(" --wait", async: false, matcher: "AskUserQuestion")],
            "PermissionRequest": [entry(" --wait", async: false)],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: ["hooks": hooks],
                                                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(data: data, encoding: .utf8) ?? ""
    }
}

@MainActor
final class AgentsPlugin {
    let state = AgentsState()
    private let context: UnsafeMutableRawPointer?
    private let command: BNExtensionCommand
    private var server: LocalHTTPServer?
    private var ticker: Task<Void, Never>?
    private var jsonBuffer: UnsafeMutablePointer<CChar>?
    private var settings: NSHostingController<AgentsSettings>?
    private var receivedInitialSnapshot = false

    init(context: UnsafeMutableRawPointer?, command: @escaping BNExtensionCommand) {
        self.context = context
        self.command = command
        state.activitiesChanged = { [weak self] in self?.send("activities.changed") }
        state.serverEnabledChanged = { [weak self] _ in self?.startServer() }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.tick()
            }
        }
        startServer()
    }

    private func send(_ name: String, _ value: Double = 0) {
        name.withCString { command(context, $0, value) }
    }

    private func tick() {
        let now = Date()
        // Requests the hook stopped waiting for fall back to the terminal.
        for action in state.pending where action.deadline.addingTimeInterval(5) < now { state.cancel(action.id) }
        state.refreshNotices(now: now)
    }

    /// Opens the drop-down conversation view, optionally on one session.
    func expand(session: String?) {
        if let session { state.selectedSessionID = session }
        else if let waiting = state.pending.first { state.selectedSessionID = waiting.sessionID }
        send("tab.expand:agents", 1)
    }

    func startServer() {
        server?.stop()
        server = nil
        guard state.isAvailable, state.serverEnabled else {
            state.isListening = false
            state.serverStatus = "Off"
            return
        }
        let port = AgentsDefaults.port
        AgentsDefaults.publishConnection()
        let state = self.state
        let server = LocalHTTPServer(
            label: "dev.kunalvirwal.notch-agents.server",
            handler: { request, reply in
                Task { @MainActor in
                    AgentsRouter.route(request, state: state, token: AgentsDefaults.token, port: port, reply: reply)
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
        let activities: [[String: Any]] = state.notices.map { notice in
            var activity: [String: Any] = ["id": notice.id, "label": "\(notice.label) · \(notice.detail)",
                                           "relevance": notice.relevance]
            if let expiresAt = notice.expiresAt { activity["expiresAt"] = expiresAt.timeIntervalSince1970 }
            return activity
        }
        return encode(["activities": activities])
    }

    func tabSnapshot() -> UnsafePointer<CChar>? {
        encode(["tabs": [["id": "agents", "title": "Agents", "symbol": "sparkles",
                          "presentations": ["regular", "compact", "expanded"],
                          "shortcuts": [["id": "expand", "key": "e", "modifiers": ["command"], "title": "Expand"],
                                        ["id": "sessions", "key": "1", "modifiers": ["command"], "title": "Sessions"],
                                        ["id": "input", "key": "2", "modifiers": ["command"], "title": "Needs input"],
                                        ["id": "up", "key": "up", "modifiers": [String](), "title": "Previous session"],
                                        ["id": "down", "key": "down", "modifiers": [String](), "title": "Next session"],
                                        ["id": "left", "key": "left", "modifiers": [String](), "title": "Previous choice"],
                                        ["id": "right", "key": "right", "modifiers": [String](), "title": "Next choice"],
                                        ["id": "mode", "key": "tab", "modifiers": [String](), "title": "Sessions / Needs input"],
                                        ["id": "open", "key": "return", "modifiers": [String](), "title": "Open session"]]]]])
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

    func tabController(id: String, presentation: TabLayoutContext.Presentation) -> NSViewController? {
        guard state.isAvailable, id == "agents" else { return nil }
        switch presentation {
        case .expanded:
            return NSHostingController(rootView: AgentsExpanded(state: state).environment(\.colorScheme, .dark))
        case .regular, .compact:
            return NSHostingController(rootView: AgentsTab(state: state, compact: presentation == .compact) { [weak self] session in
                self?.expand(session: session)
            })
        }
    }

    var settingsController: NSViewController {
        if let settings { return settings }
        let controller = NSHostingController(rootView: AgentsSettings(state: state, restart: { [weak self] in
            self?.startServer()
        }, hookSetup: { HookSetup.json }))
        controller.preferredContentSize = NSSize(width: 460, height: 600)
        settings = controller
        return controller
    }

    func event(_ name: String) {
        let testPrefix = "dev.kunalvirwal.notch-agents.test."
        switch name {
        case "wake", "session-active": state.refreshNotices()
        case "tab.shortcut:agents:expand": expand(session: state.sessionCursor)
        case "tab.shortcut:agents:sessions": state.setMode(.sessions)
        case "tab.shortcut:agents:input": state.setMode(.needsInput)
        case "tab.shortcut:agents:up": state.moveHighlight(-1)
        case "tab.shortcut:agents:down": state.moveHighlight(1)
        case "tab.shortcut:agents:mode": state.toggleMode()
        case "tab.shortcut:agents:left": state.moveHighlightAcross(-1)
        case "tab.shortcut:agents:right": state.moveHighlightAcross(1)
        case "tab.shortcut:agents:open":
            if let session = state.activateHighlight() { expand(session: session) }
        case testPrefix + "server-off": state.setServerEnabled(false)
        case testPrefix + "server-on": state.setServerEnabled(true)
        default:
            // Used by the smoke test to press the buttons a person would.
            if name.hasPrefix(testPrefix + "message:") {
                let parts = name.dropFirst((testPrefix + "message:").count).split(separator: ":", maxSplits: 1).map(String.init)
                if parts.count == 2 { state.sendMessage(parts[1], to: parts[0]) }
                return
            }
            guard name.hasPrefix(testPrefix + "decide:") else { return }
            let parts = name.dropFirst((testPrefix + "decide:").count).split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2, let action = state.pending.first(where: { $0.id == parts[0] }) else { return }
            switch parts[1] {
            case "allow": state.decide(action.id, .allow)
            case "deny": state.decide(action.id, .deny("Denied from the notch"))
            case "terminal": state.decide(action.id, .terminal)
            case "first":
                if case .question(let questions) = action.kind {
                    var answers: [String: String] = [:]
                    for question in questions { answers[question.text] = question.options.first?.label ?? "" }
                    state.decide(action.id, .answer(answers))
                } else if case .reply(_, let choices) = action.kind {
                    state.decide(action.id, .reply(choices.first ?? "Yes"))
                }
            default: break
            }
        }
    }

    func receiveSnapshot() {
        guard state.isAvailable, !receivedInitialSnapshot else { return }
        receivedInitialSnapshot = true
        send("presentation.active", 1)
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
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
public func createAgentsPlugin(_ context: UnsafeMutableRawPointer?, _ command: @escaping BNExtensionCommand) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged.passRetained(AgentsPlugin(context: context, command: command)).toOpaque()
}

@_cdecl("bn_extension_destroy_v1")
@MainActor
public func destroyAgentsPlugin(_ pointer: UnsafeMutableRawPointer) {
    guard Thread.isMainThread else { return }
    Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeRetainedValue().stop()
}

@_cdecl("bn_extension_update_v1")
@MainActor
public func updateAgentsPlugin(_ pointer: UnsafeMutableRawPointer, _ bytes: UnsafePointer<UInt8>, _ count: Int) {
    guard Thread.isMainThread, count >= 0 else { return }
    Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue().receiveSnapshot()
}

@_cdecl("bn_extension_event_v1")
@MainActor
public func eventAgentsPlugin(_ pointer: UnsafeMutableRawPointer, _ event: UnsafePointer<CChar>) {
    guard Thread.isMainThread else { return }
    Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue().event(String(cString: event))
}

@_cdecl("bn_extension_settings_v1")
@MainActor
public func settingsAgentsPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread else { return nil }
    let controller = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue().settingsController
    return Unmanaged.passUnretained(controller).toOpaque()
}

@_cdecl("bn_extension_activities_v1")
@MainActor
public func activitiesAgentsPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue().snapshot()
}

@_cdecl("bn_extension_activity_view_v1")
@MainActor
public func activityViewAgentsPlugin(
    _ pointer: UnsafeMutableRawPointer, _ activityID: UnsafePointer<CChar>,
    _ region: Int32, _ displayID: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread,
          let controller = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .activityController(id: String(cString: activityID), region: region) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}

@_cdecl("bn_extension_tabs_v1")
@MainActor
public func tabsAgentsPlugin(_ pointer: UnsafeMutableRawPointer) -> UnsafePointer<CChar>? {
    guard Thread.isMainThread else { return nil }
    return Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue().tabSnapshot()
}

@_cdecl("bn_extension_tab_view_v1")
@MainActor
public func tabViewAgentsPlugin(
    _ pointer: UnsafeMutableRawPointer, _ tabID: UnsafePointer<CChar>, _ displayID: UnsafePointer<CChar>?
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread,
          let controller = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .tabController(id: String(cString: tabID), presentation: .regular) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}

@_cdecl("bn_extension_tab_view_v2")
@MainActor
public func tabViewAgentsPluginV2(
    _ pointer: UnsafeMutableRawPointer, _ tabID: UnsafePointer<CChar>, _ contextJSON: UnsafePointer<CChar>
) -> UnsafeMutableRawPointer? {
    guard Thread.isMainThread, let layout = TabLayoutContext.decode(contextJSON),
          let controller = Unmanaged<AgentsPlugin>.fromOpaque(pointer).takeUnretainedValue()
            .tabController(id: String(cString: tabID), presentation: layout.presentation) else { return nil }
    return Unmanaged.passRetained(controller).toOpaque()
}
