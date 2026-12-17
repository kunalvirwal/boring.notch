//
//  TabSwitchingController.swift
//  boringNotch
//
//  Moves between notch tabs (Home, Shelf, extension tabs) with the
//  previous/next shortcuts, ⌘← and ⌘→ by default. The shortcuts are only
//  registered while a notch is open, so the same keys keep their usual
//  meaning in other apps the rest of the time.
//

import AppKit
import Defaults
import KeyboardShortcuts
import SwiftUI

@MainActor
final class TabSwitchingController {
    static let shared = TabSwitchingController()

    private let names: [KeyboardShortcuts.Name] = [.previousNotchTab, .nextNotchTab]
    private var openModels: [ObjectIdentifier: WeakModel] = [:]
    private var started = false
    private var registered = false

    private struct WeakModel {
        weak var model: BoringViewModel?
    }

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        KeyboardShortcuts.onKeyDown(for: .previousNotchTab) { [weak self] in self?.handle(step: -1) }
        KeyboardShortcuts.onKeyDown(for: .nextNotchTab) { [weak self] in self?.handle(step: 1) }
        // Adding handlers registers the hotkeys; hold them until a notch opens.
        KeyboardShortcuts.disable(names)
        registered = false
        refresh()
        ExtensionTabShortcutController.shared.start { [weak self] in self?.isAnyNotchOpen ?? false }
    }

    var isAnyNotchOpen: Bool { openModels.values.contains { $0.model?.notchState == .open } }

    func closeOpenNotches() {
        openModels.values.compactMap(\.model).filter { $0.notchState == .open }.forEach { $0.close() }
    }

    func notchStateChanged(_ model: BoringViewModel) {
        let key = ObjectIdentifier(model)
        if model.notchState == .open {
            openModels[key] = WeakModel(model: model)
        } else {
            openModels.removeValue(forKey: key)
        }
        refresh()
    }

    private func refresh() {
        openModels = openModels.filter { $0.value.model?.notchState == .open }
        let shouldRegister = started && !openModels.isEmpty
        ExtensionTabShortcutController.shared.refresh()
        guard shouldRegister != registered else { return }
        registered = shouldRegister
        if shouldRegister {
            KeyboardShortcuts.enable(names)
        } else {
            KeyboardShortcuts.disable(names)
        }
    }

    private func handle(step: Int) {
        refresh()
        guard registered else { return }

        // While typing in a notch text field, the default ⌘←/⌘→ keep their
        // text meaning: move to the start or end of the line.
        if let textView = editingTextView(), isDefaultShortcut(step: step) {
            textView.doCommand(by: step < 0
                ? #selector(NSResponder.moveToLeftEndOfLine(_:))
                : #selector(NSResponder.moveToRightEndOfLine(_:)))
            NotchAutoCloseTimer.shared.noteInteraction()
            return
        }

        let coordinator = BoringViewCoordinator.shared
        let tabs = TabSelectionView.availableTabs(
            registry: .shared, shelfEnabled: Defaults[.boringShelf], compact: Defaults[.compactMode]
        ).map(\.view)
        guard let target = coordinator.currentView.adjacent(in: tabs, step: step),
              target != coordinator.currentView else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(reduceMotion ? nil : .smooth) { coordinator.currentView = target }
        NotchAutoCloseTimer.shared.noteInteraction()
    }

    private func editingTextView() -> NSTextView? {
        guard let window = NSApp.keyWindow, let textView = window.firstResponder as? NSTextView,
              textView.isEditable else { return nil }
        return textView
    }

    private func isDefaultShortcut(step: Int) -> Bool {
        let name: KeyboardShortcuts.Name = step < 0 ? .previousNotchTab : .nextNotchTab
        let key: KeyboardShortcuts.Key = step < 0 ? .leftArrow : .rightArrow
        return KeyboardShortcuts.getShortcut(for: name) == .init(key, modifiers: [.command])
    }
}
