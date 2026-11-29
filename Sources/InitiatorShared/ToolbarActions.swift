//
//  ToolbarActions.swift
//
//  Which of Attach, Mount, Unmount and Detach apply to the sidebar's
//  selection. The table is in the window design's Toolbar section, with one
//  departure from it: setup not being ready disables Attach alone. Mount,
//  Unmount and Detach are local, and the way out when setup is broken; the
//  old window never disabled Detach on it either. A second, asked for after
//  the first VM run: Mount on a saved target with no disk attaches it, so it
//  is enabled wherever Attach would mount something, and needs setup there.
//

import Foundation

public struct ToolbarActions: Equatable, Sendable {
    public var attach = false, mount = false, unmount = false, detach = false

    public init(attach: Bool = false, mount: Bool = false,
                unmount: Bool = false, detach: Bool = false) {
        self.attach = attach
        self.mount = mount
        self.unmount = unmount
        self.detach = detach
    }

    /// The toolbar has one button for Mount and Unmount, as Disk Utility
    /// does: this says which it is. Unmount while anything of the selection
    /// is mounted, so a target with some volumes mounted and some not offers
    /// Unmount, as a disk does there; the rest are mounted from their own
    /// rows or the context menu, which still has both. Mount otherwise,
    /// dimmed when it does not apply either.
    public var showsUnmount: Bool { unmount }

    public static func available(for selection: SidebarID?, in tree: SidebarTree,
                                 isReady: Bool, busyTargetIDs: Set<String>) -> ToolbarActions {
        guard let selection else { return ToolbarActions() }

        func isBusy(_ node: SidebarTree.TargetNode) -> Bool {
            if case .target(let id) = node.id { return busyTargetIDs.contains(id) }
            return false
        }

        switch selection {
        case .server:
            return ToolbarActions()
        case .offered:
            return ToolbarActions(attach: isReady && tree.target(selection) != nil)
        case .target:
            guard let node = tree.target(selection), !isBusy(node) else { return ToolbarActions() }
            // Any layer of an attachment can be torn down; with no disk that is all.
            // With no disk, Mount is Attach under the name people look for:
            // attaching a saved target mounts its volumes, so Mount does both.
            // Not for one saved as a raw device, which mounts nothing on
            // purpose, and not for an offered row, which has never been
            // attached and may hold nothing to mount.
            guard let attachment = node.attachment else {
                return ToolbarActions(attach: isReady,
                                      mount: isReady && node.record?.mountsVolumes == true)
            }
            guard node.isAttached, attachment.device != nil else { return ToolbarActions(detach: true) }
            return ToolbarActions(mount: node.volumes.contains { !$0.isMounted },
                                  unmount: node.volumes.contains { $0.isMounted },
                                  detach: true)
        case .volume(_, let device):
            guard let node = tree.owner(ofVolume: selection), !isBusy(node),
                  let volume = node.volumes.first(where: { $0.device == device })
            else { return ToolbarActions() }
            return ToolbarActions(mount: !volume.isMounted, unmount: volume.isMounted, detach: true)
        case .orphan(let tag):
            return ToolbarActions(detach: tree.orphans.contains { $0.tag == tag })
        }
    }
}
