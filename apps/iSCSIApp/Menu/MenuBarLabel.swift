//
//  MenuBarLabel.swift
//  The menu bar icon, and the one place the main window is opened from
//  outside a window.
//
//  The window is `.suppressed` at launch and `openWindow` only exists inside a
//  view. This label is the only view that is always alive — at login there is
//  no window at all — so a request to show the window (a manual launch, a Dock
//  click, an auto-attach run that ended with failures) is a flag on the model
//  that this view acts on.
//
//  Alive is not the same as evaluated. A hidden menu bar item's label is not
//  evaluated while the app is in the background, so the end of an
//  attach-at-login run also opens the window by URL (`MainWindowURL`).
//
//  Settings is opened here too, on its Setup tab, for the same reason
//  (`AppModel.wantsSetup`). And this is the one place Setup opens by itself:
//  with the main window, when setup is not ready (`SetupAutoOpen`).
//

import AppKit
import InitiatorShared
import iSCSIKit
import os
import SwiftUI

struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    /// The main window opened, and whether Setup opens with it is not
    /// decided yet: the first setup check had not finished.
    @State private var awaitsSetupVerdict = false
    /// Whether that opening took the focus, which Setup opening with it
    /// then takes too.
    @State private var openingTookFocus = false

    var body: some View {
        // The icon carries the state: a filled drive when something is
        // attached — mounted or not, since its volumes can all be unmounted
        // with the disk still there — a warning when setup has something to
        // address or a marked target did not attach at login. For most users
        // on most days this is the only part of the app they look at.
        Image(systemName: symbol)
            .onChange(of: model.wantsMainWindow, initial: true) { _, wants in
                guard wants else { return }
                model.wantsMainWindow = false
                let takesFocus = model.mainWindowTakesFocus
                model.mainWindowTakesFocus = false
                DockIcon.prepareForWindow()
                openWindow(id: "main")
                // A launch by hand has to insist. The app starts as a
                // UIElement (LSUIElement, see DockIcon), and LaunchServices
                // brings an app to the front at launch only if it starts as
                // an ordinary one: on 59.8 a launch from the Dock tile, and
                // one from `open` over SSH with the icon on or off, left the
                // window behind Finder's menus, where Calculator launched the
                // same way came to the front. The polite `activate()` waits
                // for the front app to yield, and nothing had.
                if takesFocus {
                    NSApp.activate(ignoringOtherApps: true)
                } else {
                    NSApp.activate()
                }
                // First run, a broken setup at an ordinary launch, and a
                // login launch that ended by opening the window all come
                // through here; a silent login launch never does.
                openingTookFocus = takesFocus
                awaitsSetupVerdict = true
                actOnSetupVerdict()
            }
            // Waiting for the first check without a timer: every step it
            // reports changes the model, which redraws this label.
            .onChange(of: setupVerdict) { _, _ in actOnSetupVerdict() }
            .onChange(of: model.wantsSetup, initial: true) { _, wants in
                guard wants else { return }
                model.wantsSetup = false
                let takesFocus = model.setupTakesFocus
                model.setupTakesFocus = false
                DockIcon.prepareForWindow()
                openSettings()
                // As for the main window: a click from the menu bar's
                // drop-down comes while another app is in front.
                if takesFocus {
                    NSApp.activate(ignoringOtherApps: true)
                } else {
                    NSApp.activate()
                }
            }
    }

    private var setupVerdict: SetupAutoOpen.Verdict {
        SetupAutoOpen.verdict(hasReported: !model.setup.reports.isEmpty,
                              isWorking: model.setup.isWorking,
                              isReady: model.isReady,
                              alreadyDecided: !awaitsSetupVerdict)
    }

    /// Once per opening of the main window: Setup opens if the finished
    /// check says it is not ready, and either way the question is settled
    /// for that opening. Closing Setup is the user's answer, and a later
    /// check must not open it again.
    private func actOnSetupVerdict() {
        switch setupVerdict {
        case .wait:
            return
        case .open:
            awaitsSetupVerdict = false
            model.showSetup(takingFocus: openingTookFocus)
        case .nothing:
            awaitsSetupVerdict = false
        }
    }

    private var symbol: String {
        // Not `!isReady`, which is also true while the launch check runs:
        // the warning is for something to address, not for "not known yet".
        if model.setup.needsAttention || !model.autoAttachFailures.isEmpty {
            return "externaldrive.badge.exclamationmark"
        }
        return model.attachments.attachments.contains(where: \.isAttached)
            ? "externaldrive.fill.badge.checkmark"
            : "externaldrive"
    }
}

/// The main window by URL, for a request made while the app is in the
/// background.
///
/// Measured on the 26.6 VM, 2026-10-22: with the menu bar item hidden in
/// System Settings, an attach-at-login run ended with a failure and set
/// `wantsMainWindow`, and no window opened. The label was evaluated only once a
/// Dock click made the app active. A MacBook with a notch and a full menu bar
/// hides the item without any setting, which gives the same result. A URL
/// reaches the `Window` scene as an Apple event through LaunchServices,
/// whatever the UI is doing.
///
/// The URL itself is `MainWindowLink`, in iSCSIKit, where a test holds it to
/// the scheme the Info.plist declares.
enum MainWindowURL {
    @MainActor
    static func open() {
        let url = MainWindowLink.url
        let log = Logger(subsystem: "me.herko.iSCSIInitiator.app", category: "autoattach")
        log.notice("asking for the main window by URL")
        // Pinned to this copy: given only the URL, LaunchServices chooses
        // among every registered copy of the app.
        NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error {
                log.error("main window URL failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
