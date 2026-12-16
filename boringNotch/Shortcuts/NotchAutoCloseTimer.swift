//
//  NotchAutoCloseTimer.swift
//  boringNotch
//
//  Closes a notch opened with the keyboard shortcut once it has been idle for
//  a few seconds. Any interaction restarts the countdown: switching tabs,
//  clicking, scrolling or typing in the notch. It never closes while the
//  pointer is over the notch or a popover is open.
//

import AppKit

@MainActor
final class NotchAutoCloseTimer {
    static let shared = NotchAutoCloseTimer()

    static let idleInterval: Duration = .seconds(3)

    private weak var viewModel: BoringViewModel?
    private var window: () -> NSWindow? = { nil }
    private var deadline: ContinuousClock.Instant?
    private var task: Task<Void, Never>?
    private var eventMonitor: Any?
    private let clock = ContinuousClock()

    private init() {}

    var isArmed: Bool { deadline != nil }

    /// Starts the idle countdown for a notch the shortcut just opened.
    func arm(_ viewModel: BoringViewModel, window: @escaping () -> NSWindow?) {
        cancel()
        self.viewModel = viewModel
        self.window = window
        deadline = clock.now + Self.idleInterval
        installEventMonitor()
        task = Task { @MainActor [weak self] in await self?.run() }
    }

    /// Restarts the countdown. Has no effect when nothing is armed.
    func noteInteraction() {
        guard deadline != nil else { return }
        deadline = clock.now + Self.idleInterval
    }

    func cancel() {
        task?.cancel()
        task = nil
        deadline = nil
        viewModel = nil
        window = { nil }
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
        eventMonitor = nil
    }

    private func run() async {
        while !Task.isCancelled, let deadline {
            do { try await clock.sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, let current = self.deadline else { return }
            // An interaction moved the deadline while we slept.
            if clock.now < current { continue }
            guard let viewModel, viewModel.notchState == .open else {
                cancel()
                return
            }
            if isPointerOverNotch() || viewModel.isPopoverActive {
                noteInteraction()
                continue
            }
            cancel()
            viewModel.close()
            return
        }
    }

    private func isPointerOverNotch() -> Bool {
        guard let frame = window()?.frame else { return false }
        return frame.contains(NSEvent.mouseLocation)
    }

    /// Events delivered to Boring Notch's own windows: clicks, scrolling and
    /// typing in the notch, including extension tabs.
    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                                           .keyDown, .mouseMoved, .leftMouseDragged]
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.noteInteraction()
            return event
        }
    }
}
