//
//  MainWindow.swift
//  The main window, after Disk Utility: servers, their targets and the
//  targets' volumes in an outline on the left (`SidebarView`), the selection
//  on the right, and Attach, Mount, Unmount and Detach in the toolbar
//  (`MainToolbar`).
//
//  The sidebar draws `AppModel.tree` and the toolbar `ToolbarActions`, both
//  pure functions in InitiatorShared; nothing here decides what applies.
//

import AppKit
import InitiatorShared
import iSCSIKit
import os
import SwiftUI

struct MainWindow: View {
    @ObservedObject var model: AppModel
    @State private var selection: SidebarID?
    @State private var sheet: Sheet?
    /// Whether this appearance of the window has had its answer to "does
    /// Setup open with it" (`SetupAutoOpen`).
    @State private var setupAutoOpen = SetupAutoOpen.Tracker()
    /// Whether the sidebar is shown, for the app's own Hide Sidebar button
    /// (`SidebarToggle`).
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @Environment(\.openSettings) private var openSettings

    init(model: AppModel) {
        self.model = model
    }

    var body: some View {
        let tree = model.tree
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(model: model, selection: $selection, sheet: $sheet)
                .navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 360)
                // The app's own, whose title it chooses (`SidebarToggle`).
                // Not while the sidebar is hidden: AppKit moves a hidden
                // column's items into the overflow menu rather than drop
                // them, which put a second Show Sidebar there (build 60.10).
                .toolbar(removing: .sidebarToggle)
                .toolbar {
                    if columnVisibility != .detailOnly {
                        ToolbarItem { SidebarToggle(visibility: $columnVisibility) }
                    }
                }
        } detail: {
            detail(tree)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) { banner }
                // Detach on a target whose volume is mounted: offer to eject
                // rather than refuse or rip. A mounted volume can have live
                // writers — a running VM, most likely. If one still has files
                // open, the eject is refused and forcing it is a second
                // question (`ForceEjectPrompt`).
                .alert(item: $model.pendingDetach) { target in
                    Alert(
                        title: Text(String(localized: "Eject “\(target.displayName)”?")),
                        message: Text(String(localized: "Its volume is still mounted. Detaching will eject the volume first; anything still using files on it — a running virtual machine, an open document — should be shut down before continuing.")),
                        primaryButton: .default(Text(String(localized: "Eject and Detach"))) {
                            Task { await model.detach(target, ejectingMounted: true) }
                        },
                        secondaryButton: .cancel())
                }
        }
        .toolbar { MainToolbar(model: model, selection: selection, sidebar: $columnVisibility) }
        .focusedSceneValue(\.mainWindowSheet, $sheet)
        // A row that went away takes its selection with it, so the detail
        // pane and the toolbar never act on something the sidebar no longer
        // shows; an offered target that was saved stays selected as itself.
        .onChange(of: tree) { old, new in
            let kept = new.selection(keeping: selection, from: old)
            if kept != selection { selection = kept }
        }
        .onOpenURL { _ in
            Logger(subsystem: "me.herko.iSCSIInitiator.app", category: "autoattach")
                .notice("main window shown by URL")
        }
        // Setup opens by itself here, where every way of showing the window
        // passes: a launch by hand or a Dock click (through `MenuBarLabel`),
        // the menu bar's item, and the URL an attach-at-login run ends with,
        // which can show the window without the label running at all. Once
        // per appearance: closed and shown again, the window asks again.
        .onAppear {
            setupAutoOpen.appeared()
            considerOpeningSetup()
        }
        .onDisappear { setupAutoOpen.disappeared() }
        // Waiting for the first check without a timer: each step it reports
        // changes the model, which this view observes.
        .onChange(of: setupAutoOpenVerdict) { _, _ in considerOpeningSetup() }
        .task {
            await model.refresh()
            // When the window opens, and not when the app merely comes to
            // the front: asking a server is network traffic nobody asked
            // for otherwise.
            await model.discoverAll()
        }
        // Everything shown here can change without the app being told: the user
        // can eject in Finder, deny the daemon in System Settings, or power off
        // the storage. Refreshing when the app comes forward is both cheaper and
        // more accurate than a timer that is wrong most times it fires.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refresh() }
        }
        .sheet(item: $sheet) { sheet in
            content(for: sheet)
        }
        .alert(item: $model.lastError) { error in
            Alert(title: Text(error.title),
                  message: Text([error.message, error.suggestion]
                    .compactMap { $0 }.joined(separator: "\n\n")),
                  dismissButton: .default(Text("OK")))
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private func detail(_ tree: SidebarTree) -> some View {
        if let selection, let server = tree.server(selection) {
            ServerDetailView(model: model, server: server, sheet: $sheet)
                .id(selection)
        } else if let selection, let target = tree.target(selection),
                  let server = Self.server(of: selection, in: tree) {
            TargetDetailView(model: model, node: target, server: server, sheet: $sheet)
                .id(selection)
        } else if let selection, case .volume(_, let device) = selection,
                  let owner = tree.owner(ofVolume: selection),
                  let volume = owner.volumes.first(where: { $0.device == device }) {
            VolumeDetailView(volume: volume, owner: owner)
                .id(selection)
        } else if case .orphan(let tag)? = selection,
                  let orphan = tree.orphans.first(where: { $0.tag == tag }) {
            OrphanDetailView(model: model, orphan: orphan)
                .id(selection)
        } else if tree.sections.isEmpty && tree.orphans.isEmpty {
            emptyWindow
        } else {
            ContentUnavailableView(
                String(localized: "No Selection"), systemImage: "sidebar.left",
                description: Text(String(localized: "Select a server, a target or a volume in the sidebar.")))
        }
    }

    /// The server row a target row sits under.
    private static func server(of target: SidebarID, in tree: SidebarTree) -> SidebarTree.ServerNode? {
        tree.sections.lazy.flatMap(\.servers).first { $0.targets.contains { $0.id == target } }
    }

    /// Nothing in the sidebar at all. Before the first read that means only
    /// "not asked yet", so it shows progress rather than a claim nobody has
    /// checked.
    @ViewBuilder
    private var emptyWindow: some View {
        if model.isAwaitingFirstRead {
            ProgressView(String(localized: "Loading targets…"))
        } else if !model.isReady {
            // With setup unfinished, an Add button that is disabled would
            // say nothing about why.
            ContentUnavailableView {
                Label(String(localized: "No Targets"), systemImage: "externaldrive.badge.plus")
            } description: {
                Text(String(localized: "Finish setup first — the background service and filesystem extension have to be running before a target can be attached."))
            }
        } else {
            ContentUnavailableView {
                Label(String(localized: "No Servers"), systemImage: "server.rack")
            } description: {
                Text(String(localized: "Add the storage device that offers your iSCSI targets or NVMe/TCP subsystems. What it offers appears under it in the sidebar."))
            } actions: {
                Menu(String(localized: "Add Server")) {
                    AddMenuItems(model: model) { sheet = $0 }
                }
                .fixedSize()
            }
        }
    }

    /// Across the top of the detail area, for what stops the window doing
    /// its work. Not while the first check is still running: an unfinished
    /// check is not an unfinished setup. The older-service banner waits for
    /// the servers to have been read, since until then `serversAreEditable`
    /// is false for every daemon.
    @ViewBuilder
    private var banner: some View {
        if !model.isReady && !model.isAwaitingFirstRead {
            WindowBanner(title: String(localized: "Setup needs attention"),
                         message: String(localized: "Nothing can be attached until it is finished."),
                         openSetup: openSetup)
        } else if model.isReady && model.hasReadTargets && !model.serversAreEditable {
            WindowBanner(title: String(localized: "The background service is from an older version"),
                         message: String(localized: "Servers can't be added or asked what they offer until it is reinstalled. Your saved targets still attach."),
                         openSetup: openSetup)
        }
    }

    /// The banners' Open Setup. Through this window's own `openSettings`,
    /// not `AppModel.showSetup`: that one is for the menu bar, with no
    /// window to open Settings from.
    private func openSetup() {
        SettingsTab.openSetup(with: openSettings, takingFocus: true)
    }

    // MARK: - Setup opening by itself

    private var setupAutoOpenVerdict: SetupAutoOpen.Verdict {
        setupAutoOpen.verdict(hasReported: !model.setup.reports.isEmpty,
                              isWorking: model.setup.isWorking, isReady: model.isReady)
    }

    /// Opens Setup if this appearance has not had its answer yet and the
    /// finished check says setup is not ready. Not insisting on the focus:
    /// the check can end seconds after the window opened, or the window
    /// can be the end of a login-time run, and either is a moment nobody
    /// chose.
    private func considerOpeningSetup() {
        if setupAutoOpen.shouldOpenSetup(hasReported: !model.setup.reports.isEmpty,
                                         isWorking: model.setup.isWorking,
                                         isReady: model.isReady) {
            SettingsTab.openSetup(with: openSettings, takingFocus: false)
        }
    }

    // MARK: - Sheets

    @ViewBuilder
    private func content(for sheet: Sheet) -> some View {
        switch sheet {
        case .addServer(let nvme):
            ServerEditor(model: model, server: nil, nvme: nvme, onAdded: show)
        case .editServer(let server):
            ServerEditor(model: model, server: server, nvme: server.isNVMe)
        case .addTarget:
            TargetEditor(model: model, target: nil)
        case .editTarget(let target):
            TargetEditor(model: model, target: target)
        case .adoptAndEdit(let offered, let server):
            AdoptingTargetEditor(model: model, offered: offered, server: server)
        }
    }

    /// A server just added, expanded and selected, so what it offers is in
    /// view under it.
    private func show(_ server: ServerRecord) {
        SidebarView.expand(serverID: server.id)
        selection = .server(server.id)
    }
}

extension MainWindow {
    /// What the window shows as a sheet. Set by the sidebar, the detail
    /// panes and the File menu (`mainWindowSheet`).
    enum Sheet: Identifiable {
        case addServer(nvme: Bool), editServer(ServerRecord)
        case addTarget, editTarget(TargetRecord)
        /// Edit… on a target a server offers: the editor pre-filled, and
        /// saving there is what saves it.
        case adoptAndEdit(DiscoveredTargetInfo, ServerRecord)

        var id: String {
            switch self {
            case .addServer(let nvme): return "add-server-\(nvme ? "nvme" : "iscsi")"
            case .editServer(let server): return "edit-server-\(server.id)"
            case .addTarget: return "add-target"
            case .editTarget(let target): return "edit-target-\(target.id)"
            case .adoptAndEdit(let offered, let server): return "adopt-\(server.id)-\(offered.targetIQN)"
            }
        }
    }
}

extension FocusedValues {
    /// The main window's sheet while that window is in front, for the File
    /// menu's Add items.
    @Entry var mainWindowSheet: Binding<MainWindow.Sheet?>?
}

/// The File menu's Add items. They act on the main window while it is in
/// front, and are disabled otherwise, or while it already shows a sheet.
struct MainWindowFileCommands: View {
    @ObservedObject var model: AppModel
    @FocusedValue(\.mainWindowSheet) private var sheet

    var body: some View {
        AddMenuItems(model: model, present: present, withShortcut: true)
    }

    private var present: ((MainWindow.Sheet) -> Void)? {
        guard let sheet, sheet.wrappedValue == nil else { return nil }
        return { sheet.wrappedValue = $0 }
    }
}

/// What stops the window doing its work, with the way out. Styled like the
/// menu bar's setup banner: something to do, not an error.
private struct WindowBanner: View {
    let title: String
    let message: String
    let openSetup: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium)
                Text(message).foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(String(localized: "Open Setup"), action: openSetup)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
    }
}

/// The target editor for Edit… on an offered target, around one unsaved
/// record for the life of the sheet. Made in `content(for:)` instead, the
/// record — and the new id in it — would be made again on every redraw of
/// the window, and the editor rebuilt around it.
private struct AdoptingTargetEditor: View {
    let model: AppModel
    let server: ServerRecord
    @State private var record: TargetRecord

    init(model: AppModel, offered: DiscoveredTargetInfo, server: ServerRecord) {
        self.model = model
        self.server = server
        // Kept from the first of these only, as any @State's first value is.
        _record = State(initialValue: AppModel.record(adopting: offered, from: server,
                                                      asRawDevice: false))
    }

    var body: some View {
        TargetEditor(model: model, adopting: record, from: server)
    }
}
