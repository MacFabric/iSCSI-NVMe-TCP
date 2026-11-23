//
//  SettingsView.swift
//  The Settings window: the app menu's Settings… (⌘,), and the same item in
//  the menu bar's drop-down. That second way in matters once the Dock icon is
//  off, because the app menu is then only there while a window is in front.
//
//  One tab per area, in the toolbar, as in the system's own apps.
//

import ServiceManagement
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab(String(localized: "General"), systemImage: "gearshape") {
                GeneralSettingsView()
            }
        }
        .frame(width: 480)
    }
}

struct GeneralSettingsView: View {
    @AppStorage(DockIcon.preferenceKey) private var showsDockIcon = true
    @AppStorage(DockIcon.flatTileKey) private var flatDockIcon = true

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $showsDockIcon) {
                    Text(String(localized: "Show in Dock"))
                    Text(String(localized: "When this is off, the app is in the menu bar only. Opening it again from Finder or Spotlight shows its window."))
                }
                // Not tied to the switch above: a tile kept in the Dock still
                // shows while the app is not running, whatever that says.
                Toggle(isOn: $flatDockIcon) {
                    Text(String(localized: "Edge-to-edge Dock icon"))
                    Text(String(localized: "Shows the icon as designed, without the rounded-square backdrop macOS adds. While the app is not running, this also needs its Dock extension allowed in Login Items & Extensions."))
                }
                LabeledContent {
                    Button(String(localized: "Open Login Items…")) {
                        SMAppService.openSystemSettingsLoginItems()
                    }
                } label: {
                    EmptyView()
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: showsDockIcon) { _, shown in DockIcon.apply(shown: shown) }
        .onChange(of: flatDockIcon) { _, flat in DockIcon.apply(flat: flat) }
    }
}
