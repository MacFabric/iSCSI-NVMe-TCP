//
//  ToolbarActions.swift
//
//  Which of Attach, Mount, Unmount and Detach apply to the sidebar's
//  selection. The table is in the window design's Toolbar section, with one
//  departure from it: setup not being ready disables Attach alone. Mount,
//  Unmount and Detach are local, and the way out when setup is broken; the
//  old window never disabled Detach on it either.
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
            guard let attachment = node.attachment else { return ToolbarActions(attach: isReady) }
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
