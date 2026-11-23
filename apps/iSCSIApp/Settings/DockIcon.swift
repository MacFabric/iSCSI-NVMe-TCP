//
//  DockIcon.swift
//  Whether the app has a Dock icon, and which icon it draws there.
//
//  On by default, and Info.plist deliberately has no LSUIElement: a storage
//  manager needs a Dock icon, because "where did my disk go" has to be
//  answerable by looking for the app that mounted it, and an app that lives
//  only in the menu bar cannot be found by someone who does not already know it
//  is there. Settings can turn it off for people who do know. That is the
//  `.accessory` activation policy, set at run time, never the Info.plist key.
//
//  The cost of doing it at run time: LaunchServices reads Info.plist, so a
//  launch with the icon off can show the Dock tile for a moment before
//  `applyAtLaunch` takes it away. LSUIElement would move that flicker onto the
//  default instead, which is the wrong way round.
//
//  With the icon off and the menu bar item hidden as well (in System Settings,
//  or by the notch on a full menu bar) the app has nothing on screen at all.
//  Opening it again from Finder or Spotlight is then the way back to its window:
//  that is a reopen event, which `AppDelegate` answers whatever the policy.
//

import AppKit

@MainActor
enum DockIcon {
    /// `defaults write me.herko.iSCSIInitiator ShowsDockIcon -bool false` is
    /// the same switch, taking effect at the next launch.
    static let preferenceKey = "ShowsDockIcon"

    /// Shown unless someone turned it off.
    static var isShown: Bool {
        UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    }

    /// The icon as designed, edge to edge, rather than shrunk into the
    /// rounded-square backdrop macOS 26 puts around it. The Dock tile plug-in
    /// reads the same key, so the shape holds after the app quits; it and the
    /// notification below are spelled out again in DockTilePlugin.swift.
    static let flatTileKey = "FlatDockIcon"

    /// Posted to the plug-in, in the Dock's process, when the switch moves.
    /// The new value rides along as `flat`: the plug-in can hear this before
    /// cfprefsd has the write.
    static let tileStyleChanged = Notification.Name("me.herko.iSCSIInitiator.DockTileStyleChanged")

    /// Flat unless someone turned it off.
    static var isFlat: Bool {
        UserDefaults.standard.object(forKey: flatTileKey) as? Bool ?? true
    }

    /// From `applicationWillFinishLaunching`, before any window exists.
    static func applyAtLaunch() {
        if !isShown { NSApp.setActivationPolicy(.accessory) }
    }

    /// The Settings switch, while the app runs.
    static func apply(shown: Bool) {
        let policy: NSApplication.ActivationPolicy = shown ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        let window = NSApp.keyWindow
        NSApp.setActivationPolicy(policy)
        if shown { drawTile() }
        // A policy change can deactivate the app, which would drop the
        // Settings window behind whatever was under it in the middle of the
        // click. Bring both back once the change has gone through.
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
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
