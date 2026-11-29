//
//  TrafficWindow.swift
//  The traffic chart in a small window of its own, floating above the others
//  so it can sit beside whatever is being copied. It does not open at launch
//  and is not restored, for the same reason the main window is not: a login
//  launch shows nothing (see iSCSIApp.swift).
//
//  Opened from the main window's toolbar, the Window menu (⌘⇧T) and the menu
//  bar drop-down, each through `TrafficWindow.open`.
//

import AppKit
import SwiftUI

enum TrafficWindow {
    static let id = "traffic"

    /// Makes the Dock icon ready first, as the main window's openers do, and
    /// does not activate the app: the window floats, and opening it must not
    /// pull the keyboard away from whatever the person is working in.
    @MainActor
    static func open(with openWindow: OpenWindowAction) {
        DockIcon.prepareForWindow()
        openWindow(id: id)
    }
}

/// The window's content: the panel, or, with the Settings switch off, a line
/// saying so and the way to the switch.
struct TrafficWindowContent: View {
    @ObservedObject var monitor: TrafficMonitor
    @AppStorage(TrafficChartSettings.showsKey) private var showsTrafficChart = true
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Group {
            if showsTrafficChart {
                TrafficPanel(monitor: monitor)
            } else {
                VStack(spacing: 10) {
                    Text(String(localized: "The traffic chart is turned off."))
                        .foregroundStyle(.secondary)
                    Button(String(localized: "Open Settings…")) {
                        SettingsTab.openGeneral(with: openSettings)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // No smaller than the figures beside a chart still worth reading;
        // any larger, and the chart has the rest.
        .frame(minWidth: 520, idealWidth: 620, maxWidth: .infinity,
               minHeight: 150, idealHeight: 190, maxHeight: .infinity)
    }
}

/// Window ▸ Traffic.
struct TrafficWindowCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(String(localized: "Traffic")) {
            TrafficWindow.open(with: openWindow)
        }
        .keyboardShortcut("t", modifiers: [.command, .shift])
    }
}
