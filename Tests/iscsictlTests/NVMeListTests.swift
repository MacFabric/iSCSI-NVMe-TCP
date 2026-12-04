import Darwin
import Foundation
import InitiatorShared
import Testing
@testable import iscsictl

struct NVMeListTests {
    private let record = TargetRecord(id: "test", displayName: "disk", host: "nas.local",
                                      port: 4420, targetIQN: "nqn.test:disk", lun: 1)

    @Test func listIsAnNVMeSubcommand() throws {
        let command = try ISCSICtl.parseAsRoot(["nvme", "list"])
        #expect(command is NVMeList)
    }

    @Test func savedISCSITargetsDoNotAppearInNVMeList() throws {
        var iscsi = record
        iscsi.targetIQN = "iqn.2026-11.test:disk"
        let table = try NVMeList.table(for: [iscsi])
        #expect(table == ["HOST  PORT  SUBSYSTEM  NSID  DEVICE"])
    }

    @Test func omittedMountPortRetainsUpstream3260Default() throws {
        let volume = namespaceVolume(for: record, home: URL(fileURLWithPath: "/Users/test"))
        let mount = MountTableEntry(from: "nvme://nas.local/nqn.test:disk/1", on: volume.path)
        let defaultPort = try #require(MountResourceURL.make(host: record.host, port: 3260,
                                                            target: record.targetIQN, lun: record.lun))
        let alternate = try #require(MountResourceURL.make(host: record.host, port: 4420,
                                                          target: record.targetIQN, lun: record.lun))
        #expect(namespaceMountMatches(mount, volume: volume, resource: defaultPort))
        #expect(!namespaceMountMatches(mount, volume: volume, resource: alternate))
    }

    private func withHome(_ body: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }

    private func attachedImage(home: URL, device: String = "/dev/disk18") -> [[String: Any]] {
        let volume = namespaceVolume(for: record, home: home)
        return [["image-path": namespaceImage(in: volume).path,
                 "system-entities": [["dev-entry": device]]]]
    }

    private func backingMount(home: URL, source: String = "nvme://nas.local:4420/nqn.test:disk/1") -> MountTableEntry {
        MountTableEntry(from: source, on: namespaceVolume(for: record, home: home).path)
    }

    @Test(arguments: ["nvme://nas.local:4420/nqn.test:disk/1?presentation=raw",
                      "nvme://NAS.local:4420/nqn.test:disk/1"])
    func listsDiskWithMatchingBackingMount(_ source: String) throws {
        try withHome { home in
            let row = try NVMeList.row(for: record, home: home, images: { attachedImage(home: home) },
                                       mounts: { [backingMount(home: home, source: source)] })
            #expect(row.last == "/dev/disk18")
        }
    }

    @Test func marksSurvivingDiskWithoutBackingMountAsStale() throws {
        try withHome { home in
            let row = try NVMeList.row(for: record, home: home, images: { attachedImage(home: home) }, mounts: { [] })
            #expect(row.last == "/dev/disk18 (stale)")
        }
    }

    @Test(arguments: [true, false])
    func rechecksStaleCandidateAfterExternalDetach(reattached: Bool) throws {
        try withHome { home in
            var imageReads = 0
            var mountReads = 0
            let row = try NVMeList.row(for: record, home: home, images: {
                imageReads += 1
                if imageReads == 1 { return attachedImage(home: home) }
                return reattached ? attachedImage(home: home, device: "/dev/disk19") : []
            }, mounts: {
                mountReads += 1
                return mountReads > 1 && reattached ? [backingMount(home: home)] : []
            })
            #expect(row.last == (reattached ? "/dev/disk19" : "-"))
            #expect(imageReads == 2 && mountReads == (reattached ? 2 : 1))
        }
    }

    @Test(arguments: ["/dev/disk18", "/dev/disk19"])
    func externalReattachDuringImageRefreshShowsCurrentDisk(_ current: String) throws {
        try withHome { home in
            var imageReads = 0
            let row = try NVMeList.row(for: record, home: home, images: {
                imageReads += 1
                return attachedImage(home: home, device: imageReads == 1 ? "/dev/disk18" : current)
            }, mounts: {
                return imageReads >= 2 ? [backingMount(home: home)] : []
            })
            #expect(row.last == current)
        }
    }

    @Test func listWaitsForAppWriterBeforeReadingDevice() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let started = DispatchSemaphore(value: 0)
        let sampled = DispatchSemaphore(value: 0)
        let reader: Task<[String], Error>
        do {
            let lock = try await NamespaceWriteLock.acquire(at: namespaceVolume(for: record, home: home))
            defer { withExtendedLifetime(lock) {} }
            reader = Task.detached {
                started.signal()
                return try NVMeList.row(for: record, home: home, images: {
                    sampled.signal()
                    return attachedImage(home: home, device: "/dev/disk19")
                }, mounts: { [backingMount(home: home)] })
            }
            let waited = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    let began = started.wait(timeout: .now() + 5) == .success
                    let blocked = sampled.wait(timeout: .now() + 0.1) == .timedOut
                    continuation.resume(returning: began && blocked)
                }
            }
            #expect(waited)
        }
        let row = try await reader.value
        #expect(row.last == "/dev/disk19")
    }

    @Test func unrelatedMountAtSamePathDoesNotHideStaleDisk() throws {
        try withHome { home in
            let mount = backingMount(home: home, source: "nvme://nas.local:4420/nqn.test:disk/2")
            let row = try NVMeList.row(for: record, home: home, images: { attachedImage(home: home) }, mounts: { [mount] })
            #expect(row.last == "/dev/disk18 (stale)")
        }
    }

    @Test func backingMountWithoutDiskShowsDash() throws {
        try withHome { home in
            let row = try NVMeList.row(for: record, home: home, images: { [] }, mounts: { [backingMount(home: home)] })
            #expect(row.last == "-")
        }
    }

    @Test func ignoresSameNamespaceAttachedByAnotherAccount() throws {
        try withHome { home in
            let other = home.appendingPathComponent("other")
            let row = try NVMeList.row(for: record, home: home, images: { attachedImage(home: other) },
                                       mounts: { [backingMount(home: other)] })
            #expect(row.last == "-")
        }
    }

    @Test func secondWriterWaitsForFirstWriterToReleaseLock() throws {
        try withHome { home in
            let volume = namespaceVolume(for: record, home: home)
            let started = DispatchSemaphore(value: 0)
            let acquired = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            try withNamespaceWriteLock(at: volume) {
                DispatchQueue.global().async {
                    defer { finished.signal() }
                    started.signal()
                    do {
                        try withNamespaceWriteLock(at: volume) { acquired.signal() }
                    } catch {
                        Issue.record("Second writer failed: \(error)")
                    }
                }
                try #require(started.wait(timeout: .now() + 5) == .success)
                #expect(acquired.wait(timeout: .now() + 0.1) == .timedOut)
            }
            try #require(finished.wait(timeout: .now() + 5) == .success)
            #expect(acquired.wait(timeout: .now()) == .success)
        }
    }

    @Test func detachAndReattachCannotSplitListSnapshots() throws {
        try withHome { home in
            let volume = namespaceVolume(for: record, home: home)
            let writerStarted = DispatchSemaphore(value: 0)
            let writerFinished = DispatchSemaphore(value: 0)
            let row = try NVMeList.row(for: record, home: home, images: {
                DispatchQueue.global().async {
                    defer { writerFinished.signal() }
                    writerStarted.signal()
                    do {
                        try withNamespaceWriteLock(at: volume) {}
                    } catch {
                        Issue.record("Writer failed while competing with a reader: \(error)")
                    }
                }
                try #require(writerStarted.wait(timeout: .now() + 5) == .success)
                return attachedImage(home: home)
            }, mounts: {
                #expect(writerFinished.wait(timeout: .now() + 0.1) == .timedOut)
                return [backingMount(home: home)]
            })
            #expect(row.last == "/dev/disk18")
            try #require(writerFinished.wait(timeout: .now() + 5) == .success)
            let detached = try NVMeList.row(for: record, home: home, images: { [] }, mounts: { [] })
            #expect(detached.last == "-")
            let reattached = try NVMeList.row(for: record, home: home, images: {
                attachedImage(home: home, device: "/dev/disk19")
            }, mounts: { [backingMount(home: home)] })
            #expect(reattached.last == "/dev/disk19")
        }
    }
}
