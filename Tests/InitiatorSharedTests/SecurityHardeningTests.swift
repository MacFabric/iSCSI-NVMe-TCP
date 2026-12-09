//
//  SecurityHardeningTests.swift
//
//  Regression tests for security hardening in InitiatorShared:
//  - SEC-01/02: CommandLineLink root-owned binary copy classification
//  - SEC-09: LUNInfo / SessionInfo byteCount overflow & zero blockSize
//  - SEC-10: PrefetchChunkCache evicts failed speculative entries
//  - SEC-11: Overflow-safe UInt64 offset/length math across BlockAligner,
//            ReadAroundController, and PrefetchChunkCache
//  - SEC-19: MountResourceURL scheme, port, and proto-host parsing
//

import Foundation
import Testing
@testable import InitiatorShared

@Suite("Security hardening — InitiatorShared")
struct SecurityHardeningTests {

    // MARK: SEC-01 / SEC-02 — CommandLineLink

    @Test("matching installed regular binary is recognised as ours")
    func installedBinaryMatchingToolIsOurs() {
        let tool = "/Applications/iSCSI Initiator.app/Contents/MacOS/iscsictl"
        #expect(CommandLineLink.decide(exists: true, destination: nil,
                                       tool: tool, installedMatchesTool: true) == .ours)
        #expect(CommandLineLink.decide(exists: true, destination: nil,
                                       tool: tool, installedMatchesTool: false) == .notALink)
    }

    // MARK: SEC-09 — LUNInfo / SessionInfo byteCount overflow

    @Test("LUNInfo.byteCount returns nil on zero blockSize or 64-bit overflow")
    func lunInfoByteCountOverflow() {
        let zeroBlock = LUNInfo(lun: 0, blockSize: 0, blockCount: 100)
        #expect(zeroBlock.byteCount == nil)

        let overflow = LUNInfo(lun: 0, blockSize: 4096, blockCount: UInt64.max)
        #expect(overflow.byteCount == nil)

        let valid = LUNInfo(lun: 0, blockSize: 4096, blockCount: 1024)
        #expect(valid.byteCount == 4_194_304)
    }

    @Test("SessionInfo.byteCount returns nil on zero blockSize or 64-bit overflow")
    func sessionInfoByteCountOverflow() {
        let zeroBlock = SessionInfo(handle: "h", targetIQN: "iqn.x", lun: 0,
                                    blockSize: 0, blockCount: 100, writeCacheEnabled: nil,
                                    writeThrough: true, recoveryCount: 0, negotiated: [:])
        #expect(zeroBlock.byteCount == nil)

        let overflow = SessionInfo(handle: "h", targetIQN: "iqn.x", lun: 0,
                                   blockSize: 4096, blockCount: UInt64.max / 2, writeCacheEnabled: nil,
                                   writeThrough: true, recoveryCount: 0, negotiated: [:])
        #expect(overflow.byteCount == nil)
    }

    // MARK: SEC-19 — MountResourceURL

    @Test("proto host with target+lun path resolves as daemon, not prototype")
    func protoHostWithTargetAndLunIsDaemon() throws {
        let daemonURL = try #require(URL(string: "iscsi://proto/iqn.2026.test:disk0/0"))
        #expect(MountResourceURL.parse(daemonURL) == .daemon(host: "proto", port: 3260,
                                                             target: "iqn.2026.test:disk0", unit: 0))
        let protoURL = try #require(URL(string: "iscsi://proto/setup-probe"))
        #expect(MountResourceURL.parse(protoURL) == .prototype)
    }

    @Test("unknown schemes and invalid ports are rejected by MountResourceURL")
    func mountResourceURLRejectsInvalidSchemeAndPort() throws {
        #expect(MountResourceURL.make(host: "192.0.2.1", port: 0, target: "iqn.x", lun: 0) == nil)
        #expect(MountResourceURL.make(host: "192.0.2.1", port: 3260, target: "iqn.x/evil", lun: 0) == nil)

        for raw in [
            "http://192.0.2.1/iqn.x/0",
            "file:///tmp/lun0",
            "iscsi://192.0.2.1:0/iqn.x/0",
            "iscsi://192.0.2.1:70000/iqn.x/0",
        ] {
            let url = try #require(URL(string: raw))
            #expect(MountResourceURL.parse(url) == nil, "\(raw)")
        }

        let upper = try #require(URL(string: "NVME://192.0.2.1:4420/nqn.x/1"))
        #expect(MountResourceURL.parse(upper) == .daemon(host: "192.0.2.1", port: 4420,
                                                         target: "nqn.x", unit: 1))
    }

    // MARK: SEC-11 — Overflow-safe UInt64 math

    @Test("BlockAligner handles offsets near UInt64.max without trapping")
    func blockAlignerOverflowSafe() {
        let maxAligner = BlockAligner(blockSize: 4096, capacity: UInt64.max)
        #expect(maxAligner.alignUp(UInt64.max - 10) == UInt64.max)
        let plan = maxAligner.plan(offset: UInt64.max - 100, length: 4096)
        #expect(plan != nil)
        #expect(plan?.count == 100)

        let smallAligner = BlockAligner(blockSize: 4096, capacity: 1_048_576)
        #expect(smallAligner.plan(offset: UInt64.max, length: 4096) == nil)
    }

    @Test("ReadAroundController handles near-UInt64.max offsets without trapping or looping")
    func readAroundOverflowSafe() throws {
        var ctrl = try #require(ReadAroundController(sectorBytes: 4096, chunkBytes: 65536, ghostChunks: 16))
        ctrl.observe(offset: UInt64.max - 100, length: 4096)
        ctrl.observe(offset: UInt64.max - 4096, length: 4096)
        #expect(ctrl.unitBytes == 65536)
    }

    @Test("PrefetchChunkCache handles near-UInt64.max reads and peeks safely")
    func prefetchCacheOverflowSafe() throws {
        let chunk = 4096
        let cache = PrefetchChunkCache(
            chunkBytes: chunk,
            capacity: 65536,
            maxCachedBytes: 8 * chunk,
            policy: ReadaheadPolicy(budgetBytes: 4 * chunk, maxSlots: 8,
                                    minStreamBytes: chunk, chunkBytes: chunk),
            timeout: 5,
            fetchSync: { _, len in Data(count: len) },
            fetchAsync: { _, _, done in done(nil) }
        )
        #expect(try cache.read(offset: UInt64.max - 100, length: 4096).isEmpty)
        #expect(cache.peek(offset: UInt64.max - 100, length: 4096) == nil)
        cache.willWrite(offset: UInt64.max - 100, length: 4096)
        cache.didWrite(Data(count: 4096), at: UInt64.max - 100)
        cache.writeFailed(offset: UInt64.max - 100, length: 4096)
    }

    // MARK: SEC-10 — Failed speculative entries are evicted, not leaked forever

    @Test("repeated failed speculations are evicted so ready chunks remain cacheable")
    func failedSpeculationsAreEvicted() throws {
        let chunk = 4096
        let maxChunks = 4
        var syncFetches = 0
        let cache = PrefetchChunkCache(
            chunkBytes: chunk,
            capacity: UInt64(chunk * 100),
            maxCachedBytes: maxChunks * chunk,
            // Keep live in-flight speculation (2 chunks) below maxCachedBytes (4)
            // so only leaked `.failed` entries from prior iterations could ever
            // crowd out the freshly read `.ready` chunk.
            policy: ReadaheadPolicy(budgetBytes: 2 * chunk, maxSlots: 16,
                                    minStreamBytes: chunk, chunkBytes: chunk),
            timeout: 5,
            fetchSync: { offset, length in
                syncFetches += 1
                return Data(repeating: UInt8(truncatingIfNeeded: offset / UInt64(chunk)), count: length)
            },
            fetchAsync: { _, _, done in
                done(nil) // every speculative fetch fails
            }
        )

        // Drive sequential reads well past maxChunks so failed entries would
        // exhaust all slots if evictLocked() refused to remove `.failed`.
        for i in 0 ..< 20 {
            let off = UInt64(i * chunk)
            let data = try cache.read(offset: off, length: chunk)
            #expect(data == Data(repeating: UInt8(truncatingIfNeeded: i), count: chunk))
        }

        // The most recent chunk must still be cached (not starved out by leaked `.failed` entries).
        let before = syncFetches
        let last = try cache.read(offset: UInt64(19 * chunk), length: chunk)
        #expect(last == Data(repeating: 19, count: chunk))
        #expect(syncFetches == before)
    }
}
