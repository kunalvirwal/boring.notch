// SPDX-License-Identifier: GPL-3.0-only
//
// The "Live" badge beside an extension's title. Shared by the example
// extensions so Agents, Webhook and Homelab show their state the same way.

import SwiftUI

enum StatusBadgeTone {
    /// Working: green dot, white label.
    case live
    /// Turned off on purpose: grey dot, white label.
    case off
    /// Starting or checking: yellow dot and label.
    case pending
    /// Can't reach something, will retry: orange dot and label.
    case warning
    /// Broken until someone acts: red dot and label.
    case error

    var color: Color {
        switch self {
        case .live: Color(nsColor: .systemGreen)
        case .off: Color.white.opacity(0.35)
        case .pending: Color(nsColor: .systemYellow)
        case .warning: Color(nsColor: .systemOrange)
        case .error: Color(nsColor: .systemRed)
        }
    }
}

/// A dot, a one-word state and an optional detail (a port, a countdown) on a
/// faint panel. Callers wrap it in a Button for their own action.
struct StatusBadge: View {
    let label: String
    let tone: StatusBadgeTone
    var detail: String?
    var compact = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        HStack(spacing: 5) {
            Circle().fill(tone.color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: compact ? 10 : 11, weight: .medium))
                .foregroundStyle(tone == .live || tone == .off ? Color.white.opacity(0.85) : tone.color)
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: compact ? 10 : 11))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.45))
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 7)
        .frame(height: compact ? 17 : 20)
        .background(shape.fill(Color.white.opacity(0.06)))
        .overlay(shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5))
        .fixedSize()
        .contentShape(shape)
    }
}
