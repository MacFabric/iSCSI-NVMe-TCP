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
import os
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
        .defaultLaunchBehavior(.suppressed)
        // Not restored from saved state either: a window left open at logout
        // must not come back on a login launch. Every other launch asks for it.
        .restorationBehavior(.disabled)
        // Shown by URL when the app is in the background (MainWindowURL).
        .handlesExternalEvents(matching: [MainWindowLink.host])
        .commands {
            CommandGroup(after: .toolbar) {
                Button(String(localized: "Refresh")) { Task { await model.refresh() } }
                    .keyboardShortcut("r")
            }

            CommandGroup(after: .appInfo) {
                AppMenuUpdatesItem(updates: model.updates)
            }
        }

        MenuBarExtra {
            MenuBarContent(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
        }
    }
}

struct MainWindow: View {
    @ObservedObject var model: AppModel
    @State private var section: Section? = .targets
    @State private var isUninstalling = false
    /// The uninstall sheet moved the app to the Trash. The app quits once
    /// the sheet has closed: AppKit refuses to terminate an app with a
    /// sheet open ("App termination blocked by modal sheet").
    @State private var movedToTrash = false
    /// Auto-selection happens once per window, never again. 
    @State private var hasChosenLanding = false

    enum Section: String, CaseIterable, Identifiable {
        case targets, discover, sessions, setup
        var id: String { rawValue }

        var title: String {
            switch self {
            case .targets:  return String(localized: "Targets")
            case .discover: return String(localized: "Discover")
            case .sessions: return String(localized: "Sessions")
            case .setup:    return String(localized: "Setup")
            }
        }

        var symbol: String {
            switch self {
            case .targets:  return "externaldrive"
            case .discover: return "magnifyingglass"
            case .sessions: return "bolt.horizontal"
            case .setup:    return "checklist"
            }
        }
    }

    /// The list is known to be empty: read, and nothing in it. Not before the
    /// first read, when an empty list means only "not asked yet", or the
    /// sidebar would reorder under the pointer once the answer came in.
    private var hasNoTargets: Bool { model.hasReadTargets && model.targets.isEmpty }

    /// Discover leads while there is nothing on Targets: it is how most
    /// people add their first target, and an empty list above it is not
    /// where to start. Targets takes the top back with its first entry.
    private var sections: [Section] {
        hasNoTargets ? [.discover, .targets, .sessions, .setup] : Section.allCases
    }

    /// Land on Setup when there is something to do there, else on the first
    /// item in the sidebar.
    ///
    /// Targets is the right home once everything works, but on a fresh install
    /// it is an empty list with a disabled Add button and nothing saying that
    /// the work is one screen away. `!isReady` covers first launch, since a new
    /// install always has an unregistered daemon.
    ///
    /// With setup green and no targets, that is Discover, which leads the
    /// sidebar then. Setup is not: an all-green Setup screen would be a dead
    /// end.
    private func chooseLandingSection() {
        guard !hasChosenLanding else { return }
        hasChosenLanding = true
        if !model.isReady { section = .setup }
        else if hasNoTargets { section = .discover }
    }

    private func isWorking(_ item: Section) -> Bool {
        switch item {
        case .targets:             return model.isLoadingTargets
        case .setup:               return model.setup.isWorking
        case .discover, .sessions: return false
        }
    }

    var body: some View {
        NavigationSplitView {
            List(sections, selection: $section) { item in
                NavigationLink(value: item) {
                    // Setup is the only screen that can be *wrong* rather
                    // than merely empty, so it says so from the sidebar
                    // instead of waiting to be visited.
                    SidebarRow(title: item.title, symbol: item.symbol,
                               isWorking: isWorking(item),
                               needsAttention: item == .setup && model.setup.needsAttention)
                }
            }
            // The ideal width is set by the longest title, Spanish "Configuración
            // inicial" (about 123 pt at the sidebar's 13 pt), with room for the
            // "!" badge beside it. At 180 that title was cut off even without
            // the badge.
            .navigationSplitViewColumnWidth(min: 160, ideal: 220, max: 280)
        } detail: {
            switch section {
            case .targets:  TargetsView(model: model)
            case .discover: DiscoveryView(model: model)
            case .sessions: SessionsView(model: model)
            case .setup, .none:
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
                .navigationTitle(String(localized: "Setup"))
            }
        }
        .onOpenURL { _ in
            Logger(subsystem: "me.herko.iSCSIInitiator.app", category: "autoattach")
                .notice("main window shown by URL")
        }
        .task {
            await model.refresh()
            chooseLandingSection()
        }
        // Everything shown here can change without the app being told: the user
        // can eject in Finder, deny the daemon in System Settings, or power off
        // the storage. Refreshing when the app comes forward is both cheaper and
        // more accurate than a timer that is wrong most times it fires.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
        .sheet(isPresented: $isUninstalling, onDismiss: {
            if movedToTrash { NSApp.terminate(nil) }
        }) {
            UninstallView(model: model) { movedToTrash = true }
        }
        .alert(item: $model.lastError) { error in
            Alert(title: Text(error.title),
                  message: Text([error.message, error.suggestion]
                    .compactMap { $0 }.joined(separator: "\n\n")),
                  dismissButton: .default(Text("OK")))
        }
    }
}
