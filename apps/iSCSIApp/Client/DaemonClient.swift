//
//  DaemonClient.swift
//  async/await over the daemon's XPC surface.
//
//  Deliberately async rather than the blocking `DispatchSemaphore` wrapper the
//  FSKit extension uses (iSCSIFSExtension.swift:355). That wrapper exists
//  because FSKit calls the extension on a thread it must not suspend; doing the
//  same here would block the main thread on a call that can take a 30-second
//  task timeout, which is a beachball at exactly the moment the user is
//  wondering why their storage is slow.
//
//  Every call opens its own connection. A cached one that has gone stale answers
//  liveness questions wrongly and in the direction that looks like success, and
//  these calls are infrequent enough that the setup cost does not matter.
//

import Foundation
import InitiatorShared
import iSCSIKit
import os

extension DaemonConnection {

    // MARK: - What the daemon is

    private static let lastInfo = OSAllocatedUnfairLock<DaemonInfo?>(initialState: nil)

    /// The daemon's account of itself as it last gave one, to whichever of
    /// the app's callers asked (Setup's check above all, which runs at launch,
    /// on every return to the foreground and on Re-check). nil until the
    /// first answer. A failed ask leaves the last answer: nothing but a
    /// re-registration replaces the daemon, and Setup asks again after one;
    /// clearing it on every failure would let a cancelled traffic sample make
    /// every server look unaskable.
    static var knownInfo: DaemonInfo? { lastInfo.withLock { $0 } }

    /// Called by `info()` with every answer.
    static func remember(_ info: DaemonInfo) {
        lastInfo.withLock { $0 = info }
    }

    /// The daemon's info, asked now when none has been given yet.
    static func currentInfo() async throws -> DaemonInfo {
        if let known = knownInfo { return known }
        return try await info()
    }

    // MARK: - Configured targets

    static func listTargets() async throws -> [TargetRecord] {
        try await decode([TargetRecord].self) { proxy, finish in
            proxy.listTargets { data, error in finish(data, error) }
        }
    }

    /// Returns the record as stored. The id can differ from the one sent — see
    /// the protocol note — so anything keyed by it must use the result.
    @discardableResult
    static func saveTarget(_ record: TargetRecord) async throws -> TargetRecord {
        let encoded = try JSONEncoder().encode(record)
        return try await decode(TargetRecord.self) { proxy, finish in
            proxy.saveTarget(encoded) { data, error in finish(data, error) }
        }
    }

    static func deleteTarget(id: String) async throws {
        try await call { proxy, finish in
            proxy.deleteTarget(id: id) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    // MARK: - Credentials
    //
    // One-way by design: there is no `getCHAPSecret`. The GUI can ask whether a
    // secret exists so it can say "saved", and can replace it, but cannot read
    // it back — so a client compromised later cannot recover what an earlier
    // trusted one stored.

    static func setCHAPSecret(targetID: String, secret: String) async throws {
        try await call { proxy, finish in
            proxy.setCHAPSecret(targetID: targetID, secret: secret) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func deleteCHAPSecret(targetID: String) async throws {
        try await call { proxy, finish in
            proxy.deleteCHAPSecret(targetID: targetID) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func hasCHAPSecret(targetID: String) async throws -> Bool {
        try await call { proxy, finish in
            proxy.hasCHAPSecret(targetID: targetID) { finish(.success($0)) }
        }
    }

    static func setMutualCHAPSecret(targetID: String, secret: String) async throws {
        try await call { proxy, finish in
            proxy.setMutualCHAPSecret(targetID: targetID, secret: secret) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func deleteMutualCHAPSecret(targetID: String) async throws {
        try await call { proxy, finish in
            proxy.deleteMutualCHAPSecret(targetID: targetID) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func hasMutualCHAPSecret(targetID: String) async throws -> Bool {
        try await call { proxy, finish in
            proxy.hasMutualCHAPSecret(targetID: targetID) { finish(.success($0)) }
        }
    }

    // MARK: - Discovery and sessions

    static func discoverTargets(host: String, port: UInt16,
                                chapUser: String?, chapSecret: String?,
                                interface: InterfaceBinding? = nil)
        async throws -> [DiscoveredTargetInfo] {
        try await decode([DiscoveredTargetInfo].self) { proxy, finish in
            proxy.discoverTargets(host: host, port: NSNumber(value: port),
                                  chapUser: chapUser, chapSecret: chapSecret,
                                  interfaceName: interface?.name,
                                  interfaceFallback: interface?.fallback ?? false) { data, error in
                finish(data, error)
            }
        }
    }

    /// NVMe/TCP discovery: the subsystems a portal's discovery log page lists,
    /// with `targetIQN` carrying each subsystem NQN. No credentials: NVMe-oF
    /// discovery has none, and access is decided per subsystem by host NQN.
    static func discoverSubsystems(host: String, port: UInt16,
                                   interface: InterfaceBinding? = nil)
        async throws -> [DiscoveredTargetInfo] {
        try await decode([DiscoveredTargetInfo].self) { proxy, finish in
            proxy.discoverSubsystems(host: host, port: NSNumber(value: port),
                                     interfaceName: interface?.name,
                                     interfaceFallback: interface?.fallback ?? false) { data, error in
                finish(data, error)
            }
        }
    }

    /// Check reachability and credentials without holding a session. See the
    /// protocol note — this exists because handles are connection-scoped and
    /// this client opens a connection per call.
    /// No credential parameter: the daemon resolves the portal against its own
    /// saved targets and uses that record's CHAP identity. Passing one was the
    /// bug — it let a caller pick which stored secret got spent, and where.
    static func testConnection(host: String, port: UInt16, targetIQN: String,
                               lun: UInt64) async throws -> LUNInfo {
        try await decode(LUNInfo.self) { proxy, finish in
            proxy.testConnection(host: host, port: NSNumber(value: port),
                                 targetIQN: targetIQN,
                                 lun: NSNumber(value: lun)) { data, error in finish(data, error) }
        }
    }

    /// The LUNs (or namespaces) behind a target, with sizes, from a session
    /// the daemon opens and closes itself. Credentials as for discovery:
    /// typed ones when given, otherwise the saved record's.
    static func listUnits(host: String, port: UInt16, targetIQN: String,
                          chapUser: String?, chapSecret: String?,
                          interface: InterfaceBinding? = nil) async throws -> [LUNInfo] {
        try await decode([LUNInfo].self) { proxy, finish in
            proxy.listUnits(host: host, port: NSNumber(value: port), targetIQN: targetIQN,
                            chapUser: chapUser, chapSecret: chapSecret,
                            interfaceName: interface?.name,
                            interfaceFallback: interface?.fallback ?? false) { data, error in
                finish(data, error)
            }
        }
    }

    static func sessions() async throws -> [SessionInfo] {
        try await decode([SessionInfo].self) { proxy, finish in
            proxy.listSessionsDetailed { data, error in finish(data, error) }
        }
    }

    // MARK: - Saved servers
    //
    // Answered from build 60 (`DaemonCapabilities.serversSinceBuild`). Every
    // call here goes through `askServers`, which sends nothing unless the
    // daemon is known to answer them: asking one that lacks a method drops
    // the connection, and DaemonCapabilities says what that costs.

    /// What a server call throws, having sent nothing, when the daemon is
    /// older than the server calls or has not yet said what it is.
    struct NeedsNewerDaemon: LocalizedError {
        var errorDescription: String? {
            String(localized: "The background service is from an older version of the app, and doesn't keep servers.")
        }
        var recoverySuggestion: String? {
            String(localized: "Open Setup and reinstall the background service.")
        }
    }

    static let needsNewerDaemon = NeedsNewerDaemon()

    /// Creates a server for every saved target none owns first, so the list
    /// covers every target.
    static func listServers() async throws -> [ServerRecord] {
        try await decodeAskingServers([ServerRecord].self) { proxy, finish in
            proxy.listServers { data, error in finish(data, error) }
        }
    }

    /// Returns the record as stored: a new one at a saved server's address
    /// takes that server's id, so the secret goes under the result's.
    @discardableResult
    static func saveServer(_ record: ServerRecord) async throws -> ServerRecord {
        let encoded = try JSONEncoder().encode(record)
        return try await decodeAskingServers(ServerRecord.self) { proxy, finish in
            proxy.saveServer(encoded) { data, error in finish(data, error) }
        }
    }

    /// The server, its saved targets and all their secrets. `record` must be
    /// the server as last listed: the daemon refuses one that changed since.
    static func deleteServer(_ record: ServerRecord) async throws {
        let encoded = try JSONEncoder().encode(record)
        try await askServers { proxy, finish in
            proxy.deleteServerIfUnchanged(encoded) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    /// The server's discovery secret. One-way, as a target's is.
    static func setServerCHAPSecret(serverID: String, secret: String) async throws {
        try await askServers { proxy, finish in
            proxy.setServerCHAPSecret(serverID: serverID, secret: secret) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func deleteServerCHAPSecret(serverID: String) async throws {
        try await askServers { proxy, finish in
            proxy.deleteServerCHAPSecret(serverID: serverID) { error in
                finish(error.map { .failure($0) } ?? .success(()))
            }
        }
    }

    static func hasServerCHAPSecret(serverID: String) async throws -> Bool {
        try await askServers { proxy, finish in
            proxy.hasServerCHAPSecret(serverID: serverID) { finish(.success($0)) }
        }
    }

    /// What a saved server offers. The daemon takes the address, protocol,
    /// interface and credentials from the record, so no secret is sent.
    static func discoverServer(id: String) async throws -> [DiscoveredTargetInfo] {
        try await decodeAskingServers([DiscoveredTargetInfo].self) { proxy, finish in
            proxy.discoverServer(id: id) { data, error in finish(data, error) }
        }
    }

    /// Save a target its server offered. A record with no CHAP user takes
    /// the server's, and the daemon copies the server's secret to it. Returns
    /// the record as stored, as `saveTarget(_:)` does.
    @discardableResult
    static func saveTarget(_ record: TargetRecord,
                           fromServer serverID: String) async throws -> TargetRecord {
        let encoded = try JSONEncoder().encode(record)
        return try await decodeAskingServers(TargetRecord.self) { proxy, finish in
            proxy.saveTarget(encoded, fromServer: serverID) { data, error in finish(data, error) }
        }
    }

    /// The one way to a server call: `call`, once the daemon is known to
    /// answer it. Unknown — no `daemonInfo` answer yet — is not known.
    private static func askServers<T: Sendable>(
        _ body: @escaping @Sendable (ISCSIDaemonProtocol,
                                     @escaping @Sendable (Result<T, any Error>) -> Void) -> Void
    ) async throws -> T {
        guard DaemonCapabilities.answersServers(knownInfo) else { throw needsNewerDaemon }
        return try await call(body)
    }

    /// `decode` through `askServers`.
    private static func decodeAskingServers<T: Decodable & Sendable>(
        _ type: T.Type,
        _ body: @escaping @Sendable (ISCSIDaemonProtocol,
                                     @escaping @Sendable (Data?, Error?) -> Void) -> Void
    ) async throws -> T {
        try decoded(T.self, from: await askServers(replyingData(body)))
    }

    // MARK: - Plumbing

    /// Shared shape for every call that replies with JSON in `Data`.
    ///
    /// The three failure modes — an error, a nil payload, and a payload that
    /// will not decode — are all real across a version skew between the app and
    /// the daemon, and each needs to be distinguishable in a bug report rather
    /// than collapsed into "something went wrong".
    private static func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        _ body: @escaping @Sendable (ISCSIDaemonProtocol,
                                     @escaping @Sendable (Data?, Error?) -> Void) -> Void
    ) async throws -> T {
        try decoded(T.self, from: await call(replyingData(body)))
    }

    /// A reply of `(Data?, Error?)` as one result: the error, else the data,
    /// else the daemon's having replied with neither.
    private static func replyingData(
        _ body: @escaping @Sendable (ISCSIDaemonProtocol,
                                     @escaping @Sendable (Data?, Error?) -> Void) -> Void
    ) -> @Sendable (ISCSIDaemonProtocol,
                    @escaping @Sendable (Result<Data, any Error>) -> Void) -> Void {
        { proxy, finish in
            body(proxy) { data, error in
                if let error { finish(.failure(error)) }
                else if let data { finish(.success(data)) }
                else { finish(.failure(Unreachable(reason: String(localized: "the daemon replied with nothing")))) }
            }
        }
    }

    private static func decoded<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw Unreachable(reason:
                String(localized: "the daemon sent a reply this version cannot read (\(String(describing: error))). This usually means the app and the background service are different versions; open Setup in Settings to reinstall it."))
        }
    }
}
