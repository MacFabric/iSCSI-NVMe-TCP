//
//  SetupSettingsView.swift
//  Settings' Setup tab: what was the main window's Setup screen, whole —
//  the steps, Remove iSCSI/NVMe/TCP Initiator… with its sheet, and
//  Diagnostics.
//
//  It opens by itself when the main window appears and setup is not ready
//  (`MainWindow`, `SetupAutoOpen`), from the window's banner, and from the
//  menu bar's "Finish setting up" (`AppModel.showSetup`), every way through
//  `SettingsTab.openSetup`.
//

import AppKit
import SwiftUI

struct SetupSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var isUninstalling = false
    /// The uninstall sheet moved the app to the Trash. The app quits once
    /// the sheet has closed: AppKit refuses to terminate an app with a
    /// sheet open ("App termination blocked by modal sheet").
    @State private var movedToTrash = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SetupView(setup: model.setup)

                HStack {
                    Spacer()
                    Button(String(localized: "Remove iSCSI/NVMe/TCP Initiator…")) { isUninstalling = true }
                }

                DisclosureGroup(String(localized: "Diagnostics")) {
                    VStack(alignment: .leading, spacing: 12) {
                        FSKitProbeView()
                        DaemonPanelView()
                    }
                    .padding(.top, 6)
                }
            }
            .padding()
        }
        // Larger than General, which keeps its own size: the steps' captions
        // wrap, and Diagnostics, opened, is longer than any screen. The
        // Settings window takes each tab's size.
        .frame(width: 580, height: 600)
        .sheet(isPresented: $isUninstalling, onDismiss: {
            if movedToTrash { NSApp.terminate(nil) }
        }) {
            UninstallView(model: model) { movedToTrash = true }
        }
    }
}
