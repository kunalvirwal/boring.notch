// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Harsh Vardhan Goswami (@theboringhumane).
// Attribution applies to the extension platform contributions.

import AppKit
import Foundation
import ImageIO

enum ExtensionTabPresentation: String, Codable, Hashable, Sendable {
    case regular
    case compact
    /// A large panel that drops down from the notch toward the middle of the
    /// screen. A tab opts in by listing it and opens it with the command
    /// "tab.expand:<tab id>"; it never appears in the tab strip on its own.
    case expanded
}

enum ExtensionExpandedLayout {
    static let maximumWidth: Double = 1_600
    static let maximumHeight: Double = 1_200
}

/// Finite native points proposed by the host, independent of SwiftUI and the
/// extension's preferred size. Every field is supplied to the v2 render call.
struct ExtensionTabLayoutContext: Codable, Hashable, Sendable {
    struct ContentSize: Codable, Hashable, Sendable {
        let width: Double
        let height: Double
    }

    let presentation: ExtensionTabPresentation
    let displayID: String?
    let contentSize: ContentSize

    init(presentation: ExtensionTabPresentation, displayID: String?, contentSize: CGSize) {
        self.presentation = presentation
        self.displayID = displayID
        self.contentSize = ContentSize(width: Double(contentSize.width), height: Double(contentSize.height))
    }

    var isValid: Bool {
        contentSize.width.isFinite && contentSize.height.isFinite
            && contentSize.width > 0 && contentSize.height > 0
            && (displayID.map { !$0.isEmpty && $0.utf8.count <= 128 } ?? true)
            && (presentation != .compact
                || (contentSize.width <= Double(NotchWorkspaceLayout.compactContentWidth)
                    && contentSize.height <= Double(NotchWorkspaceLayout.compactContentHeight)))
            && (presentation != .expanded
                || (contentSize.width <= ExtensionExpandedLayout.maximumWidth
                    && contentSize.height <= ExtensionExpandedLayout.maximumHeight))
    }

    private enum CodingKeys: String, CodingKey { case presentation, displayID, contentSize }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(presentation, forKey: .presentation)
        // The JSON contract explicitly distinguishes a missing display from
        // malformed/incomplete context; encode nil as null rather than omit it.
        try values.encode(displayID, forKey: .displayID)
        try values.encode(contentSize, forKey: .contentSize)
    }
}

/// Wire metadata is independent of the plugin's view implementation. Publishing
/// a title or icon change does not replace a mounted content controller.
struct ExtensionTabSnapshot: Decodable {
    let tabs: [ExtensionTabDescriptor]

    func validate() throws {
        guard tabs.count <= 8, Set(tabs.map(\.id)).count == tabs.count else {
            throw ExtensionError.invalidPackage
        }
        try tabs.forEach { try $0.validate() }
    }
}

struct ExtensionTabDescriptor: Decodable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let presentations: [ExtensionTabPresentation]?
    let iconPNG: String?
    /// Keyboard shortcuts active while this tab is showing in an open notch.
    let shortcuts: [ExtensionTabShortcut]

    init(id: String, title: String, symbol: String, presentations: [ExtensionTabPresentation]? = nil, iconPNG: String? = nil,
         shortcuts: [ExtensionTabShortcut] = []) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.presentations = presentations
        self.iconPNG = ExtensionTabIcon.bounded(iconPNG)
        self.shortcuts = ExtensionTabShortcut.bounded(shortcuts)
    }

    private enum CodingKeys: String, CodingKey { case id, title, symbol, presentations, iconPNG, shortcuts }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        symbol = try values.decode(String.self, forKey: .symbol)
        presentations = values.contains(.presentations)
            ? try values.decode([ExtensionTabPresentation].self, forKey: .presentations) : nil
        // An optional artwork mistake must not remove an otherwise valid tab.
        iconPNG = ExtensionTabIcon.bounded(try? values.decode(String.self, forKey: .iconPNG))
        // Like the icon, a bad shortcut is dropped rather than removing the tab.
        let declared = (try? values.decode([LossyShortcut].self, forKey: .shortcuts))?.compactMap(\.value) ?? []
        shortcuts = ExtensionTabShortcut.bounded(declared)
    }

    private struct LossyShortcut: Decodable {
        let value: ExtensionTabShortcut?
        init(from decoder: Decoder) throws { value = try? ExtensionTabShortcut(from: decoder) }
    }

    func supports(_ presentation: ExtensionTabPresentation) -> Bool {
        (presentations ?? [.regular]).contains(presentation)
    }

    func validate() throws {
        let declared = presentations ?? [.regular]
        guard id.utf8.count <= 100,
              id.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.utf8.count <= 64,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              symbol.utf8.count <= 128,
              !declared.isEmpty, Set(declared).count == declared.count
        else { throw ExtensionError.invalidPackage }
    }

    @MainActor
    var systemSymbol: String {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil
            ? "puzzlepiece.extension" : symbol
    }
}

/// A key a tab handles while it is showing in an open notch, such as ⌘C to
/// clear. The host registers it only then, and tells the extension with the
/// event `tab.shortcut:<tab id>:<shortcut id>`. Letters and digits need ⌘ or
/// ⌃, so a tab can't capture plain typing. The navigation keys up, down, left,
/// right, tab and return may be used alone, for moving through the open notch.
struct ExtensionTabShortcut: Decodable, Hashable, Sendable {
    enum Modifier: String, Decodable, Hashable, Sendable, CaseIterable {
        case command, shift, option, control
    }

    static let maximumCount = 10
    static let navigationKeys: Set<String> = ["up", "down", "left", "right", "tab", "return"]

    let id: String
    let key: String
    let modifiers: Set<Modifier>
    let title: String?

    init(id: String, key: String, modifiers: Set<Modifier>, title: String? = nil) {
        self.id = id
        self.key = key.lowercased()
        self.modifiers = modifiers
        self.title = title
    }

    private enum CodingKeys: String, CodingKey { case id, key, modifiers, title }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let modifiers = try values.decode([Modifier].self, forKey: .modifiers)
        self.init(id: try values.decode(String.self, forKey: .id),
                  key: try values.decode(String.self, forKey: .key),
                  modifiers: Set(modifiers),
                  title: try values.decodeIfPresent(String.self, forKey: .title))
        guard modifiers.count == self.modifiers.count, isValid else {
            throw DecodingError.dataCorruptedError(forKey: .key, in: values, debugDescription: "Invalid tab shortcut")
        }
    }

    var isValid: Bool {
        id.utf8.count <= 64
            && id.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*\z"#, options: .regularExpression) != nil
            && (Self.navigationKeys.contains(key)
                || (key.count == 1 && key.range(of: #"\A[a-z0-9]\z"#, options: .regularExpression) != nil
                    && (modifiers.contains(.command) || modifiers.contains(.control))))
            && (title.map { $0.utf8.count <= 64 && $0.rangeOfCharacter(from: .controlCharacters) == nil } ?? true)
    }

    /// Valid, distinct by id and by key combination, and at most `maximumCount`.
    static func bounded(_ shortcuts: [ExtensionTabShortcut]) -> [ExtensionTabShortcut] {
        var ids = Set<String>()
        var combos = Set<String>()
        var result: [ExtensionTabShortcut] = []
        for shortcut in shortcuts where shortcut.isValid && result.count < maximumCount {
            guard ids.insert(shortcut.id).inserted, combos.insert(shortcut.comboKey).inserted else { continue }
            result.append(shortcut)
        }
        return result
    }

    var comboKey: String { Modifier.allCases.filter(modifiers.contains).map(\.rawValue).joined(separator: "+") + "+" + key }

    /// The event the host sends the extension when this is pressed.
    func eventName(tabID: String) -> String { "tab.shortcut:\(tabID):\(id)" }

    /// Shown to people, for example ⇧⌘C.
    var displayString: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        switch key {
        case "up": return text + "↑"
        case "down": return text + "↓"
        case "left": return text + "←"
        case "right": return text + "→"
        case "tab": return text + "⇥"
        case "return": return text + "↩"
        default: return text + key.uppercased()
        }
    }
}

/// Small publisher artwork is decoded once when metadata changes, never in a
/// tab render body. URLs, vector formats, animation and oversized rasters are
/// intentionally outside this optional chrome contract.
enum ExtensionTabIcon {
    static let maximumEncodedBytes = 16_384
    static let maximumPixelDimension = 128

    static func bounded(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= maximumEncodedBytes else { return nil }
        return value
    }

    @MainActor
    static func decode(_ value: String?) -> NSImage? {
        guard let value = bounded(value), let bytes = Data(base64Encoded: value),
              isStaticPNG(bytes),
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == "public.png",
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...maximumPixelDimension).contains(width), (1...maximumPixelDimension).contains(height),
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              decoded.width == width, decoded.height == height else { return nil }
        let scale = 16 / CGFloat(max(width, height))
        let image = NSImage(cgImage: decoded, size: NSSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale))
        image.isTemplate = true
        return image
    }

    private static func isStaticPNG(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 33, Array(bytes.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10] else { return false }
        func uint32(_ offset: Int) -> Int {
            (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
        }
        var offset = 8
        var foundHeader = false
        while offset <= bytes.count - 12 {
            let count = uint32(offset)
            guard count <= bytes.count - offset - 12 else { return false }
            let type = Array(bytes[(offset + 4)..<(offset + 8)])
            if !foundHeader {
                guard type == [73, 72, 68, 82], count == 13,
                      (1...maximumPixelDimension).contains(uint32(offset + 8)),
                      (1...maximumPixelDimension).contains(uint32(offset + 12)) else { return false }
                foundHeader = true
            } else if type == [73, 72, 68, 82] { return false }
            if type == [97, 99, 84, 76] { return false } // APNG acTL, including a one-frame animation.
            offset += count + 12
            if type == [73, 69, 78, 68] { return count == 0 && offset == bytes.count }
        }
        return false
    }
}

/// The verified package supplies the provider namespace; plugins supply only a
/// local ID. Identical local IDs from different publishers never alias.
struct ExtensionTabID: Hashable, Sendable {
    let providerID: String
    let localID: String
}
