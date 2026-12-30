import Testing
@testable import InitiatorShared

@Suite("The sidebar tree")
struct SidebarTreeTests {
    static let nameA = "iqn.2026-01.me.herko:a"
    static let nameB = "iqn.2026-01.me.herko:b"

    static let server = ServerRecord(id: "s1", displayName: "NAS", host: "nas.local",
                                     port: 3260, isNVMe: false)
    static let nvmeServer = ServerRecord(id: "s2", host: "10.0.0.2", port: 4420, isNVMe: true)

    static func record(_ id: String, name: String = nameA, lun: UInt64 = 0,
                       display: String = "Photos", host: String = "nas.local") -> TargetRecord {
        TargetRecord(id: id, displayName: display, host: host, port: 3260,
                     targetIQN: name, lun: lun)
    }

    static func volume(_ device: String, mounted: Bool = true) -> VolumeInfo {
        VolumeInfo(device: device, name: device, mountPoint: mounted ? "/Volumes/\(device)" : nil)
    }

    static func build(servers: [ServerRecord] = [server], targets: [TargetRecord] = [],
                      state: DiscoveryState = .unknown,
                      attachments: [AttachmentSummary] = []) -> SidebarTree {
        .build(servers: servers, targets: targets, discovery: [servers.first?.id ?? "": state],
               attachments: attachments)
    }

    @Test func sectionsAppearOnlyWithServersAndISCSILeads() {
        #expect(Self.build(servers: []).sections.isEmpty)
        #expect(Self.build(servers: [Self.nvmeServer, Self.server]).sections.map(\.kind) == [.iSCSI, .nvme])
        #expect(Self.build(servers: [Self.nvmeServer]).sections.map(\.kind) == [.nvme])
    }

    @Test func savedTargetsShowBeforeTheServerAnswers() {
        let tree = Self.build(targets: [Self.record("t1")], state: .unknown)
        let rows = tree.sections[0].servers[0].targets
        #expect(rows.count == 1)
        #expect(rows[0].isNoLongerOffered == false)
    }

    @Test func aFailedAskMarksNothingAsGone() {
        let tree = Self.build(targets: [Self.record("t1")], state: .failed(message: "x"))
        let rows = tree.sections[0].servers[0].targets
        #expect(rows.count == 1)
        #expect(rows.allSatisfy { !$0.isNoLongerOffered })
    }

    @Test func anOfferedTargetAlreadySavedShowsOnce() {
        let info = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: ["10.0.0.9:3260"])
        let tree = Self.build(targets: [Self.record("t1")], state: .offered([info]))
        let rows = tree.sections[0].servers[0].targets
        #expect(rows.count == 1)
        #expect(rows[0].record != nil)
        #expect(rows[0].offered == info)
        #expect(rows[0].isNoLongerOffered == false)
    }

    @Test func unsavedOfferedTargetsFollowSavedOnes() {
        let a = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: [])
        let b = DiscoveredTargetInfo(targetIQN: Self.nameB, addresses: [])
        let tree = Self.build(targets: [Self.record("t1", name: Self.nameB)], state: .offered([a, b]))
        let rows = tree.sections[0].servers[0].targets
        #expect(rows.map(\.id) == [.target("t1"), .offered(serverID: "s1", name: Self.nameA)])
        #expect(rows[1].title == "a")
        #expect(rows[1].record == nil)
    }

    @Test func aSavedTargetMissingFromTheAnswerIsMarked() {
        let b = DiscoveredTargetInfo(targetIQN: Self.nameB, addresses: [])
        let tree = Self.build(targets: [Self.record("t1")], state: .offered([b]))
        let rows = tree.sections[0].servers[0].targets
        #expect(rows[0].id == .target("t1"))
        #expect(rows[0].isNoLongerOffered)
        #expect(rows[0].offered == nil)
    }

    // Issue #35: Synology DSM lists no CHAP target to a discovery that did
    // not sign in, and has no discovery CHAP to sign in with.
    @Test func anAttachedTargetMissingFromTheAnswerIsNotMarked() {
        let disk = AttachmentSummary(tag: "x", targetID: "t1", title: "", device: "disk8")
        let tree = Self.build(targets: [Self.record("t1")], state: .offered([]), attachments: [disk])
        #expect(tree.sections[0].servers[0].targets[0].isNoLongerOffered == false)
    }

    @Test func aCHAPTargetMissingFromAnAnswerGivenWithoutSigningInIsNotMarked() {
        var record = Self.record("t1")
        record.chapUser = "mac"
        let tree = Self.build(targets: [record], state: .offered([]))
        #expect(tree.sections[0].servers[0].targets[0].isNoLongerOffered == false)
    }

    @Test func aCHAPTargetMissingFromAnAnswerGivenAfterSigningInIsMarked() {
        var server = Self.server
        server.chapUser = "mac"
        var record = Self.record("t1")
        record.chapUser = "mac"
        let tree = Self.build(servers: [server], targets: [record], state: .offered([]))
        #expect(tree.sections[0].servers[0].targets[0].isNoLongerOffered)
    }

    @Test func twoLUNsOfOneTargetAreTwoRowsWithTheLUNInTheTitle() {
        let tree = Self.build(targets: [Self.record("t1", lun: 0), Self.record("t2", lun: 1)])
        #expect(tree.sections[0].servers[0].targets.map(\.title) == ["Photos — LUN 0", "Photos — LUN 1"])
    }

    @Test func twoNamespacesUseNSIDInTheTitle() {
        let nq = TargetRecord(id: "n1", displayName: "Fast", host: "10.0.0.2", port: 4420,
                              targetIQN: "nqn.2026-01.me.herko:d", lun: 1)
        let nq2 = TargetRecord(id: "n2", displayName: "Fast", host: "10.0.0.2", port: 4420,
                               targetIQN: "nqn.2026-01.me.herko:d", lun: 2)
        let tree = Self.build(servers: [Self.nvmeServer], targets: [nq, nq2])
        #expect(tree.sections[0].servers[0].targets.map(\.title) == ["Fast — NSID 1", "Fast — NSID 2"])
    }

    @Test func aSingleLUNTitleHasNoSuffix() {
        let tree = Self.build(targets: [Self.record("t1")])
        #expect(tree.sections[0].servers[0].targets[0].title == "Photos")
    }

    @Test func aTargetNoServerOwnsIsDropped() {
        let tree = Self.build(targets: [Self.record("t1", host: "elsewhere")])
        #expect(tree.sections[0].servers[0].targets.isEmpty)
    }

    /// What the app draws, so that a list of servers older than the targets,
    /// or none at all, hides no saved target — an attached one least of all,
    /// whose row is where its Detach is.
    @Test func standInsDrawEveryTargetTheListedServersMiss() {
        let targets = [Self.record("t1"), Self.record("t2", name: Self.nameB, host: "elsewhere")]
        let attached = AttachmentSummary(tag: "tag2", targetID: "t2", title: "", device: "disk8",
                                         volumes: [Self.volume("disk8s1")])
        for listed in [[Self.server], []] {
            let servers = listed + ServerMembership.standIns(for: targets, missingFrom: listed)
            let tree = SidebarTree.build(servers: servers, targets: targets, discovery: [:],
                                         attachments: [attached])
            #expect(tree.target(.target("t1")) != nil)
            #expect(tree.target(.target("t2"))?.isAttached == true)
            #expect(tree.contains(.volume(tag: "tag2", device: "disk8s1")))
        }
    }

    /// Stand-ins give way to the daemon's servers on the next list that
    /// succeeds: their ids differ, so a stand-in's selection goes, and a
    /// target's stays.
    @Test func aStandInsSelectionGoesWhenTheListArrives() throws {
        let targets = [Self.record("t1")]
        let before = SidebarTree.build(
            servers: ServerMembership.standIns(for: targets, missingFrom: []), targets: targets,
            discovery: [:], attachments: [])
        let after = SidebarTree.build(servers: [Self.server], targets: targets, discovery: [:],
                                      attachments: [])
        let standIn = try #require(before.sections.first?.servers.first?.id)
        #expect(after.selection(keeping: standIn, from: before) == nil)
        #expect(after.selection(keeping: .target("t1"), from: before) == .target("t1"))
    }

    @Test func volumesAppearOnlyUnderAnAttachedNonRawTarget() {
        let vols = [Self.volume("disk8s1"), Self.volume("disk8s2")]
        func rows(_ a: AttachmentSummary) -> SidebarTree.TargetNode {
            Self.build(targets: [Self.record("t1")], attachments: [a]).sections[0].servers[0].targets[0]
        }
        let attached = rows(AttachmentSummary(tag: "g", targetID: "t1", title: "x", device: "disk8", volumes: vols))
        #expect(attached.volumes.count == 2)
        #expect(attached.isAttached)
        let raw = rows(AttachmentSummary(tag: "g", targetID: "t1", title: "x", device: "disk8",
                                         isRawDevice: true, volumes: vols))
        #expect(raw.volumes.isEmpty)
        #expect(raw.isAttached)
        let pending = rows(AttachmentSummary(tag: "g", targetID: "t1", title: "x", device: nil, volumes: vols))
        #expect(pending.volumes.isEmpty)
        #expect(pending.isAttached == false)
    }

    @Test func anAttachmentWithEveryVolumeUnmountedIsAttached() {
        let a = AttachmentSummary(tag: "g", targetID: "t1", title: "x", device: "disk8",
                                  volumes: [Self.volume("disk8s1", mounted: false)])
        let node = Self.build(targets: [Self.record("t1")], attachments: [a]).sections[0].servers[0].targets[0]
        #expect(node.isAttached)
        #expect(node.volumes.count == 1)
    }

    @Test func orphansAreAttachmentsWithNoTargetID() {
        let orphan = AttachmentSummary(tag: "o", targetID: "", title: "Old", device: "disk9")
        let owned = AttachmentSummary(tag: "g", targetID: "t1", title: "x", device: "disk8")
        let tree = Self.build(targets: [Self.record("t1")], attachments: [owned, orphan])
        #expect(tree.orphans == [orphan])
    }

    @Test func ownerOfVolumeFindsItsTarget() {
        let a = AttachmentSummary(tag: "g", targetID: "t1", title: "x", device: "disk8",
                                  volumes: [Self.volume("disk8s1")])
        let tree = Self.build(targets: [Self.record("t1")], attachments: [a])
        #expect(tree.owner(ofVolume: .volume(tag: "g", device: "disk8s1"))?.id == .target("t1"))
        #expect(tree.owner(ofVolume: .volume(tag: "g", device: "disk9s1")) == nil)
        #expect(tree.target(.target("t1")) != nil)
        #expect(tree.server(.server("s1")) != nil)
    }

    @Test func aNameListedTwiceShowsOnce() {
        let first = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: ["10.0.0.1:3260"])
        let again = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: ["10.0.0.2:3260"])
        let tree = Self.build(state: .offered([first, again]))
        let rows = tree.sections[0].servers[0].targets
        #expect(rows.count == 1)
        #expect(rows[0].offered == first)
    }

    // MARK: - Asking again

    @Test func askingAgainKeepsTheLastAnswersRows() {
        let a = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: [])
        let answered = Self.build(targets: [Self.record("t1", name: Self.nameB)], state: .offered([a]))
        let asking = Self.build(targets: [Self.record("t1", name: Self.nameB)],
                                state: .asking(previous: [a]))
        #expect(asking.sections[0].servers[0].targets == answered.sections[0].servers[0].targets)
        // The saved one the last answer did not list stays marked meanwhile.
        #expect(asking.sections[0].servers[0].targets[0].isNoLongerOffered)
        #expect(asking.sections[0].servers[0].state.isAsking)
    }

    @Test func aFirstAskShowsOnlySavedTargetsAndMarksNoneGone() {
        let tree = Self.build(targets: [Self.record("t1")], state: .asking(previous: nil))
        let rows = tree.sections[0].servers[0].targets
        #expect(rows.map(\.id) == [.target("t1")])
        #expect(rows.allSatisfy { !$0.isNoLongerOffered })
    }

    @Test func anOfferedRowStaysSelectedWhileTheServerIsAskedAgain() {
        let info = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: [])
        let offered = SidebarID.offered(serverID: "s1", name: Self.nameA)
        let before = Self.build(state: .offered([info]))
        let during = Self.build(state: .asking(previous: [info]))
        #expect(during.selection(keeping: offered, from: before) == offered)
    }

    // MARK: - What stays selected

    @Test func aRowStillThereStaysSelected() {
        let orphan = AttachmentSummary(tag: "o", targetID: "", title: "Old", device: "disk9")
        let tree = Self.build(targets: [Self.record("t1")], attachments: [orphan])
        for id in [SidebarID.server("s1"), .target("t1"), .orphan(tag: "o")] {
            #expect(tree.selection(keeping: id, from: tree) == id)
        }
        #expect(tree.selection(keeping: nil, from: tree) == nil)
    }

    @Test func aRowThatWentAwayTakesTheSelectionWithIt() {
        let orphan = AttachmentSummary(tag: "o", targetID: "", title: "Old", device: "disk9")
        let before = Self.build(targets: [Self.record("t1")], attachments: [orphan])
        let after = Self.build(servers: [], targets: [])
        for id in [SidebarID.server("s1"), .target("t1"), .orphan(tag: "o")] {
            #expect(after.selection(keeping: id, from: before) == nil)
        }
    }

    @Test func anOfferedTargetOnceSavedIsSelectedAsTheSavedOne() {
        let info = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: [])
        let offered = SidebarID.offered(serverID: "s1", name: Self.nameA)
        let before = Self.build(state: .offered([info]))
        #expect(before.selection(keeping: offered, from: before) == offered)
        let after = Self.build(targets: [Self.record("t9")], state: .offered([info]))
        #expect(after.selection(keeping: offered, from: before) == .target("t9"))
    }

    @Test func anOfferedTargetGoneUnsavedSelectsNothing() {
        let info = DiscoveredTargetInfo(targetIQN: Self.nameA, addresses: [])
        let offered = SidebarID.offered(serverID: "s1", name: Self.nameA)
        let before = Self.build(state: .offered([info]))
        // Saved under another server: not this row's successor.
        let elsewhere = Self.build(targets: [Self.record("t9", host: "other.local")],
                                   state: .offered([]))
        #expect(elsewhere.selection(keeping: offered, from: before) == nil)
    }

    @Test func aVolumeThatWentAwaySelectsItsTarget() {
        let mounted = AttachmentSummary(tag: "g", targetID: "t1", title: "x", device: "disk8",
                                        volumes: [Self.volume("disk8s1")])
        let volume = SidebarID.volume(tag: "g", device: "disk8s1")
        let before = Self.build(targets: [Self.record("t1")], attachments: [mounted])
        #expect(before.selection(keeping: volume, from: before) == volume)
        let detached = Self.build(targets: [Self.record("t1")])
        #expect(detached.selection(keeping: volume, from: before) == .target("t1"))
        let removed = Self.build(targets: [])
        #expect(removed.selection(keeping: volume, from: before) == nil)
    }
}
