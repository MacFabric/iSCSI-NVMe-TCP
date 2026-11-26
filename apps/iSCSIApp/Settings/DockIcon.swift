//
//  DockIcon.swift
//  Whether the app has a Dock icon, and which icon it draws there.
//
//  On by default: a storage manager needs a Dock icon, because "where did my
//  disk go" has to be answerable by looking for the app that mounted it, and an
//  app that lives only in the menu bar cannot be found by someone who does not
//  already know it is there. Settings can turn it off for people who do know.
//
//  Info.plist has LSUIElement, so the app starts without an icon and gains one
//  in `applyAtLaunch` when the switch is on. The other way round, with no key
//  and the icon taken away at launch, the Dock showed the icon for as long as
//  launching took and then dropped it, on every launch of someone who had
//  turned it off (seen on 59.5). This way the default gets an icon a moment
//  after launch, and nobody gets one that appears and goes.
//
//  Off means the `.accessory` activation policy, and an accessory app has no
//  menu bar even with its window in front: the menu bar stays with the app
//  that had it before (59.5 again). The icon and the menus come together or
//  not at all, so off is "only while a window is open": the main window,
//  Settings or Sparkle's, minimized ones included. Opening one brings the icon
//  and the menus, closing the last takes them away, and a login launch, which
//  opens nothing, shows neither.
//
//  With the icon off and the menu bar item hidden as well (in System Settings,
//  or by the notch on a full menu bar) the app has nothing on screen at all.
//  Opening it again from Finder or Spotlight is then the way back to its window:
//  that is a reopen event, which `AppDelegate` answers whatever the policy.
//

import AppKit
import os

private let dockLog = Logger(subsystem: "me.herko.iSCSIInitiator.app", category: "dock")

@MainActor
enum DockIcon {
    /// `defaults write me.herko.iSCSIInitiator ShowsDockIcon -bool false` is
    /// the same switch, taking effect at the next launch.
    nonisolated static let preferenceKey = "ShowsDockIcon"

    /// Shown unless someone turned it off.
    nonisolated static var isShown: Bool {
        UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    }

    /// The icon as designed, edge to edge, rather than shrunk into the
    /// rounded-square backdrop macOS 26 puts around it. The Dock tile plug-in
    /// reads the same key, so the shape holds after the app quits; it and the
    /// notification below are spelled out again in DockTilePlugin.swift.
    nonisolated static let flatTileKey = "FlatDockIcon"

    /// Posted to the plug-in, in the Dock's process, when the switch moves.
    /// The new value rides along as `flat`: the plug-in can hear this before
    /// cfprefsd has the write.
    static let tileStyleChanged = Notification.Name("me.herko.iSCSIInitiator.DockTileStyleChanged")

    /// Flat unless someone turned it off.
    nonisolated static var isFlat: Bool {
        UserDefaults.standard.object(forKey: flatTileKey) as? Bool ?? true
    }

    /// Window changes that can open the first window or close the last.
    private static var windowObservers: [any NSObjectProtocol] = []

    /// From `applicationWillFinishLaunching`, before any window exists and
    /// before the app is active, which is when becoming `.regular` hands it
    /// the menu bar without help (`claimMenuBar`).
    static func applyAtLaunch() {
        if isShown { NSApp.setActivationPolicy(.regular) }
        guard windowObservers.isEmpty else { return }
        let center = NotificationCenter.default
        // Opening a window orders it in, which changes its occlusion state,
        // and nearly always makes it main. Closing one posts willClose while
        // it is still on screen, so that one is looked at on the next turn.
        let now: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeMainNotification,
            NSApplication.didUnhideNotification,
        ]
        for name in now {
            windowObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { update() }
            })
        }
        windowObservers.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in update() }
        })
    }

    /// The Settings switch, while the app runs. Settings is a window, so
    /// turning the icon off takes it away when Settings closes, not at once.
    static func apply(shown: Bool) {
        update(shown: shown)
    }

    /// Make the policy match the switch and the windows.
    private static func update(shown: Bool = isShown) {
        // A hidden app's windows are not visible, but they are still open,
        // and the icon is how a hidden app comes back. Looked at again on
        // unhide.
        guard !NSApp.isHidden else { return }
        let windowOpen = hasWindowOpen
        let wanted: NSApplication.ActivationPolicy = shown || windowOpen ? .regular : .accessory
        guard NSApp.activationPolicy() != wanted else { return }
        NSApp.setActivationPolicy(wanted)
        dockLog.notice("activation policy \(wanted == .regular ? "regular" : "accessory", privacy: .public): Show in Dock \(shown ? "on" : "off", privacy: .public), window open \(windowOpen ? "yes" : "no", privacy: .public)")
        if wanted == .regular {
            // A new icon, so a new tile to draw on.
            drawTile()
            claimMenuBar()
        }
    }

    /// A window someone opened and has not closed: the main window, Settings,
    /// Sparkle's, minimized or not. Only windows that can become main count,
    /// which leaves out the menu bar item's own window, sheets, alerts,
    /// popovers and panels.
    private static var hasWindowOpen: Bool {
        NSApp.windows.contains { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }
    }

    /// An app that becomes `.regular` while it is already active, as it can
    /// be when a window opens from the menu bar item, is widely reported to
    /// get its Dock icon but not the menu bar, which stays with the app before
    /// it until this one is activated again. So: look, and if the menu bar is
    /// not ours, step aside and come back, with the window that was in front
    /// in front again. The `dock` log says which happened.
    private static func claimMenuBar() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard NSApp.activationPolicy() == .regular, NSApp.isActive else { return }
            if ownsMenuBar {
                dockLog.debug("menu bar ours as is")
                return
            }
            // A window that counts, never the menu bar item's: bringing that
            // back would reopen a drop-down its item just closed.
            let window = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 }.first { $0.canBecomeMain }
            NSApp.deactivate()
            try? await Task.sleep(for: .milliseconds(50))
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            try? await Task.sleep(for: .milliseconds(250))
            dockLog.notice("menu bar \(ownsMenuBar ? "claimed" : "still not ours", privacy: .public) after reactivating")
        }
    }

    private static var ownsMenuBar: Bool {
        NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
            == ProcessInfo.processInfo.processIdentifier
    }

    /// The Settings switch for the icon's shape: this tile now, the
    /// plug-in's for when the app is not running.
    static func apply(flat: Bool) {
        drawTile(flat: flat)
        DistributedNotificationCenter.default().postNotificationName(
            tileStyleChanged, object: nil, userInfo: ["flat": flat], deliverImmediately: true)
    }

    /// Draws icon.png straight into the Dock tile, escaping macOS 26's forced
    /// squircle backdrop, or hands the tile back to the Dock's own drawing
    /// when the icon should be in the squircle. The dock tile plug-in covers
    /// the tile while the app is not running; this is the same image for the
    /// running case. It lives in the plug-in's bundle so it ships only once.
    ///
    /// Again after the icon comes back: the tile is a new one.
    static func drawTile(flat: Bool = isFlat) {
        let tile = NSApp.dockTile
        guard flat,
              let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent(
                  "iSCSI Initiator Dock.docktileplugin/Contents/Resources/DockIcon.png"),
              let image = NSImage(contentsOf: url)
        else {
            tile.contentView = nil
            tile.display()
            return
        }
        let view = NSImageView(frame: NSRect(origin: .zero, size: tile.size))
        view.imageScaling = .scaleProportionallyUpOrDown
        view.autoresizingMask = [.width, .height]
        view.image = image
        tile.contentView = view
        tile.display()
    }
}
