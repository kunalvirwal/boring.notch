//
//  ExtensionExpandedPanel.swift
//  boringNotch
//
//  A large panel an extension tab can drop down from the notch toward the
//  middle of the screen, for content that needs more room than the notch,
//  such as a conversation. It springs down from under the notch, takes
//  keyboard input without activating Boring Notch, and closes with Esc, its
//  close button, a click outside it, or the extension's "tab.expand" command
//  with value 0.
//

import AppKit
import Combine
import Defaults
import SwiftUI

@MainActor
final class ExtensionExpandedPanel {
    static let shared = ExtensionExpandedPanel()

    /// Half the screen wide; as tall as fits below the open notch, up to 60%.
    static let widthFraction: CGFloat = 0.5
    static let heightFraction: CGFloat = 0.6
    private static let margin: CGFloat = 24 // room for the shadow

    private final class Model: ObservableObject {
        @Published var shown = false
    }

    private var panel: ExpandedPanelWindow?
    private var model = Model()
    private var current: ExtensionTabID?
    private var outsideClickMonitor: Any?
    private var hideTask: Task<Void, Never>?

    private init() {}

    var isShowing: Bool { current != nil }
    func isShowing(_ id: ExtensionTabID) -> Bool { current == id }

    /// Handles "tab.expand:<tab id>" from an extension. Opening must come from
    /// something the person just did in Boring Notch, so an extension can't
    /// pop a panel over their work on its own.
    func handleCommand(providerID: String, tabID: String, expand: Bool, isUserInitiated: Bool) {
        let id = ExtensionTabID(providerID: providerID, localID: tabID)
        guard expand else {
            if current == id { hide() }
            return
        }
        guard isUserInitiated, let tab = ExtensionTabRegistry.shared.tab(for: id, presentation: .expanded) else { return }
        show(tab)
    }

    func show(_ tab: ExtensionTab) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        else { return }
        hideTask?.cancel()
        hideTask = nil
        if current != nil { tearDown() }
        current = tab.id

        let visible = screen.frame
        // Centred on the screen, but never under the open notch (and its
        // detached tab strip in compact mode): the height gives way instead.
        let notchBottom = openNotchSize.height + (Defaults[.compactMode] ? NotchTabStripMetrics.floatingReservation : 0) + 12
        let centredRoom = visible.height - 2 * notchBottom
        let size = CGSize(width: max(560, (visible.width * Self.widthFraction).rounded()),
                          height: max(360, min(visible.height * Self.heightFraction, centredRoom)))
        let top = min(visible.midY + size.height / 2, visible.maxY - notchBottom)
        let frame = NSRect(x: visible.midX - size.width / 2 - Self.margin,
                           y: top - size.height - Self.margin,
                           width: size.width + 2 * Self.margin, height: size.height + 2 * Self.margin)

        let model = Model()
        self.model = model
        let displayID = screen.displayUUID
        let root = ExpandedPanelView(tab: tab, displayID: displayID, model: model,
                                     margin: Self.margin) { [weak self] in self?.hide() }
        let panel = ExpandedPanelWindow(contentRect: frame)
        panel.onCancel = { [weak self] in self?.hide() }
        panel.contentView = NSHostingView(rootView: root)
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
        // Close any open notch so the panel is the one thing in focus.
        TabSwitchingController.shared.closeOpenNotches()
        DispatchQueue.main.async { model.shown = true }
    }

    func hide() {
        guard current != nil, hideTask == nil else { return }
        model.shown = false
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 0 : 260))
            guard !Task.isCancelled else { return }
            self?.tearDown()
        }
    }

    /// The extension went away or stopped offering an expanded view.
    func providerChanged() {
        guard let current else { return }
        if ExtensionTabRegistry.shared.tab(for: current, presentation: .expanded) == nil { hide() }
    }

    private func tearDown() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        current = nil
        hideTask = nil
    }

    private struct ExpandedPanelView: View {
        let tab: ExtensionTab
        let displayID: String?
        @ObservedObject var model: Model
        let margin: CGFloat
        let close: () -> Void

        var body: some View {
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            VStack(spacing: 0) {
                header
                ExtensionTabContent(id: tab.id, displayID: displayID, presentation: .expanded)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            }
            .background(
                // Frosted glass, like Spotlight, darkened for contrast.
                ZStack {
                    PanelMaterial()
                    LinearGradient(colors: [Color.black.opacity(0.45), Color.black.opacity(0.62)],
                                   startPoint: .top, endPoint: .bottom)
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.18), .white.opacity(0.05)],
                                                 startPoint: .top, endPoint: .bottom), lineWidth: 1))
                .shadow(color: .black.opacity(0.5), radius: 22, y: 12)
            )
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(margin)
            // Drops down from the notch.
            .scaleEffect(x: model.shown ? 1 : 0.7, y: model.shown ? 1 : 0.3, anchor: .top)
            .offset(y: model.shown ? 0 : -120)
            .opacity(model.shown ? 1 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.8), value: model.shown)
            .environment(\.colorScheme, .dark)
        }

        private var header: some View {
            HStack(spacing: 8) {
                Group {
                    if let icon = tab.iconImage {
                        Image(nsImage: icon)
                    } else {
                        Image(systemName: tab.systemSymbol)
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                Text(tab.descriptor.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                Spacer()
                Text("esc")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.4))
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.7))
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(.white.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("Close")
                .accessibilityLabel("Close \(tab.descriptor.title)")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)
        }
    }
}

private struct PanelMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Takes the keyboard for text fields and Esc without activating Boring Notch,
/// so the app you were using stays in front.
private final class ExpandedPanelWindow: NSPanel {
    var onCancel: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .mainMenu + 3
        isMovable = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        appearance = NSAppearance(named: .darkAqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) { onCancel?() }
}
