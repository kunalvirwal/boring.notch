//
//  ShortcutConstants.swift
//  boringNotch
//
//  Created by Richard Kunkli on 16/08/2024.
//

import KeyboardShortcuts
import SwiftUI

extension KeyboardShortcuts.Name {
    static let toggleSneakPeek = Self("toggleSneakPeek", initial: .init(.h, modifiers: [.command, .shift]))
    static let toggleNotchOpen = Self("toggleNotchOpen", initial: .init(.i, modifiers: [.command, .shift]))
    /// Only registered while a notch is open; see TabSwitchingController.
    static let previousNotchTab = Self("previousNotchTab", initial: .init(.leftArrow, modifiers: [.command]))
    static let nextNotchTab = Self("nextNotchTab", initial: .init(.rightArrow, modifiers: [.command]))
}
