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
//  Where the app opens a window itself, `prepareForWindow` makes it `.regular`
//  first, so the activation that follows is an ordinary one and the window
//  comes up with the focus. 59.7 instead checked `menuBarOwningApplication`
//  after each promotion, and stepped aside and back when it said the menu bar
//  was another app's. It said so every time, with the app's own menus on
//  screen, and the stepping aside left the new window without the focus.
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

    /// Windows between willMiniaturize and didMiniaturize. Minimizing orders
    /// the window out first, and the occlusion change that reports it comes
    /// while the window is neither visible nor yet `isMiniaturized`. On 59.8
    /// that turned the icon off mid-minimize, and the window, with no Dock
    /// to go to, went nowhere: no icon, no window, nothing in the Dock.
    private static var miniaturizing = Set<ObjectIdentifier>()

    /// From `applicationWillFinishLaunching`, before any window exists and
    /// before the app is active: `.regular` first, activation after, the
    /// order `prepareForWindow` keeps too.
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
            NSWindow.didDeminiaturizeNotification,
            NSApplication.didUnhideNotification,
        ]
        for name in now {
            windowObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { update() }
            })
        }
        windowObservers.append(center.addObserver(
            forName: NSWindow.willMiniaturizeNotification, object: nil, queue: .main
        ) { note in
            guard let id = windowID(note) else { return }
            MainActor.assumeIsolated { _ = miniaturizing.insert(id) }
        })
        windowObservers.append(center.addObserver(
            forName: NSWindow.didMiniaturizeNotification, object: nil, queue: .main
        ) { note in
            guard let id = windowID(note) else { return }
            MainActor.assumeIsolated {
                miniaturizing.remove(id)
                if let window = NSApp.windows.first(where: { ObjectIdentifier($0) == id }) {
                    dockLog.debug("minimized: \(String(describing: type(of: window)), privacy: .public), isMiniaturized \(window.isMiniaturized ? "yes" : "no", privacy: .public), canBecomeMain \(window.canBecomeMain ? "yes" : "no", privacy: .public)")
                }
                update()
            }
        })
        windowObservers.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: nil, queue: .main
        ) { note in
            let id = windowID(note)
            Task { @MainActor in
                if let id { miniaturizing.remove(id) }
                update()
            }
        })
    }

    private nonisolated static func windowID(_ note: Notification) -> ObjectIdentifier? {
        (note.object as? NSWindow).map(ObjectIdentifier.init)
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
        // A new icon, so a new tile to draw on.
        if wanted == .regular { drawTile() }
    }

    /// The app is about to open a window and activate for it. Becoming
    /// `.regular` before that activation, not after it from the window
    /// observer, is what gives the window the focus. If no window comes after
    /// all, the check a moment later sets the policy back.
    static func prepareForWindow() {
        guard NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
        dockLog.notice("activation policy regular: a window is opening")
        drawTile()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            update()
        }
    }

    /// A window someone opened and has not closed: the main window, Settings,
    /// Sparkle's, minimized or not. On screen, only windows that can become
    /// main count, which leaves out the menu bar item's own window, sheets,
    /// alerts, popovers and panels. Off screen that test is not one to lean
    /// on, so a minimized window, or one on its way there, counts if it has a
    /// title bar and is not a panel.
    private static var hasWindowOpen: Bool {
        NSApp.windows.contains { window in
            if window.isVisible { return window.canBecomeMain }
            let minimized = window.isMiniaturized || miniaturizing.contains(ObjectIdentifier(window))
            return minimized && window.styleMask.contains(.titled) && !(window is NSPanel)
        }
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
