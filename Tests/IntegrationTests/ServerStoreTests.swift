//
//  ServerStoreTests.swift
//
//  servers.json sits beside targets.json and is held to the same rules:
//  private to root, never overwritten when corrupt, one record per server.
//

import Foundation
import Testing
@testable import iSCSIDaemon
@testable import InitiatorShared
@testable import iSCSIKit

@Suite("Server persistence")
struct ServerStoreTests {

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("iscsi-servers-\(UUID().uuidString)")
            .appendingPathComponent("servers.json")
    }

    private func server(_ id: String, host: String = "nas.local", port: UInt16 = 3260,
                        isNVMe: Bool = false) -> ServerRecord {
        ServerRecord(id: id, host: host, port: port, isNVMe: isNVMe)
    }

    private func target(_ id: String, host: String, port: UInt16 = 3260) -> TargetRecord {
        TargetRecord(id: id, displayName: id, host: host, port: port,
                     targetIQN: "iqn.2026-08.me.herko:\(id)", lun: 0)
    }

    @Test("the servers file and its directory are readable only by root")
    func permissionsAreRestrictive() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        try await ServerStore(url: url).save(server("a"))

        let fm = FileManager.default
        let fileMode = try #require(
            fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        let dirMode = try #require(
            fm.attributesOfItem(atPath: url.deletingLastPathComponent().path)[.posixPermissions]
                as? NSNumber)
        #expect(fileMode.intValue == 0o600)
        #expect(dirMode.intValue == 0o700)
    }

    @Test("saving the same server under another id keeps the existing id")
    func saveKeepsExistingIDForSameServer() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = ServerStore(url: url)
        try await store.save(server("a", host: "nas.local"))
        let stored = try await store.save(server("b", host: "NAS.local"))

        let all = await store.all()
        #expect(all.count == 1)
        #expect(all[0].id == "a")
        #expect(stored.id == "a")
    }

    @Test("an edit that makes one server the same as another keeps the other's id")
    func editedServerCollapsesOntoExistingID() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = ServerStore(url: url)
        try await store.save(server("b", host: "b.local"))
        try await store.save(server("a", host: "a.local"))
        let stored = try await store.save(server("a", host: "B.local"))

        #expect(stored.id == "b")
        #expect(await store.all().map(\.id) == ["b"])
    }

    @Test("a stored server's protocol is refused a change, and nothing is written")
    func protocolChangeIsRefused() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = ServerStore(url: url)
        try await store.saveRefusingMerge(server("a"))

        await #expect(throws: ServerConfigurationError.protocolChanged(server: "nas.local")) {
            try await store.saveRefusingMerge(server("a", isNVMe: true))
        }
        #expect(await store.all() == [server("a")])
        // The other protocol at the same address is another server, and a
        // new one.
        try await store.saveRefusingMerge(server("b", isNVMe: true))
        #expect(await store.all() == [server("a"), server("b", isNVMe: true)])
    }

    @Test("ensureServers adds a server only for targets nothing owns, and writes only then")
    func ensureServersAddsOnlyMissing() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = ServerStore(url: url)
        try await store.save(server("a", host: "nas.local"))

        let targets = [target("1", host: "nas.local"), target("2", host: "other.local")]
        let result = try await store.ensureServers(for: targets)
        #expect(result.count == 2)
        #expect(await store.all().count == 2)

        // Back-date the file so an unwanted rewrite shows as a new date.
        let past = Date(timeIntervalSince1970: 1_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: url.path)
        let again = try await store.ensureServers(for: targets)
        #expect(again.count == 2)
        let modified = try #require(
            FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
        #expect(modified == past)
    }

    @Test("a corrupt file is set aside and the list starts empty")
    func corruptFileIsQuarantined() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: url)

        let store = ServerStore(url: url)
        #expect(await store.all() == [])
        #expect(FileManager.default.fileExists(
            atPath: url.appendingPathExtension("corrupt").path))
    }

    @Test("delete refuses a record that changed since it was read, before any side effect")
    func deleteRefusesAChangedRecord() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = ServerStore(url: url)
        let original = try await store.save(server("a"))
        var renamed = original
        renamed.displayName = "Renamed"
        try await store.save(renamed)

        let ran = Flag()
        await #expect(throws: ServerRemovalError.changed) {
            try await store.delete(expected: original, beforeDelete: { ran.set() })
        }
        #expect(!ran.value)
        #expect(await store.all().count == 1)

        try await store.delete(expected: renamed, beforeDelete: { ran.set() })
        #expect(ran.value)
        #expect(await store.all().isEmpty)
    }

    @Test("a file replaced behind the store's back is re-read")
    func externalWriteIsNoticed() async throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = ServerStore(url: url)
        try await store.save(server("a"))
        #expect(await store.all().count == 1)
        try ServerStore.write([server("a"), server("b", host: "x.local")], to: url)
        #expect(await store.all().count == 2)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
