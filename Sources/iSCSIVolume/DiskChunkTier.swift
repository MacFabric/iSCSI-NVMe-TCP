//
//  DiskChunkTier.swift
//
//  The local disk cache: a second tier under `PrefetchChunkCache`, holding
//  chunks the RAM tier evicted after they were read. Session-scoped,
//  encrypted, and never a reason for a read to fail. Design and rationale:
//  docs/superpowers/specs/2026-10-02-local-disk-cache-design.md.
//

import CryptoKit
import Foundation
import os

/// Positional I/O on the cache file. Injectable so tests can fail or tamper
/// with it; the real one is `UnlinkedFile`.
protocol ChunkFile: AnyObject, Sendable {
    /// Exactly `count` bytes at `offset`, or a throw.
    func read(at offset: Int64, count: Int) throws -> Data
    func write(_ data: Data, at offset: Int64) throws
    /// Give the space back. Called once, when the tier disables itself;
    /// reads after it fail, which the tier already treats as a miss.
    func discard()
}

/// A file that exists only as an open descriptor: created under a random
/// name and unlinked at once, so a detach, an exit or a crash all return its
/// space, and nothing is ever left behind to sweep.
final class UnlinkedFile: ChunkFile, @unchecked Sendable {
    private let fd: Int32

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("chunks-\(UUID().uuidString)").path
        let opened = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { throw Self.posixError() }
        unlink(path)
        // The tier sits under the buffer cache; caching its file there too
        // would spend RAM twice on one chunk.
        _ = fcntl(opened, F_NOCACHE, 1)
        fd = opened
    }

    deinit { close(fd) }

    func read(at offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        guard n == count else { throw n < 0 ? Self.posixError() : POSIXError(.EIO) }
        return data
    }

    func write(_ data: Data, at offset: Int64) throws {
        let n = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, data.count, off_t(offset)) }
        guard n == data.count else { throw n < 0 ? Self.posixError() : POSIXError(.EIO) }
    }

    func discard() { _ = ftruncate(fd, 0) }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO)
    }
}

/// Chunks on local disk, keyed by their LUN offset. Bytes arrive only by
/// `spill` — from the RAM tier, so they have already passed its write
/// generation guard — and leave by eviction, by the fence every write puts
/// up (`beginWrite`) and takes down (`endWrite`), dropping the range at both
/// edges, or by failing authentication.
///
/// Each slot is `chunkBytes` of AES-GCM ciphertext. Its 16-byte tag stays in
/// memory beside the slot's other bookkeeping: the tier is session-scoped, so
/// a tag on disk would outlive nothing the table does not, and it cost a page
/// per slot and a second read and write per chunk. The key lives only in this
/// object; the nonce is the slot
/// number and a per-tier seal counter, so it never repeats under the key; the
/// chunk's offset and length are the additional authenticated data, so a slot
/// read for the wrong chunk fails authentication instead of returning bytes.
public final class DiskChunkTier: @unchecked Sendable {

    public struct Stats: Sendable, Equatable {
        /// Fetches that consulted the tier, and those it served.
        public var lookups = 0
        public var hits = 0
        /// Bytes served from disk instead of fetched.
        public var savedBytes: UInt64 = 0
        /// Chunks written to the tier.
        public var spilled = 0
        /// Chunks that failed authentication.
        public var corrupt = 0
        /// Why the tier turned itself off, if it did.
        public var disabledReason: String?
    }

    /// Why no tier was made at attach. The volume mounts without one.
    enum Unavailable: Error, Equatable, CustomStringConvertible {
        case tooLittleSpace(availableBytes: Int64)
        case cannotCreate(String)

        var description: String {
            switch self {
            case .tooLittleSpace(let available): "space (\(available >> 30) GiB free)"
            case .cannotCreate(let why): "create (\(why))"
            }
        }
    }

    /// Free space never handed to the tier.
    static let reserveBytes: Int64 = 10 << 30
    /// Below this, a tier is not worth its bookkeeping.
    static let minimumBytes = 1 << 30
    /// Most spills waiting to be written. A spill is optional; past this,
    /// one is dropped rather than buffered, so a backlog cannot grow the
    /// extension's memory 256 KiB at a time.
    static let maxQueuedSpills = 64

    let chunkBytes: Int
    let slotCount: Int
    private let file: ChunkFile
    private let key = SymmetricKey(size: .bits256)
    private let spillQueue: DispatchQueue

    private struct Slot {
        let index: Int
        let nonce: AES.GCM.Nonce
        /// The seal's authentication tag. Never written to the file.
        let tag: Data
        let length: Int
        /// Unique per seal: tells a reader whether its slot was reused.
        let version: UInt64
    }

    private let lock = NSLock()
    private var slots: [UInt64: Slot] = [:]
    private var order: SegmentedLRU<UInt64>
    private var freeSlots: [Int]
    /// Chunk offset → ticket of the spill queued for it. `invalidate` removes
    /// the ticket; a queued spill lands only if its ticket is still current.
    private var tickets: [UInt64: UInt64] = [:]
    /// Chunk offset → writes in flight over it. A fenced chunk is never
    /// spilled, landed or served: between a write's edges the RAM tier can
    /// evict the chunk's pre-write bytes, and its generation guard protects
    /// only what it fetches — not bytes this tier would hand back after the
    /// write is acknowledged.
    private var fences: [UInt64: Int] = [:]
    private var nextTicket: UInt64 = 0
    /// Free-space recheck as the file grows: slots below `checkedSlots` were
    /// cleared by a check; past `growthLimit` the file may not grow at all.
    private let freeSpaceCheck: (() -> Int64?)?
    private let growthCheckSlots: Int
    private var checkedSlots = 0
    private var growthLimit: Int
    private var sealCount: UInt64 = 0
    private var statsStore = Stats()

    /// Chunk data the tier can hold.
    var capacityBytes: Int { slotCount * chunkBytes }

    public var stats: Stats {
        lock.lock(); defer { lock.unlock() }
        return statsStore
    }

    init(file: ChunkFile, budgetBytes: Int, chunkBytes: Int,
         spillQueue: DispatchQueue = DispatchQueue(label: "me.herko.iSCSIInitiator.fsext.spill",
                                                    qos: .utility),
         freeSpace: (() -> Int64?)? = nil, growthCheckSlots: Int? = nil) {
        precondition(chunkBytes > 0)
        self.file = file
        self.chunkBytes = chunkBytes
        slotCount = max(1, budgetBytes / chunkBytes)
        freeSlots = Array((0 ..< slotCount).reversed())
        order = SegmentedLRU(protectedCapacity: slotCount * 4 / 5)
        self.spillQueue = spillQueue
        freeSpaceCheck = freeSpace
        self.growthCheckSlots = max(1, growthCheckSlots ?? ((256 << 20) / chunkBytes))
        growthLimit = slotCount
    }

    /// The tier for an attach: an unlinked file under `directory`, sized to
    /// `min(budget, free space − reserve)`. A failure is a reason to log, never
    /// a reason to fail the mount.
    static func make(directory: URL, budgetBytes: Int, chunkBytes: Int,
                     freeSpace: @escaping (URL) -> Int64? = DiskChunkTier.freeSpace)
        -> Result<DiskChunkTier, Unavailable> {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .failure(.cannotCreate("\(error)"))
        }
        let available = freeSpace(directory) ?? 0
        let usable = min(Int64(budgetBytes), available - reserveBytes)
        guard usable >= Int64(minimumBytes) else {
            return .failure(.tooLittleSpace(availableBytes: available))
        }
        do {
            let file = try UnlinkedFile(directory: directory)
            return .success(DiskChunkTier(file: file, budgetBytes: Int(usable), chunkBytes: chunkBytes,
                                          freeSpace: { freeSpace(directory) }))
        } catch {
            return .failure(.cannotCreate("\(error)"))
        }
    }

    /// Bytes available to an unprivileged writer on the volume holding `url`.
    static func freeSpace(_ url: URL) -> Int64? {
        var st = statfs()
        guard statfs(url.path, &st) == 0 else { return nil }
        let (bytes, overflow) = UInt64(st.f_bavail).multipliedReportingOverflow(by: UInt64(st.f_bsize))
        if overflow || bytes > UInt64(Int64.max) { return Int64.max }
        return Int64(bytes)
    }

    // MARK: - Spill

    /// A chunk the RAM tier evicted after it was read. Records a ticket and
    /// writes it on the spill queue. Nothing to do if it is already on disk —
    /// unchanged since, because any write would have invalidated it — or
    /// already queued.
    func spill(offset: UInt64, data: Data) {
        lock.lock()
        guard statsStore.disabledReason == nil, !data.isEmpty, data.count <= chunkBytes,
              slots[offset] == nil, tickets[offset] == nil, fences[offset] == nil,
              tickets.count < Self.maxQueuedSpills else {
            lock.unlock()
            return
        }
        nextTicket &+= 1
        let ticket = nextTicket
        tickets[offset] = ticket
        lock.unlock()
        spillQueue.async { self.store(offset: offset, data: data, ticket: ticket) }
    }

    private func store(offset: UInt64, data: Data, ticket: UInt64) {
        // Check whether growing into the next free slot requires a `statfs`
        // call, and run it outside `lock` so `lookup`/`beginWrite`/`endWrite`
        // never block on filesystem metadata I/O.
        lock.lock()
        guard tickets[offset] == ticket, statsStore.disabledReason == nil else {
            lock.unlock()
            return
        }
        let needsSpaceCheck: Int? = {
            guard let next = freeSlots.last, next < growthLimit,
                  next >= checkedSlots, freeSpaceCheck != nil else { return nil }
            return next
        }()
        lock.unlock()

        if let next = needsSpaceCheck {
            let free = freeSpaceCheck?() ?? 0
            let stretch = Int64(growthCheckSlots) * Int64(chunkBytes)
            lock.lock()
            if next >= checkedSlots && next < growthLimit {
                if free - stretch >= Self.reserveBytes {
                    checkedSlots = next + growthCheckSlots
                } else {
                    growthLimit = next
                    fsLog.log("local cache stopped growing at \(next) slots: the disk is down to its reserve")
                }
            }
            lock.unlock()
        }

        lock.lock()
        guard tickets[offset] == ticket, statsStore.disabledReason == nil else {
            lock.unlock()
            return
        }
        // Grow into a fresh slot while the disk can afford it; otherwise
        // reuse the coldest chunk's.
        var slot: Int?
        if let next = freeSlots.last, next < growthLimit, growthAllowedLocked(through: next) {
            slot = freeSlots.popLast()
        } else if let victim = order.evict(), let freed = slots.removeValue(forKey: victim) {
            slot = freed.index
        }
        guard let index = slot else {
            tickets[offset] = nil
            lock.unlock()
            return
        }
        sealCount &+= 1
        let seal = sealCount
        lock.unlock()

        let nonce = Self.nonce(slot: index, seal: seal)
        let tag: Data
        do {
            let sealed = try AES.GCM.seal(data, using: key, nonce: nonce,
                                          authenticating: Self.aad(offset: offset, length: data.count))
            try file.write(sealed.ciphertext, at: Int64(index) * Int64(chunkBytes))
            tag = sealed.tag
        } catch {
            disable("write failed: \(error)")
            return
        }

        lock.lock()
        if tickets[offset] == ticket, statsStore.disabledReason == nil {
            tickets[offset] = nil
            slots[offset] = Slot(index: index, nonce: nonce, tag: tag, length: data.count, version: seal)
            order.insert(offset)
            statsStore.spilled += 1
        } else if statsStore.disabledReason == nil {
            // Invalidated while it was being written: the bytes are stale.
            freeSlots.append(index)
        }
        lock.unlock()
    }

    // MARK: - Lookup

    /// The bytes of `[offset, offset + length)` if every chunk it touches is
    /// on disk and authentic, nil otherwise — never an error. `offset` need
    /// not be chunk-aligned: once the RAM tier's read-around unit shrinks, a
    /// miss asks for part of a chunk, and a chunk on disk answers it whole and
    /// is sliced.
    func lookup(offset: UInt64, length: Int) -> Data? {
        guard length > 0 else { return nil }
        let (end, endOverflow) = offset.addingReportingOverflow(UInt64(length))
        guard !endOverflow else { return nil }
        let chunk = UInt64(chunkBytes)
        var wanted: [(offset: UInt64, slot: Slot)] = []

        lock.lock()
        guard statsStore.disabledReason == nil else {
            lock.unlock()
            return nil
        }
        statsStore.lookups += 1
        var co = (offset / chunk) * chunk
        while co < end {
            // A slot holds its chunk from the chunk's first byte, so it
            // answers if it reaches as far as the request does in this chunk.
            let reach = Int(min(chunk, end - co))
            guard let slot = slots[co], slot.length >= reach, fences[co] == nil else {
                lock.unlock()
                return nil
            }
            wanted.append((co, slot))
            let (next, overflow) = co.addingReportingOverflow(chunk)
            if overflow { break }
            co = next
        }
        lock.unlock()
        guard !wanted.isEmpty else { return nil }

        // Each chunk is a read and a decryption of its own, so a request
        // that spans several does them at once: a megabyte is four chunks.
        // One chunk, the usual case below the chunk size, stays on this
        // thread.
        let plains = OSAllocatedUnfairLock(initialState: [Data?](repeating: nil, count: wanted.count))
        let readFailure = OSAllocatedUnfairLock<String?>(initialState: nil)
        let key = self.key
        let file = self.file
        let chunkBytes = self.chunkBytes
        @Sendable func open(_ index: Int, _ co: UInt64, _ slot: Slot) {
            let ciphertext: Data
            do {
                ciphertext = try file.read(at: Int64(slot.index) * Int64(chunkBytes), count: slot.length)
            } catch {
                readFailure.withLock { $0 = $0 ?? "\(error)" }
                return
            }
            guard let box = try? AES.GCM.SealedBox(nonce: slot.nonce, ciphertext: ciphertext, tag: slot.tag),
                  let plain = try? AES.GCM.open(box, using: key,
                                                authenticating: Self.aad(offset: co, length: slot.length))
            else { return }
            plains.withLock { $0[index] = plain }
        }
        if wanted.count == 1 {
            open(0, wanted[0].offset, wanted[0].slot)
        } else {
            let all = wanted
            DispatchQueue.concurrentPerform(iterations: all.count) { open($0, all[$0].offset, all[$0].slot) }
        }
        if let why = readFailure.withLock({ $0 }) {
            disable("read failed: \(why)")
            return nil
        }
        let opened = plains.withLock { $0 }
        var out = Data(capacity: length)
        for (index, (co, _)) in wanted.enumerated() {
            guard let plain = opened[index] else {
                // Every chunk that failed is settled, not just the first.
                for (other, entry) in wanted.enumerated() where opened[other] == nil {
                    notAuthentic(entry.offset, entry.slot)
                }
                return nil
            }
            let from = Int(max(offset, co) - co)
            let (chunkEnd, chunkEndOverflow) = co.addingReportingOverflow(chunk)
            let to = Int((chunkEndOverflow ? end : min(end, chunkEnd)) - co)
            out.append(plain[plain.startIndex + from ..< plain.startIndex + to])
        }

        lock.lock()
        defer { lock.unlock() }
        // Read without the lock, so check again: a chunk invalidated, reused
        // or fenced by a write meanwhile must not be returned.
        guard wanted.allSatisfy({ slots[$0.offset]?.version == $0.slot.version
                                  && fences[$0.offset] == nil }) else { return nil }
        statsStore.hits += 1
        statsStore.savedBytes += UInt64(length)
        for (co, _) in wanted { order.hit(co) }
        return out
    }

    /// Authentication failed. If the slot still belongs to this chunk at this
    /// version, the bytes really are bad: free and count it. If it changed —
    /// evicted and reused mid-read — it is a plain miss, and the new owner's
    /// slot must not be touched.
    private func notAuthentic(_ co: UInt64, _ slot: Slot) {
        lock.lock()
        if let current = slots[co], current.version == slot.version {
            slots[co] = nil
            order.remove(co)
            freeSlots.append(slot.index)
            statsStore.corrupt += 1
        }
        lock.unlock()
    }

    // MARK: - Invalidation

    /// Forget every chunk overlapping `[offset, offset + length)` and cancel
    /// any spill queued for one. Synchronous: no read after this returns can
    /// find the old bytes. Tests use it directly; the store's writes go
    /// through `beginWrite`/`endWrite`, which also fence the range.
    func invalidate(offset: UInt64, length: Int) {
        forEachChunk(offset: offset, length: length) { dropLocked($0) }
    }

    /// A write is about to be sent: drop the range and fence it, so nothing
    /// for it is spilled, landed or served until `endWrite`.
    func beginWrite(offset: UInt64, length: Int) {
        forEachChunk(offset: offset, length: length) { co in
            dropLocked(co)
            fences[co, default: 0] += 1
        }
    }

    /// The write is acknowledged and the RAM tier patched (or the write
    /// failed and the RAM tier dropped it): drop the range again and lift
    /// this write's fence. Every exit of a write must reach this.
    func endWrite(offset: UInt64, length: Int) {
        forEachChunk(offset: offset, length: length) { co in
            dropLocked(co)
            if let n = fences[co] { fences[co] = n > 1 ? n - 1 : nil }
        }
    }

    /// Run `body` under the lock for each chunk key overlapping the range.
    private func forEachChunk(offset: UInt64, length: Int, _ body: (UInt64) -> Void) {
        guard length > 0 else { return }
        let chunk = UInt64(chunkBytes)
        let (rawEnd, endOverflow) = offset.addingReportingOverflow(UInt64(length))
        let end = endOverflow ? UInt64.max : rawEnd
        lock.lock()
        var co = (offset / chunk) * chunk
        while co < end {
            body(co)
            let (next, overflow) = co.addingReportingOverflow(chunk)
            if overflow { break }
            co = next
        }
        lock.unlock()
    }

    /// Forget `co` and cancel its queued spill. Must hold `lock`.
    private func dropLocked(_ co: UInt64) {
        tickets[co] = nil
        if let slot = slots.removeValue(forKey: co) {
            order.remove(co)
            freeSlots.append(slot.index)
        }
    }

    /// Whether the file may grow into slot `next`. Every `growthCheckSlots`
    /// slots of growth, free space is checked again: the reserve must still
    /// hold past the next stretch, or the tier stops growing for good and
    /// evicts instead. Must hold `lock`.
    private func growthAllowedLocked(through next: Int) -> Bool {
        guard next >= checkedSlots else { return true }
        guard let freeSpaceCheck else {
            checkedSlots = slotCount
            return true
        }
        let free = freeSpaceCheck() ?? 0
        let stretch = Int64(growthCheckSlots) * Int64(chunkBytes)
        if free - stretch >= Self.reserveBytes {
            checkedSlots = next + growthCheckSlots
            return true
        }
        growthLimit = next
        fsLog.log("local cache stopped growing at \(next) slots: the disk is down to its reserve")
        return false
    }

    /// The volume is detaching: give the space back now rather than whenever
    /// the last reference goes, which FSKit decides. Not a failure, so quiet.
    func release() { shutDown("detached", failure: false) }

    // MARK: - Failure

    /// Turn the tier off for the rest of the session: forget everything, give
    /// the file's space back, log once. Every later lookup misses without
    /// touching the file.
    private func disable(_ reason: String) { shutDown(reason, failure: true) }

    private func shutDown(_ reason: String, failure: Bool) {
        lock.lock()
        let first = statsStore.disabledReason == nil
        if first {
            statsStore.disabledReason = reason
            slots.removeAll()
            tickets.removeAll()
            fences.removeAll()
            freeSlots.removeAll()
            order = SegmentedLRU(protectedCapacity: 0)
        }
        lock.unlock()
        guard first else { return }
        file.discard()
        // Re-discard on `spillQueue` after any in-flight `pwrite` finishes so
        // an overlapping spill cannot re-extend the unlinked file.
        let file = self.file
        spillQueue.async { file.discard() }
        if failure {
            fsLog.error("local cache disabled: \(reason, privacy: .public); reads go to the network")
        }
    }

    // MARK: - Crypto framing

    private static func nonce(slot: Int, seal: UInt64) -> AES.GCM.Nonce {
        let bytes = withUnsafeBytes(of: UInt32(truncatingIfNeeded: slot).bigEndian, Array.init)
            + withUnsafeBytes(of: seal.bigEndian, Array.init)
        // 12 bytes is always a valid GCM nonce.
        return try! AES.GCM.Nonce(data: bytes)
    }

    private static func aad(offset: UInt64, length: Int) -> Data {
        Data(withUnsafeBytes(of: offset.bigEndian, Array.init)
             + withUnsafeBytes(of: UInt64(length).bigEndian, Array.init))
    }
}
