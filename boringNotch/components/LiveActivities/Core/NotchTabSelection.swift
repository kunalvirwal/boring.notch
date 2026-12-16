// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Harsh Vardhan Goswami (@theboringhumane).
// Attribution applies to the extension platform contributions.

enum NotchViews: Hashable {
    case home
    case shelf
    case extensionTab(ExtensionTabID)

    /// Registration never steals selection. Removing or disabling the selected
    /// extension returns to Home while built-in selections remain untouched.
    func reconciled(availableExtensionTabs: Set<ExtensionTabID>) -> Self {
        if case .extensionTab(let id) = self, !availableExtensionTabs.contains(id) {
            return .home
        }
        return self
    }

    /// The tab `step` places away from this one in strip order, wrapping at
    /// either end. A selection missing from `tabs` moves to the first tab when
    /// stepping forward and the last when stepping back. Nil when there is
    /// nowhere else to go.
    func adjacent(in tabs: [Self], step: Int) -> Self? {
        guard !tabs.isEmpty, step != 0 else { return nil }
        guard let index = tabs.firstIndex(of: self) else { return step > 0 ? tabs.first : tabs.last }
        guard tabs.count > 1 else { return nil }
        let count = tabs.count
        return tabs[((index + step) % count + count) % count]
    }
}
