//
//  SecurityHardeningIntegrationTests.swift
//
//  Regression tests for security hardening across iSCSIDaemon and iSCSIVolume:
//  - SEC-03: VolumeIOOptions release build ignores debug URL overrides
//  - SEC-06: XPC role scoping (.volumeDataPlane cannot access management/secrets),
//            portal change clears stored CHAP secrets, input validation
//  - SEC-07: Cross-account session listing and target-removal isolation
//  - SEC-11: BackingStore negative length & buffer clamping; DiskChunkTier overflow safety
//  - SEC-18: KeychainStore targetID ("mutual:") and oversized secret rejection
//

import Foundation
import Testing
@testable import iSCSIDaemon
@testable import iSCSIVolume
@testable import InitiatorShared
@testable import iSCSIKit

@Suite("Security hardening — Daemon & Volume", .serialized)
struct SecurityHardeningIntegrationTests {
    private let alice: uid_t = 501
    private let bob: uid_t = 502

    private func withFakeKeychain(_ body: (FakeKeychain) async throws -> Void) async rethrows {
        let fake = FakeKeychain()
        let previous = KeychainStore.backend
        KeychainStore.backend = fake
        defer { KeychainStore.backend = previous }
        try await body(fake)
    }

    private func makeRoot() throws -> ConfigurationRoot {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ConfigurationRoot(url: url)
    }

    private func makeCore() -> DaemonCore {
        DaemonCore(initiatorName: "iqn.test:initiator") { _, _, _ in
            throw TransportError.connectFailed("no target in this test")
        }
    }

    private func replyError(_ call: (@escaping ((any Error)?) -> Void) -> Void) async -> (any Error)? {
        await withCheckedContinuation { done in
            call { err in done.resume(returning: err) }
        }
    }

    private func saveError(_ record: TargetRecord, _ svc: ISCSIXPCService) async throws -> (any Error)? {
        let encoded = try JSONEncoder().encode(record)
        return await withCheckedContinuation { done in
            svc.saveTarget(encoded) { _, err in done.resume(returning: err) }
        }
    }

    // MARK: SEC-03 — VolumeIOOptions release mode ignores debug overrides

    @Test("release mode ignores raw reads= and cache= URL overrides")
    func releaseModeIgnoresDebugOverrides() {
        let items = URLComponents(string: "nvme://h/t/1?engine=diskimages2&reads=blocking&cache=fskit")!
            .queryItems ?? []
        let resolved = VolumeIOOptions.resolve(query: items, osMajor: 27, allowDebugOverrides: false)
        #expect(resolved == VolumeIOOptions(asyncReads: true, cacheGrant: .writeThrough))

        let bare = URLComponents(string: "nvme://h/t/1?reads=async&cache=readcache")!.queryItems ?? []
        let resolvedBare = VolumeIOOptions.resolve(query: bare, osMajor: 26, allowDebugOverrides: false)
        #expect(resolvedBare == .shipping)
    }

    // MARK: SEC-06 — FSKit .volumeDataPlane role cannot invoke management or secret RPCs

    @Test("volumeDataPlane role is refused management, secret, discovery, and restart RPCs")
    func volumeDataPlaneRoleCannotManageDaemon() async throws {
        try await withFakeKeychain { _ in
            let root = try makeRoot()
            let fsext = ISCSIXPCService(
                core: makeCore(),
                account: root.account(alice),
                adoption: LegacyConfigurationAdoption(root: root),
                role: .volumeDataPlane
            )

            let record = TargetRecord(id: "t1", displayName: "T1", host: "192.0.2.1", targetIQN: "iqn.test:t1")
            #expect(try await saveError(record, fsext) != nil)

            let delErr = await replyError { fsext.deleteTarget(id: "t1", reply: $0) }
            #expect(delErr != nil)

            let setChapErr = await replyError { fsext.setCHAPSecret(targetID: "t1", secret: "0123456789abcdef", reply: $0) }
            #expect(setChapErr != nil)

            let delChapErr = await replyError { fsext.deleteCHAPSecret(targetID: "t1", reply: $0) }
            #expect(delChapErr != nil)

            let setMutErr = await replyError { fsext.setMutualCHAPSecret(targetID: "t1", secret: "0123456789abcdef", reply: $0) }
            #expect(setMutErr != nil)

            let delMutErr = await replyError { fsext.deleteMutualCHAPSecret(targetID: "t1", reply: $0) }
            #expect(delMutErr != nil)

            let listTargetsErr: (any Error)? = await withCheckedContinuation { done in
                fsext.listTargets { _, err in done.resume(returning: err) }
            }
            #expect(listTargetsErr != nil)

            let listSessionsErr: (any Error)? = await withCheckedContinuation { done in
                fsext.listSessionsDetailed { _, err in done.resume(returning: err) }
            }
            #expect(listSessionsErr != nil)

            let discoverErr: (any Error)? = await withCheckedContinuation { done in
                fsext.discoverTargets(host: "192.0.2.1", port: 3260, chapUser: nil,
                                      chapSecret: nil, interfaceName: nil, interfaceFallback: false) { _, err in
                    done.resume(returning: err)
                }
            }
            #expect(discoverErr != nil)

            let refreshErr = await replyError { fsext.refreshFSKitEnablement(reply: $0) }
            #expect(refreshErr != nil)
        }
    }

    // MARK: SEC-06 — Changing a saved target's portal or IQN wipes its CHAP secrets

    @Test("updating a target's host or IQN removes stored CHAP and mutual CHAP secrets")
    func portalChangeClearsStoredCHAPSecrets() async throws {
        try await withFakeKeychain { _ in
            let root = try makeRoot()
            let svc = ISCSIXPCService(
                core: makeCore(),
                account: root.account(alice),
                adoption: LegacyConfigurationAdoption(root: root)
            )

            let original = TargetRecord(id: "nas-1", displayName: "NAS", host: "192.0.2.10",
                                        port: 3260, targetIQN: "iqn.2026.test:disk0", chapUser: "user1")
            #expect(try await saveError(original, svc) == nil)
            #expect(await replyError { svc.setCHAPSecret(targetID: "nas-1", secret: "initiator-secret-123", reply: $0) } == nil)
            #expect(await replyError { svc.setMutualCHAPSecret(targetID: "nas-1", secret: "mutual-secret-456", reply: $0) } == nil)
            #expect(KeychainStore.chapSecret(for: "nas-1", owner: alice) != nil)
            #expect(KeychainStore.chapSecret(for: "nas-1", owner: alice, kind: .mutual) != nil)

            // Editing displayName only must keep secrets intact.
            var renamed = original
            renamed.displayName = "NAS Renamed"
            #expect(try await saveError(renamed, svc) == nil)
            #expect(KeychainStore.chapSecret(for: "nas-1", owner: alice) != nil)
            #expect(KeychainStore.chapSecret(for: "nas-1", owner: alice, kind: .mutual) != nil)

            // Changing host must wipe both initiator and mutual CHAP secrets.
            var redirected = renamed
            redirected.host = "198.51.100.99"
            #expect(try await saveError(redirected, svc) == nil)
            #expect(KeychainStore.chapSecret(for: "nas-1", owner: alice) == nil)
            #expect(KeychainStore.chapSecret(for: "nas-1", owner: alice, kind: .mutual) == nil)
        }
    }

    // MARK: SEC-06 / SEC-18 — XPC input validation & KeychainStore targetID namespace check

    @Test("KeychainStore rejects mutual: prefix, control chars, and oversized secrets")
    func keychainStoreInputValidation() async {
        await withFakeKeychain { _ in
            #expect(!KeychainStore.isValidTargetID(""))
            #expect(!KeychainStore.isValidTargetID("mutual:victim"))
            #expect(!KeychainStore.isValidTargetID("bad\nid"))
            #expect(!KeychainStore.isValidTargetID(String(repeating: "a", count: 129)))
            #expect(KeychainStore.isValidTargetID("valid-target_01"))

            #expect(throws: Error.self) {
                try KeychainStore.store("0123456789abcdef", for: "mutual:victim", owner: alice)
            }
            #expect(throws: Error.self) {
                try KeychainStore.store(String(repeating: "x", count: 5000), for: "ok-id", owner: alice)
            }
        }
    }

    @Test("XPC validates port, LUN, offset, write size, and record payload size")
    func xpcInputValidation() async throws {
        try await withFakeKeychain { _ in
            let root = try makeRoot()
            let svc = ISCSIXPCService(
                core: makeCore(),
                account: root.account(alice),
                adoption: LegacyConfigurationAdoption(root: root)
            )

            let badPortErr: (any Error)? = await withCheckedContinuation { done in
                svc.login(host: "192.0.2.1", port: 0, targetIQN: "iqn.x", lun: 0) { _, err in
                    done.resume(returning: err)
                }
            }
            #expect(badPortErr != nil)

            let badLUNErr: (any Error)? = await withCheckedContinuation { done in
                svc.login(host: "192.0.2.1", port: 3260, targetIQN: "iqn.x", lun: -1) { _, err in
                    done.resume(returning: err)
                }
            }
            #expect(badLUNErr != nil)

            let negReadErr: (any Error)? = await withCheckedContinuation { done in
                svc.read(session: "h", offset: -512, length: 512) { _, err in
                    done.resume(returning: err)
                }
            }
            #expect(negReadErr != nil)

            let negWriteErr: (any Error)? = await withCheckedContinuation { done in
                svc.write(session: "h", offset: -512, data: Data(count: 512)) { err in
                    done.resume(returning: err)
                }
            }
            #expect(negWriteErr != nil)

            let oversizedWrite = Data(count: Int(ISCSIXPCService.maxReadLength) + 1)
            let bigWriteErr: (any Error)? = await withCheckedContinuation { done in
                svc.write(session: "h", offset: 0, data: oversizedWrite) { err in
                    done.resume(returning: err)
                }
            }
            #expect(bigWriteErr != nil)

            let oversizedRecord = Data(count: 70_000)
            let bigRecErr: (any Error)? = await withCheckedContinuation { done in
                svc.saveTarget(oversizedRecord) { _, err in done.resume(returning: err) }
            }
            #expect(bigRecErr != nil)

            let mutualIdErr = await replyError {
                svc.setCHAPSecret(targetID: "mutual:foo", secret: "0123456789abcdef", reply: $0)
            }
            #expect(mutualIdErr != nil)
        }
    }

    // MARK: SEC-07 — Cross-account session listing and target-removal isolation

    @Test("listSessionsDetailed hides another user's sessions and withTargetRemoval is per-account")
    func crossAccountSessionAndRemovalIsolation() async throws {
        let (core, cleanup) = DaemonCoreTests().makeDaemon()
        defer { cleanup() }
        let root = try makeRoot()

        let aliceSvc = ISCSIXPCService(core: core, account: root.account(alice),
                                       adoption: LegacyConfigurationAdoption(root: root))
        let bobSvc = ISCSIXPCService(core: core, account: root.account(bob),
                                     adoption: LegacyConfigurationAdoption(root: root))

        let rec = TargetRecord(id: "t1", displayName: "SharedNAS", host: "192.0.2.50",
                               port: 3260, targetIQN: "iqn.2026-08.test.example:disk0")
        let recData = try JSONEncoder().encode(rec)
        #expect(try await saveError(rec, aliceSvc) == nil)
        #expect(try await saveError(rec, bobSvc) == nil)

        // Alice logs in.
        let handle: String? = await withCheckedContinuation { done in
            aliceSvc.login(host: rec.host, port: NSNumber(value: rec.port),
                           targetIQN: rec.targetIQN, lun: 0) { h, _ in
                done.resume(returning: h)
            }
        }
        let aliceHandle = try #require(handle)

        // Alice sees her session; Bob sees none.
        let aliceSessionsData: Data? = await withCheckedContinuation { done in
            aliceSvc.listSessionsDetailed { data, _ in done.resume(returning: data) }
        }
        let bobSessionsData: Data? = await withCheckedContinuation { done in
            bobSvc.listSessionsDetailed { data, _ in done.resume(returning: data) }
        }
        let aliceSessions = try JSONDecoder().decode([SessionInfo].self, from: try #require(aliceSessionsData))
        let bobSessions = try JSONDecoder().decode([SessionInfo].self, from: try #require(bobSessionsData))
        #expect(aliceSessions.count == 1)
        #expect(bobSessions.isEmpty)

        // Alice's active session must NOT block Bob from deleting his own target record.
        let bobDeleteErr = await replyError { bobSvc.deleteTargetIfUnchanged(recData, reply: $0) }
        #expect(bobDeleteErr == nil)

        // Alice's own active session still blocks Alice from deleting hers.
        let aliceDeleteErr = await replyError { aliceSvc.deleteTargetIfUnchanged(recData, reply: $0) }
        #expect(aliceDeleteErr != nil)

        _ = await replyError { aliceSvc.logout(session: aliceHandle, reply: $0) }
    }

    // MARK: SEC-11 — BackingStore and DiskChunkTier edge safety

    @Test("BackingStore.read rejects negative length and clamps to buffer capacity")
    func backingStoreReadClampsLength() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".img")
        let store = try BackingStore(path: url.path)
        defer { try? FileManager.default.removeItem(at: url) }

        var buf = Data(count: 16)
        let neg = try buf.withUnsafeMutableBytes { try store.read(into: $0, at: 0, length: -100) }
        #expect(neg == 0)

        let clamped = try buf.withUnsafeMutableBytes { try store.read(into: $0, at: 0, length: 4096) }
        #expect(clamped == 16)
    }

    @Test("DiskChunkTier handles empty lookup and near-UInt64.max ranges without trapping")
    func diskChunkTierOverflowSafe() {
        let queue = DispatchQueue(label: "test.security.spill")
        let tier = DiskChunkTier(
            file: MemoryChunkFile(),
            budgetBytes: 65536,
            chunkBytes: 4096,
            spillQueue: queue
        )

        #expect(tier.lookup(offset: 0, length: 0) == nil)
        #expect(tier.lookup(offset: UInt64.max - 100, length: 4096) == nil)
        tier.beginWrite(offset: UInt64.max - 100, length: 4096)
        tier.endWrite(offset: UInt64.max - 100, length: 4096)
        tier.invalidate(offset: UInt64.max - 100, length: 4096)
    }
}
