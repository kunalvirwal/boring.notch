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
        return token
    }
}

enum Brand {
    static let claude = Color(red: 0.851, green: 0.467, blue: 0.341) // #D97757
}

// MARK: - Model

enum SessionPhase: String {
    case working, waiting, finished, idle, ended

    var label: String {
        switch self {
        case .working: return "Working"
        case .waiting: return "Needs you"
        case .finished: return "Your turn"
        case .idle: return "Idle"
        case .ended: return "Ended"
        }
    }

    var color: Color {
        switch self {
        case .working: return .blue
        case .waiting: return .orange
        case .finished: return .green
        case .idle, .ended: return .gray
        }
    }
}

struct TimelineItem: Identifiable, Equatable {
    enum Kind: String { case user, assistant, tool, decision }
    let id: String
    let kind: Kind
    let text: String
    let date: Date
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
    var title: String?
    var phase: SessionPhase = .idle
    var updatedAt: Date
    var timeline: [TimelineItem] = []
    var lastError: String?

    var project: String {
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? "Claude" : name
    }

    var displayTitle: String {
        if let title, !title.isEmpty { return title }
        if let prompt = timeline.last(where: { $0.kind == .user })?.text, !prompt.isEmpty {
            return String(prompt.prefix(80))
        }
        return project
    }

    var lastLine: String {
        guard let item = timeline.last else { return "No messages yet" }
        let line = item.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? item.text
        switch item.kind {
        case .user: return "You: " + line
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
    static let idleAfter: TimeInterval = 30 * 60
    static let forgetEndedAfter: TimeInterval = 60 * 60
    static let finishedNoticeSeconds: TimeInterval = 8
    static let longPollSeconds: TimeInterval = 25

    static func clip(_ text: String, _ count: Int = maximumText) -> String {
        text.count <= count ? text : String(text.prefix(count)) + "…"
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
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        messages = ((object["messages"] as? [[String: Any]]) ?? []).prefix(60).compactMap { item in
            guard let id = item["id"] as? String, id.count <= 160,
                  let role = (item["role"] as? String).flatMap(TimelineItem.Kind.init(rawValue:)),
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
                             sourceID: (object["source_id"] as? String).map { Limits.clip($0, 128) })
    }
}

// MARK: - State

@MainActor
final class AgentsState: ObservableObject {
    @Published private(set) var sessions: [AgentSession] = []
    @Published private(set) var pending: [PendingAction] = []
    @Published private(set) var notices: [AgentNotice] = []
    @Published var selectedSessionID: String?
    /// Where the arrow keys are in the notch tab: "a:allow", "a:deny",
    /// "a:optN" or "a:open" on the waiting request, or "s:<session id>".
    @Published var highlightKey: String?

    var highlightedSessionID: String? {
        guard let key = highlightKey, key.hasPrefix("s:") else { return nil }
        return String(key.dropFirst(2))
    }

    /// The waiting request's choices, as the tab shows them, then the sessions.
    var navigationKeys: [String] {
        var keys: [String] = []
        if let action = pending.first {
            switch action.kind {
            case .permission: keys = ["a:allow", "a:deny"]
            case .question(let questions):
                if questions.count == 1, !questions[0].multiSelect {
                    keys = questions[0].options.indices.map { "a:opt\($0)" }
                } else {
                    keys = ["a:open"]
                }
            case .reply(_, let choices):
                keys = choices.indices.map { "a:opt\($0)" } + ["a:open"]
            }
        }
        return keys + sessions.map { "s:" + $0.id }
    }
    @Published var serverStatus = "Starting…"
    @Published var isListening = false
    @Published private(set) var serverEnabled = AgentsDefaults.enabled
    @Published private(set) var lastEventAt: Date?
    @Published var showWorking = AgentsDefaults.showWorking { didSet { AgentsDefaults.showWorking = showWorking; refreshNotices() } }
    @Published var notifyOnFinish = AgentsDefaults.notifyOnFinish { didSet { AgentsDefaults.notifyOnFinish = notifyOnFinish } }
    private(set) var isAvailable = true

    var activitiesChanged: (() -> Void)?
    var serverEnabledChanged: ((Bool) -> Void)?

    /// Decisions waiting to be collected by the hook's long poll.
    private var decisions: [String: Decision] = [:]
    /// End-of-turn questions already shown, so a later stop in the same turn
    /// isn't held for the same question again.
    private var seenSources: [String] = []
    private var waiters: [String: [(Decision?) -> Void]] = [:]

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

    func moveHighlight(_ offset: Int) {
        let keys = navigationKeys
        guard !keys.isEmpty else { highlightKey = nil; return }
        guard let current = highlightKey, let index = keys.firstIndex(of: current) else {
            highlightKey = offset > 0 ? keys.first : keys.last
            return
        }
        highlightKey = keys[min(max(index + offset, 0), keys.count - 1)]
    }

    /// Return on the highlight. Answers the request, or names the session to open.
    func activateHighlight() -> String? {
        guard let key = highlightKey else { return pending.first?.sessionID ?? sessions.first?.id }
        if key.hasPrefix("s:") { return String(key.dropFirst(2)) }
        guard let action = pending.first else { return nil }
        switch key {
        case "a:allow": decide(action.id, .allow)
        case "a:deny": decide(action.id, .deny("Denied from the notch"))
        case "a:open": return action.sessionID
        default:
            guard key.hasPrefix("a:opt"), let index = Int(key.dropFirst(5)) else { return nil }
            switch action.kind {
            case .question(let questions):
                if let question = questions.first, question.options.indices.contains(index) {
                    decide(action.id, .answer([question.text: question.options[index].label]))
                }
            case .reply(_, let choices):
                if choices.indices.contains(index) { decide(action.id, .reply(choices[index])) }
            case .permission:
                break
            }
        }
        return nil
    }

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
                session.lastError = payload.message ?? "Claude stopped with an error"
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
        if payload.event == "SessionEnd" { resolve(sessionID: payload.sessionID, with: .terminal) }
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
                             detail: session.project, relevance: "active",
                             expiresAt: now.addingTimeInterval(Limits.finishedNoticeSeconds)))
        } else if payload.event == "StopFailure", let session = session(id: payload.sessionID) {
            post(AgentNotice(id: "done-\(session.id)", sessionID: session.id, kind: .failed, label: "Failed",
                             detail: session.project, relevance: "active",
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
        sessions.removeAll { $0.id == sessionID }
        notices.removeAll { $0.sessionID == sessionID }
        if selectedSessionID == sessionID { selectedSessionID = nil }
        refreshNotices()
    }

    func clearEnded() {
        sessions.removeAll { $0.phase == .ended }
        refreshNotices()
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
        if highlightKey?.hasPrefix("a:") == true || pending.count == 1 { highlightKey = nil }
        withSession(action.sessionID, cwd: "", now: action.createdAt) { $0.phase = .waiting }
        refreshNotices(now: action.createdAt)
    }

    /// How a request ended when it wasn't answered in the notch.
    enum Handoff { case button, timeout, app }

    func decide(_ id: String, _ decision: Decision, handoff: Handoff = .button) {
        guard let action = pending.first(where: { $0.id == id }) else { return }
        pending.removeAll { $0.id == id }
        if highlightKey?.hasPrefix("a:") == true { highlightKey = nil }
        // Keep what you decided in the conversation.
        let now = Date()
        let record: String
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
            case .app: record = "You replied in Claude"
            case .timeout: record = "No reply from the notch; Claude stopped as usual"
            case .button: record = "Left to reply in Claude"
            }
        case (.terminal, _):
            switch handoff {
            case .app: record = "Answered in Claude"
            case .timeout: record = "Not answered in time, so Claude asked in the terminal"
            case .button: record = "Handed back to the terminal"
            }
        default:
            record = "Answered"
        }
        withSession(action.sessionID, cwd: "", now: now) { session in
            append(TimelineItem(id: "d-\(action.id)", kind: .decision, text: record, date: now), to: &session)
        }
        decisions[id] = decision
        if let callbacks = waiters.removeValue(forKey: id) { callbacks.forEach { $0(decision) } }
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
            let project = session(id: action.sessionID)?.project ?? "Claude"
            let label: String
            switch action.kind {
            case .permission(let tool, _, _): label = "Allow \(tool)?"
            case .question: label = "Question"
            case .reply: label = "Asks you"
            }
            next.append(AgentNotice(id: "act-\(action.id)", sessionID: action.sessionID, kind: .needsYou,
                                    label: label, detail: project, relevance: "timeSensitive", expiresAt: nil))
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
                                    label: working.count > 1 ? "\(working.count) working" : "Working",
                                    detail: working.count > 1 ? "Claude" : first.project,
                                    relevance: "passive", expiresAt: nil))
        }
        if next != notices {
            notices = next
            activitiesChanged?()
        } else if notices.isEmpty {
            // Nothing changed.
        }
    }

    func notice(id: String) -> AgentNotice? { notices.first { $0.id == id } }

    func shutdown() {
        resolveAll(.terminal)
        waiters.values.flatMap { $0 }.forEach { $0(nil) }
        waiters.removeAll()
        isAvailable = false
        activitiesChanged = nil
        serverEnabledChanged = nil
        notices.removeAll()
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
        case "/cancel":
            guard let id = object["id"] as? String, id.count <= 64 else { return reply(.error(400, "send {\"id\": \"...\"}")) }
            state.cancel(id, handoff: object["reason"] as? String == "app" ? .app : .timeout)
            reply(.ok())
        default:
            reply(.error(404, "unknown path; use /event, /request, /wait, /cancel or /health"))
        }
    }
}

// MARK: - Shared views

/// Claude's app icon when installed, otherwise an orange tile with a spark.
private struct ClaudeMark: View {
    let size: CGFloat
    private static let icon: NSImage? = {
        for id in ["com.anthropic.claudefordesktop", "com.anthropic.claude"] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                return NSWorkspace.shared.icon(forFile: url.path)
            }
        }
        return nil
    }()

    var body: some View {
        if let icon = Self.icon {
            Image(nsImage: icon).resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            Image(systemName: "sparkle")
                .font(.system(size: size * 0.55, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).fill(Brand.claude))
        }
    }
}

private struct PhaseDot: View {
    let phase: SessionPhase
    @State private var pulse = false

    var body: some View {
        Circle()
            .fill(phase.color)
            .frame(width: 7, height: 7)
            .shadow(color: phase.color.opacity(phase == .working || phase == .waiting ? 0.8 : 0), radius: 3)
            .opacity(phase == .working && pulse ? 0.35 : 1)
            .animation(phase == .working ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default, value: pulse)
            .onAppear { pulse = true }
            .accessibilityLabel(phase.label)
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

private struct PillButtonStyle: ButtonStyle {
    var tint: Color = .white
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(prominent ? Color.black : tint.opacity(0.9))
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(prominent ? tint : tint.opacity(0.12)))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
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
                if region == 0 { leading(notice) } else { trailing(notice) }
            }
        }
        .onAppear { last = state.notice(id: noticeID) }
        .onReceive(state.$notices) { list in
            if let current = list.first(where: { $0.id == noticeID }) { last = current }
        }
    }

    private func color(_ notice: AgentNotice) -> Color {
        switch notice.kind {
        case .needsYou: return .orange
        case .finished: return .green
        case .failed: return .red
        case .working: return .white.opacity(0.75)
        }
    }

    private func leading(_ notice: AgentNotice) -> some View {
        HStack(spacing: 6) {
            ClaudeMark(size: 18)
            Text(notice.label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color(notice))
                .lineLimit(1)
        }
        .frame(maxWidth: 150, alignment: .leading)
    }

    private func trailing(_ notice: AgentNotice) -> some View {
        HStack(spacing: 6) {
            Text(notice.detail)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
            switch notice.kind {
            case .working: PhaseDot(phase: .working)
            case .needsYou: PhaseDot(phase: .waiting)
            case .finished: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
        }
        .font(.system(size: 12))
        .frame(maxWidth: 160, alignment: .trailing)
    }
}

@MainActor
private final class NoticeRegionController: NSHostingController<NoticeRegion> {
    init(state: AgentsState, notice: AgentNotice, region: Int32) {
        super.init(rootView: NoticeRegion(state: state, noticeID: notice.id, region: region))
        let font = NSFont.systemFont(ofSize: 12, weight: region == 0 ? .semibold : .regular)
        let text = region == 0 ? notice.label : notice.detail
        let width = (text as NSString).size(withAttributes: [.font: font]).width
        preferredContentSize = NSSize(width: min(region == 0 ? 150 : 160, ceil(width + 24)), height: 24)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
}

// MARK: - Action cards

/// Allow or deny a tool, or answer Claude's questions.
private struct ActionCard: View {
    @ObservedObject var state: AgentsState
    let action: PendingAction
    let roomy: Bool
    /// The arrow-key highlight from the notch tab, if it is on this card.
    var highlight: String? = nil
    @State private var selections: [String: Set<String>] = [:]
    @State private var others: [String: String] = [:]
    @State private var now = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: roomy ? 10 : 6) {
            switch action.kind {
            case .permission(let tool, let summary, let detail):
                permission(tool: tool, summary: summary, detail: detail)
            case .question(let questions):
                question(questions)
            case .reply(let question, let choices):
                reply(question: question, choices: choices)
            }
        }
        .padding(roomy ? 14 : 8)
        .background(RoundedRectangle(cornerRadius: roomy ? 14 : 10, style: .continuous)
            .fill(Color.orange.opacity(highlight == "a:open" ? 0.18 : 0.08)))
        .overlay(RoundedRectangle(cornerRadius: roomy ? 14 : 10, style: .continuous).strokeBorder(Color.orange.opacity(0.25)))
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now = $0 }
    }

    private var remaining: String {
        let seconds = max(0, Int(action.deadline.timeIntervalSince(now)))
        return seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
    }

    private var isReply: Bool { if case .reply = action.kind { return true } else { return false } }

    private var footer: some View {
        HStack(spacing: 6) {
            Button(isReply ? "Reply in Claude instead" : "Answer in terminal") { state.decide(action.id, .terminal) }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.5))
                .help(isReply ? "Let the session finish now; reply in the terminal or Claude app"
                              : "Let Claude ask in the terminal or Claude app instead")
            Text(isReply ? "· held for \(remaining)" : "· falls back in \(remaining)")
                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.35))
        }
    }

    @State private var replyText = ""

    @ViewBuilder
    private func reply(question: String, choices: [String]) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "bubble.left.and.text.bubble.right.fill").foregroundStyle(.orange)
            Text("CLAUDE ASKS").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.orange.opacity(0.9))
            if let project = state.session(id: action.sessionID)?.project {
                Text(project).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        Text(question)
            .font(.system(size: roomy ? 13 : 12, weight: .semibold))
            .foregroundStyle(.white)
            .lineLimit(roomy ? 4 : 2)
        if !choices.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
                    let lit = !roomy && highlight == "a:opt\(index)"
                    Button { state.decide(action.id, .reply(choice)) } label: {
                        HStack(spacing: 5) {
                            if roomy {
                                Text("\(index + 1)").font(.system(size: 10, weight: .bold, design: .rounded))
                                    .foregroundStyle(index == 0 ? .black.opacity(0.5) : .white.opacity(0.5))
                            }
                            Text(choice)
                        }
                    }
                    .buttonStyle(PillButtonStyle(tint: index == 0 ? .orange : .white, prominent: index == 0))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(lit ? 0.9 : 0), lineWidth: 1.5))
                    .modifier(NumberKey(index: index, enabled: roomy))
                }
            }
        }
        if roomy {
            HStack(spacing: 8) {
                TextField("", text: $replyText, prompt: Text("Reply to Claude…").foregroundColor(.white.opacity(0.35)), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .lineLimit(1...4)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.07)))
                    .onSubmit(sendReply)
                Button(action: sendReply) {
                    HStack(spacing: 5) { Text("Send"); Text("⌘↩").font(.system(size: 9.5, weight: .semibold, design: .rounded)) }
                }
                .buttonStyle(PillButtonStyle(tint: .orange, prominent: true))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .opacity(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
            }
        } else {
            Text(choices.isEmpty ? "↩ on this card opens a reply box" : "Or open the reply box to type your own")
                .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.4))
        }
        footer
    }

    private func sendReply() {
        let text = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        state.decide(action.id, .reply(text))
    }

    @ViewBuilder
    private func permission(tool: String, summary: String, detail: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text("Allow \(tool)?").font(.system(size: roomy ? 14 : 12, weight: .semibold)).foregroundStyle(.white)
            if let project = state.session(id: action.sessionID)?.project {
                Text(project).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
            }
            Spacer(minLength: 4)
            if !roomy {
                Button("Deny") { state.decide(action.id, .deny("Denied from the notch")) }
                    .buttonStyle(PillButtonStyle(tint: .white))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(highlight == "a:deny" ? 0.9 : 0), lineWidth: 1.5))
                Button(highlight == "a:allow" ? "Allow ↩" : "Allow") { state.decide(action.id, .allow) }
                    .buttonStyle(PillButtonStyle(tint: .orange, prominent: true))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(highlight == "a:allow" ? 0.9 : 0), lineWidth: 1.5))
            }
        }
        if !roomy, !summary.isEmpty {
            Text(summary)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        if roomy {
            // The full request: the command, the edit, or the tool's input.
            let text = detail.isEmpty ? summary : detail
            if !text.isEmpty {
                let code = Text(text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Group {
                    if text.split(whereSeparator: \.isNewline).count > 8 || text.count > 600 {
                        ScrollView { code }.frame(height: 150)
                    } else {
                        code.fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.05)))
            }
            HStack(spacing: 8) {
                footer
                Spacer()
                Button { state.decide(action.id, .deny("Denied from the notch")) } label: {
                    HStack(spacing: 5) { Text("Deny"); KeyCap(text: "⌘⌫") }
                }
                .buttonStyle(PillButtonStyle(tint: .white))
                .keyboardShortcut(.delete, modifiers: .command)
                Button { state.decide(action.id, .allow) } label: {
                    HStack(spacing: 5) { Text("Allow"); Text("⌘↩").font(.system(size: 9.5, weight: .semibold, design: .rounded)) }
                }
                .buttonStyle(PillButtonStyle(tint: .orange, prominent: true))
                .keyboardShortcut(.return, modifiers: .command)
            }
        } else {
            footer
        }
    }

    @ViewBuilder
    private func question(_ questions: [Question]) -> some View {
        let shown = roomy ? questions : Array(questions.prefix(1))
        ForEach(Array(shown.enumerated()), id: \.element.id) { index, question in
            VStack(alignment: .leading, spacing: roomy ? 6 : 4) {
                HStack(spacing: 6) {
                    Image(systemName: "questionmark.bubble.fill").foregroundStyle(.orange)
                    if !question.header.isEmpty {
                        Text(question.header.uppercased())
                            .font(.system(size: 9.5, weight: .bold)).foregroundStyle(.orange.opacity(0.9))
                    }
                    if index == 0, let project = state.session(id: action.sessionID)?.project {
                        Text(project).font(.system(size: 11)).foregroundStyle(.white.opacity(0.45)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                Text(question.text)
                    .font(.system(size: roomy ? 13 : 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(roomy ? 4 : 2)
                options(for: question, numbered: roomy && questions.count == 1)
                if roomy {
                    TextField("", text: Binding(get: { others[question.text] ?? "" },
                                                set: { others[question.text] = $0 }),
                              prompt: Text("Other answer…").foregroundColor(.white.opacity(0.35)))
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.white.opacity(0.06)))
                        .onSubmit { submitIfReady(questions) }
                }
            }
        }
        HStack(spacing: 8) {
            footer
            Spacer()
            if roomy || questions.count > 1 || questions.contains(where: \.multiSelect) {
                Button { submitIfReady(questions) } label: {
                    HStack(spacing: 5) { Text("Submit"); Text("⌘↩").font(.system(size: 9.5, weight: .semibold, design: .rounded)) }
                }
                .buttonStyle(PillButtonStyle(tint: .orange, prominent: true))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!isComplete(questions))
                .opacity(isComplete(questions) ? 1 : 0.4)
            }
        }
    }

    private func options(for question: Question, numbered: Bool) -> some View {
        let columns = roomy ? [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
                            : [GridItem(.adaptive(minimum: 110), spacing: 6)]
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
            ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                let selected = selections[question.text]?.contains(option.label) == true
                    || (!roomy && highlight == "a:opt\(index)")
                Button { choose(option.label, in: question) } label: {
                    HStack(alignment: .top, spacing: 6) {
                        if numbered {
                            Text("\(index + 1)").font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.5)).frame(width: 12)
                        } else if question.multiSelect {
                            Image(systemName: selected ? "checkmark.square.fill" : "square")
                                .foregroundStyle(selected ? .orange : .white.opacity(0.5))
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(option.label).font(.system(size: 12, weight: .medium)).foregroundStyle(.white).lineLimit(1)
                            if roomy, !option.detail.isEmpty {
                                Text(option.detail).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5)).lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8).padding(.vertical, roomy ? 6 : 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(selected ? Color.orange.opacity(0.25) : Color.white.opacity(0.07)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .modifier(NumberKey(index: index, enabled: numbered))
            }
        }
    }

    private func choose(_ label: String, in question: Question) {
        var set = selections[question.text] ?? []
        if question.multiSelect {
            if set.contains(label) { set.remove(label) } else { set.insert(label) }
            selections[question.text] = set
            return
        }
        selections[question.text] = [label]
        // One single-choice question answers straight away, like the terminal.
        if case .question(let questions) = action.kind, questions.count == 1 { submitIfReady(questions) }
    }

    private func answer(for question: Question) -> String? {
        let other = (others[question.text] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !other.isEmpty { return other }
        guard let chosen = selections[question.text], !chosen.isEmpty else { return nil }
        // Keep the options' order for multi-select answers.
        return question.options.map(\.label).filter(chosen.contains).joined(separator: ", ")
    }

    private func isComplete(_ questions: [Question]) -> Bool {
        questions.allSatisfy { answer(for: $0) != nil }
    }

    private func submitIfReady(_ questions: [Question]) {
        guard isComplete(questions) else { return }
        var answers: [String: String] = [:]
        for question in questions { answers[question.text] = answer(for: question) }
        state.decide(action.id, .answer(answers))
    }
}

/// 1–9 pick an option in the drop-down panel.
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
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            header
            if !state.serverEnabled {
                banner("pause.circle", "Agents is off. Claude asks in the terminal as usual.")
            } else if state.serverEnabled, !state.isListening, state.serverStatus != "Starting…" {
                banner("exclamationmark.triangle.fill", state.serverStatus)
            }
            if let action = state.pending.first {
                ActionCard(state: state, action: action, roomy: false, highlight: state.highlightKey)
            }
            if state.sessions.isEmpty {
                empty
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(state.sessions) { session in row(session).id(session.id) }
                        }
                    }
                    .scrollIndicators(.never)
                    .onChange(of: state.highlightedSessionID) { _, id in
                        guard let id else { return }
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
        .padding(compact ? 10 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .disabled(!state.isAvailable)
    }

    private var header: some View {
        HStack(spacing: 8) {
            ClaudeMark(size: 20)
            Text("Agents").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            summary
            Spacer(minLength: 6)
            Button { expand(nil) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.backward.and.arrow.up.forward").font(.system(size: 10, weight: .bold))
                    if !compact { Text("Open"); KeyCap(text: "⌘E") }
                }
            }
            .buttonStyle(PillButtonStyle())
            .help("Open the conversation view (⌘E)")
            Toggle("Agents", isOn: Binding(get: { state.serverEnabled }, set: { state.setServerEnabled($0) }))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                .help(state.serverEnabled ? "Stop mirroring Claude sessions" : "Mirror Claude sessions")
        }
    }

    @ViewBuilder
    private var summary: some View {
        let waiting = state.pending.count
        let working = state.workingCount
        if waiting > 0 || working > 0 {
            HStack(spacing: 6) {
                if waiting > 0 { stat(waiting, "waiting", .orange) }
                if working > 0 { stat(working, "working", .blue) }
            }
        }
    }

    private func stat(_ count: Int, _ label: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(count) \(label)").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.75))
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(.white.opacity(0.06)))
    }

    private func banner(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(.orange)
            Text(text).foregroundStyle(.white.opacity(0.6)).lineLimit(2)
        }
        .font(.system(size: 11))
    }

    private var empty: some View {
        VStack(spacing: 4) {
            Image(systemName: "sparkles").font(.system(size: 18, weight: .light)).foregroundStyle(.white.opacity(0.3))
            Text(state.lastEventAt == nil ? "Waiting for Claude Code" : "No sessions")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.6))
            if !compact, state.lastEventAt == nil {
                Text("Add the hooks from Settings → Extensions → Notch Agents.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func highlighted(_ session: AgentSession) -> Bool { state.highlightedSessionID == session.id }

    private func row(_ session: AgentSession) -> some View {
        Button { expand(session.id) } label: {
            HStack(spacing: 8) {
                PhaseDot(phase: state.pending(for: session.id) != nil ? .waiting : session.phase)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(session.displayTitle).font(.system(size: 12, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(relativeTime(session.updatedAt)).font(.system(size: 10)).foregroundStyle(.white.opacity(0.4))
                    }
                    Text("\(session.project) · \(session.lastLine)")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, compact ? 4 : 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(highlighted(session) ? 0.13 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(highlighted(session) ? 0.25 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open this conversation (↑↓ to choose, ↩ to open)")
    }
}

// MARK: - Drop-down conversation view

private struct AgentsExpanded: View {
    @ObservedObject var state: AgentsState

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 230)
            Rectangle().fill(.white.opacity(0.07)).frame(width: 1)
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(.white)
        .background {
            // ↑ and ↓ switch sessions; the panel holds the keyboard while open.
            Group {
                Button("Previous session") { state.moveSelection(-1) }.keyboardShortcut(.upArrow, modifiers: [])
                Button("Next session") { state.moveSelection(1) }.keyboardShortcut(.downArrow, modifiers: [])
            }
            .opacity(0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    // Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Sessions").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.5))
                Text("↑↓").font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(.white.opacity(0.3))
                Spacer()
                if state.sessions.contains(where: { $0.phase == .ended }) {
                    Button("Clear ended") { state.clearEnded() }
                        .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.45))
                }
            }
            .padding(.horizontal, 6)
            if state.sessions.isEmpty {
                Text("No Claude sessions yet.").font(.system(size: 12)).foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, 6)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(state.sessions) { session in sidebarRow(session).id(session.id) }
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
        .padding(.trailing, 10)
    }

    private func sidebarRow(_ session: AgentSession) -> some View {
        let selected = state.selectedSession?.id == session.id
        let waiting = state.pending(for: session.id) != nil
        return Button { state.selectedSessionID = session.id } label: {
            HStack(alignment: .top, spacing: 8) {
                PhaseDot(phase: waiting ? .waiting : session.phase).padding(.top, 5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.displayTitle).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    Text("\(waiting ? "Needs you" : session.phase.label) · \(session.project) · \(relativeTime(session.updatedAt))")
                        .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.5)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? Color.white.opacity(0.1) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Copy Session ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.id, forType: .string)
            }
            Button("Remove from List") { state.forget(session.id) }
        }
    }

    // Detail

    @ViewBuilder
    private var detail: some View {
        if let session = state.selectedSession {
            VStack(alignment: .leading, spacing: 10) {
                detailHeader(session)
                transcript(session)
                if let action = state.pending(for: session.id) {
                    ActionCard(state: state, action: action, roomy: true)
                        .id(action.id)
                } else {
                    footer(session)
                }
            }
            .padding(.leading, 14)
        } else {
            VStack(spacing: 6) {
                ClaudeMark(size: 34)
                Text("Your Claude sessions show up here").font(.system(size: 13, weight: .semibold))
                Text("Start Claude Code with the Notch Agents hooks installed.")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detailHeader(_ session: AgentSession) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.displayTitle).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(session.cwd.isEmpty ? session.project : (session.cwd as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.45))
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer()
            let waiting = state.pending(for: session.id) != nil
            HStack(spacing: 5) {
                PhaseDot(phase: waiting ? .waiting : session.phase)
                Text(waiting ? "Needs you" : session.phase.label).font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(.white.opacity(0.07)))
        }
    }

    private func transcript(_ session: AgentSession) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if session.timeline.isEmpty {
                        Text("Messages appear as Claude works.")
                            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.4))
                    }
                    ForEach(session.timeline) { item in bubble(item).id(item.id) }
                    if let error = session.lastError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12)).foregroundStyle(.red)
                    }
                    if session.phase == .working {
                        HStack(spacing: 6) {
                            PhaseDot(phase: .working)
                            Text("Claude is working…").font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
                        }
                        .id("working")
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.trailing, 6)
            }
            .scrollIndicators(.automatic)
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.timeline.last?.id) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: session.id) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    @ViewBuilder
    private func bubble(_ item: TimelineItem) -> some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 60)
                Text(item.text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white)
                    .lineLimit(12)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.12)))
            }
        case .assistant:
            HStack(alignment: .top, spacing: 8) {
                ClaudeMark(size: 16).padding(.top, 1)
                Text(markdown(item.text))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.92))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .tool:
            HStack(spacing: 6) {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: 9))
                Text(item.text).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(.white.opacity(0.5))
            .padding(.leading, 24)
        case .decision:
            HStack {
                Spacer(minLength: 60)
                Label {
                    Text(item.text).lineLimit(3).truncationMode(.middle)
                } icon: {
                    Image(systemName: item.text.hasPrefix("You denied") ? "xmark.circle.fill"
                          : item.text.hasPrefix("You") ? "checkmark.circle.fill" : "arrow.uturn.backward.circle")
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(item.text.hasPrefix("You denied") ? Color.red.opacity(0.85)
                                 : item.text.hasPrefix("You") ? Color.orange : Color.white.opacity(0.5))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Capsule().fill(Color.orange.opacity(item.text.hasPrefix("You") ? 0.1 : 0)))
            }
        }
    }

    private func footer(_ session: AgentSession) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "keyboard").foregroundStyle(.white.opacity(0.35))
            Text(session.phase == .finished
                 ? "Claude is waiting for your reply. Answer in the terminal or the Claude app."
                 : "Approvals and Claude's questions appear here.")
                .foregroundStyle(.white.opacity(0.45))
            Spacer()
        }
        .font(.system(size: 11.5))
        .padding(.vertical, 4)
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
    /// background; the three that wait for you block, up to the wait setting.
    static var json: String {
        func entry(_ args: String = "", async: Bool, matcher: String? = nil) -> [String: Any] {
            var hook: [String: Any] = ["type": "command", "command": command + args]
            if async { hook["async"] = true } else { hook["timeout"] = 600 }
            var item: [String: Any] = ["hooks": [hook]]
            if let matcher { item["matcher"] = matcher }
            return item
        }
        let report = [entry(async: true)]
        let hooks: [String: Any] = [
            "SessionStart": report, "UserPromptSubmit": report, "PostToolUse": report,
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
        _ = AgentsDefaults.token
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
            var activity: [String: Any] = ["id": notice.id, "label": "Claude: \(notice.label)", "relevance": notice.relevance]
            if let expiresAt = notice.expiresAt { activity["expiresAt"] = expiresAt.timeIntervalSince1970 }
            return activity
        }
        return encode(["activities": activities])
    }

    func tabSnapshot() -> UnsafePointer<CChar>? {
        encode(["tabs": [["id": "agents", "title": "Agents", "symbol": "sparkles",
                          "presentations": ["regular", "compact", "expanded"],
                          "shortcuts": [["id": "expand", "key": "e", "modifiers": ["command"], "title": "Open conversations"],
                                        ["id": "up", "key": "up", "modifiers": [String](), "title": "Previous session"],
                                        ["id": "down", "key": "down", "modifiers": [String](), "title": "Next session"],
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
            return NSHostingController(rootView: AgentsExpanded(state: state))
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
        case "tab.shortcut:agents:expand": expand(session: state.highlightedSessionID)
        case "tab.shortcut:agents:up": state.moveHighlight(-1)
        case "tab.shortcut:agents:down": state.moveHighlight(1)
        case "tab.shortcut:agents:open":
            if let session = state.activateHighlight() { expand(session: session) }
        case testPrefix + "server-off": state.setServerEnabled(false)
        case testPrefix + "server-on": state.setServerEnabled(true)
        default:
            // Used by the smoke test to press the buttons a person would.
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
