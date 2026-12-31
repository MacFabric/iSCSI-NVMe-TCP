//
//  SidebarTree.swift
//
//  What the Disk Utility-style window's sidebar shows — servers, then
//  targets, then volumes — as a pure function of the saved servers and
//  targets, each server's last discovery answer, and what is attached. The
//  views render exactly this and decide nothing.
//

import Foundation

public struct VolumeInfo: Equatable, Sendable, Identifiable {
    public var id: String { device }
    public var device: String
    public var name: String
    public var mountPoint: String?
    public var fileSystem: String?
    public var isLocked: Bool
    public var volumeUUID: String?
    public var sizeBytes: UInt64?
    public var isMounted: Bool { mountPoint != nil }

    public init(device: String, name: String, mountPoint: String? = nil,
                fileSystem: String? = nil, isLocked: Bool = false,
                volumeUUID: String? = nil, sizeBytes: UInt64? = nil) {
        self.device = device
        self.name = name
        self.mountPoint = mountPoint
        self.fileSystem = fileSystem
        self.isLocked = isLocked
        self.volumeUUID = volumeUUID
        self.sizeBytes = sizeBytes
    }
}

public enum DiscoveryState: Equatable, Sendable {
    case unknown
    /// An ask in flight. `previous` is the list the last answer gave, if
    /// it gave one: the tree keeps drawing it meanwhile, so asking again
    /// takes away no offered row, or a selection of one, until the new
    /// answer replaces it.
    case asking(previous: [DiscoveredTargetInfo]?)
    case offered([DiscoveredTargetInfo])
    case failed(message: String)

    /// What the rows are drawn from: the answer, or while asking again,
    /// the last one. nil: nothing is known of what the server offers.
    public var offeredList: [DiscoveredTargetInfo]? {
        switch self {
        case .offered(let list): return list
        case .asking(let previous): return previous
        case .unknown, .failed: return nil
        }
    }

    public var isAsking: Bool {
        if case .asking = self { return true }
        return false
    }
}

public struct AttachmentSummary: Equatable, Sendable {
    public var tag: String
    /// Empty: an orphan.
    public var targetID: String
    /// Used for orphans.
    public var title: String
    /// nil: not attached yet.
    public var device: String?
    public var isRawDevice: Bool
    public var volumes: [VolumeInfo]

    public init(tag: String, targetID: String, title: String, device: String?,
                isRawDevice: Bool = false, volumes: [VolumeInfo] = []) {
        self.tag = tag
        self.targetID = targetID
        self.title = title
        self.device = device
        self.isRawDevice = isRawDevice
        self.volumes = volumes
    }
}

public enum SidebarID: Hashable, Sendable {
    case server(String)
    /// A saved record's id.
    case target(String)
    /// Offered by a server, not saved.
    case offered(serverID: String, name: String)
    case volume(tag: String, device: String)
    case orphan(tag: String)
}

public struct SidebarTree: Equatable, Sendable {
    public enum Kind: Sendable { case iSCSI, nvme }

    public struct Section: Equatable, Sendable {
        public var kind: Kind
        public var servers: [ServerNode]

        public init(kind: Kind, servers: [ServerNode]) {
            self.kind = kind
            self.servers = servers
        }
    }

    public struct ServerNode: Equatable, Sendable, Identifiable {
        public var id: SidebarID
        public var record: ServerRecord
        public var state: DiscoveryState
        public var targets: [TargetNode]

        public init(id: SidebarID, record: ServerRecord, state: DiscoveryState,
                    targets: [TargetNode]) {
            self.id = id
            self.record = record
            self.state = state
            self.targets = targets
        }
    }

    public struct TargetNode: Equatable, Sendable, Identifiable {
        public var id: SidebarID
        public var title: String
        /// nil: offered, not saved.
        public var record: TargetRecord?
        /// nil: saved, not in the answer.
        public var offered: DiscoveredTargetInfo?
        public var attachment: AttachmentSummary?
        /// `attachment?.device != nil`.
        public var isAttached: Bool
        public var isNoLongerOffered: Bool
        /// Empty unless attached and not raw.
        public var volumes: [VolumeInfo]

        public init(id: SidebarID, title: String, record: TargetRecord?,
                    offered: DiscoveredTargetInfo?, attachment: AttachmentSummary?,
                    isAttached: Bool, isNoLongerOffered: Bool, volumes: [VolumeInfo]) {
            self.id = id
            self.title = title
            self.record = record
            self.offered = offered
            self.attachment = attachment
            self.isAttached = isAttached
            self.isNoLongerOffered = isNoLongerOffered
            self.volumes = volumes
        }
    }

    /// Only kinds that have a server; iSCSI first.
    public var sections: [Section]
    public var orphans: [AttachmentSummary]

    public init(sections: [Section], orphans: [AttachmentSummary]) {
        self.sections = sections
        self.orphans = orphans
    }

    public static func build(servers: [ServerRecord], targets: [TargetRecord],
                             discovery: [String: DiscoveryState],
                             attachments: [AttachmentSummary]) -> SidebarTree {
        func node(for server: ServerRecord) -> ServerNode {
            let state = discovery[server.id] ?? .unknown
            let mine = targets.filter { ServerMembership.owns(server, $0) }
            let answer = state.offeredList
            let offeredList = answer ?? []

            var rows: [TargetNode] = mine.map { record in
                let shared = mine.filter { $0.targetIQN == record.targetIQN }.count > 1
                var title = record.displayName
                if shared {
                    title += server.isNVMe ? " — NSID \(record.lun)" : " — LUN \(record.lun)"
                }
                let match = offeredList.first { $0.targetIQN == record.targetIQN }
                // Only from an answer: a server that could not be reached,
                // or has not been asked, proves nothing.
                let attachment = attachments.first { $0.targetID == record.id }
                let attached = attachment?.device != nil
                // Nor does an answer that could not have listed it: a server
                // asked without signing in may hide a target that wants CHAP
                // (Synology DSM does), and an attached disk is plainly there.
                let hidden = (server.chapUser ?? "").isEmpty && !(record.chapUser ?? "").isEmpty
                let isGone = answer != nil && match == nil && !attached && !hidden
                return TargetNode(
                    id: .target(record.id), title: title, record: record, offered: match,
                    attachment: attachment, isAttached: attached, isNoLongerOffered: isGone,
                    volumes: attached && attachment?.isRawDevice == false
                        ? attachment?.volumes ?? [] : [])
            }
            var seen = Set<String>()
            for info in offeredList
            where !mine.contains(where: { $0.targetIQN == info.targetIQN })
                && seen.insert(info.targetIQN).inserted {
                let short = info.targetIQN.split(separator: ":", omittingEmptySubsequences: false)
                    .last.map(String.init) ?? info.targetIQN
                rows.append(TargetNode(
                    id: .offered(serverID: server.id, name: info.targetIQN), title: short,
                    record: nil, offered: info, attachment: nil, isAttached: false,
                    isNoLongerOffered: false, volumes: []))
            }
            return ServerNode(id: .server(server.id), record: server, state: state, targets: rows)
        }

        var sections: [Section] = []
        let iscsi = servers.filter { !$0.isNVMe }.map(node(for:))
        let nvme = servers.filter(\.isNVMe).map(node(for:))
        if !iscsi.isEmpty { sections.append(Section(kind: .iSCSI, servers: iscsi)) }
        if !nvme.isEmpty { sections.append(Section(kind: .nvme, servers: nvme)) }
        return SidebarTree(sections: sections, orphans: attachments.filter { $0.targetID.isEmpty })
    }

    private var allTargets: [TargetNode] { sections.flatMap { $0.servers.flatMap(\.targets) } }

    public func target(_ id: SidebarID) -> TargetNode? {
        allTargets.first { $0.id == id }
    }

    public func server(_ id: SidebarID) -> ServerNode? {
        sections.lazy.flatMap(\.servers).first { $0.id == id }
    }

    /// The target a volume row belongs to.
    public func owner(ofVolume id: SidebarID) -> TargetNode? {
        guard case .volume(let tag, let device) = id else { return nil }
        return allTargets.first { node in
            node.attachment?.tag == tag && node.volumes.contains { $0.device == device }
        }
    }

    /// Whether the tree has a row for `id`.
    public func contains(_ id: SidebarID) -> Bool {
        switch id {
        case .server: return server(id) != nil
        case .target, .offered: return target(id) != nil
        case .volume: return owner(ofVolume: id) != nil
        case .orphan(let tag): return orphans.contains { $0.tag == tag }
        }
    }

    /// What stays selected once the tree has changed from `previous` to
    /// this: the same row while it is here; for an offered target that has
    /// since been saved (Attach and Edit… on it save it), the saved row with
    /// its name under the same server; for a volume that has gone (Detach,
    /// an eject in Finder), the target it was on. Otherwise nothing, rather
    /// than a selection no row shows.
    public func selection(keeping selection: SidebarID?, from previous: SidebarTree) -> SidebarID? {
        guard let selection else { return nil }
        if contains(selection) { return selection }
        switch selection {
        case .offered(let serverID, let name):
            return server(.server(serverID))?.targets
                .first { $0.record?.targetIQN == name }?.id
        case .volume:
            guard let owner = previous.owner(ofVolume: selection)?.id, contains(owner)
            else { return nil }
            return owner
        case .server, .target, .orphan:
            return nil
        }
    }
}
