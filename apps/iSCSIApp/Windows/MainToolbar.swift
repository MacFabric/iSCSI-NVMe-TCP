//
//  MainToolbar.swift
//  Attach, Mount, Unmount and Detach, each enabled only when it applies to
//  the sidebar's selection (`ToolbarActions`), and Traffic at the trailing
//  end.
//

import AppKit
import InitiatorShared
import SwiftUI

struct MainToolbar: ToolbarContent {
    /// Not observed here: the window that builds this toolbar observes the
    /// model, and builds it again on every change.
    let model: AppModel
    let selection: SidebarID?

    init(model: AppModel, selection: SidebarID?) {
        self.model = model
        self.selection = selection
    }

    var body: some ToolbarContent {
        let commands = SidebarCommands(model: model, tree: model.tree)
        let actions = commands.available(for: selection)

        ToolbarItem(placement: .navigation) {
            button(String(localized: "Attach"), symbol: "externaldrive.badge.plus",
                   help: String(localized: "Connect to the selected target and mount its volumes"),
                   enabled: actions.attach) { commands.attach($0) }
        }
        ToolbarItem(placement: .navigation) {
            button(String(localized: "Mount"), symbol: "externaldrive.badge.checkmark",
                   help: String(localized: "Mount the selected volume, or every unmounted volume of the selected target"),
                   enabled: actions.mount) { commands.mount($0) }
        }
        ToolbarItem(placement: .navigation) {
            button(String(localized: "Unmount"), symbol: "externaldrive.badge.minus",
                   help: String(localized: "Unmount the selected volume, or every volume of the selected target. The disk stays attached."),
                   enabled: actions.unmount) { commands.unmount($0) }
        }
        ToolbarItem(placement: .navigation) {
            button(String(localized: "Detach"), symbol: "eject",
                   help: String(localized: "Eject the selected target's volumes and disconnect from it"),
                   enabled: actions.detach) { commands.detach($0) }
        }
        // At the trailing end, away from the four that act on the selection.
        ToolbarItem(placement: .automatic) {
            TrafficButton()
        }
    }

    private func button(_ title: String, symbol: String, help: String, enabled: Bool,
                        action: @escaping (SidebarID) -> Void) -> some View {
        Button {
            if let selection { action(selection) }
        } label: {
            Label(title, systemImage: symbol)
                .labelStyle(.titleAndIcon)
        }
        .disabled(!enabled)
        .help(help)
    }
}

/// Opens the traffic window.
private struct TrafficButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            // Task 11 adds the scene, `Window(id: "traffic")`, and calls
            // `DockIcon.prepareForWindow()` first, as the main window's
            // openers do. Until then this opens nothing.
            openWindow(id: "traffic")
        } label: {
            Label(String(localized: "Traffic"), systemImage: "chart.xyaxis.line")
                .labelStyle(.titleAndIcon)
        }
        .help(String(localized: "Show the traffic chart"))
    }
}

/// What Attach, Mount, Unmount, Detach and Reveal in Finder do to a sidebar
/// item, for the toolbar and the sidebar's context menus alike. Which of
/// them apply is `ToolbarActions`'; this only carries them out.
@MainActor
struct SidebarCommands {
    let model: AppModel
    let tree: SidebarTree

    /// `ToolbarActions`, and Detach on an orphan only while it is not
    /// already being detached: the rule there keys on targets alone.
    func available(for id: SidebarID?) -> ToolbarActions {
        var actions = ToolbarActions.available(for: id, in: tree, isReady: model.isReady,
                                               busyTargetIDs: model.busy)
        if case .orphan(let tag)? = id, model.busy.contains(tag) { actions.detach = false }
        return actions
    }

    /// A saved target attaches as it is; an offered one is saved with its
    /// server's settings first (`AppModel.attachOffered`).
    func attach(_ id: SidebarID, asRawDevice: Bool = false) {
        guard let node = tree.target(id) else { return }
        if let record = node.record {
            Task { await model.attach(record) }
        } else if let offered = node.offered, case .offered(let serverID, _) = id,
                  let server = tree.server(.server(serverID)) {
            Task { await model.attachOffered(offered, from: server.record, asRawDevice: asRawDevice) }
        }
    }

    /// On a target, every volume of its disk that is not mounted; on a
    /// volume, it alone.
    func mount(_ id: SidebarID) {
        switch id {
        case .target(let targetID):
            Task { await model.mountAll(ofTargetID: targetID) }
        case .volume:
            guard let found = volume(id) else { return }
            Task { await model.mount(found.volume, ofTargetID: found.targetID) }
        case .server, .offered, .orphan:
            break
        }
    }

    /// On a target, every mounted volume of its disk, which stays attached;
    /// on a volume, it alone.
    func unmount(_ id: SidebarID) {
        switch id {
        case .target(let targetID):
            Task { await model.unmountAll(ofTargetID: targetID) }
        case .volume:
            guard let found = volume(id) else { return }
            Task { await model.unmount(found.volume, ofTargetID: found.targetID) }
        case .server, .offered, .orphan:
            break
        }
    }

    /// On a volume, its target: a disk is detached whole. A mounted one is
    /// asked about first (`AppModel.pendingDetach`).
    func detach(_ id: SidebarID) {
        switch id {
        case .target:
            guard let record = tree.target(id)?.record else { return }
            Task { await model.detach(record) }
        case .volume:
            guard let record = tree.owner(ofVolume: id)?.record else { return }
            Task { await model.detach(record) }
        case .orphan(let tag):
            guard let orphan = model.orphans.first(where: { $0.tag == tag }) else { return }
            Task { await model.detachOrphan(orphan) }
        case .server, .offered:
            break
        }
    }

    /// Where Reveal in Finder goes: a volume's mount point, or a target's
    /// first mounted volume's. nil when nothing is mounted.
    func revealablePath(_ id: SidebarID) -> String? {
        switch id {
        case .target:
            return tree.target(id)?.volumes.lazy.compactMap(\.mountPoint).first
        case .volume:
            return volume(id)?.volume.mountPoint
        case .server, .offered, .orphan:
            return nil
        }
    }

    func reveal(_ id: SidebarID) {
        guard let path = revealablePath(id) else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    /// A volume row's volume, and the id of the saved target it is on.
    private func volume(_ id: SidebarID) -> (volume: VolumeInfo, targetID: String)? {
        guard case .volume(_, let device) = id, let owner = tree.owner(ofVolume: id),
              let targetID = owner.record?.id,
              let volume = owner.volumes.first(where: { $0.device == device })
        else { return nil }
        return (volume, targetID)
    }
}
