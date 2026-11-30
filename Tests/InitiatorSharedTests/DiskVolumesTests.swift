import Foundation
import Testing
@testable import InitiatorShared

/// The volumes the sidebar lists under an attached disk, from `diskutil`'s
/// own answers for scratch disk images (Fixtures/diskutil/README). The disk
/// is disk20 in every fixture; an APFS container on it is disk21.
@Suite("Disk volumes")
struct DiskVolumesTests {
    private func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "plist",
                                                 subdirectory: "Fixtures/diskutil"),
                               "missing fixture \(name).plist")
        return try Data(contentsOf: url)
    }

    private func volumes(_ name: String, onDisk disk: String = "disk20") throws -> [VolumeInfo]? {
        DiskVolumes.volumes(onDisk: disk, list: try fixture("\(name).list"),
                            apfsList: try fixture("\(name).apfs"))
    }

    /// `list` with one more whole disk, with nothing on it, listed first.
    private func addingDisk(_ identifier: String, to list: Data) throws -> Data {
        try editing(list) { root in
            let disks = try #require(root["AllDisksAndPartitions"] as? [[String: Any]])
            root["AllDisksAndPartitions"] = [["DeviceIdentifier": identifier, "Content": "",
                                              "Size": 314_572_800, "OSInternal": false]] + disks
        }
    }

    /// A fixture with one change, made through the plist's own structure.
    private func editing(_ data: Data, _ edit: (inout [String: Any]) throws -> Void) throws -> Data {
        var root = try #require(try PropertyListSerialization.propertyList(from: data, format: nil)
                                as? [String: Any])
        try edit(&root)
        return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    /// `list`'s `AllDisksAndPartitions[disk][key][index]`, changed by `edit`.
    private func editingListEntry(_ data: Data, disk: Int, key: String, index: Int,
                                  _ edit: (inout [String: Any]) -> Void) throws -> Data {
        try editing(data) { root in
            var disks = try #require(root["AllDisksAndPartitions"] as? [[String: Any]])
            var entries = try #require(disks[disk][key] as? [[String: Any]])
            edit(&entries[index])
            disks[disk][key] = entries
            root["AllDisksAndPartitions"] = disks
        }
    }

    // MARK: - APFS

    @Test("an APFS container lists its user volumes, mounted or not")
    func apfsContainerListsItsUserVolumes() throws {
        let found = try volumes("apfs-multi")
        #expect(found == [
            VolumeInfo(device: "disk21s1", name: "One", mountPoint: "/Volumes/One",
                       fileSystem: "APFS", isLocked: false,
                       volumeUUID: "585E724F-F21B-4289-96E1-3349606B4D42", sizeBytes: 4_085_211_136),
            VolumeInfo(device: "disk21s2", name: "Two", mountPoint: nil,
                       fileSystem: "APFS", isLocked: false,
                       volumeUUID: "6389D83F-B892-40D2-838F-D32743EDAB07", sizeBytes: 4_085_211_136),
        ])
    }

    /// The attachment's device, as `hdiutil` reports it, answers the same.
    @Test("the disk can be named as its device node")
    func theDiskCanBeNamedAsItsDeviceNode() throws {
        #expect(try volumes("apfs-multi", onDisk: "/dev/disk20") == volumes("apfs-multi"))
    }

    @Test("a locked volume is listed, as locked and unmounted")
    func aLockedVolumeIsListedAsLockedAndUnmounted() throws {
        let found = try #require(try volumes("apfs-locked"))
        #expect(found.map(\.device) == ["disk21s1", "disk21s2", "disk21s3"])
        let locked = try #require(found.first { $0.device == "disk21s3" })
        #expect(locked.isLocked)
        #expect(locked.mountPoint == nil)
        #expect(locked.name == "Locked")
        #expect(locked.volumeUUID == "39CFF9CB-C386-4694-AAED-7DACDD6708DB")
        #expect(found.filter(\.isLocked).map(\.device) == ["disk21s3"])
    }

    @Test("the partition map, EFI, the APFS physical store and the container are not volumes")
    func partitionMapAndEFIAndContainerEntriesAreNotVolumes() throws {
        let devices = try #require(try volumes("apfs-multi")).map(\.device)
        for plumbing in ["disk20", "disk20s1", "disk20s2", "disk21"] {
            #expect(!devices.contains(plumbing), "\(plumbing) is not a volume")
        }
    }

    @Test("APFS volumes with system roles (VM, Preboot) are not listed")
    func systemRoleVolumesAreNotListed() throws {
        // disk21s4 is Swap (role VM), disk21s5 is Boot (role Preboot).
        #expect(try volumes("apfs-roles")?.map(\.device) == ["disk21s1", "disk21s2", "disk21s3"])
    }

    /// Without the APFS listing nothing says which volume is locked or is
    /// system plumbing. Listing them anyway would offer Mount on a locked
    /// volume as if it were not; listing none would say nothing is there,
    /// and an `apfs list` that ran before the disks reached it describes
    /// no container at all, as `list` can name no disk (`aListingWithoutTheDisk`).
    @Test("an APFS container the APFS listing does not describe is no answer")
    func apfsVolumesNeedTheAPFSListing() throws {
        let list = try fixture("apfs-multi.list")
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: list, apfsList: Data("x".utf8)) == nil)
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: list,
                                    apfsList: try fixture("blank.apfs")) == nil)
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: list, apfsList: Data()) == nil)
    }

    /// A volume added between the two listings is in `list` and not yet in
    /// the APFS listing. Its container is described, so the answer stands,
    /// without the volume nothing yet says is unlocked.
    @Test("a volume the described container does not yet have is left out")
    func aVolumeTheAPFSListingDoesNotHaveYetIsLeftOut() throws {
        let apfs = try editing(try fixture("apfs-multi.apfs")) { root in
            var containers = try #require(root["Containers"] as? [[String: Any]])
            var entries = try #require(containers[0]["Volumes"] as? [[String: Any]])
            entries.removeLast()
            containers[0]["Volumes"] = entries
            root["Containers"] = containers
        }
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: try fixture("apfs-multi.list"),
                                    apfsList: apfs)?.map(\.device) == ["disk21s1"])
    }

    // MARK: - Partitions and whole disks

    @Test("a plain partition is a volume, with its file system")
    func aPlainPartitionIsAVolume() throws {
        #expect(try volumes("gpt-hfs") == [
            VolumeInfo(device: "disk20s1", name: "Mac", mountPoint: nil, fileSystem: "HFS+",
                       isLocked: false, volumeUUID: "6BD7066D-9B6C-31A3-847E-2EAACDB31F12",
                       sizeBytes: 314_531_840),
        ])
    }

    /// `Microsoft Basic Data` is what FAT, ExFAT and NTFS all use: it names
    /// no one file system, so none is claimed.
    @Test("a partition whose type names no one file system is a volume with none named")
    func aMicrosoftBasicDataPartitionIsAVolume() throws {
        #expect(try volumes("gpt-exfat") == [
            VolumeInfo(device: "disk20s1", name: "Plain", mountPoint: "/Volumes/Plain",
                       fileSystem: nil, isLocked: false,
                       volumeUUID: "D984232C-0D99-3887-838D-ABB7A70D67A2", sizeBytes: 312_475_648),
        ])
    }

    /// What a LUN formatted with no partition table looks like.
    @Test("a file system on the whole disk is a volume")
    func aFileSystemOnTheWholeDiskIsAVolume() throws {
        #expect(try volumes("whole-hfs") == [
            VolumeInfo(device: "disk20", name: "Whole", mountPoint: "/Volumes/Whole",
                       fileSystem: nil, isLocked: false, volumeUUID: nil, sizeBytes: 104_857_600),
        ])
    }

    /// An answer, unlike a listing that does not have the disk.
    @Test("a blank disk has no volumes")
    func aBlankDiskHasNoVolumes() throws {
        #expect(try volumes("blank") == [])
    }

    @Test("another disk's volumes are not listed, even one whose name shares the prefix")
    func anotherDisksVolumesAreNotListed() throws {
        // disk20 and disk21 both start with disk2, here a disk with nothing on it.
        for name in ["apfs-multi", "gpt-hfs", "whole-hfs"] {
            let list = try addingDisk("disk2", to: try fixture("\(name).list"))
            #expect(DiskVolumes.volumes(onDisk: "disk2", list: list,
                                        apfsList: try fixture("\(name).apfs")) == [], "\(name)")
        }
    }

    /// What VM 27 caught (macOS 27.2.1, build 60.9, 2026-11-29): `diskutil
    /// list -plist` exited 0 with every list empty, about one run in 300,
    /// when it ran before storagekitd had handed it the disks. Read as an
    /// answer, it said a disk with a volume mounted had none, and the window
    /// showed it attached with nothing mounted.
    @Test("a listing that does not have the disk is no answer")
    func aListingWithoutTheDisk() throws {
        let starved = try fixture("starved.list")
        for name in ["apfs-multi", "gpt-hfs", "whole-hfs", "blank"] {
            #expect(DiskVolumes.volumes(onDisk: "disk20", list: starved,
                                        apfsList: try fixture("\(name).apfs")) == nil, "\(name)")
        }
        // Other disks listed, this one not.
        #expect(try volumes("apfs-multi", onDisk: "disk7") == nil)
        #expect(try volumes("apfs-multi", onDisk: "/dev/disk7") == nil)
    }

    // MARK: - Names

    @Test("a volume with no name gets its device as its name")
    func aVolumeWithNoNameGetsItsDeviceAsName() throws {
        let unnamed = try editingListEntry(try fixture("gpt-hfs.list"), disk: 0, key: "Partitions",
                                           index: 0) { $0["VolumeName"] = nil }
        let found = DiskVolumes.volumes(onDisk: "disk20", list: unnamed,
                                        apfsList: try fixture("gpt-hfs.apfs"))
        #expect(found?.map(\.name) == ["disk20s1"])

        let empty = try editingListEntry(try fixture("gpt-hfs.list"), disk: 0, key: "Partitions",
                                         index: 0) { $0["VolumeName"] = "" }
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: empty,
                                    apfsList: try fixture("gpt-hfs.apfs"))?.map(\.name) == ["disk20s1"])
    }

    @Test("an APFS volume missing from list's names takes APFS's, and then its device")
    func anAPFSVolumeWithNoNameGetsItsDeviceAsName() throws {
        // AllDisksAndPartitions[1] is the container disk21; volume 1 is Two.
        let list = try editingListEntry(try fixture("apfs-multi.list"), disk: 1, key: "APFSVolumes",
                                        index: 1) { $0["VolumeName"] = nil }
        let apfs = try fixture("apfs-multi.apfs")
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: list, apfsList: apfs)?.map(\.name)
                == ["One", "Two"])

        let unnamed = try editing(apfs) { root in
            var containers = try #require(root["Containers"] as? [[String: Any]])
            var entries = try #require(containers[0]["Volumes"] as? [[String: Any]])
            entries[1]["Name"] = nil
            containers[0]["Volumes"] = entries
            root["Containers"] = containers
        }
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: list, apfsList: unnamed)?.map(\.name)
                == ["One", "disk21s2"])
    }

    // MARK: - Unreadable input

    /// Not "no volumes": the app keeps the list it had, or lists what
    /// `hdiutil` reports mounted, rather than say nothing is mounted.
    @Test("garbage input is no answer")
    func garbageInputIsNoAnswer() throws {
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: Data("x".utf8),
                                    apfsList: Data("x".utf8)) == nil)
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: Data(), apfsList: Data()) == nil)
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: try fixture("starved.list"),
                                    apfsList: Data()) == nil)
        // A partition needs only diskutil list.
        #expect(DiskVolumes.volumes(onDisk: "disk20", list: try fixture("gpt-hfs.list"),
                                    apfsList: Data("x".utf8))?.map(\.device) == ["disk20s1"])
    }

    // MARK: - UnmountOutcome

    @Test("an unmount of a volume that is not ours is ignored")
    func notOursIsIgnored() {
        for raw in [false, true] {
            for attached in [false, true] {
                #expect(UnmountOutcome.after(isOurVolume: false, isRawDevice: raw,
                                             deviceStillAttached: attached) == .ignore)
            }
        }
    }

    /// Someone mounted a raw device's volume by hand; unmounting it is no
    /// eject of the disk.
    @Test("an unmount on a raw device is ignored")
    func rawDeviceIsIgnored() {
        #expect(UnmountOutcome.after(isOurVolume: true, isRawDevice: true,
                                     deviceStillAttached: true) == .ignore)
        #expect(UnmountOutcome.after(isOurVolume: true, isRawDevice: true,
                                     deviceStillAttached: false) == .ignore)
    }

    @Test("our volume unmounted with the disk still attached: refresh the volumes")
    func oursWithTheDiskAttachedRefreshes() {
        #expect(UnmountOutcome.after(isOurVolume: true, isRawDevice: false,
                                     deviceStillAttached: true) == .refreshVolumes)
    }

    /// What ejecting a disk image in Finder does.
    @Test("our volume unmounted with the disk gone: detach the rest")
    func oursWithTheDiskGoneDetachesTheRest() {
        #expect(UnmountOutcome.after(isOurVolume: true, isRawDevice: false,
                                     deviceStillAttached: false) == .detachTheRest)
    }

    // MARK: - Asking hdiutil whether the disk is still there

    private func hdiutilInfo(_ root: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    @Test("hdiutil's image list says whether the image is attached")
    func imageListedReadsTheList() throws {
        let info = try hdiutilInfo(["images": [
            ["image-path": "/cache/a/lun0.img",
             "system-entities": [["dev-entry": "/dev/disk8"]]],
            ["image-path": "/other.dmg"],
        ]])
        #expect(UnmountOutcome.imageListed("/cache/a/lun0.img", hdiutilInfo: info) == true)
        #expect(UnmountOutcome.imageListed("/cache/b/lun0.img", hdiutilInfo: info) == false)
    }

    /// Nothing attached at all is an answer too, however `hdiutil` words it:
    /// an empty list, or — not confirmed either way — no `images` key. Were
    /// that "no answer", a Finder eject of the only attached image would
    /// never be noticed.
    @Test("a readable answer with no image listed means the image is not attached")
    func imageListedWithNothingAttached() throws {
        for root: [String: Any] in [["images": []], [:], ["framework": "x"],
                                    ["images": "not a list"]] {
            #expect(UnmountOutcome.imageListed("/cache/a/lun0.img",
                                               hdiutilInfo: try hdiutilInfo(root)) == false)
        }
    }

    /// No answer says nothing either way, so it must not read as "gone".
    @Test("an unreadable hdiutil answer is no answer")
    func imageListedWithoutAnAnswer() throws {
        let array = try PropertyListSerialization.data(
            fromPropertyList: [["image-path": "/cache/a/lun0.img"]], format: .xml, options: 0)
        for info in [Data(), Data("not a plist".utf8), array] {
            #expect(UnmountOutcome.imageListed("/cache/a/lun0.img", hdiutilInfo: info) == nil)
        }
    }

    /// A probe that failed — hdiutil did not run, exited non-zero, or
    /// answered nothing readable — would otherwise detach a disk in use, with
    /// its other volumes and its session, on a mere Unmount.
    @Test("a probe that did not answer counts as the disk still attached")
    func noAnswerIsStillAttached() {
        #expect(UnmountOutcome.deviceStillAttached(imageListed: nil) == true)
        #expect(UnmountOutcome.deviceStillAttached(imageListed: true) == true)
        #expect(UnmountOutcome.deviceStillAttached(imageListed: false) == false)
        #expect(UnmountOutcome.after(isOurVolume: true, isRawDevice: false,
                                     deviceStillAttached: UnmountOutcome.deviceStillAttached(
                                        imageListed: nil)) == .refreshVolumes)
    }

    // MARK: - A disk that went with nothing to say so

    private func detachesTheRest(hadDevice: Bool = true, isRawDevice: Bool = false,
                                 operationInFlight: Bool = false, imageListed: Bool? = false,
                                 deviceNodeExists: Bool = false) -> Bool {
        UnnoticedEject.detachesTheRest(hadDevice: hadDevice, isRawDevice: isRawDevice,
                                       operationInFlight: operationInFlight,
                                       imageListed: imageListed,
                                       deviceNodeExists: deviceNodeExists)
    }

    /// Every volume unmounted in the app, then the disk ejected in Disk
    /// Utility or with `hdiutil detach`; or a Finder eject whose image
    /// detach came after the last look.
    @Test("a disk that had a device and is positively gone has the rest taken down")
    func aDiskPositivelyGoneIsTakenDown() {
        #expect(detachesTheRest())
    }

    @Test("an hdiutil that did not answer, or still lists the image, is no evidence")
    func onlyAnAnswerThatLacksTheImageCounts() {
        #expect(!detachesTheRest(imageListed: nil))
        #expect(!detachesTheRest(imageListed: true))
    }

    /// The device node outliving the image's entry is a list that has not
    /// caught up, or the number taken by another disk: either way not proof.
    @Test("a device node still there keeps it")
    func aDeviceNodeStillThereKeepsIt() {
        #expect(!detachesTheRest(deviceNodeExists: true))
    }

    /// An attach that did not get as far as a device stays for the user's
    /// Detach; one still coming up, or anything else under way on the
    /// target, is left to finish.
    @Test("never one that had no device, or with an operation under way")
    func neverWithoutADeviceOrMidOperation() {
        #expect(!detachesTheRest(hadDevice: false))
        #expect(!detachesTheRest(operationInFlight: true))
    }

    @Test("a raw device is left alone, as the eject handler leaves it")
    func aRawDeviceIsLeftAlone() {
        #expect(!detachesTheRest(isRawDevice: true))
    }
}
