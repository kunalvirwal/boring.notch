//
//  ExtensionTabShortcutController.swift
//  boringNotch
//
//  Registers the keyboard shortcuts an extension tab declares, such as ⌘C to
//  clear the Webhook tab, only while a notch is open on that tab. The notch
//  doesn't take keyboard focus from the app you're using, so these work like
//  the tab-switching keys: as hotkeys that exist only while you're looking at
//  the tab. The rest of the time the same keys keep their usual meaning.
//

import AppKit
import Carbon.HIToolbox
import Combine

@MainActor
final class ExtensionTabShortcutController {
    static let shared = ExtensionTabShortcutController()

    /// "BNts": separate from the KeyboardShortcuts library's own hotkeys,
    /// which ignore events with any other signature.
    private static let signature: OSType = 0x424E_7473

    private struct Active {
        let tab: ExtensionTab
        let shortcut: ExtensionTabShortcut
        let ref: EventHotKeyRef
    }

    private var active: [UInt32: Active] = [:]
    private var activeKey: [String] = []
    private var nextID: UInt32 = 1
    private var handler: EventHandlerRef?
    private var observations = Set<AnyCancellable>()
    private var isNotchOpen: () -> Bool = { false }
    private var started = false
    /// True while an extension handles one of these key presses, so it may
    /// open its expanded panel in response.
    private(set) var isHandlingPress = false

    private init() {}

    func start(isNotchOpen: @escaping () -> Bool) {
        guard !started else { return }
        started = true
        self.isNotchOpen = isNotchOpen
        installHandler()
        BoringViewCoordinator.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.refresh() }
            .store(in: &observations)
        ExtensionTabRegistry.shared.$tabs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &observations)
        refresh()
    }

    /// Re-reads which tab is showing and registers exactly its shortcuts.
    func refresh() {
        guard started else { return }
        var wanted: (ExtensionTab, [ExtensionTabShortcut])?
        if isNotchOpen(), case .extensionTab(let id) = BoringViewCoordinator.shared.currentView,
           let tab = ExtensionTabRegistry.shared.tabs.first(where: { $0.id == id }),
           !tab.descriptor.shortcuts.isEmpty {
            wanted = (tab, tab.descriptor.shortcuts)
        }
        let key = wanted.map { pair in
            ["\(pair.0.id.providerID)/\(pair.0.id.localID)/\(ObjectIdentifier(pair.0.source).hashValue)"]
                + pair.1.map(\.comboKey) + pair.1.map(\.id)
        } ?? []
        guard key != activeKey else { return }
        unregisterAll()
        activeKey = key
        guard let (tab, shortcuts) = wanted else { return }
        for shortcut in shortcuts {
            guard let keyCode = Self.keyCodes[shortcut.key] else { continue }
            let id = nextID
            nextID &+= 1
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(keyCode), Self.carbonModifiers(shortcut.modifiers),
                                             EventHotKeyID(signature: Self.signature, id: id),
                                             GetEventDispatcherTarget(), 0, &ref)
            // Another app may already own the combination; skip it quietly.
            if status == noErr, let ref { active[id] = Active(tab: tab, shortcut: shortcut, ref: ref) }
        }
    }

    private func unregisterAll() {
        active.values.forEach { UnregisterEventHotKey($0.ref) }
        active.removeAll()
        activeKey = []
    }

    fileprivate func pressed(_ id: UInt32) -> Bool {
        guard let entry = active[id] else { return false }
        // Typing in a notch text field keeps the standard editing keys.
        if let selector = Self.textSelector(for: entry.shortcut), let textView = editingTextView() {
            textView.window?.makeFirstResponder(textView)
            if textView.responds(to: selector), [#selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)),
                                                  #selector(NSResponder.insertNewline(_:))].contains(selector) {
                textView.doCommand(by: selector)
            } else {
                NSApp.sendAction(selector, to: textView, from: nil)
            }
            return true
        }
        isHandlingPress = true
        entry.tab.source.tabShortcutPressed(entry.shortcut, tabID: entry.tab.id.localID)
        isHandlingPress = false
        NotchAutoCloseTimer.shared.noteInteraction()
        return true
    }

    private func installHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr, hotKeyID.signature == ExtensionTabShortcutController.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let id = hotKeyID.id
            let handled = MainActor.assumeIsolated { ExtensionTabShortcutController.shared.pressed(id) }
            return handled ? noErr : OSStatus(eventNotHandledErr)
        }, 1, &spec, nil, &handler)
    }

    private func editingTextView() -> NSTextView? {
        guard let window = NSApp.keyWindow, let textView = window.firstResponder as? NSTextView,
              textView.isEditable else { return nil }
        return textView
    }

    private static func textSelector(for shortcut: ExtensionTabShortcut) -> Selector? {
        if shortcut.modifiers.isEmpty {
            switch shortcut.key {
            case "up": return #selector(NSResponder.moveUp(_:))
            case "down": return #selector(NSResponder.moveDown(_:))
            case "left": return #selector(NSResponder.moveLeft(_:))
            case "right": return #selector(NSResponder.moveRight(_:))
            case "tab": return #selector(NSResponder.insertTab(_:))
            case "return": return #selector(NSResponder.insertNewline(_:))
            default: return nil
            }
        }
        guard shortcut.modifiers == [.command] else { return nil }
        switch shortcut.key {
        case "c": return #selector(NSText.copy(_:))
        case "x": return #selector(NSText.cut(_:))
        case "v": return #selector(NSText.paste(_:))
        case "a": return #selector(NSText.selectAll(_:))
        default: return nil
        }
    }

    private static func carbonModifiers(_ modifiers: Set<ExtensionTabShortcut.Modifier>) -> UInt32 {
        var value = 0
        if modifiers.contains(.command) { value |= cmdKey }
        if modifiers.contains(.shift) { value |= shiftKey }
        if modifiers.contains(.option) { value |= optionKey }
        if modifiers.contains(.control) { value |= controlKey }
        return UInt32(value)
    }

    private static let keyCodes: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "tab": kVK_Tab, "return": kVK_Return,
    ]
}
