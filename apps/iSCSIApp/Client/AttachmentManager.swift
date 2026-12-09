//
//  AttachmentManager.swift
//  Turning a configured target into a volume in Finder, and back.
//
//  Lives in the app, not the daemon: the whole path is unprivileged and
//  user-context — `mount -F` resolves the module through the *user's*
//  fskit_agent, and a root daemon's lookup goes to fskitd, which holds no
//  third-party modules (docs/backend-a-fskit-notes.md).
//
//  Two layers, and the order matters in both directions:
//
//      iscsi://host[:port]/target/lun  --mount -F-->  ~/Library/Caches/.../<tag>/lun0.img
//      lun0.img  --hdiutil attach-->  /dev/diskN  --DiskArbitration-->  /Volumes/…
//
//  With the `ImageAttachEngine` preference on macOS 27 the middle step is
//  DiskImages2 instead (`attachWithDiskImages2`), which reads lun0.img
//  concurrently; `hdiutil` is the default and the fallback.
//
//  Each volume is then remounted `noatime` (`NoATimeRemount`): on a LUN, an
//  access-time update is a write to the target.
//
//  After that, a volume can be unmounted and mounted again on its own
//  (`unmount`, `mount`) while the disk stays attached. So a volume going away
//  is no longer the disk going away (`UnmountOutcome`).
//

import AppKit
import Foundation
import InitiatorShared
import iSCSIKit
import os

struct Attachment: Identifiable, Equatable, Sendable {
    var id: String { tag }
    let tag: String
    let targetID: String
    /// Where the FSKit volume is mounted; the LUN appears inside as lun0.img.
    let hiddenPath: String
    /// /dev/diskN of the attached raw image, when the image layer is up.
    var device: String?
    /// The volumes on the disk that a person could mount, mounted or not,
    /// as `diskutil` lists them (`DiskVolumes`). Empty while there is no
    /// device.
    var volumes: [VolumeInfo]
    /// Mount points of the disk's volumes whose device nothing could name:
    /// `hdiutil` reports them mounted while `diskutil` could not be read and
    /// the mount table does not have them (`mountedVolumes`). Never rows —
    /// with no device there is nothing Mount or Unmount could name — but
    /// mounted all the same, so they count wherever `volumePaths` does.
    var unidentifiedMountPoints: [String] = []
    /// Where the user's data actually appears. Empty when the LUN is blank,
    /// carries a filesystem macOS will not mount, or has every volume
    /// unmounted.
    var volumePaths: [String] { volumes.compactMap(\.mountPoint) + unidentifiedMountPoints }
    /// The FSKit mount's source URL, kept for an orphan: with no record
    /// behind it, this is the only thing that says what it is.
    var mountSource: String? = nil
    /// Whether the disk's first MiB is all zeros (`PartitionTableProbe.isBlank`),
    /// as read when this app attached it; nil when not read. Only a blank
    /// disk is called "not formatted": one that holds anything else and did
    /// not mount may be data macOS cannot read — ext4, ZFS, a locked volume —
    /// and must never be met with advice to erase it.
    var isBlank: Bool? = nil
    /// Encrypted APFS volumes on the disk that are locked, by name: why a
    /// disk that is neither blank nor unreadable mounted nothing. Asked only
    /// when nothing mounted (`LockedAPFSVolumes`).
    var lockedVolumes: [String] = []
    /// Attached as a raw device (`TargetRecord.attachAsRawDevice`): the
    /// device is the whole of it, and nothing was mounted on purpose.
    var isRawDevice: Bool = false
    /// Which engine serves the device, as `hdiutil info` reports it; nil
    /// while there is no device.
    var engine: ImageAttachEngine? = nil

    /// The disk exists. Whether anything of it is mounted is a separate
    /// question: an attached disk can have every volume unmounted, and is
    /// still attached — for the sidebar, auto-attach, the update guard and
    /// the menu bar alike.
    var isAttached: Bool { device != nil }
    /// Attached to be mounted, with nothing mounted: blank, unreadable,
    /// locked, or every volume unmounted. A raw device mounts nothing on
    /// purpose.
    var mountedNothing: Bool { device != nil && !isRawDevice && volumePaths.isEmpty }
    /// What the sidebar tree is built from (`SidebarTree.build`).
    var summary: AttachmentSummary {
        AttachmentSummary(tag: tag, targetID: targetID,
                          // A target's row takes its title from the record.
                          title: isOrphan ? AppModel.orphanTitle(self) : "",
                          device: device.map(Self.diskIdentifier),
                          isRawDevice: isRawDevice, volumes: volumes)
    }
    /// `disk8` for `/dev/disk8`: a disk as `diskutil`, `DiskVolumes` and
    /// `VolumeInfo` name it.
    static func diskIdentifier(_ node: String) -> String {
        node.hasPrefix("/dev/") ? String(node.dropFirst("/dev/".count)) : node
    }
    /// The device's character node, which is what a hypervisor opens:
    /// `/dev/rdiskN` for `/dev/diskN`.
    var rawDeviceNode: String? {
        device.map { $0.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk") }
    }
    /// Mounted by this app, but no record derives its mount point any more:
    /// the target was edited while attached, or removed. `reconcile` finds
    /// these so they can still be detached.
    var isOrphan: Bool { targetID.isEmpty }

    /// What a detach found still up afterwards.
    struct Layers: Sendable {
        let device: String?
        let volumes: [VolumeInfo]
        /// As `Attachment.unidentifiedMountPoints`.
        let unidentifiedMountPoints: [String]
        let fskitMountPoint: String?

        var volumePaths: [String] { volumes.compactMap(\.mountPoint) + unidentifiedMountPoints }

        var description: String {
            var parts: [String] = []
            if !volumePaths.isEmpty { parts.append(volumePaths.joined(separator: ", ")) }
            if let device { parts.append(device) }
            if fskitMountPoint != nil { parts.append(String(localized: "the volume serving the LUN")) }
            return ListFormatter.localizedString(byJoining: parts)
        }
    }
}

enum DetachError: LocalizedError, Equatable {
    /// A plain unmount or detach was refused — nearly always because
    /// something has a file open on the volume. Carries the tool's own words,
    /// which name the process when `diskutil` knows it.
    case inUse(String)
    /// Teardown ran and something is still up.
    case incomplete(String)

    var errorDescription: String? {
        switch self {
        case .inUse(let detail):
            return String(localized: "The volume is in use, so it was not ejected. \(detail)")
        case .incomplete(let left):
            return String(localized: "Detaching did not finish: \(left) is still attached.")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .inUse:
            return String(localized: "Quit the apps using files on it — Finder windows and Terminal sessions inside it count — and detach again.")
        case .incomplete:
            return String(localized: "Detach again. If the storage device is unreachable, detaching waits for it to answer.")
        }
    }
}

/// Mounting or unmounting one volume of an attached disk went wrong. Each
/// case carries the volume's name.
enum VolumeError: LocalizedError {
    /// The unmount was refused because something has a file open on the
    /// volume. Never forced: the disk stays attached either way, so there is
    /// no layer underneath that forcing would free.
    case inUse(String)
    /// Encrypted and locked, and no password macOS saved for it unlocked it.
    case locked(String)
    /// Anything else, with the tool's own words.
    case failed(String, detail: String)

    var errorDescription: String? {
        switch self {
        case .inUse(let name):
            return String(localized: "“\(name)” is in use, so it was not unmounted.")
        case .locked(let name):
            return String(localized: "“\(name)” is encrypted and locked, and no password saved on this Mac unlocks it.")
        case .failed(let name, let detail):
            return String(localized: "macOS reported a problem with “\(name)”: \(detail)")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .inUse:
            return String(localized: "Quit the apps using files on it — Finder windows and Terminal sessions inside it count — and unmount again.")
        case .locked:
            // Disk Utility asks for the password and can save it in the
            // login keychain, where `EncryptedVolumePassword` finds it.
            return String(localized: "Mount it once in Disk Utility, which asks for its password, and tick “Remember this password in my keychain”. From then on this app unlocks it.")
        case .failed:
            return nil
        }
    }
}

enum AttachmentError: LocalizedError {
    case invalidAddress(String)
    case fskitMountFailed(String, duplicates: [String])
    case noImageServed(String)
    case imageAttachFailed(String)
    /// The same unit is mounted elsewhere already. `ownAccount`: by this
    /// user, under a mount point the record no longer derives.
    case alreadyAttached(at: String, ownAccount: Bool)

    var errorDescription: String? {
        switch self {
        case .invalidAddress(let host):
            return String(localized: "“\(host)” is not an address the target can be reached at.")
        case .fskitMountFailed(let detail, let duplicates):
            if duplicates.isEmpty {
                return String(localized: "Could not serve the LUN as a file: \(detail)")
            }
            // Reached only when the automatic repair did not help; say that.
            return String(localized: "Could not serve the LUN as a file, even after removing \(duplicates.count) stale copy(s) of the filesystem extension. Details: \(detail)")
        case .noImageServed(let path):
            return String(localized: "The filesystem extension mounted but produced no LUN file at \(path).")
        case .imageAttachFailed(let detail):
            return String(localized: "Could not attach the LUN as a disk: \(detail)")
        case .alreadyAttached(_, let ownAccount):
            return ownAccount
                ? String(localized: "This disk is already attached, under the settings the target had before it was edited.")
                : String(localized: "Another account on this Mac has this disk attached.")
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .invalidAddress:
            return String(localized: "Edit the target: enter a host name, an IPv4 address or an IPv6 address, without brackets, and put the port in the Port field.")
        case .fskitMountFailed(_, let duplicates):
            if duplicates.isEmpty {
                return String(localized: "Open Setup in Settings and check that the background service is running and the filesystem extension is enabled.")
            }
            // The extra copies are already gone; a relaunch settles whatever
            // still holds the old registration.
            return String(localized: "The extra copies were removed. Quit and reopen the app, then try again. If a disk image of an older version is still mounted in Finder, eject it first — that is usually where the extra copies come from.")
        case .noImageServed:
            return String(localized: "The connection to the target may have dropped. Try again.")
        case .imageAttachFailed:
            return nil
        case .alreadyAttached(_, let ownAccount):
            return ownAccount
                ? String(localized: "Detach it under Other Attached Disks, then attach again.")
                : String(localized: "Attaching it from two accounts at once would corrupt it. Detach it in that account first.")
        }
    }
}

/// What the attach decided and why, for `/usr/bin/log` — the block size most
/// of all, which nothing else on screen shows.
private let attachLog = Logger(subsystem: "me.herko.iSCSIInitiator.app", category: "attach")

@MainActor
final class AttachmentManager: ObservableObject {
    @Published private(set) var attachments: [Attachment] = []

    /// Bumped by every `attachments` mutation. `reconcile` now suspends between
    /// snapshotting what is mounted and publishing the result (the blocking
    /// `hdiutil info` probe runs off the main actor), and the main actor is free
    /// during that suspension. A `detach` — a Detach tap, or a Finder eject via
    /// `volumeDisappeared` — an `attach`, or a volume refresh that lands in that
    /// window would be clobbered when `reconcile` resumes and overwrites the
    /// whole list, resurrecting a volume the user just removed or dropping one
    /// just added. So `reconcile` captures this on entry and skips its publish
    /// if anyone mutated the list while it was probing; a later
    /// foreground/refresh reconciles again from the settled state.
    /// `refreshVolumes` checks it the same way, and reads again instead.
    private var attachmentsGeneration = 0

    /// Dedicated queue for blocking subprocess I/O (`mount`, `hdiutil`,
    /// `diskutil`, `umount`) so stalled targets never starve Swift's fixed-
    /// width cooperative concurrency thread pool.
    nonisolated private static let subprocessQueue = DispatchQueue(
        label: "me.herko.iSCSIInitiator.app.subprocess",
        qos: .userInitiated,
        attributes: .concurrent
    )

    nonisolated private static func runBlocking<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            subprocessQueue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    nonisolated private static func runBlocking<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            subprocessQueue.async { continuation.resume(returning: work()) }
        }
    }

    private var unmountObserver: NSObjectProtocol?
    private var mountObserver: NSObjectProtocol?

    /// When an unmount leaves the disk attached, the disk may still be on its
    /// way out: a Finder eject unmounts a disk image's volumes before it
    /// detaches the image, and the notification can come in between. So the
    /// disk is asked about again at these times after the notification, and
    /// one gone by then was ejected after all. Two looks, then nothing.
    private static let ejectRechecks: [Duration] = [.seconds(1), .seconds(3)]
    /// The pending second look per attachment tag (`lookAgainForEject`): at
    /// most one, since a newer unmount replaces it.
    private var ejectChecks: [String: Task<Void, Never>] = [:]
    /// Detaches under way, by tag, counted because two can overlap (a Detach
    /// tap and a Finder eject). While one runs it takes the rest down, so
    /// `settle`, the second look and `reconcile` start no other and schedule
    /// no look.
    private var detachesInFlight: [String: Int] = [:]
    /// Attaches under way, by tag. Until one returns, the image can come and
    /// go as part of it (`attachUnmountedIfLocked`, a stale device replaced),
    /// so `reconcile` takes nothing of it down.
    private var attachesInFlight: [String: Int] = [:]

    private func isDetaching(_ tag: String) -> Bool { detachesInFlight[tag] != nil }
    private func isListed(_ tag: String) -> Bool { attachments.contains { $0.tag == tag } }

    private func detachBegan(_ tag: String) { detachesInFlight[tag, default: 0] += 1 }
    private func detachEnded(_ tag: String) {
        let left = (detachesInFlight[tag] ?? 1) - 1
        detachesInFlight[tag] = left > 0 ? left : nil
    }

    init() {
        // A Finder eject takes down the APFS volume and disk image but leaves
        // the FSKit mount — and the iSCSI session behind it — running until
        // noticed; an Unmount leaves the disk attached, and only its volume
        // list changes. NSWorkspace rather than DiskArbitration: "did a volume
        // go away, or come" is exactly what the workspace notifications answer.
        let center = NSWorkspace.shared.notificationCenter
        unmountObserver = center.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            else { return }
            MainActor.assumeIsolated { self?.volumeDisappeared(at: url.path) }
        }
        mountObserver = center.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            else { return }
            MainActor.assumeIsolated { self?.volumeAppeared(at: url.path) }
        }
    }

    /// A volume we put there has gone. That is the disk going only if the
    /// disk went with it: Unmount leaves the disk attached, while ejecting it
    /// in Finder takes the disk image away too (`UnmountOutcome`), sometimes
    /// a moment after this notification (`ejectRechecks`). The app's own
    /// `unmount` lands here as well, and the disk it leaves attached — still
    /// there at every look — is what keeps that from becoming a detach.
    private func volumeDisappeared(at path: String) {
        // Not ours: most notifications are for other disks, and stop here.
        guard let owner = attachments.first(where: { $0.volumePaths.contains(path) })
        else { return }
        let noticed = ContinuousClock.now
        Task { await settle(owner, afterChangeAt: path, unmountNoticedAt: noticed) }
    }

    /// A volume has been mounted. If it is on one of our disks — by Mount
    /// here, by Disk Utility, or by unlocking it — its disk's list changes.
    private func volumeAppeared(at path: String) {
        // Not yet among the mount points the list knows, so matched by its
        // device as well. The mount table does not block.
        let device = Self.mountTable().first { $0.on == path }
            .map { Attachment.diskIdentifier($0.from) }
        guard let owner = attachments.first(where: { attachment in
            attachment.volumePaths.contains(path)
                || attachment.volumes.contains { $0.device == device }
        }) else { return }
        Task { await settle(owner, afterChangeAt: path) }
    }

    /// What a mount or unmount of one of `owner`'s volumes means
    /// (`UnmountOutcome`), done. `unmountNoticedAt`: when an unmount was
    /// noticed; nil for a mount, which needs no second look.
    private func settle(_ owner: Attachment, afterChangeAt path: String,
                        unmountNoticedAt noticed: ContinuousClock.Instant? = nil) async {
        let stillAttached = await Self.isImageAttached(tag: owner.tag)
        // A Detach or a reconcile may have landed while hdiutil ran.
        guard isListed(owner.tag) else { return }
        switch UnmountOutcome.after(isOurVolume: true, isRawDevice: owner.isRawDevice,
                                    deviceStillAttached: stillAttached) {
        case .ignore:
            return
        case .refreshVolumes:
            // The look first: the refresh asks DiskArbitration, which may be
            // busy with the very eject the look is for.
            if let noticed, !isDetaching(owner.tag) {
                lookAgainForEject(of: owner, after: path, noticed: noticed)
            }
            await refreshVolumes(tag: owner.tag)
        case .detachTheRest:
            // Already decided: a pending second look would only detach twice,
            // and so would a second detach beside one already under way.
            ejectChecks.removeValue(forKey: owner.tag)?.cancel()
            guard !isDetaching(owner.tag) else { return }
            await detachTheRest(of: owner, after: "a Finder eject of \(path)")
        }
    }

    /// The second look after an unmount that left the disk attached: at each
    /// of `ejectRechecks` after the notification, the same rule with the
    /// disk asked about again, and `.detachTheRest` the moment it is gone.
    /// Stops when the attachment leaves the list (a Detach, a reconcile),
    /// when a detach of it is under way, or when a newer unmount of it
    /// replaces this look.
    private func lookAgainForEject(of owner: Attachment, after path: String,
                                   noticed: ContinuousClock.Instant) {
        let tag = owner.tag
        ejectChecks.removeValue(forKey: tag)?.cancel()
        ejectChecks[tag] = Task {
            // Replaced: the newer look owns the entry.
            defer { if !Task.isCancelled { ejectChecks[tag] = nil } }
            for offset in Self.ejectRechecks {
                do { try await Task.sleep(until: noticed + offset, clock: .continuous) } catch { return }
                guard isListed(tag), !isDetaching(tag) else { return }
                let stillAttached = await Self.isImageAttached(tag: tag)
                // Asked again: any of these can have changed while hdiutil ran.
                guard !Task.isCancelled, isListed(tag), !isDetaching(tag) else { return }
                switch UnmountOutcome.after(isOurVolume: true, isRawDevice: owner.isRawDevice,
                                            deviceStillAttached: stillAttached) {
                case .ignore:
                    return
                case .refreshVolumes:
                    continue
                case .detachTheRest:
                    attachLog.notice("the disk under \(path, privacy: .private) was gone by the look \(offset.description, privacy: .public) after its unmount: ejected after all")
                    await detachTheRest(of: owner, after: "a Finder eject of \(path)")
                    return
                }
            }
        }
    }

    /// Whether the attachment's disk is still there, for `UnmountOutcome.after`.
    /// Gone only when `hdiutil info` answered and its list lacks the image; no
    /// answer counts as still attached (`UnmountOutcome.deviceStillAttached`),
    /// and is logged. Asked off the main actor, since it is a subprocess.
    private static func isImageAttached(tag: String) async -> Bool {
        let image = hiddenDirectory(tag: tag).appendingPathComponent("lun0.img").path
        let listed = await Task.detached { imageListed(image) }.value
        if listed == nil {
            attachLog.error("hdiutil info gave no answer about \(image, privacy: .public); taking its disk as still attached")
        }
        return UnmountOutcome.deviceStillAttached(imageListed: listed)
    }

    /// `hdiutil info`'s answer about `image`: nil when it did not run, exited
    /// non-zero or said nothing readable (`UnmountOutcome.imageListed`).
    nonisolated private static func imageListed(_ image: String) -> Bool? {
        guard let result = try? run("/usr/bin/hdiutil", ["info", "-plist"]), result.status == 0
        else { return nil }
        return UnmountOutcome.imageListed(image, hdiutilInfo: result.stdout)
    }

    /// The disk under a volume we put there has gone: take down what is left
    /// underneath it. `cause`, for the log: what took the disk.
    private func detachTheRest(of orphan: Attachment, after cause: String) async {
        // detach() tolerates layers already gone, so one path handles both
        // Finder ejects and the Detach button. `performDetach`, not `detach`:
        // this runs inside a second look too, and must not cancel it.
        do {
            try await performDetach(tag: orphan.tag, afterEject: true)
        } catch DetachError.inUse {
            // Forced only once Finder has taken every filesystem on the
            // device down: what refused is the image or the FSKit volume
            // beneath them, which nothing can have a file open on any more.
            // That is the wedged-image case (docs/resilience.md), where a
            // forced detach is the only thing that frees DiskArbitration —
            // and every disk client on the Mac with it.
            guard let left = attachments.first(where: { $0.tag == orphan.tag }),
                  left.volumePaths.isEmpty else {
                attachLog.notice("after \(cause, privacy: .public): skipping forced cleanup of \(orphan.tag, privacy: .public) because the attachment is gone or has mounted volumes")
                return
            }
            attachLog.notice("after \(cause, privacy: .public): forcing the layers beneath it")
            do { try await performDetach(tag: orphan.tag, force: true, afterEject: true) } catch {
                attachLog.error("after \(cause, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        } catch {
            // Left listed, for the Detach button to try again.
            attachLog.error("after \(cause, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// `reconcile` has seen an attachment's disk go with nothing noticed
    /// when it went (`UnnoticedEject`): the rest goes as after a Finder
    /// eject. Counted as a detach from this moment, not from when the task
    /// gets to run, so that nothing — a second reconcile, a notification —
    /// starts another meanwhile.
    private func detachTheRestUnnoticed(_ attachment: Attachment, device: String) {
        let tag = attachment.tag
        detachBegan(tag)
        attachLog.notice("\(device, privacy: .public) of \(tag, privacy: .public) is gone with no unmount noticed: taking down the rest")
        Task {
            defer { detachEnded(tag) }
            await detachTheRest(of: attachment, after: "\(device) went unnoticed")
        }
    }

    /// Unmounts one volume of an attached disk; the disk and its session stay.
    /// Never forced: a volume in use is refused (`VolumeError.inUse`).
    func unmount(_ volume: VolumeInfo, tag: String) async throws {
        let outcome = await Task.detached { Result { try Self.unmountVolume(volume) } }.value
        await refreshVolumes(tag: tag)
        try outcome.get()
    }

    /// Mounts one volume of an attached disk, unlocking it first with the
    /// password macOS saved for it if it is locked (`VolumeError.locked`
    /// when there is none), and remounts it `noatime`.
    func mount(_ volume: VolumeInfo, tag: String) async throws {
        // Off the main actor: `diskutil` blocks, and reading a saved
        // password can wait on the keychain's own prompt.
        let outcome = await Task.detached { Result { try Self.mountVolume(volume) } }.value
        // Either way: an unlock that worked before the mount failed has
        // changed the list too.
        await refreshVolumes(tag: tag)
        try outcome.get()
    }

    /// Re-reads one attachment's volumes from `diskutil` and publishes them.
    ///
    /// Respects `attachmentsGeneration`, but reads again rather than skip:
    /// what landed meanwhile may be a `reconcile` that listed the disk before
    /// this change, and skipping would leave a volume shown mounted after it
    /// went. Three reads are plenty; the next refresh settles anything left.
    ///
    /// A read that gives no answer for the disk (`DiskVolumes.volumes`) is
    /// read again too, within the same three: `diskutil list` now and then
    /// lists no disks at all, and the next run does. When none answers, the
    /// list stays as it was: an empty one would say nothing is mounted, and
    /// a later Finder eject of a volume still mounted could no longer be
    /// matched to its disk.
    private func refreshVolumes(tag: String) async {
        var unanswered: String?
        for _ in 0 ..< 3 {
            guard let attachment = attachments.first(where: { $0.tag == tag }),
                  let device = attachment.device else { return }
            let isRaw = attachment.isRawDevice
            let generation = attachmentsGeneration
            let read = await Task.detached { () -> (volumes: [VolumeInfo], locked: [String])? in
                guard let volumes = Self.volumes(ofDevice: device) else { return nil }
                // By `lockedVolumes`' rule, as `reconcile` reads it.
                return (volumes, isRaw ? [] : Self.lockedVolumes(
                    device: device, ifNoneOf: volumes.compactMap(\.mountPoint)))
            }.value
            guard let read else {
                attachLog.notice("diskutil gave no answer for \(device, privacy: .public)")
                unanswered = device
                continue
            }
            unanswered = nil
            guard generation == attachmentsGeneration else { continue }
            guard let index = attachments.firstIndex(where: { $0.tag == tag }) else { return }
            attachments[index].volumes = read.volumes
            // `diskutil` named every volume this time.
            attachments[index].unidentifiedMountPoints = []
            attachments[index].lockedVolumes = read.locked
            attachmentsGeneration &+= 1
            return
        }
        if let unanswered {
            attachLog.error("diskutil gave no answer for \(unanswered, privacy: .public) in three reads; keeping its volume list as it was")
        }
    }

    /// `unmount`'s blocking half. A refusal is re-asked before it counts, as
    /// in `tearDown`: the volume may have gone anyway.
    nonisolated private static func unmountVolume(_ volume: VolumeInfo) throws {
        let result = try? run("/usr/sbin/diskutil", ["unmount", volume.device])
        guard result?.status != 0, mountPoint(ofVolume: volume.device) != nil else { return }
        let detail = result?.combined ?? String(localized: "diskutil did not run")
        attachLog.notice("could not unmount \(volume.device, privacy: .public): \(detail, privacy: .public)")
        // DiskArbitration words a refusal over open files as a dissent,
        // naming the process when it knows it, or as the kernel's EBUSY.
        if ["dissent", "busy"].contains(where: { detail.localizedCaseInsensitiveContains($0) }) {
            throw VolumeError.inUse(volume.name)
        }
        throw VolumeError.failed(volume.name, detail: detail)
    }

    /// `mount`'s blocking half. A locked volume goes through the attach's own
    /// unlock (`unlockWithSavedPassword`), which mounts it as well.
    nonisolated private static func mountVolume(_ volume: VolumeInfo) throws {
        if volume.isLocked {
            let locked = LockedAPFSVolumes.Volume(name: volume.name, identifier: volume.device,
                                                  uuid: volume.volumeUUID)
            guard unlockWithSavedPassword(locked) else { throw VolumeError.locked(volume.name) }
        }
        // Whatever the unlock did not mount; for a mounted volume, `diskutil`
        // only says so.
        if mountPoint(ofVolume: volume.device) == nil {
            let result = try? run("/usr/sbin/diskutil", ["mount", volume.device])
            if result?.status != 0, mountPoint(ofVolume: volume.device) == nil {
                throw VolumeError.failed(volume.name,
                                         detail: result?.combined ?? String(localized: "diskutil did not run"))
            }
        }
        // Mounted by the time `diskutil` returns; the table can trail by a
        // moment.
        var point = mountPoint(ofVolume: volume.device)
        for _ in 0 ..< 8 where point == nil {
            Thread.sleep(forTimeInterval: 0.25)
            point = mountPoint(ofVolume: volume.device)
        }
        guard let point else {
            attachLog.error("mounted \(volume.device, privacy: .public), but the mount table does not show it; access times left on")
            return
        }
        disableAccessTimes(on: [point])
    }

    /// Where the volume `device` (`disk9s1`) is mounted, from the mount
    /// table, which names it `/dev/disk9s1`: no subprocess, and it cannot
    /// block on a wedged target.
    nonisolated private static func mountPoint(ofVolume device: String) -> String? {
        mountTable().first { $0.from == "/dev/" + device }?.on
    }


    /// Where this user's FSKit mounts go, one directory per `MountpointTag`.
    nonisolated static var cacheRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/me.herko.iSCSIInitiator")
    }

    nonisolated static func hiddenDirectory(tag: String) -> URL {
        cacheRoot.appendingPathComponent(tag)
    }

    func attach(_ target: TargetRecordView) async throws -> Attachment {
        let portal = MountpointTag.portal(host: target.host, port: target.port)
        let tag = MountpointTag.derive(portal: portal, targetIQN: target.targetIQN,
                                       lun: target.lun)
        let hidden = Self.hiddenDirectory(tag: tag)
        let hiddenPath = hidden.path
        let imagePath = hidden.appendingPathComponent("lun0.img").path
        attachesInFlight[tag, default: 0] += 1
        defer {
            let left = (attachesInFlight[tag] ?? 1) - 1
            attachesInFlight[tag] = left > 0 ? left : nil
        }
        let namespaceLock = try await NamespaceWriteLock.acquire(at: hidden)
        defer { withExtendedLifetime(namespaceLock) {} }
        try Task.checkCancellation()
        // `-t iSCSI` is the FSKit module's short name, not a protocol; the
        // scheme only names the protocol for anyone reading the mount table,
        // and the daemon decides from the target name.
        guard let base = MountResourceURL.make(host: target.host, port: target.port,
                                               target: target.targetIQN, lun: target.lun)
        else { throw AttachmentError.invalidAddress(target.host) }
        // Decided before the FSKit mount, because the volume serves the two
        // engines differently (`VolumeIOOptions`) and its mount URL is the only
        // way it can learn which one is coming.
        // A raw device always goes through `hdiutil`: DiskImages2 holds single
        // requests for seconds under a VM's load (issue #4), and a VM is what
        // a raw device is for.
        let raw = !target.mountsVolumes
        let engine: ImageAttachEngine = raw ? .hdiutil : ImageAttachEngine.choose(
            osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            override: UserDefaults.standard.string(forKey: ImageAttachEngine.preferenceKey))
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        if engine == .diskImages2 { components?.queryItems = [ImageAttachEngine.mountQuery] }
        let url = components?.url?.absoluteString ?? base.absoluteString
        let targetID = target.id

        // Before anything is mounted: another mount of this unit — another
        // account's, or this account's own under an address the record has
        // since changed — would make this a second writer on one filesystem.
        // The daemon refuses that too (`DaemonCore.claimedUnits`), but only
        // here can it be said in words the user can act on.
        if let other = AutoAttachRun.otherMount(ofTarget: target.targetIQN, lun: target.lun,
                                                mounts: Self.mountTable(), except: hiddenPath) {
            throw AttachmentError.alreadyAttached(
                at: other.on, ownAccount: other.on.hasPrefix(Self.cacheRoot.path + "/"))
        }

        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)

        // Everything below shells out — `mount -F`, `hdiutil attach` — and each
        // call blocks until the target answers, which is *never* while it is
        // unreachable. Run on `subprocessQueue` so blocking I/O never starves
        // the main actor or Swift's cooperative thread pool.
        let probe: (device: String?, volumes: [String], isBlank: Bool?, locked: [String]) = try await Self.runBlocking {
            // Idempotent: attaching something already attached should report the
            // existing volume, not stack a second mount on the same path.
            let fskitWasMounted = Self.isMounted(hiddenPath)
                var mountedFSKitHere = false
                if !fskitWasMounted {
                    let result = try Self.run("/sbin/mount",
                                              ["-F", "-t", "iSCSI", url, hiddenPath])
                    if result.status != 0 {
                        // "File system named iSCSI not found" is as often "installed
                        // more than once" as "not installed". Prune, retry once, and
                        // only explain if that still fails.
                        let pruned = FSKitRegistrationAudit.pruneDuplicates()
                        var retried: ProcessResult?
                        if !pruned.isEmpty {
                            retried = try? Self.run("/sbin/mount",
                                                    ["-F", "-t", "iSCSI", url, hiddenPath])
                        }
                        if retried?.status != 0 {
                            throw AttachmentError.fskitMountFailed(
                                (retried ?? result).combined, duplicates: pruned)
                        }
                    }
                    mountedFSKitHere = true
                }

                // If we mounted FSKit in this call and fail before producing an
                // attached device, unmount it so we don't leak an invisible
                // FSKit mount and daemon session.
                var succeeded = false
                defer {
                    if mountedFSKitHere, !succeeded,
                       Self.attachedDevice(forImage: imagePath) == nil,
                       Self.isMounted(hiddenPath) {
                        _ = try? Self.run("/sbin/umount", [hiddenPath])
                        if !Self.isMounted(hiddenPath) { rmdir(hiddenPath) }
                    }
                }

                guard FileManager.default.fileExists(atPath: imagePath) else {
                    throw AttachmentError.noImageServed(imagePath)
                }

                switch ImageAttachPlan.decide(fskitWasMounted: fskitWasMounted,
                                              existingDevice: Self.attachedDevice(forImage: imagePath)) {
                case .reuse(let existing) where raw:
                    succeeded = true
                    return (existing, Self.mountPoints(ofDevice: existing), nil, [])
                case .reuse(let existing):
                    let volumes = Self.mountPoints(ofDevice: existing)
                    Self.disableAccessTimes(on: volumes)
                    let after = Self.unlockSavedVolumes(device: existing, volumes: volumes)
                    succeeded = true
                    return (existing, after.volumes, nil, after.locked)
                case .replaceStale(let stale):
                    // Left by a logout that took the FSKit mount down but not the
                    // device; it serves nothing, so forcing it off loses nothing.
                    attachLog.notice("detaching stale \(stale, privacy: .public), left over from an earlier FSKit mount of \(imagePath, privacy: .private)")
                    _ = try? Self.run("/usr/bin/hdiutil", ["detach", stale, "-force"])
                case .attach:
                    break
                }
                // A GPT written with 4096-byte blocks is invisible at DiskImages'
                // default of 512 (GitHub issue #2), and a blank 4Kn LUN should be
                // partitioned at 4096; see PartitionTableProbe. Every other disk
                // gets the default.
                let (blockSize, isBlank, holdsAPFS) = Self.attachBlockSize(image: imagePath, volume: hiddenPath)

                // Nothing mounted, so nothing to unlock and no access times to
                // turn off: whatever is on the disk belongs to its user.
                if raw {
                    let device = try Self.attachRawDevice(image: imagePath, blockSize: blockSize)
                    attachLog.log("attached \(device, privacy: .public) as a raw device, nothing mounted")
                    succeeded = true
                    return (device, [], isBlank, [])
                }

                // A disk with locked volumes stays attached without mounting, so
                // nothing asks for a password the attach could not use; its saved
                // password, if any, unlocks it. DiskImages2 keeps its own attach,
                // unchanged and untested with locked volumes.
                if engine == .hdiutil, holdsAPFS,
                   let device = Self.attachUnmountedIfLocked(image: imagePath, blockSize: blockSize) {
                    let after = Self.unlockSavedVolumes(device: device, volumes: [])
                    succeeded = true
                    return (device, after.volumes, isBlank, after.locked)
                }

                var attached: (device: String?, volumes: [String])?
                if engine == .diskImages2 {
                    do {
                        attached = try Self.attachWithDiskImages2(image: imagePath, blockSize: blockSize)
                    } catch {
                        // Never attach the same image twice: if the newer engine
                        // got as far as a device, that is the attach.
                        if let device = Self.attachedDevice(forImage: imagePath) {
                            attachLog.error("DiskImages2 attach reported \(String(describing: error), privacy: .public), but \(device, privacy: .public) serves the image; using it")
                            attached = (device, Self.waitForVolumes(of: device, image: imagePath))
                        } else {
                            attachLog.error("DiskImages2 attach failed, falling back to hdiutil: \(String(describing: error), privacy: .public)")
                        }
                    }
                }
                let result = try attached ?? Self.attachWithHdiutil(image: imagePath, blockSize: blockSize)
                Self.disableAccessTimes(on: result.volumes)
                let after = Self.unlockSavedVolumes(device: result.device, volumes: result.volumes)
                succeeded = true
                return (result.device, after.volumes, isBlank, after.locked)
        }
        // What the disk ended up as: its engine, and every volume on it that
        // can be mounted and unmounted, mounted or not.
        var served: ImageAttachEngine?
        var volumes: [VolumeInfo] = []
        var unidentified: [String] = []
        if let device = probe.device {
            let (engine, listed) = await Self.runBlocking {
                (Self.attachedEngine(forImage: imagePath), Self.volumes(ofDevice: device))
            }
            served = engine
            if let listed {
                volumes = listed
                // `hdiutil` said where the volumes mounted, and `diskutil` now
                // says what the app shows. They should agree; if not, say so.
                let shown = Set(listed.compactMap(\.mountPoint))
                let unlisted = probe.volumes.filter { !shown.contains($0) }
                if !unlisted.isEmpty {
                    attachLog.error("hdiutil reports \(unlisted.joined(separator: ", "), privacy: .private) mounted, but diskutil lists no volume of \(device, privacy: .public) there")
                }
            } else {
                // Never "nothing mounted" after a mount that worked.
                attachLog.error("diskutil gave no answer for \(device, privacy: .public) after attaching it; listing what hdiutil reports mounted")
                (volumes, unidentified) = Self.mountedVolumes(at: probe.volumes)
            }
        }

        // Recorded before anything else can go wrong: throwing after the
        // layers are up leaves them mounted but invisible — not listed, not
        // detachable.
        let attachment = Attachment(tag: tag, targetID: targetID, hiddenPath: hiddenPath,
                                    device: probe.device, volumes: volumes,
                                    unidentifiedMountPoints: unidentified,
                                    isBlank: probe.isBlank, lockedVolumes: probe.locked,
                                    isRawDevice: raw, engine: served)
        attachments.removeAll { $0.tag == tag }
        attachments.append(attachment)
        attachmentsGeneration &+= 1
        return attachment
    }

    /// Innermost first: the filesystem, then the raw device, then the FSKit
    /// volume that was serving the file underneath it. Detaching the outer
    /// layer while the inner one is live is how a volume gets ripped out from
    /// under a writer.
    ///
    /// Throws unless every layer is verifiably gone, and the list then shows
    /// what is still there rather than what was asked for. This used to
    /// discard every result and always report success, so a volume something
    /// still had open vanished from the app while staying mounted — and target
    /// removal, uninstall and Sparkle, each of which waits on a detach, went
    /// ahead over it.
    ///
    /// - Parameter force: when a plain unmount or detach is refused, force
    ///   it. Forcing takes the volume from whatever has files open on it, so
    ///   only a second, explicit "Force Eject" passes true (`AppModel.detach`);
    ///   everything else stops at `DetachError.inUse`.
    ///
    /// For every caller outside this class — Detach, Remove, Uninstall,
    /// Detach All — so it first cancels the attachment's pending second look,
    /// whatever its outcome: a look that woke after this detach was refused
    /// would find the image gone and force what the user was about to be
    /// asked about. The detach a look or `settle` starts itself goes through
    /// `performDetach` instead, which cancels nothing.
    func detach(tag: String, force: Bool = false) async throws {
        ejectChecks.removeValue(forKey: tag)?.cancel()
        try await performDetach(tag: tag, force: force)
    }

    /// `detach`'s body, without the cancel: `detachTheRest`'s two calls,
    /// so the look running them is not cancelled before its forced retry.
    private func performDetach(tag: String, force: Bool = false, afterEject: Bool = false) async throws {
        detachBegan(tag)
        defer { detachEnded(tag) }
        let hidden = Self.hiddenDirectory(tag: tag)
        let imagePath = hidden.appendingPathComponent("lun0.img").path
        let namespaceLock: NamespaceWriteLock
        if afterEject {
            guard let cleanupLock = try await NamespaceWriteLock.acquireForEjectCleanup(at: hidden, imageListed: {
                await Task.detached { Self.imageListed(imagePath) }.value
            }) else {
                attachLog.notice("skipping eject cleanup of \(tag, privacy: .public): hdiutil still lists \(imagePath, privacy: .public)")
                return
            }
            namespaceLock = cleanupLock
        } else {
            namespaceLock = try await NamespaceWriteLock.acquire(at: hidden)
        }
        defer { withExtendedLifetime(namespaceLock) {} }
        try Task.checkCancellation()
        let hiddenPath = hidden.path

        // The teardown blocks on `subprocessQueue` so it never blocks the main
        // actor or Swift's cooperative pool. `namespaceLock` above already
        // holds the shared advisory flock for `hidden`.
        let (failure, left) = await Self.runBlocking { () -> (DetachError?, Attachment.Layers?) in
            let failure = Self.tearDown(image: imagePath, mountPoint: hiddenPath, force: force)
            return (failure, Self.layers(image: imagePath, mountPoint: hiddenPath))
        }

        if let left {
            // Something is still up: keep it listed — and detachable — as it is.
            if let index = attachments.firstIndex(where: { $0.tag == tag }) {
                attachments[index].device = left.device
                attachments[index].volumes = left.volumes
                attachments[index].unidentifiedMountPoints = left.unidentifiedMountPoints
            }
        } else {
            attachments.removeAll { $0.tag == tag }
        }
        attachmentsGeneration &+= 1

        if let failure { throw failure }
        if let left { throw DetachError.incomplete(left.description) }
    }

    /// The teardown itself, each step checked. A step that fails is re-asked
    /// before it counts: the layer may have gone anyway — a Finder eject
    /// racing ours — and that is success, not refusal.
    nonisolated private static func tearDown(image: String, mountPoint: String,
                                             force: Bool) -> DetachError? {
        // Ask hdiutil which device is backed by *this* image: disk numbers
        // are reused, and detaching a stale one ejects somebody else's disk.
        if let device = attachedDevice(forImage: image) {
            let unmounted = try? run("/usr/sbin/diskutil", ["unmountDisk", device])
            if unmounted?.status != 0, !force, attachedDevice(forImage: image) != nil {
                return .inUse(unmounted?.combined ?? String(localized: "diskutil did not run"))
            }
            let detached = try? run("/usr/bin/hdiutil", ["detach", device])
            if detached?.status != 0, attachedDevice(forImage: image) != nil {
                guard force else { return .inUse(detached?.combined ?? String(localized: "hdiutil did not run")) }
                _ = try? run("/usr/bin/hdiutil", ["detach", device, "-force"])
            }
        }
        if isMounted(mountPoint) {
            let unmounted = try? run("/sbin/umount", [mountPoint])
            if unmounted?.status != 0, isMounted(mountPoint) {
                guard force else { return .inUse(unmounted?.combined ?? String(localized: "umount did not run")) }
                _ = try? run("/sbin/umount", ["-f", mountPoint])
            }
        }
        // `rmdir`, never `removeItem`: that recurses, and through a mount
        // point still up it would be deleting inside the LUN. An empty
        // directory is all that should be left; anything else stays.
        if !isMounted(mountPoint) { rmdir(mountPoint) }
        return nil
    }

    /// What of an attachment is still up, or nil when nothing is.
    nonisolated private static func layers(image: String, mountPoint: String) -> Attachment.Layers? {
        let device = attachedDevice(forImage: image)
        let fskitMounted = isMounted(mountPoint)
        guard device != nil || fskitMounted else { return nil }
        let contents: (volumes: [VolumeInfo], unidentified: [String]) =
            device.map { volumesOrMounted(ofDevice: $0) } ?? ([], [])
        return Attachment.Layers(device: device, volumes: contents.volumes,
                                 unidentifiedMountPoints: contents.unidentified,
                                 fskitMountPoint: fskitMounted ? mountPoint : nil)
    }

    /// Rebuild the list from what is actually mounted.
    ///
    /// Runs at launch and whenever the app returns to the foreground, because
    /// the user can eject in Finder and nothing tells us.
    ///
    /// An attachment whose disk it finds gone with nothing noticed when it
    /// went has the rest taken down as the eject handler would have
    /// (`UnnoticedEject`): only one the list had a device for, never a raw
    /// device, and never while anything is under way on it — a detach, an
    /// attach of its own, or what `operationsInFlight` names: target ids and
    /// orphan tags with an operation in flight (`AppModel.busy`).
    func reconcile(targets: [TargetRecordView], operationsInFlight: Set<String>) async {
        // Two phases, split by what can block. Resolving tags and asking
        // `getmntinfo(MNT_NOWAIT)` whether our mount points exist touches no
        // filesystem, so it stays on the main actor. Probing each attachment
        // shells out to `hdiutil info`, which blocks for as long as a wedged
        // disk image takes to answer — which is *forever* while its NVMe/TCP
        // or iSCSI target is unreachable. Running that inline on `@MainActor`
        // beach-balled the whole app for the 15 minutes a dead NAS took to be
        // noticed on 2026-09-11. So the blocking half runs off the main actor
        // and only the result is published back on it. `Candidate` and
        // `Attachment` are `Sendable`, so nothing non-Sendable crosses.
        //
        // Bump-and-capture the generation around the suspension so a `detach`
        // or `attach` that lands while `hdiutil info` runs is not overwritten
        // by our stale snapshot (see `attachmentsGeneration`).
        attachmentsGeneration &+= 1
        let generation = attachmentsGeneration
        struct Candidate: Sendable {
            let tag: String, targetID: String, hiddenPath: String, imagePath: String
            var source: String? = nil
            var isRawDevice = false
        }
        var recordMountPoints: Set<String> = []
        var candidates: [Candidate] = targets.compactMap { target in
            let portal = MountpointTag.portal(host: target.host, port: target.port)
            let tag = MountpointTag.derive(portal: portal, targetIQN: target.targetIQN,
                                           lun: target.lun)
            let hidden = Self.hiddenDirectory(tag: tag)
            recordMountPoints.insert(hidden.path)
            guard Self.isMounted(hidden.path) else { return nil }
            return Candidate(tag: tag, targetID: target.id, hiddenPath: hidden.path,
                             imagePath: hidden.appendingPathComponent("lun0.img").path,
                             isRawDevice: !target.mountsVolumes)
        }
        // Orphans: this app's FSKit mounts that no record derives any more —
        // the target was edited while attached (its tag hashes the address,
        // name and unit) or removed. Listed, so they can be detached; before,
        // they stayed mounted with nothing in the app that could reach them.
        let root = Self.cacheRoot.path + "/"
        for entry in Self.mountTable() where entry.on.hasPrefix(root)
            && !recordMountPoints.contains(entry.on)
            && !entry.on.dropFirst(root.count).contains("/")
            && AutoAttachRun.mountedUnit(entry.from) != nil {
            candidates.append(Candidate(
                tag: String(entry.on.dropFirst(root.count)), targetID: "",
                hiddenPath: entry.on, imagePath: entry.on + "/lun0.img", source: entry.from))
        }
        let probes = candidates
        // The devices the list being replaced has. One of them missing from
        // this probe is asked about again below, for `UnnoticedEject`.
        let hadDevices = Dictionary(attachments.compactMap { attachment in
            attachment.device.map { (attachment.tag, $0) }
        }, uniquingKeysWith: { first, _ in first })
        struct Vanished: Sendable { let device: String, imageListed: Bool?, nodeExists: Bool }
        let (found, vanished) = await Self.runBlocking { () -> ([Attachment], [String: Vanished]) in
            let devices = probes.map { Self.attachedDevice(forImage: $0.imagePath) }
            // One pair of `diskutil` listings serves every disk.
            let listings = devices.contains { $0 != nil } ? Self.diskListings() : nil
            if listings == nil, devices.contains(where: { $0 != nil }) {
                attachLog.error("diskutil could not be read; listing what hdiutil reports mounted")
            }
            // `attachedDevice` reads a failed `hdiutil` as no device, so a
            // device it no longer finds is asked about in three values: only
            // an answer that lacks the image is evidence it went.
            var vanished: [String: Vanished] = [:]
            for (candidate, device) in zip(probes, devices) where device == nil {
                guard let had = hadDevices[candidate.tag] else { continue }
                vanished[candidate.tag] = Vanished(
                    device: had, imageListed: Self.imageListed(candidate.imagePath),
                    nodeExists: FileManager.default.fileExists(atPath: had))
            }
            let found = zip(probes, devices).map { candidate, device -> Attachment in
                let contents: (volumes: [VolumeInfo], unidentified: [String]) =
                    device.map { Self.volumesOrMounted(ofDevice: $0, in: listings) } ?? ([], [])
                return Attachment(
                    tag: candidate.tag, targetID: candidate.targetID,
                    hiddenPath: candidate.hiddenPath, device: device,
                    volumes: contents.volumes,
                    unidentifiedMountPoints: contents.unidentified,
                    mountSource: candidate.source,
                    lockedVolumes: candidate.isRawDevice ? [] : Self.lockedVolumes(
                        device: device,
                        ifNoneOf: contents.volumes.compactMap(\.mountPoint) + contents.unidentified),
                    isRawDevice: candidate.isRawDevice,
                    engine: device == nil ? nil : Self.attachedEngine(forImage: candidate.imagePath))
            }
            return (found, vanished)
        }
        // Someone mutated the list while we were probing (a detach, an attach,
        // or a newer reconcile). Their state is fresher than ours; leave it,
        // and what this probe saw go with it.
        guard generation == attachmentsGeneration else { return }
        let replaced = attachments
        attachments = found
        for attachment in found {
            guard let seen = vanished[attachment.tag],
                  let before = replaced.first(where: { $0.tag == attachment.tag }) else { continue }
            let busy = isDetaching(attachment.tag) || attachesInFlight[attachment.tag] != nil
                || operationsInFlight.contains(attachment.tag)
                || (!attachment.targetID.isEmpty && operationsInFlight.contains(attachment.targetID))
            if UnnoticedEject.detachesTheRest(
                hadDevice: before.device != nil,
                isRawDevice: before.isRawDevice || attachment.isRawDevice,
                operationInFlight: busy, imageListed: seen.imageListed,
                deviceNodeExists: seen.nodeExists) {
                detachTheRestUnnoticed(attachment, device: seen.device)
            }
        }
    }

    // MARK: - Asking the system

    /// The `-blocksize` for this image, from its first MiB — one read,
    /// through FSKit to the target like the attach that follows — and the
    /// LUN's block size, which the FSKit volume reports as its own (statfs
    /// `f_bsize`, iSCSIFSExtension `volumeStatistics`). nil if either read
    /// fails, which leaves the attach exactly as it was. The same read says
    /// whether the disk is blank; nil when it could not be read.
    nonisolated private static func attachBlockSize(
        image: String, volume: String
    ) -> (blockSize: Int?, isBlank: Bool?, holdsAPFS: Bool) {
        guard let handle = FileHandle(forReadingAtPath: image) else { return (nil, nil, false) }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: PartitionTableProbe.prefixLength) else {
            return (nil, nil, false)
        }
        var stats = statfs()
        let lunBlockSize = statfs(volume, &stats) == 0 ? Int(stats.f_bsize) : nil
        let chosen = PartitionTableProbe.attachBlockSize(prefix: prefix, lunBlockSize: lunBlockSize)
        let isBlank = PartitionTableProbe.isBlank(prefix)
        attachLog.log("""
            block size: read \(prefix.count, privacy: .public) bytes, \
            GPT at \(PartitionTableProbe.gptBlockSize(prefix: prefix).map(String.init) ?? "none", privacy: .public), \
            LUN \(lunBlockSize.map(String.init) ?? "unknown", privacy: .public), \
            blank \(isBlank, privacy: .public) → \
            \(chosen.map { "-blocksize \($0)" } ?? "default", privacy: .public)
            """)
        return (chosen, isBlank, PartitionTableProbe.holdsAPFS(prefix: prefix))
    }

    /// For a disk holding APFS, ahead of the attach that mounts: attach it
    /// without mounting and look for locked volumes. With none, detach and
    /// return nil, and the usual attach goes ahead as it always has. With
    /// some, keep this attach and return its device.
    ///
    /// The usual attach asks DiskArbitration to mount everything, and for a
    /// disk whose only volumes are locked that goes wrong twice. `hdiutil`
    /// fails with "no mountable file systems" and ejects the disk within
    /// milliseconds. And macOS's APFSUserAgent, woken by the failed mount,
    /// looks for a saved password and then puts up its prompt for the disk
    /// that is already gone, so a password entered there can only fail ("The
    /// disk can't be unlocked"). `-mount optional` changes neither (macOS
    /// 26.7.2, 2026-11-09). A `-nomount` attach wakes nothing.
    nonisolated private static func attachUnmountedIfLocked(image: String, blockSize: Int?) -> String? {
        var arguments = ["attach", "-imagekey", "diskimage-class=CRawDiskImage", "-noverify",
                         "-plist", "-nomount"]
        if let blockSize { arguments += ["-blocksize", String(blockSize)] }
        arguments.append(image)
        guard let result = try? run("/usr/bin/hdiutil", arguments), result.status == 0,
              let device = parseAttachPlist(result.stdout).device else { return nil }
        // APFS lists the container a moment after the device appears; until
        // it does, an empty answer means nothing.
        var locked: [LockedAPFSVolumes.Volume] = []
        for _ in 0 ..< 12 {
            if let listing = try? run("/usr/sbin/diskutil", ["apfs", "list", "-plist"]),
               listing.status == 0,
               LockedAPFSVolumes.hasContainer(onDisk: device, apfsList: listing.stdout) {
                locked = LockedAPFSVolumes.find(onDisk: device, apfsList: listing.stdout)
                break
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        if !locked.isEmpty { return device }
        if let detached = try? run("/usr/bin/hdiutil", ["detach", device]), detached.status == 0 {
            return nil
        }
        // Never attach the same image twice: if this one will not go, it is
        // the attach, with nothing mounted.
        attachLog.error("could not detach \(device, privacy: .public) after looking for locked volumes; keeping it, unmounted")
        return device
    }

    /// A raw device: attached with `-nomount`, so DiskArbitration mounts
    /// nothing and wakes nothing, whatever the disk holds. `hdiutil` gives the
    /// device nodes to the account that attached, so a hypervisor running as
    /// that account opens `/dev/rdiskN` without root.
    nonisolated private static func attachRawDevice(image: String, blockSize: Int?) throws -> String {
        var arguments = ["attach", "-imagekey", "diskimage-class=CRawDiskImage", "-noverify",
                         "-plist", "-nomount"]
        if let blockSize { arguments += ["-blocksize", String(blockSize)] }
        arguments.append(image)
        let result = try run("/usr/bin/hdiutil", arguments)
        guard result.status == 0, let device = parseAttachPlist(result.stdout).device else {
            throw AttachmentError.imageAttachFailed(result.combined)
        }
        return device
    }

    /// The DiskImages engine, as every release before macOS 27 did it.
    /// -noverify: a raw LUN has no checksum, and verification would read the
    /// whole device over the network first.
    nonisolated private static func attachWithHdiutil(
        image: String, blockSize: Int?
    ) throws -> (device: String?, volumes: [String]) {
        var common = ["attach", "-imagekey", "diskimage-class=CRawDiskImage", "-noverify", "-plist"]
        if let blockSize { common += ["-blocksize", String(blockSize)] }
        common.append(image)
        var result = try run("/usr/bin/hdiutil", common)
        if result.status != 0 {
            // "No mountable file systems" is a *new* LUN, not a broken
            // attach; re-attach -nomount so Disk Utility has a device.
            let bare = try run("/usr/bin/hdiutil", common + ["-nomount"])
            guard bare.status == 0 else {
                throw AttachmentError.imageAttachFailed(result.combined)
            }
            result = bare
        }
        return parseAttachPlist(result.stdout)
    }

    /// The DiskImages2 engine (`ImageAttachEngine`): concurrent reads, and on
    /// macOS 27 the FSKit volume grants write-through so its page cache never
    /// holds a write the target has not acknowledged.
    ///
    /// `diskutil image attach` for the default block size; DiskImages2's own
    /// attach for any other, since `diskutil` has no block-size option. Both
    /// with auto-mount, which mounts what `hdiutil attach` would — and leaves
    /// an EFI partition alone, where `diskutil mountDisk` mounts it (measured
    /// 2026-10-31) — and simply attaches an image with nothing mountable.
    /// Throws when nothing got attached; the caller then uses `hdiutil`.
    nonisolated private static func attachWithDiskImages2(
        image: String, blockSize: Int?
    ) throws -> (device: String?, volumes: [String]) {
        var reported: String?
        if let blockSize {
            reported = try DiskImages2Attach.attach(image: URL(fileURLWithPath: image),
                                                    blockSize: blockSize, autoMount: true)
        } else {
            let result = try run("/usr/sbin/diskutil",
                                 ["image", "attach", "--mountPolicy", "autoMount", "--plist", image])
            guard result.status == 0 else { throw AttachmentError.imageAttachFailed(result.combined) }
            reported = parseAttachPlist(result.stdout).device
        }
        // The device as `hdiutil info` sees it, which is what reuse and detach
        // ask too, so all three agree on which disk this image is. `diskutil`
        // and DiskImages2 name it without "/dev/".
        let fallback = reported.map { $0.hasPrefix("/dev/") ? $0 : "/dev/\($0)" }
        guard let device = attachedDevice(forImage: image) ?? fallback else {
            throw AttachmentError.imageAttachFailed(String(localized: "DiskImages2 attached nothing for \(image)"))
        }
        attachLog.log("""
            attached \(device, privacy: .public) with DiskImages2\
            \(blockSize.map { " at \($0)-byte blocks" } ?? "", privacy: .public)
            """)
        return (device, waitForVolumes(of: device, image: image))
    }

    /// The device's mount points, giving auto-mount up to five seconds to
    /// finish. An image whose only entity is the whole disk has nothing to
    /// mount (a blank LUN) and returns at once.
    nonisolated private static func waitForVolumes(of device: String, image: String) -> [String] {
        let deadline = Date().addingTimeInterval(5)
        repeat {
            let points = mountPoints(ofDevice: device)
            if !points.isEmpty || !hasPartitions(image: image) { return points }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return mountPoints(ofDevice: device)
    }

    /// Whether `hdiutil info` lists anything under this image besides the
    /// whole disk.
    nonisolated private static func hasPartitions(image: String) -> Bool {
        guard let result = try? run("/usr/bin/hdiutil", ["info", "-plist"]),
              result.status == 0,
              let plist = try? PropertyListSerialization.propertyList(
                from: result.stdout, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]],
              let entry = images.first(where: { $0["image-path"] as? String == image }),
              let entities = entry["system-entities"] as? [[String: Any]]
        else { return false }
        return entities.count > 1
    }

    /// The locked encrypted volumes on `device`, when nothing of it mounted.
    /// `diskutil apfs list` reads container metadata already in memory, so it
    /// does not wait on the target; and it only runs when there is something
    /// to explain.
    nonisolated private static func lockedVolumes(device: String?, ifNoneOf volumes: [String]) -> [String] {
        guard let device, volumes.isEmpty else { return [] }
        let locked = lockedAPFSVolumes(onDevice: device).map(\.name)
        if !locked.isEmpty {
            attachLog.log("\(device, privacy: .public) holds locked encrypted volumes: \(locked.joined(separator: ", "), privacy: .private)")
        }
        return locked
    }

    nonisolated private static func lockedAPFSVolumes(onDevice device: String) -> [LockedAPFSVolumes.Volume] {
        guard let result = try? run("/usr/sbin/diskutil", ["apfs", "list", "-plist"]),
              result.status == 0 else { return [] }
        return LockedAPFSVolumes.find(onDisk: device, apfsList: result.stdout)
    }

    /// An attach's last step when nothing of the disk mounted: unlock each
    /// locked encrypted volume whose password macOS saved in the keychain
    /// (`EncryptedVolumePassword`), then report what is mounted and what is
    /// still locked, with the same rule as `lockedVolumes`: locked volumes
    /// are only reported while nothing mounted.
    ///
    /// Best effort, and silent. No saved password, a denied keychain prompt,
    /// a wrong password or a volume that will not mount leaves that volume
    /// locked and is only logged; the attach itself has succeeded either way.
    nonisolated private static func unlockSavedVolumes(
        device: String?, volumes: [String]
    ) -> (volumes: [String], locked: [String]) {
        guard let device, volumes.isEmpty else { return (volumes, []) }
        let locked = lockedAPFSVolumes(onDevice: device)
        guard !locked.isEmpty else { return (volumes, []) }
        var unlockedAny = false
        for volume in locked {
            if unlockWithSavedPassword(volume) { unlockedAny = true }
        }
        guard unlockedAny else {
            let names = locked.map(\.name)
            attachLog.log("\(device, privacy: .public) holds locked encrypted volumes: \(names.joined(separator: ", "), privacy: .private)")
            return (volumes, names)
        }
        // `diskutil` has mounted it by the time it returns; hdiutil's view of
        // the mount can trail by a moment.
        var mounted = mountPoints(ofDevice: device)
        for _ in 0 ..< 8 where mounted.isEmpty {
            Thread.sleep(forTimeInterval: 0.25)
            mounted = mountPoints(ofDevice: device)
        }
        disableAccessTimes(on: mounted)
        return (mounted, lockedVolumes(device: device, ifNoneOf: mounted))
    }

    /// Unlocks one locked encrypted volume with the password macOS saved for
    /// it, which mounts it as well. False when there is no saved password or
    /// it did not unlock; both are only logged. The attach's unlock and
    /// Mount's.
    nonisolated private static func unlockWithSavedPassword(_ volume: LockedAPFSVolumes.Volume) -> Bool {
        guard volume.identifier.range(of: #"^disk\d+s\d+$"#, options: .regularExpression) != nil,
              let uuid = volume.uuid,
              var password = EncryptedVolumePassword.saved(forVolumeUUID: uuid) else { return false }
        defer {
            password.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        // Unprivileged, and it mounts the volume as well (0.28 s on the
        // 26 VM). On stdin, so the password is in no argument list.
        let result = try? run("/usr/sbin/diskutil",
                              ["apfs", "unlockVolume", volume.identifier, "-stdinpassphrase"],
                              input: password)
        if result?.status == 0 {
            attachLog.log("unlocked \(volume.name, privacy: .private) (\(volume.identifier, privacy: .public)) with its saved password")
            return true
        }
        attachLog.notice("could not unlock \(volume.name, privacy: .private) with its saved password: \(result?.combined ?? "diskutil did not run", privacy: .public)")
        return false
    }

    /// `diskutil list -plist` and `diskutil apfs list -plist`, which
    /// `DiskVolumes` reads together; read once, they serve any number of
    /// disks. nil when the first cannot be read. The APFS listing is empty
    /// when it cannot be: a disk without APFS needs none, and `DiskVolumes`
    /// then lists no APFS volume rather than guess whether one is locked.
    nonisolated private static func diskListings() -> (list: Data, apfs: Data)? {
        guard let list = try? run("/usr/sbin/diskutil", ["list", "-plist"]), list.status == 0
        else { return nil }
        let apfs = (try? run("/usr/sbin/diskutil", ["apfs", "list", "-plist"]))
            .flatMap { $0.status == 0 ? $0.stdout : nil }
        return (list.stdout, apfs ?? Data())
    }

    /// The volumes on `device` (`/dev/diskN`) a person could mount, mounted
    /// or not. nil when `diskutil` could not be read or gave no answer for
    /// the disk (`DiskVolumes.volumes`), which is not the same as a disk
    /// with nothing on it.
    nonisolated private static func volumes(ofDevice device: String,
                                            in listings: (list: Data, apfs: Data)?) -> [VolumeInfo]? {
        guard let listings else { return nil }
        return DiskVolumes.volumes(onDisk: Attachment.diskIdentifier(device),
                                   list: listings.list, apfsList: listings.apfs)
    }

    nonisolated private static func volumes(ofDevice device: String) -> [VolumeInfo]? {
        volumes(ofDevice: device, in: diskListings())
    }

    /// `volumes(ofDevice:in:)`, or when `diskutil` gives no answer for the
    /// disk, what `hdiutil` reports mounted (`mountedVolumes`), so that one
    /// failed read does not make a mounted volume look like none — to the
    /// check before a forced detach above all. A mounted volume whose device
    /// cannot be named comes back among `unidentified`, not as a volume.
    /// When `hdiutil` cannot be read either, both are empty: no answer,
    /// which reads exactly like nothing mounted, and the check before a
    /// forced detach cannot tell the two apart.
    nonisolated private static func volumesOrMounted(
        ofDevice device: String, in listings: (list: Data, apfs: Data)?
    ) -> (volumes: [VolumeInfo], unidentified: [String]) {
        if let listed = volumes(ofDevice: device, in: listings) { return (listed, []) }
        // `reconcile` logs a listing it could not read at all; this is one
        // that was read and had no answer for the disk.
        if listings != nil {
            attachLog.error("diskutil gave no answer for \(device, privacy: .public); listing what hdiutil reports mounted")
        }
        return mountedVolumes(at: mountPoints(ofDevice: device))
    }

    nonisolated private static func volumesOrMounted(
        ofDevice device: String
    ) -> (volumes: [VolumeInfo], unidentified: [String]) {
        volumesOrMounted(ofDevice: device, in: diskListings())
    }

    /// Mounted volumes from their mount points alone, for when `diskutil`
    /// cannot be read. The device comes from the mount table (`disk9s1` for
    /// `/dev/disk9s1`), and the name is the mount point's last component. A
    /// mount point the table does not have is no volume — Unmount would have
    /// no device to name, and an empty one would collide as a row's id —
    /// and comes back alone, in `unidentified`, since it is still mounted.
    /// What is not mounted cannot be known this way, and is left out until
    /// the next read.
    nonisolated private static func mountedVolumes(
        at paths: [String]
    ) -> (volumes: [VolumeInfo], unidentified: [String]) {
        let table = mountTable()
        var volumes: [VolumeInfo] = []
        var unidentified: [String] = []
        for path in paths {
            guard let node = table.first(where: { $0.on == path && $0.from.hasPrefix("/dev/") })?.from
            else {
                unidentified.append(path)
                continue
            }
            volumes.append(VolumeInfo(device: Attachment.diskIdentifier(node),
                                      name: URL(fileURLWithPath: path).lastPathComponent,
                                      mountPoint: path))
        }
        return (volumes, unidentified)
    }

    nonisolated private static func isMounted(_ path: String) -> Bool {
        mountTable().contains { $0.on == path }
    }

    /// Remount each volume `noatime`, keeping its other options
    /// (`NoATimeRemount` says why both halves matter). Best effort: a volume
    /// that refuses keeps its access times and the attach still succeeds —
    /// this saves metadata writes, it is not what makes the volume usable.
    /// Runs on the attach's detached task, so a slow remount blocks nothing.
    nonisolated private static func disableAccessTimes(on volumes: [String]) {
        for path in volumes {
            var info = statfs()
            guard statfs(path, &info) == 0,
                  let options = NoATimeRemount.options(forMountFlags: info.f_flags)
            else { continue }
            let result = try? run("/sbin/mount", ["-u", "-o", options, path])
            if result?.status == 0 {
                attachLog.log("remounted \(path, privacy: .private) with \(options, privacy: .public)")
            } else {
                attachLog.error("""
                    could not remount \(path, privacy: .private) noatime: \
                    \(result?.combined ?? "mount did not run", privacy: .public)
                    """)
            }
        }
    }

    /// Every mount on this Mac, every user's. getmntinfo: no subprocess, no
    /// locale, no substring false matches, and `MNT_NOWAIT`, so it cannot
    /// block on a wedged target.
    ///
    /// The `_r_np` form, with a buffer of our own: plain `getmntinfo` returns
    /// one static buffer that the next call may free, and the attach-at-login
    /// run reads the table on the main actor while attach and detach read it
    /// on detached tasks.
    nonisolated static func mountTable() -> [MountTableEntry] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard let buffer else { return [] }
        defer { free(buffer) }
        guard count > 0 else { return [] }
        return (0..<Int(count)).map { index in
            var entry = buffer[index]
            return MountTableEntry(from: cString(&entry.f_mntfromname),
                                   on: cString(&entry.f_mntonname),
                                   isFSKit: entry.f_flags_ext & UInt32(MNT_EXT_FSKIT) != 0)
        }
    }

    nonisolated private static func cString<T>(_ field: inout T) -> String {
        withUnsafeBytes(of: &field) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }

    /// Which /dev/diskN is serving a given image, according to hdiutil.
    nonisolated private static func attachedDevice(forImage path: String) -> String? {
        guard let result = try? run("/usr/bin/hdiutil", ["info", "-plist"]),
              result.status == 0,
              let plist = try? PropertyListSerialization.propertyList(
                from: result.stdout, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return nil }

        for image in images where image["image-path"] as? String == path {
            guard let entities = image["system-entities"] as? [[String: Any]] else { continue }
            // The whole-disk entry, not a partition: detaching needs the parent.
            for entity in entities {
                if let dev = entity["dev-entry"] as? String,
                   dev.range(of: #"^/dev/disk\d+$"#, options: .regularExpression) != nil {
                    return dev
                }
            }
        }
        return nil
    }

    /// Which engine serves the image, from the same `hdiutil info`, which
    /// lists DiskImages2's images too. nil when the image is not attached.
    nonisolated private static func attachedEngine(forImage path: String) -> ImageAttachEngine? {
        guard let result = try? run("/usr/bin/hdiutil", ["info", "-plist"]),
              result.status == 0,
              let plist = try? PropertyListSerialization.propertyList(
                from: result.stdout, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]],
              let image = images.first(where: { $0["image-path"] as? String == path })
        else { return nil }
        return ImageAttachEngine.serving(hdiutilInfoImage: image)
    }

    /// Where a device's filesystems are mounted. Asks hdiutil, not
    /// `mount | grep`: APFS mounts a *synthesized* container under a different
    /// disk number, so device-number matching reports healthy volumes as
    /// unmounted.
    nonisolated private static func mountPoints(ofDevice device: String) -> [String] {
        guard let result = try? run("/usr/bin/hdiutil", ["info", "-plist"]),
              result.status == 0,
              let plist = try? PropertyListSerialization.propertyList(
                from: result.stdout, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else { return [] }

        var points: [String] = []
        for image in images {
            guard let entities = image["system-entities"] as? [[String: Any]] else { continue }
            guard entities.contains(where: { ($0["dev-entry"] as? String) == device })
            else { continue }
            for entity in entities {
                if let point = entity["mount-point"] as? String, !point.isEmpty {
                    points.append(point)
                }
            }
        }
        return points
    }

    /// Parse `hdiutil attach -plist` or `diskutil image attach --plist`; the
    /// latter names devices without "/dev/".
    nonisolated private static func parseAttachPlist(_ data: Data) -> (device: String?, volumes: [String]) {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]]
        else { return (nil, []) }

        var device: String?
        var volumes: [String] = []
        for entity in entities {
            if let dev = entity["dev-entry"] as? String, device == nil,
               dev.range(of: #"^(/dev/)?disk\d+$"#, options: .regularExpression) != nil {
                device = dev.hasPrefix("/dev/") ? dev : "/dev/\(dev)"
            }
            if let point = entity["mount-point"] as? String, !point.isEmpty {
                volumes.append(point)
            }
        }
        return (device, volumes)
    }

    struct ProcessResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
        var combined: String {
            let out = String(data: stdout, encoding: .utf8) ?? ""
            let err = String(data: stderr, encoding: .utf8) ?? ""
            return [err, out].filter { !$0.isEmpty }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// - Parameter input: written to the child's stdin, which is then closed;
    ///   how a secret reaches a tool without appearing in its arguments.
    @discardableResult
    nonisolated private static func run(_ path: String, _ arguments: [String],
                                        input: Data? = nil) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let stdin = input.map { _ in Pipe() }
        if let stdin {
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            process.standardInput = stdin
        }
        try process.run()
        if let stdin, let input {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        // Drain stdout and stderr concurrently so a child writing >64 KiB to
        // stderr cannot deadlock while we wait on stdout.
        let group = DispatchGroup()
        let outBox = OSAllocatedUnfairLock(initialState: Data())
        let errBox = OSAllocatedUnfairLock(initialState: Data())
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = out.fileHandleForReading.readDataToEndOfFile()
            outBox.withLock { $0 = data }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = err.fileHandleForReading.readDataToEndOfFile()
            errBox.withLock { $0 = data }
            group.leave()
        }
        group.wait()
        process.waitUntilExit()
        return ProcessResult(status: process.terminationStatus,
                             stdout: outBox.withLock { $0 },
                             stderr: errBox.withLock { $0 })
    }
}

/// What `AttachmentManager` needs to know about a target. A protocol-shaped view
/// rather than `TargetRecord` itself so this file does not depend on the XPC
/// models, and so tests can drive it with a stub.
protocol TargetRecordView {
    var id: String { get }
    var host: String { get }
    var port: UInt16 { get }
    var targetIQN: String { get }
    var lun: UInt64 { get }
    var mountsVolumes: Bool { get }
}

extension TargetRecord: TargetRecordView {}
