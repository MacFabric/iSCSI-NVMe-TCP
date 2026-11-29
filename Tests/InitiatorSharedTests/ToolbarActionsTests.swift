import Testing
@testable import InitiatorShared

@Suite("The toolbar's rules")
struct ToolbarActionsTests {
    static let server = ServerRecord(id: "s1", host: "nas.local", port: 3260, isNVMe: false)

    static func record(_ id: String) -> TargetRecord {
        TargetRecord(id: id, displayName: id, host: "nas.local", port: 3260,
                     targetIQN: "iqn.2026-01.me.herko:\(id)")
    }

    static func vol(_ device: String, mounted: Bool) -> VolumeInfo {
        VolumeInfo(device: device, name: device, mountPoint: mounted ? "/Volumes/\(device)" : nil)
    }

    static func tree(_ attachment: AttachmentSummary? = nil,
                     orphan: AttachmentSummary? = nil,
                     offered: [DiscoveredTargetInfo] = [],
                     savedAsRaw: Bool = false) -> SidebarTree {
        var saved = record("t1")
        if savedAsRaw { saved.attachAsRawDevice = true }
        return .build(servers: [server], targets: [saved],
               discovery: ["s1": offered.isEmpty ? .unknown : .offered(offered)],
               attachments: [attachment, orphan].compactMap { $0 })
    }

    static func attachment(device: String? = "disk8", raw: Bool = false,
                           volumes: [VolumeInfo] = []) -> AttachmentSummary {
        AttachmentSummary(tag: "g", targetID: "t1", title: "t1", device: device,
                          isRawDevice: raw, volumes: volumes)
    }

    static func actions(_ sel: SidebarID?, _ tree: SidebarTree, ready: Bool = true,
                        busy: Set<String> = []) -> ToolbarActions {
        .available(for: sel, in: tree, isReady: ready, busyTargetIDs: busy)
    }

    @Test func aServerEnablesNothing() {
        #expect(Self.actions(.server("s1"), Self.tree()) == ToolbarActions())
    }

    /// Attach mounts a saved target's volumes too, so Mount on one that is
    /// not attached is the same request and does both.
    @Test func aTargetNotAttachedEnablesAttachAndMount() {
        #expect(Self.actions(.target("t1"), Self.tree()) == ToolbarActions(attach: true, mount: true))
    }

    /// Attaching it mounts nothing, on purpose.
    @Test func aRawTargetNotAttachedEnablesOnlyAttach() {
        #expect(Self.actions(.target("t1"), Self.tree(savedAsRaw: true)) == ToolbarActions(attach: true))
    }

    /// Mount on a target with no disk attaches, and attaching needs setup.
    @Test func mountAttachesNothingWhileSetupIsNotReady() {
        #expect(Self.actions(.target("t1"), Self.tree(), ready: false) == ToolbarActions())
    }

    @Test func anAttachedTargetWithEveryVolumeMountedEnablesUnmountAndDetach() {
        let t = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: true)]))
        #expect(Self.actions(.target("t1"), t) == ToolbarActions(unmount: true, detach: true))
    }

    @Test func anAttachedTargetWithEveryVolumeUnmountedEnablesMountAndDetach() {
        let t = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: false)]))
        #expect(Self.actions(.target("t1"), t) == ToolbarActions(mount: true, detach: true))
    }

    @Test func anAttachedTargetWithMixedVolumesEnablesBoth() {
        let t = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: true),
                                                    Self.vol("disk8s2", mounted: false)]))
        #expect(Self.actions(.target("t1"), t) == ToolbarActions(mount: true, unmount: true, detach: true))
    }

    @Test func theOneMountButtonIsUnmountWhileAnythingIsMounted() {
        let mixed = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: true),
                                                        Self.vol("disk8s2", mounted: false)]))
        #expect(Self.actions(.target("t1"), mixed).showsUnmount)
        #expect(Self.actions(.volume(tag: "g", device: "disk8s1"), mixed).showsUnmount)
        #expect(!Self.actions(.volume(tag: "g", device: "disk8s2"), mixed).showsUnmount)
        #expect(!Self.actions(.target("t1"), Self.tree()).showsUnmount)
        #expect(!Self.actions(nil, Self.tree()).showsUnmount)
    }

    @Test func anAttachedRawTargetEnablesOnlyDetach() {
        let t = Self.tree(Self.attachment(raw: true, volumes: [Self.vol("disk8s1", mounted: true)]))
        #expect(Self.actions(.target("t1"), t) == ToolbarActions(detach: true))
    }

    @Test func anUnmountedVolumeEnablesMountAndDetach() {
        let t = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: false)]))
        #expect(Self.actions(.volume(tag: "g", device: "disk8s1"), t) == ToolbarActions(mount: true, detach: true))
    }

    @Test func aMountedVolumeEnablesUnmountAndDetach() {
        let t = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: true)]))
        #expect(Self.actions(.volume(tag: "g", device: "disk8s1"), t) == ToolbarActions(unmount: true, detach: true))
    }

    @Test func anOtherAttachedDiskEnablesOnlyDetach() {
        let orphan = AttachmentSummary(tag: "o", targetID: "", title: "Old", device: "disk9")
        let t = Self.tree(orphan: orphan)
        #expect(Self.actions(.orphan(tag: "o"), t) == ToolbarActions(detach: true))
    }

    @Test func anOfferedRowEnablesOnlyAttach() {
        let info = DiscoveredTargetInfo(targetIQN: "iqn.2026-01.me.herko:new", addresses: [])
        let t = Self.tree(offered: [info])
        #expect(Self.actions(.offered(serverID: "s1", name: info.targetIQN), t) == ToolbarActions(attach: true))
    }

    @Test func nothingAttachesWhileSetupIsNotReady() {
        let info = DiscoveredTargetInfo(targetIQN: "iqn.2026-01.me.herko:new", addresses: [])
        let t = Self.tree(offered: [info])
        #expect(Self.actions(.target("t1"), t, ready: false) == ToolbarActions())
        #expect(Self.actions(.offered(serverID: "s1", name: info.targetIQN), t, ready: false)
                == ToolbarActions())
    }

    /// Mount, Unmount and Detach are local, and the way out when setup is
    /// broken: only Attach waits on it.
    @Test func whatIsAttachedCanStillBeTakenDownWhileSetupIsNotReady() {
        let mixed = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: true),
                                                        Self.vol("disk8s2", mounted: false)]))
        #expect(Self.actions(.target("t1"), mixed, ready: false)
                == ToolbarActions(mount: true, unmount: true, detach: true))
        #expect(Self.actions(.volume(tag: "g", device: "disk8s1"), mixed, ready: false)
                == ToolbarActions(unmount: true, detach: true))
        #expect(Self.actions(.volume(tag: "g", device: "disk8s2"), mixed, ready: false)
                == ToolbarActions(mount: true, detach: true))
        let half = Self.tree(Self.attachment(device: nil))
        #expect(Self.actions(.target("t1"), half, ready: false) == ToolbarActions(detach: true))
        let raw = Self.tree(Self.attachment(raw: true))
        #expect(Self.actions(.target("t1"), raw, ready: false) == ToolbarActions(detach: true))
        let orphan = AttachmentSummary(tag: "o", targetID: "", title: "Old", device: "disk9")
        #expect(Self.actions(.orphan(tag: "o"), Self.tree(orphan: orphan), ready: false)
                == ToolbarActions(detach: true))
    }

    @Test func busyStillWinsWhileSetupIsNotReady() {
        let t = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: true)]))
        #expect(Self.actions(.target("t1"), t, ready: false, busy: ["t1"]) == ToolbarActions())
        #expect(Self.actions(.volume(tag: "g", device: "disk8s1"), t, ready: false, busy: ["t1"])
                == ToolbarActions())
    }

    @Test func nothingAppliesToABusyTarget() {
        let t = Self.tree(Self.attachment(volumes: [Self.vol("disk8s1", mounted: true)]))
        #expect(Self.actions(.target("t1"), t, busy: ["t1"]) == ToolbarActions())
        #expect(Self.actions(.volume(tag: "g", device: "disk8s1"), t, busy: ["t1"]) == ToolbarActions())
        #expect(Self.actions(.target("t1"), Self.tree(), busy: ["t1"]) == ToolbarActions())
    }

    @Test func noSelectionEnablesNothing() {
        #expect(Self.actions(nil, Self.tree()) == ToolbarActions())
    }

    @Test func aHalfAttachedTargetOffersOnlyDetach() {
        let t = Self.tree(Self.attachment(device: nil))
        #expect(Self.actions(.target("t1"), t) == ToolbarActions(detach: true))
    }

    @Test func anOrphanWithNoDeviceCanBeDetached() {
        let orphan = AttachmentSummary(tag: "o", targetID: "", title: "Old", device: nil)
        let t = Self.tree(orphan: orphan)
        #expect(Self.actions(.orphan(tag: "o"), t) == ToolbarActions(detach: true))
    }
}
