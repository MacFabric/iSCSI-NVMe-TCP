//
//  SettingsView.swift
//  The Settings window: the app menu's Settings… (⌘,), and the same item in
//  the menu bar's drop-down. That second way in matters once the Dock icon is
//  off, because the app menu then comes and goes with the icon, and with no
//  window open neither is there.
//
//  One tab per area, in the toolbar, as in the system's own apps. The traffic
//  chart's two settings take effect through `TrafficMonitor`, which watches
//  them: nothing here has to call it.
//
//  The tab shown is a stored value rather than the view's own state, so that
//  the app can open Settings on Setup (`SettingsTab.openSetup`) by writing it
//  first: a window already open on General moves to Setup as the value
//  changes, and one about to open opens there.
//

import AppKit
import ServiceManagement
import SwiftUI

enum SettingsTab: String {
    case general, setup
    static let storageKey = "SettingsSelectedTab"

    /// Settings, on its Setup tab, through the `openSettings` of the view
    /// asking: the main window's, or the menu bar label's for
    /// `AppModel.showSetup`. Every way Setup is shown comes through here,
    /// so the Dock icon is always made ready before the window opens
    /// (`DockIcon.prepareForWindow`).
    ///
    /// `takingFocus`: a click does. Setup opening by itself with the main
    /// window does not insist: it can end a check that took seconds, or a
    /// login-time run, at a moment nobody chose.
    @MainActor
    static func openSetup(with openSettings: OpenSettingsAction, takingFocus: Bool) {
        UserDefaults.standard.set(SettingsTab.setup.rawValue, forKey: storageKey)
        DockIcon.prepareForWindow()
        openSettings()
        if takingFocus {
            NSApp.activate(ignoringOtherApps: true)
        } else {
            NSApp.activate()
        }
    }
}

extension SettingsTab {
    /// Settings on its General tab, where the traffic chart switch is.
    @MainActor
    static func openGeneral(with openSettings: OpenSettingsAction) {
        UserDefaults.standard.set(SettingsTab.general.rawValue, forKey: storageKey)
        DockIcon.prepareForWindow()
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct SettingsView: View {
    let model: AppModel
    @AppStorage(SettingsTab.storageKey) private var tab: SettingsTab = .general

    var body: some View {
        TabView(selection: $tab) {
            Tab(String(localized: "General"), systemImage: "gearshape", value: SettingsTab.general) {
                GeneralSettingsView()
                    .frame(width: 480)
            }
            Tab(String(localized: "Setup"), systemImage: "checklist", value: SettingsTab.setup) {
                SetupSettingsView(model: model)
            }
        }
    }
}

struct GeneralSettingsView: View {
    @AppStorage(DockIcon.preferenceKey) private var showsDockIcon = true
    @AppStorage(DockIcon.flatTileKey) private var flatDockIcon = true
    @AppStorage(TrafficChartSettings.showsKey) private var showsTrafficChart = true
    @AppStorage(TrafficChartSettings.intervalKey) private var trafficInterval = TrafficChartSettings.defaultInterval

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $showsDockIcon) {
                    Text(String(localized: "Show in Dock"))
                    Text(String(localized: "When this is off, the app has a Dock icon and menus only while one of its windows is open. Otherwise it is in the menu bar only, and opening it again from Finder or Spotlight shows its window."))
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
            Section(String(localized: "Traffic")) {
                Toggle(isOn: $showsTrafficChart) {
                    Text(String(localized: "Traffic chart"))
                    Text(String(localized: "Everything the initiator sends and receives over the network, in the Traffic window. While this is on, the app asks for the numbers at the interval below, with the window closed too, so the chart has the last few minutes when you open it."))
                }
                Picker(String(localized: "Update every"), selection: $trafficInterval) {
                    ForEach(TrafficChartSettings.intervals, id: \.self) { seconds in
                        Text(Duration.seconds(seconds).formatted(
                            .units(allowed: [.seconds, .minutes], width: .wide)))
                            .tag(seconds)
                    }
                }
                .disabled(!showsTrafficChart)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: showsDockIcon) { _, shown in DockIcon.apply(shown: shown) }
        .onChange(of: flatDockIcon) { _, flat in DockIcon.apply(flat: flat) }
    }
}
