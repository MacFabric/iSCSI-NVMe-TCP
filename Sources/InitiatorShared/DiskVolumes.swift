//
//  DiskVolumes.swift
//
//  The volumes on an attached disk that a person could mount — what the
//  sidebar lists under an attached target, and what Mount and Unmount act
//  on — read from `diskutil`'s own answers. And what the app does when one
//  of them is unmounted.
//

import Foundation

public enum DiskVolumes {
    /// - `list`: output of `diskutil list -plist` (all disks).
    /// - `apfsList`: output of `diskutil apfs list -plist`.
    /// Volumes a person could mount, on `wholeDisk` ("disk8") or on the APFS
    /// container whose physical store is one of its partitions.
    ///
    /// It takes both because neither is enough alone (macOS 27.2.1,
    /// `Tests/InitiatorSharedTests/Fixtures/diskutil/README`): only `list`
    /// has partitions, the container a partition stores and mount points,
    /// and only `apfsList` says which volume is locked and which is system
    /// plumbing. An APFS volume `apfsList` does not describe is not listed,
    /// since a locked one would otherwise be offered Mount as if it were
    /// not. `wholeDisk` may also be the device node, `/dev/disk8`, as
    /// `hdiutil` reports it.
    ///
    /// nil when the listings give no answer for the disk, which is not the
    /// same as a disk with nothing on it: the app then keeps the list it had,
    /// or lists what `hdiutil` reports mounted, rather than say nothing is
    /// mounted. That is `list` unreadable or without the disk, and an APFS
    /// container on the disk with volumes `apfsList` describes none of —
    /// unreadable, or empty because `diskutil apfs list` failed. `diskutil
    /// list -plist` exits 0 with every list empty about one run in 300
    /// (macOS 27.2.1, 2026-11-29): when it runs before storagekitd has
    /// handed it the disks. `apfs list` came back whole in 600 runs.
    public static func volumes(onDisk wholeDisk: String, list: Data, apfsList: Data) -> [VolumeInfo]? {
        guard let root = try? PropertyListSerialization.propertyList(from: list, format: nil)
                as? [String: Any],
              let disks = root["AllDisksAndPartitions"] as? [[String: Any]] else { return nil }
        let whole = wholeDisk.hasPrefix("/dev/") ? String(wholeDisk.dropFirst(5)) : wholeDisk
        // Every attached disk is listed, even a blank one.
        guard let disk = disks.first(where: { $0["DeviceIdentifier"] as? String == whole })
        else { return nil }

        // A file system on the disk itself, as on a LUN with no partition
        // table, or on its partitions.
        let entries = [disk] + (disk["Partitions"] as? [[String: Any]] ?? [])
        var found = entries.compactMap(fileSystemVolume)

        // The volumes of each APFS container stored on it, which `list`
        // files under the container's synthesized disk.
        var described: [String: [String: Any]] = [:]
        for container in LockedAPFSVolumes.containers(onDisk: whole, apfsList: apfsList) {
            for volume in container["Volumes"] as? [[String: Any]] ?? [] {
                if let device = volume["DeviceIdentifier"] as? String { described[device] = volume }
            }
        }
        for container in disks {
            let stores = (container["APFSPhysicalStores"] as? [[String: Any]] ?? [])
                .compactMap { $0["DeviceIdentifier"] as? String }
            guard stores.contains(where: { LockedAPFSVolumes.isOn($0, wholeDisk: whole) })
            else { continue }
            let volumes = container["APFSVolumes"] as? [[String: Any]] ?? []
            // A volume added between the two listings is only left out; a
            // container the APFS listing does not describe at all is no answer.
            guard volumes.isEmpty || volumes.contains(where: {
                ($0["DeviceIdentifier"] as? String).map { described[$0] != nil } ?? false
            }) else { return nil }
            for volume in volumes {
                guard let device = volume["DeviceIdentifier"] as? String,
                      let apfs = described[device],
                      !(apfs["Roles"] as? [String] ?? []).contains(where: plumbingRoles.contains)
                else { continue }
                found.append(VolumeInfo(
                    device: device,
                    name: nonEmpty(volume["VolumeName"]) ?? nonEmpty(apfs["Name"]) ?? device,
                    mountPoint: volume["MountPoint"] as? String,
                    fileSystem: "APFS",
                    isLocked: apfs["Locked"] as? Bool == true,
                    // What macOS files a saved volume password under.
                    volumeUUID: apfs["APFSVolumeUUID"] as? String,
                    // The container's capacity, which its volumes share.
                    sizeBytes: volume["Size"] as? UInt64))
            }
        }
        return found
    }

    /// The roles of APFS volumes that hold the system's own machinery: boot
    /// files, recovery, swap and updates, none of it for a person to mount.
    private static let plumbingRoles: Set<String> = ["Preboot", "Recovery", "VM", "Update"]

    /// Neither listing names a file system, and these are the only
    /// partition types that imply one. `Microsoft Basic Data` is FAT, ExFAT
    /// and NTFS alike, and a whole-disk file system's `Content` is empty.
    private static let fileSystemByPartitionType: [String: String] = ["Apple_HFS": "HFS+"]

    /// A disk or partition entry from `list` that holds a file system, as
    /// a volume. DiskArbitration gives a name, a UUID or a mount point only
    /// to an entry it found a file system on, which leaves out partition
    /// maps, APFS physical stores and blank space. EFI holds a FAT file
    /// system, but it is boot plumbing.
    private static func fileSystemVolume(_ entry: [String: Any]) -> VolumeInfo? {
        guard let device = entry["DeviceIdentifier"] as? String,
              entry["VolumeName"] is String || entry["VolumeUUID"] is String
                || entry["MountPoint"] is String
        else { return nil }
        let content = entry["Content"] as? String ?? ""
        guard content != "EFI" else { return nil }
        return VolumeInfo(
            device: device,
            name: nonEmpty(entry["VolumeName"]) ?? device,
            mountPoint: entry["MountPoint"] as? String,
            fileSystem: fileSystemByPartitionType[content],
            volumeUUID: entry["VolumeUUID"] as? String,
            sizeBytes: entry["Size"] as? UInt64)
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        (value as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// What the app does when a volume is unmounted. An unmount no longer means
/// the disk is going away: Unmount in the toolbar leaves the disk attached,
/// while ejecting a disk image in Finder takes the disk with it, and whether
/// the disk is still there is what tells the two apart.
public enum UnmountOutcome: Equatable, Sendable {
    /// Not ours, or a raw device's volume someone mounted by hand: this app
    /// did not mount it, and unmounting it is no eject of the disk.
    case ignore
    /// The disk is still attached: only its volume list has changed.
    case refreshVolumes
    /// The disk is gone: take down what is underneath it.
    case detachTheRest

    public static func after(isOurVolume: Bool, isRawDevice: Bool,
                             deviceStillAttached: Bool) -> UnmountOutcome {
        guard isOurVolume, !isRawDevice else { return .ignore }
        return deviceStillAttached ? .refreshVolumes : .detachTheRest
    }

    /// Whether `hdiutil info -plist`'s answer lists the image at `path`.
    /// Any property-list dictionary is an answer: one without an `images`
    /// list lists no image, so not this one. nil only for data that is no
    /// property list, or not a dictionary, which says nothing either way.
    public static func imageListed(_ path: String, hdiutilInfo: Data) -> Bool? {
        guard let root = try? PropertyListSerialization.propertyList(from: hdiutilInfo, format: nil)
                as? [String: Any] else { return nil }
        let images = root["images"] as? [[String: Any]] ?? []
        return images.contains { $0["image-path"] as? String == path }
    }

    /// `after`'s `deviceStillAttached`, from `imageListed` — nil also when
    /// `hdiutil` did not run or exited non-zero. Only an image list that was
    /// read and does not hold the image means the disk is gone: a probe that
    /// failed is no evidence, and taking it for one detaches a disk in use,
    /// its other volumes and its session with it, on a mere Unmount.
    public static func deviceStillAttached(imageListed: Bool?) -> Bool {
        imageListed ?? true
    }
}

/// A disk that went with nothing to say so. The eject handler starts only
/// from an unmount notification and asks again 1 s and 3 s after it, which
/// misses two ways a disk goes: every volume unmounted in the app and the
/// disk then ejected in Disk Utility or with `hdiutil detach`, which posts
/// no unmount at all; and a Finder eject whose image detach lands after the
/// last look. Either leaves the FSKit mount and its session up. So
/// `reconcile`, which runs on every return to the front, takes the rest
/// down for an attachment whose disk it has seen go, as the eject handler
/// would have.
public enum UnnoticedEject {
    /// Whether to take down what is left of an attachment `reconcile` is
    /// about to list with no device.
    ///
    /// - `hadDevice`: the list being replaced had a device for it. An
    ///   attach that never got as far as one stays, for the user's Detach.
    /// - `isRawDevice`: left alone, as the eject handler leaves it.
    /// - `operationInFlight`: an attach, a detach or anything else under
    ///   way on it. An attach still coming up is not finished with the image.
    /// - `imageListed`: `UnmountOutcome.imageListed`, nil when `hdiutil` did
    ///   not answer, which is no evidence (`UnmountOutcome.deviceStillAttached`).
    /// - `deviceNodeExists`: whether the device node the list had is still
    ///   there. A node that outlives the image's entry is a list that has not
    ///   caught up, or the number taken by another disk: no proof either way.
    public static func detachesTheRest(hadDevice: Bool, isRawDevice: Bool,
                                       operationInFlight: Bool, imageListed: Bool?,
                                       deviceNodeExists: Bool) -> Bool {
        guard hadDevice, !isRawDevice, !operationInFlight else { return false }
        return !UnmountOutcome.deviceStillAttached(imageListed: imageListed) && !deviceNodeExists
    }
}
