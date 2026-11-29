//
//  ServerStore.swift
//  Where an account's saved servers live: `UserConfiguration.serversURL`,
//  beside `targets.json` and kept the same way (0600 in a 0700 directory, a
//  corrupt file set aside, a cache that notices the file was replaced).
//
//  No secret is here. A server's discovery CHAP secret, if any, is in the
//  keychain under the record's id.
//

import Foundation
import InitiatorShared

public actor ServerStore {
    private let url: URL
    private var cache: [ServerRecord]?
    /// As `TargetStore.cacheStamp`: the file is not only this actor's.
    private var cacheStamp: FileStamp?

    public init(url: URL) {
        self.url = url
    }

    public func all() -> [ServerRecord] {
        let stamp = FileStamp(url)
        if let cache, stamp == cacheStamp { return cache }
        let loaded = load()
        cache = loaded
        cacheStamp = FileStamp(url)
        return loaded
    }

    /// Insert or update. Returns the record as stored: when another stored
    /// server is the same server the **existing** id wins, and any further
    /// twins are collapsed, as `TargetStore.save` does.
    @discardableResult
    public func save(_ record: ServerRecord) throws -> ServerRecord {
        var records = all()
        var incoming = record

        if let index = records.firstIndex(where: {
            $0.id != record.id && ServerMembership.isSameServer($0, record)
        }) {
            incoming.id = records[index].id
            records[index] = incoming
            // The edited record's own old entry goes too: it has become that
            // server, and keeping it would leave a server nothing can reach.
            records.removeAll {
                $0.id != incoming.id
                    && ($0.id == record.id || ServerMembership.isSameServer($0, incoming))
            }
        } else if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = incoming
        } else {
            records.append(incoming)
        }
        try persist(records)
        return incoming
    }

    /// Adds a server for every target none owns. Writes only when it added one.
    @discardableResult
    public func ensureServers(for targets: [TargetRecord]) throws -> [ServerRecord] {
        let records = all()
        let added = ServerMembership.implied(by: targets, existing: records) {
            UUID().uuidString
        }
        guard !added.isEmpty else { return records }
        try persist(records + added)
        return records + added
    }

    /// Compare and delete in one actor turn; `beforeDelete` (credential
    /// cleanup) runs only once the record is known to be unchanged.
    public func delete(expected: ServerRecord, beforeDelete: @Sendable () throws -> Void) throws {
        let records = all()
        guard records.first(where: { $0.id == expected.id }) == expected else {
            throw ServerRemovalError.changed
        }
        try beforeDelete()
        try persist(records.filter { $0.id != expected.id })
    }

    /// Account erasure removed the file; drop the cache in the same actor turn.
    public func removeConfiguration() {
        cache = []
        cacheStamp = FileStamp(url)
    }

    // MARK: - Disk

    private func load() -> [ServerRecord] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return try JSONDecoder().decode([ServerRecord].self, from: Data(contentsOf: url))
        } catch {
            let quarantined = url.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: quarantined)
            try? FileManager.default.moveItem(at: url, to: quarantined)
            DaemonLog.error("servers.json was unreadable (\(error)); moved to "
                            + "\(quarantined.lastPathComponent) and starting empty")
            return []
        }
    }

    private func persist(_ records: [ServerRecord]) throws {
        try Self.write(records, to: url)
        cache = records
        cacheStamp = FileStamp(url)
    }

    static func decode(contentsOf url: URL) throws -> [ServerRecord] {
        try JSONDecoder().decode([ServerRecord].self, from: Data(contentsOf: url))
    }

    static func write(_ records: [ServerRecord], to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public enum ServerRemovalError: Error, LocalizedError, Equatable {
    case changed
    public var errorDescription: String? {
        "Server configuration changed. Refresh and retry."
    }
}
