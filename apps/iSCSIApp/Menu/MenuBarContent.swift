//
//  MenuBarContent.swift
//  What drops down from the menu bar.
//
//  The fast path: see what is attached, attach or eject it, get to it in
//  Finder. A row is attached while its disk exists, even with every volume
//  unmounted, and then offers Eject. Mounting and unmounting single volumes,
//  and anything that needs typing, live in the window.
//
//  What closes it, as in Control Center: an item that goes somewhere else (a
//  window, Settings, Finder, the update check) closes it, and one whose result
//  shows right here (Attach, Eject, Detach All, with progress in the row) does
//  not. SwiftUI closes this window only on a click elsewhere or the app
//  losing focus, so the first kind has to close it: `MenuBarWindow`. Escape
//  did nothing on 59.8, with the Dock icon off and no window open; since
//  59.9 `MenuBarWindow` closes it on Escape whenever the key press reaches
//  this app, and logs whether the window was key when it opened. It also
//  logs an error if the window is placed off every screen, which happened
//  once (see `checkPlacement`).
//

import AppKit
import os
import SwiftUI

struct MenuBarContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !model.isReady {
                setupBanner
                Divider()
            }

            if model.rows.isEmpty {
                Text(model.isReady ? String(localized: "No targets yet") : String(localized: "Setup is not finished"))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            } else {
                ForEach(model.rows) { row in
                    MenuRow(row: row, model: model)
                }
            }

            Divider()

            if !model.attachments.attachments.isEmpty {
                menuButton(String(localized: "Detach All"), systemImage: "eject", closesMenu: false) {
                    // Labelled with an eject icon and reachable only
                    // deliberately: the click is the consent, and the
                    // confirmation alert lives in a window that may not even
                    // be open. Orphans and half-attached disks included.
                    Task { await model.detachAll() }
                }
            }
            menuButton(String(localized: "iSCSI/NVMe/TCP Initiator…"), systemImage: "macwindow") {
                DockIcon.prepareForWindow()
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            menuButton(String(localized: "Traffic"), systemImage: "chart.xyaxis.line") {
                TrafficWindow.open(with: openWindow)
            }
            // Also in the app menu, but with the Dock icon off there is no app
            // menu until a window is open: this is the way in.
            menuButton(String(localized: "Settings…"), systemImage: "gearshape") {
                DockIcon.prepareForWindow()
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            }
            // Second from last, above Quit. It used to sit between "Detach All"
            // and the window item, which put the least-used command in the
            // popover ahead of the two most-used ones.
            CheckForUpdatesButton(updates: model.updates)
            menuButton(String(localized: "Quit"), systemImage: "power") { NSApp.terminate(nil) }
        }
        .padding(.vertical, 6)
        .frame(width: 300)
        .background(MenuBarWindowProbe())
        .task { await model.refresh() }
    }

    /// Not an error, and deliberately not styled as one: an unfinished setup is
    /// the expected state on a new install, and the useful thing is a way in
    /// rather than a warning. It leads to Settings' Setup tab, where the
    /// work is.
    private var setupBanner: some View {
        Button {
            MenuBarWindow.close()
            model.showSetup()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(localized: "Finish setting up")).fontWeight(.medium)
                    Text(String(localized: "A few permissions are still needed"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    /// `closesMenu`: whether the item goes somewhere else, which closes this
    /// window first (see the file header).
    private func menuButton(_ title: String, systemImage: String, closesMenu: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button {
            if closesMenu { MenuBarWindow.close() }
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .padding(.horizontal, 12).padding(.vertical, 5)
        }
        .buttonStyle(.plain)
    }
}

private struct MenuRow: View {
    let row: AppModel.Row
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(row.isAttached ? Color.green
                      : row.autoAttachFailure != nil ? Color.orange
                      : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text(row.target.displayName).lineLimit(1)
                if let bytes = row.session?.byteCount {
                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes),
                                                   countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Spacer()

            if row.isBusy {
                ProgressView().controlSize(.small)
            } else if row.isAttached {
                if row.volumePath != nil {
                    Button(String(localized: "Show")) {
                        MenuBarWindow.close()
                        model.reveal(row)
                    }
                    .buttonStyle(.link)
                }
                Button(String(localized: "Eject")) { Task { await model.detach(row.target, ejectingMounted: true) } }
                    .buttonStyle(.borderless)
            } else {
                Button(String(localized: "Attach")) { Task { await model.attach(row.target) } }
                    .buttonStyle(.borderless)
                    .disabled(!model.isReady)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }
}

private let menuLog = Logger(subsystem: "me.herko.iSCSIInitiator.app", category: "menubar")

/// Closes the menu bar item's window the way a second click on the item does.
/// SwiftUI has no call for it (`MenuBarExtra` takes no `isPresented`), and
/// ordering the window out behind SwiftUI's back would leave the item
/// highlighted and the next click spent closing a window already gone. So it
/// clicks the item's button, which SwiftUI answers as it would a person.
@MainActor
enum MenuBarWindow {
    /// The window this content is in, from `MenuBarWindowProbe`.
    fileprivate static weak var window: NSWindow? {
        didSet { if let window, window !== oldValue { watch(window) } }
    }

    private static var windowObservers: [any NSObjectProtocol] = []
    private static var escapeMonitor: Any?
    /// The last frame `checkPlacement` reported, so a drop-down that keeps
    /// opening in the same wrong place is logged once.
    private static var reportedFrame: NSRect?

    /// Escape closes a menu and Control Center, so it closes this too. A
    /// local monitor hears it only when the key press comes to this app,
    /// which needs the drop-down to be key: hence the debug line on each
    /// opening, to say whether it was.
    private static func watch(_ window: NSWindow) {
        let center = NotificationCenter.default
        windowObservers.forEach { center.removeObserver($0) }
        windowObservers = [center.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                checkPlacement()
                guard let window = MenuBarWindow.window, window.occlusionState.contains(.visible) else { return }
                menuLog.debug("opened: key \(window.isKeyWindow ? "yes" : "no", privacy: .public), app active \(NSApp.isActive ? "yes" : "no", privacy: .public)")
            }
        }]
        // A window placed off every screen never becomes visible, so the
        // occlusion change alone may not come: these do when it is placed.
        for name in [NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification,
                     NSWindow.didBecomeKeyNotification] {
            windowObservers.append(center.addObserver(forName: name, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { checkPlacement() }
            })
        }
        guard escapeMonitor == nil else { return }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53, let target = event.window.map(ObjectIdentifier.init) else { return event }
            let closed = MainActor.assumeIsolated { () -> Bool in
                guard let window = MenuBarWindow.window, ObjectIdentifier(window) == target,
                      window.isVisible else { return false }
                close(reason: "Escape")
                return true
            }
            return closed ? nil : event
        }
    }

    /// Logs a drop-down placed where no screen is. On 59.9 (2026-11-27, the
    /// 26.6 VM) one process put it exactly one screen height above the
    /// display, so it never showed, and that process's menus took no clicks;
    /// every app launched in that session had logged SkyLight's "display 0
    /// had unexpectedly empty bounds" (docs/test-playbook.md). The status
    /// item's own window says whether the item's geometry was wrong too.
    private static func checkPlacement() {
        guard let window, window.isVisible else { return }
        let frame = window.frame
        guard !NSScreen.screens.contains(where: { $0.frame.intersects(frame) }) else {
            reportedFrame = nil
            return
        }
        guard frame != reportedFrame else { return }
        reportedFrame = frame
        let screens = NSScreen.screens.map { NSStringFromRect($0.frame) }.joined(separator: ", ")
        let item = statusButton?.window.map { NSStringFromRect($0.frame) } ?? "none"
        menuLog.error("drop-down placed off every screen: frame \(NSStringFromRect(frame), privacy: .public), screens \(screens.isEmpty ? "none" : screens, privacy: .public), item window \(item, privacy: .public)")
    }

    static func close(reason: String = "an item that goes elsewhere") {
        // Only an open window: a click on the item would otherwise open it.
        guard let window, window.isVisible else { return }
        guard let button = statusButton else {
            menuLog.error("no status item button found; ordering the window out")
            window.orderOut(nil)
            return
        }
        button.performClick(nil)
        menuLog.debug("closed by \(reason, privacy: .public): \(window.isVisible ? "still visible" : "gone", privacy: .public)")
    }

    /// The menu bar item's button. AppKit keeps each status item in a window
    /// of the app's own, and this app has one status item.
    private static var statusButton: NSStatusBarButton? {
        for candidate in NSApp.windows {
            if let button = find(in: candidate.contentView) { return button }
        }
        return nil
    }

    private static func find(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for subview in view.subviews {
            if let button = find(in: subview) { return button }
        }
        return nil
    }
}

/// Tells `MenuBarWindow` which window the drop-down is in.
private struct MenuBarWindowProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ view: ProbeView, context: Context) {}

    final class ProbeView: NSView {
        // Only there to look: clicks belong to the items above it.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { MenuBarWindow.window = window }
        }
    }
}
