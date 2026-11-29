// Dock tile plug-in: draws the raw, un-squircled app icon into the Dock tile.
//
// macOS 26 (Tahoe) forces regular app icons into a squircle with a backdrop,
// which double-processes an icon that already fills its square edge to edge.
// A dock tile plug-in draws the tile itself, so the flat design survives
// intact. The Dock loads this bundle (named by the app Info.plist's
// NSDockTilePlugIn key) whenever the app's tile is in the Dock but the app
// isn't running; the app's `DockIcon` draws the same view itself while it runs.
//
// Settings can put the icon back in the squircle (`FlatDockIcon` false). This
// bundle honours that too, or the icon would change shape every time the app
// quit. It runs in the Dock's plug-in host, not in the app, so it reads the
// app's preferences by domain, and it redraws when the app says the switch
// moved. macOS loads it only while the app's Dock Tile switch is on (System
// Settings, Login Items & Extensions, the app's Extensions); otherwise the
// Dock draws the icon itself, squircle and all, whatever the switch says.
import AppKit
import os

/// The other half of these is in apps/iSCSIApp/Settings/DockIcon.swift.
private enum AppPreference {
    static let domain = "me.herko.iSCSIInitiator"
    static let flatKey = "FlatDockIcon"
    static let changed = Notification.Name("me.herko.iSCSIInitiator.DockTileStyleChanged")
    static let flatInfoKey = "flat"
}

private let log = Logger(subsystem: "me.herko.iSCSIInitiator.docktile", category: "tile")

// The principal class is looked up by the un-prefixed name in Info.plist.
// The Dock calls into the plug-in on the main thread; @preconcurrency lets
// the MainActor-isolated class satisfy the nonisolated ObjC protocol, with
// the isolation enforced at runtime instead of in the signature.
@objc(DockTilePlugin)
@MainActor
final class DockTilePlugin: NSObject, @preconcurrency NSDockTilePlugIn {
    private var tile: NSDockTile?
    private var observer: (any NSObjectProtocol)?

    func setDockTile(_ dockTile: NSDockTile?) {
        tile = dockTile
        guard dockTile != nil else {
            // The tile left the Dock.
            if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
            observer = nil
            return
        }
        if observer == nil {
            observer = DistributedNotificationCenter.default().addObserver(
                forName: AppPreference.changed, object: nil, queue: .main
            ) { [weak self] note in
                // The app sends the new value along: its write to the
                // preference can reach cfprefsd after this notification does.
                let flat = note.userInfo?[AppPreference.flatInfoKey] as? Bool
                MainActor.assumeIsolated { self?.draw(flat: flat) }
            }
        }
        draw(flat: nil)
    }

    private func draw(flat announced: Bool?) {
        guard let tile else { return }
        let flat = announced ?? Self.storedFlat
        if flat, let image = Bundle(for: DockTilePlugin.self).image(forResource: "DockIcon") {
            let view = NSImageView(frame: NSRect(origin: .zero, size: tile.size))
            view.imageScaling = .scaleProportionallyUpOrDown
            view.autoresizingMask = [.width, .height]
            view.image = image
            tile.contentView = view
        } else {
            // No content view: the Dock draws the app's icon the usual way.
            tile.contentView = nil
        }
        tile.display()
        log.info("drew the \(flat ? "flat" : "standard", privacy: .public) tile")
    }

    /// On unless someone turned it off, as in the app.
    private static var storedFlat: Bool {
        let domain = AppPreference.domain as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue(AppPreference.flatKey as CFString, domain) as? Bool ?? true
    }
}
