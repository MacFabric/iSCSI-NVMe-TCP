//
//  iSCSIApp.swift
//  Scene graph for iSCSI Initiator.
//
//  MenuBarExtra plus a real window. The Dock icon is on unless Settings turns
//  it off, and then it is there only while a window is open. Info.plist has
//  LSUIElement so that an icon that is off never shows: `DockIcon` says why.
//
//  The window does not open by itself at launch: a login launch attaches
//  marked targets with nothing on screen. `AppDelegate` decides, and
//  `MenuBarLabel` opens it.
//

import AppKit
import InitiatorShared
import iSCSIKit
import SwiftUI

@main
struct ISCSIInitiatorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private var model: AppModel { appDelegate.model }

    init() {
        // Deferred so NSApp exists.
        DispatchQueue.main.async { DockIcon.drawTile() }
    }

    var body: some Scene {
        Window(String(localized: "iSCSI/NVMe/TCP Initiator"), id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 760, minHeight: 480)
        }
        // Each toolbar title under its glyph, as in Disk Utility, and not
        // the user's to change: the buttons are sized for it.
        .windowToolbarLabelStyle(fixed: .titleAndIcon)
        .defaultLaunchBehavior(.suppressed)
        // Not restored from saved state either: a window left open at logout
        // must not come back on a login launch. Every other launch asks for it.
        .restorationBehavior(.disabled)
        // Shown by URL when the app is in the background (MainWindowURL).
        .handlesExternalEvents(matching: [MainWindowLink.host])
        .commands {
            // View > Hide Sidebar and Show Sidebar (⌃⌘S), the system's own,
            // which act on the split view directly. The toolbar's button is
            // the app's (`SidebarToggle`) and goes by the split view's
            // binding, so this is also a way back that does not.
            SwiftUI.SidebarCommands()
            // Add iSCSI Server… (⌘N), Add NVMe/TCP Server… and Add Target
            // Manually…, as in the sidebar's + menu.
            CommandGroup(replacing: .newItem) {
                MainWindowFileCommands(model: model)
            }
            // Refresh reads everything again and, unlike coming to the
            // front, asks every server what it offers.
            CommandGroup(after: .toolbar) {
                Button(String(localized: "Refresh")) {
                    Task {
                        await model.refresh()
                        await model.discoverAll()
                    }
                }
                .keyboardShortcut("r")
            }

            CommandGroup(after: .appInfo) {
                AppMenuUpdatesItem(updates: model.updates)
            }
        }

        Window(String(localized: "Traffic"), id: TrafficWindow.id) {
            TrafficWindowContent(monitor: model.traffic)
        }
        // Above other apps' windows, beside whatever is being copied. Not at
        // launch and not restored, like the main window.
        .windowLevel(.floating)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // Resizable down to the content's minimum, with the chart scaling.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 620, height: 190)
        .commands {
            CommandGroup(after: .windowArrangement) {
                TrafficWindowCommand()
            }
        }

        MenuBarExtra {
            MenuBarContent(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
        }
    }
}
