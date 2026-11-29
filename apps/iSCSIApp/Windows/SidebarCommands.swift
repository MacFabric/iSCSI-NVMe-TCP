//
//  SidebarCommands.swift
//  What the main window's actions do to a sidebar item. The toolbar, the
//  sidebar's context menus and eject buttons, and the orphan pane all go
//  through here, so each offers an action exactly when the others do.
//

import AppKit
import InitiatorShared
import SwiftUI

/// What Attach, Mount, Unmount, Detach and Reveal in Finder do to a sidebar
/// item, for every control that offers them. Which of them apply is
/// `ToolbarActions`'; this only carries them out.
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
    /// volume, it alone. A target with no disk is attached, which mounts its
    /// volumes (`ToolbarActions` offers that only where it does).
    func mount(_ id: SidebarID) {
        switch id {
        case .target(let targetID):
            if let node = tree.target(id), node.attachment == nil, let record = node.record {
                Task { await model.attach(record) }
            } else {
                Task { await model.mountAll(ofTargetID: targetID) }
            }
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
