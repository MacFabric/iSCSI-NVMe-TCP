#if canImport(Network)
import Foundation
import os
import InitiatorShared
import iSCSIKit

/// XPC reply blocks are safe to invoke from any thread but aren't typed
/// Sendable; wrap them to cross into a Task without a data-race diagnostic.
private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Bridges the @objc XPC protocol to the async `DaemonCore`. One instance per
/// XPC connection. Runs on macOS where NSXPCConnection is available.
public final class ISCSIXPCService: NSObject, ISCSIDaemonProtocol, @unchecked Sendable {
    /// Which subset of `ISCSIDaemonProtocol` a connection may invoke.
    /// The sandboxed FSKit extension (`me.herko.iSCSIInitiator.fsext`) only
    /// needs data-plane operations (`login`, `logout`, `capacity`,
    /// `localCacheBytes`, `read`, `write`, `flush`, `daemonInfo`); restricting
    /// it prevents a compromised extension from editing saved targets,
    /// rotating/deleting CHAP secrets, probing arbitrary networks, or
    /// restarting `fskitd`.
    public enum ClientRole: Sendable, Equatable {
        case full
        case volumeDataPlane
    }

    private let core: DaemonCore

    /// The account on the other end, from the connection and never the caller.
    private let account: UserConfiguration
    private let adoption: LegacyConfigurationAdoption
    private let store: TargetStore
    private let serverStore: ServerStore
    private let role: ClientRole

    /// Maximum serialized DTO payload accepted from a client.
    static let maxRecordPayloadBytes = 64 << 10
    /// Serializes `refreshFSKitEnablement` so concurrent callers cannot race
    /// the mount-table check against `killall fskitd`.
    private static let restartLock = NSLock()

    /// This account's targets. Reading this, `servers` or `owner` runs any
    /// pending adoption first, so every path to configuration or a secret
    /// sees it finished, and only once a call has passed the code-signing
    /// requirement.
    private var targets: TargetStore {
        adoption.adoptIfNeeded(by: account.uid)
        return store
    }

    /// This account's servers. Adoption brings none, but the servers derive
    /// from the targets it brings, so they are read only after it too.
    private var servers: ServerStore {
        adoption.adoptIfNeeded(by: account.uid)
        return serverStore
    }

    /// Whose secrets this connection reaches.
    private var owner: uid_t {
        adoption.adoptIfNeeded(by: account.uid)
        return account.uid
    }

    /// Handles created on *this* connection. DaemonCore's registry is one
    /// flat namespace shared by every client, so without this check any
    /// connected process could use a session it did not open — and the app
    /// and extension are connected at the same time. A lock, not an actor:
    /// consulted on every read/write, per-connection so contention is nil.
    private let owned = OSAllocatedUnfairLock(initialState: Ownership())

    private struct Ownership {
        var handles: Set<String> = []
        /// The connection is gone. A login still in flight when it went
        /// finds this when it ends, and logs its session out instead of
        /// claiming it: `connectionInvalidated` released what it could see,
        /// and nothing would ever release a handle claimed after that.
        var invalidated = false
    }

    public init(core: DaemonCore, account: UserConfiguration,
                adoption: LegacyConfigurationAdoption, targets: TargetStore? = nil,
                servers: ServerStore? = nil, role: ClientRole = .full) {
        self.core = core
        self.account = account
        self.adoption = adoption
        self.store = targets ?? TargetStore(url: account.targetsURL)
        self.serverStore = servers ?? ServerStore(url: account.serversURL)
        self.role = role
    }

    private func checkFullAccess(_ context: String) -> NSError? {
        guard role == .full else {
            return ISCSIError.nsError(from: POSIXError(.EACCES), context: context)
        }
        return nil
    }

    private static func validPort(_ port: NSNumber) -> UInt16? {
        let value = port.int64Value
        guard (1 ... Int64(UInt16.max)).contains(value) else { return nil }
        return UInt16(value)
    }

    private static func validLUN(_ lun: NSNumber) -> UInt64? {
        guard lun.int64Value >= 0 else { return nil }
        return lun.uint64Value
    }

    /// Local cache size per owned handle, resolved once at login (like
    /// `FlushPolicy`): editing a target takes effect on the next attach, not
    /// under a live session.
    private let budgets = OSAllocatedUnfairLock(initialState: [String: SessionBudgets]())

    /// What the extension asks for after login, resolved once from the record.
    private struct SessionBudgets {
        var localCache: Int
    }

    /// False when the connection has already been invalidated: the caller
    /// owns the session and must log it out.
    private func claim(_ handle: String, budgets value: SessionBudgets) -> Bool {
        let claimed = owned.withLock { state -> Bool in
            guard !state.invalidated else { return false }
            state.handles.insert(handle)
            return true
        }
        if claimed { budgets.withLock { $0[handle] = value } }
        return claimed
    }

    private func release(_ handle: String) {
        _ = owned.withLock { $0.handles.remove(handle) }
        budgets.withLock { $0[handle] = nil }
    }

    /// Refuses rather than silently doing nothing: a client using a handle it
    /// does not own is a bug in that client, and it should hear about it.
    private func checkOwned(_ handle: String) -> NSError? {
        guard owned.withLock({ $0.handles.contains(handle) }) else {
            return ISCSIError.nsError(
                from: SessionError.notActive,
                context: "Session \(handle) does not belong to this connection")
        }
        return nil
    }

    /// Resolve a portal to the configured target and *that* target's
    /// credentials — the whole authorization model for login:
    /// - an unknown portal is refused, so the daemon only authenticates to
    ///   targets the user set up (`mount(8)` needs no root);
    /// - the CHAP identity comes from the record, so a client cannot choose
    ///   which stored secret is spent or where it goes;
    /// - a configured username with no secret throws, because a nil credential
    ///   makes `LoginStateMachine.start()` offer `AuthMethod=None`.
    private func credentials(host: String, port: UInt16, targetIQN: String, lun: UInt64)
        async throws -> (record: TargetRecord, chap: CHAP.Credentials?) {
        guard let record = await targets.record(host: host, port: port,
                                                targetIQN: targetIQN, lun: lun) else {
            throw DaemonAuthError.notConfigured(host: host, port: port,
                                                targetIQN: targetIQN, lun: lun)
        }
        guard let user = record.chapUser, !user.isEmpty else {
            return (record, nil)   // deliberately unauthenticated: the user configured no CHAP
        }
        guard let secret = KeychainStore.chapSecret(for: record.id, owner: owner) else {
            throw DaemonAuthError.secretMissing(user: user, target: record.displayName)
        }
        var chap = CHAP.Credentials(name: user, secret: secret)
        // Mutual CHAP only when both halves are configured — a mutual user
        // with no secret throws rather than silently going one-way. Gated on
        // CHAP.mutualIsOffered (see the note there); the record and keychain
        // item are left intact so re-enabling the flag restores the setup.
        if CHAP.mutualIsOffered, let mutualUser = record.mutualChapUser, !mutualUser.isEmpty {
            guard let mutualSecret = KeychainStore.chapSecret(for: record.id, owner: owner,
                                                               kind: .mutual) else {
                throw DaemonAuthError.mutualSecretMissing(user: mutualUser,
                                                          target: record.displayName)
            }
            chap.mutualName = mutualUser
            chap.mutualSecret = mutualSecret
        } else if let mutualUser = record.mutualChapUser, !mutualUser.isEmpty {
            DaemonLog.auth("\(record.displayName): ignoring the stored mutual CHAP user "
                           + "“\(mutualUser)” — mutual CHAP is switched off in this build")
        }
        return (record, chap)
    }

    public func login(
        host: String, port: NSNumber, targetIQN: String, lun: NSNumber,
        reply: @escaping (String?, Error?) -> Void
    ) {
        guard let validPort = Self.validPort(port), let validLUN = Self.validLUN(lun) else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EINVAL),
                                          context: "Connecting to \(targetIQN)"))
            return
        }
        let box = SendableBox(reply)
        Task {
            var presented: ISCSIError.LoginIdentity?
            do {
                let (record, chap) = try await self.credentials(
                    host: host, port: validPort,
                    targetIQN: targetIQN, lun: validLUN)
                presented = self.identity(targetIQN: targetIQN, chap: chap)
                // The filesystem's session: it holds the unit for its life.
                // `testConnection` below is a read-only probe and does not.
                let handle = try await core.login(
                    host: host, port: validPort,
                    targetIQN: targetIQN, lun: validLUN, chap: chap,
                    flushPolicy: FlushPolicy(intervalSeconds: record.flushIntervalSeconds),
                    binding: record.interfaceBinding,
                    claimingUnit: true,
                    owner: self.owner,
                    validateConfiguration: { [targets = self.targets] in try await targets.validate(record) }
                )
                guard self.claim(handle, budgets: SessionBudgets(
                    localCache: record.localCacheBytes)) else {
                    // The client went away mid-login. Nobody can use or
                    // release this session, and it holds the unit.
                    DaemonLog.error("login to \(targetIQN) finished after its connection dropped; logging \(handle) out")
                    do { try await self.core.logout(handle) }
                    catch { DaemonLog.error("releasing \(handle) after its connection dropped: \(error)") }
                    box.value(nil, ISCSIError.nsError(from: CancellationError(),
                                                      context: "Connecting to \(targetIQN)"))
                    return
                }
                box.value(handle, nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error,
                                                  context: "Connecting to \(targetIQN)",
                                                  presentedAs: presented))
            }
        }
    }

    /// Who a login presents itself as, for the alert when the target refuses
    /// it: the target's own log names this, and the user is comparing the two.
    /// nil for NVMe, whose refusals already name the host NQN.
    private func identity(targetIQN: String, chap: CHAP.Credentials?) -> ISCSIError.LoginIdentity? {
        guard !IQN.isNQN(targetIQN) else { return nil }
        return ISCSIError.LoginIdentity(initiatorName: core.initiatorName, chapUser: chap?.name)
    }

    /// The client's XPC connection dropped (crash, kill, or a clean close
    /// without logout). Release every handle this connection owned, exactly
    /// as an explicit logout would: without this a client that dies mid-
    /// session leaks a live controller, its periodic flush timer, and a
    /// registry entry no surviving client may touch (they are refused by
    /// `checkOwned`). Runs on an XPC queue, so it hands the teardown to a
    /// detached task and returns at once — `core.logout` on a wedged session
    /// can take a full recovery cycle, which must not block the connection's
    /// invalidation.
    public func connectionInvalidated() {
        let handles = owned.withLock { state -> [String] in
            state.invalidated = true
            let snapshot = Array(state.handles)
            state.handles.removeAll()
            return snapshot
        }
        budgets.withLock { for h in handles { $0[h] = nil } }
        guard !handles.isEmpty else { return }
        let box = SendableBox(handles)
        Task { [core] in
            for handle in box.value {
                do { try await core.logout(handle) }
                catch { DaemonLog.error("releasing \(handle) after its connection dropped: \(error)") }
            }
        }
    }

    public func logout(session: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkOwned(session) { reply(denied); return }
        release(session)
        let box = SendableBox(reply)
        Task {
            do { try await core.logout(session); box.value(nil) }
            catch { box.value(ISCSIError.nsError(from: error, context: "Disconnecting")) }
        }
    }

    public func capacity(session: String, reply: @escaping (NSNumber, NSNumber, Error?) -> Void) {
        if let denied = checkOwned(session) { reply(0, 0, denied); return }
        let box = SendableBox(reply)
        Task {
            do {
                let (bs, count) = try await core.capacity(session)
                box.value(NSNumber(value: bs), NSNumber(value: count), nil)
            } catch {
                box.value(0, 0, ISCSIError.nsError(from: error,
                                                   context: "Reading the device size"))
            }
        }
    }

    public func localCacheBytes(session: String, reply: @escaping (NSNumber, Error?) -> Void) {
        if let denied = checkOwned(session) { reply(0, denied); return }
        // 0 is off — also the answer for a missing entry: a mount must never
        // fail for a cache.
        let bytes = budgets.withLock { $0[session]?.localCache } ?? 0
        reply(NSNumber(value: bytes), nil)
    }

    /// The most one `read` call may ask for. The extension asks for a cache
    /// chunk or one FSKit request, a few MiB at most; this bounds what a
    /// client can make the root daemon allocate, and keeps a nonsense length
    /// an error rather than a trap.
    static let maxReadLength: Int64 = 64 << 20

    public func read(session: String, offset: NSNumber, length: NSNumber, reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkOwned(session) { reply(nil, denied); return }
        guard offset.int64Value >= 0,
              (0 ... Self.maxReadLength).contains(length.int64Value) else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EINVAL),
                                          context: "Reading \(length) bytes"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let data = try await core.read(session, offset: offset.uint64Value, length: length.intValue)
                box.value(data, nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error, context: "Reading"))
            }
        }
    }

    public func write(session: String, offset: NSNumber, data: Data, reply: @escaping (Error?) -> Void) {
        if let denied = checkOwned(session) { reply(denied); return }
        guard offset.int64Value >= 0, Int64(data.count) <= Self.maxReadLength else {
            reply(ISCSIError.nsError(from: POSIXError(.EINVAL), context: "Writing \(data.count) bytes"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do { try await core.write(session, offset: offset.uint64Value, data: data); box.value(nil) }
            catch { box.value(ISCSIError.nsError(from: error, context: "Writing")) }
        }
    }

    public func flush(session: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkOwned(session) { reply(denied); return }
        let box = SendableBox(reply)
        Task {
            do { try await core.flush(session); box.value(nil) }
            catch { box.value(ISCSIError.nsError(from: error, context: "Flushing")) }
        }
    }

    /// Synchronous and stateless on purpose: it must answer even when the
    /// session engine is wedged — this call is what tells "daemon alive but
    /// stuck" apart from "daemon not running". The two identities are the
    /// core's own `nonisolated` constants, so reading them never waits on it.
    public func daemonInfo(reply: @escaping (Data?, Error?) -> Void) {
        // Bundle.main inside <app>/Contents/MacOS resolves to the containing
        // .app, so this reports the shipping app's version; loose `swift run`
        // has no Info.plist, hence "dev".
        let info = Bundle.main.infoDictionary
        let relaxed: Bool
        #if DEBUG
        relaxed = true
        #else
        relaxed = false
        #endif
        let payload = DaemonInfo(
            version: info?["CFBundleShortVersionString"] as? String ?? "dev",
            build: info?["CFBundleVersion"] as? String ?? "0",
            pid: ProcessInfo.processInfo.processIdentifier,
            authorizationRelaxed: relaxed,
            hostNQN: core.hostNQN,
            initiatorName: core.initiatorName,
            // Which copy launchd runs, so the app can tell a daemon registered
            // from another copy of itself (docs/daemon-registration.md).
            bundlePath: DaemonPlacement.bundlePath(ofBundleAt: Bundle.main.bundleURL),
            // Atomics, so this does not wait on the core either.
            traffic: core.traffic.totals
        )
        do {
            reply(try JSONEncoder().encode(payload), nil)
        } catch {
            reply(nil, error)
        }
    }

    /// The mount table and the restart, swapped by tests so that no test can
    /// read this Mac's mounts as empty and then really kill fskitd.
    nonisolated(unsafe) static var mountTable: () -> [MountTableEntry] = { MountTable.read() }
    nonisolated(unsafe) static var restartFSKit: () throws -> Int32 = {
        // killall, not `launchctl kickstart -k`: SIP forbids launchctl job
        // control on Apple's daemons, while signalling as root is allowed and
        // launchd respawns on demand (docs/backend-a-fskit-notes.md). The
        // argument list is a literal; nothing from the client reaches it.
        let killall = Process()
        killall.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        killall.arguments = ["fskitd"]
        try killall.run()
        killall.waitUntilExit()
        return killall.terminationStatus
    }

    public func refreshFSKitEnablement(reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Turning on the filesystem extension") {
            reply(denied)
            return
        }
        Self.restartLock.lock()
        defer { Self.restartLock.unlock() }
        // Killing fskitd kills every FSKit extension instance on the Mac, in
        // every account, and their volumes go down mid-write
        // (docs/open-questions.md item 14: seen 2026-10-22 and again
        // 2026-11-02, a second account's first Setup taking the first
        // account's attached volume with it). Root sees every account's
        // mounts, so the refusal belongs here, where the kill is; Setup
        // checks first only to say it in its own words.
        let mounted = FSKitRestart.mountsItWouldDisconnect(Self.mountTable())
        guard mounted.isEmpty else {
            let refused = FSKitRestart.Refused(mounted: mounted)
            DaemonLog.error("refreshFSKitEnablement (uid \(account.uid)) refused: would disconnect "
                            + refused.mounted.joined(separator: "; "))
            reply(ISCSIError.nsError(from: refused, context: "Turning on the filesystem extension"))
            return
        }
        do {
            let status = try Self.restartFSKit()
            // Exit 1 (nothing matched) is fine: fskitd is on-demand, and the
            // next mount starts a fresh one that reads the new file.
            DaemonLog.lifecycle("refreshFSKitEnablement (uid \(account.uid)): killall fskitd exited \(status)")
            reply(nil)
        } catch {
            DaemonLog.error("refreshFSKitEnablement failed: \(error)")
            reply(error)
        }
    }

    // MARK: - Configured targets

    public func listTargets(reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Reading saved targets") { reply(nil, denied); return }
        let box = SendableBox(reply)
        Task {
            do { box.value(try JSONEncoder().encode(await targets.all()), nil) }
            catch { box.value(nil, ISCSIError.nsError(from: error, context: "Reading saved targets")) }
        }
    }

    public func saveTarget(_ record: Data, reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Saving the target") { reply(nil, denied); return }
        guard record.count <= Self.maxRecordPayloadBytes else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EMSGSIZE), context: "Saving the target"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let owner = self.owner
                let decoded = try JSONDecoder().decode(TargetRecord.self, from: record)
                let stored = try await targets.save(decoded) { changedID in
                    // Repointing an existing target ID to another host/port/IQN
                    // must not carry over stored CHAP credentials to the new endpoint.
                    try KeychainStore.deleteAllSecrets(for: changedID, owner: owner)
                }
                await self.ensureServers(after: stored)
                box.value(try JSONEncoder().encode(stored), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error, context: "Saving the target"))
            }
        }
    }

    /// Every saved target has a server, so a target saved at a new address
    /// gets one here. A failure is logged and the save still answered: the
    /// target, which is what the caller asked for, is saved, and
    /// `listServers` makes the same repair — and reports the same failure —
    /// the next time it is asked.
    private func ensureServers(after saved: TargetRecord) async {
        let all = await targets.all()
        do { try await servers.ensureServers(for: all) }
        catch {
            DaemonLog.error("saved \(saved.displayName) at \(saved.host):\(saved.port) "
                            + "but could not add its server: \(error)")
        }
    }

    public func deleteTarget(id: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Deleting the target") { reply(denied); return }
        let box = SendableBox(reply)
        Task {
            do {
                // Preserve the app's ID-based repair path, including duplicate IDs.
                let owner = self.owner
                try await targets.remove(id: id) {
                    try KeychainStore.deleteAllSecrets(for: id, owner: owner)
                }
                box.value(nil)
            } catch {
                box.value(ISCSIError.nsError(from: error, context: "Deleting the target"))
            }
        }
    }

    public func deleteTargetIfUnchanged(_ data: Data, reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Deleting the target") { reply(denied); return }
        guard data.count <= Self.maxRecordPayloadBytes else {
            reply(ISCSIError.nsError(from: POSIXError(.EMSGSIZE), context: "Deleting the target"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                try await remove(JSONDecoder().decode(TargetRecord.self, from: data))
                box.value(nil)
            } catch {
                box.value(ISCSIError.nsError(from: error, context: "Deleting the target"))
            }
        }
    }

    private func remove(_ record: TargetRecord) async throws {
        // Secrets first: a keychain refusal must leave the record available
        // for retry. Deleting the record first would lose the only pointer to
        // credentials that could be inherited by a later target using its ID.
        let targets = self.targets
        let owner = self.owner
        try await core.withTargetRemoval(record: record, owner: owner) {
            try await targets.delete(expected: record) {
                try KeychainStore.deleteAllSecrets(for: record.id, owner: owner)
            }
        }
    }

    // MARK: - Credentials

    public func setCHAPSecret(targetID: String, secret: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Saving the CHAP secret") { reply(denied); return }
        reply(Self.storeSecret(secret, for: targetID, owner: owner, kind: .initiator,
                               context: "Saving the CHAP secret"))
    }

    public func deleteCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Removing the CHAP secret") { reply(denied); return }
        guard KeychainStore.isValidTargetID(targetID) else {
            reply(ISCSIError.nsError(from: POSIXError(.EINVAL), context: "Removing the CHAP secret"))
            return
        }
        do {
            try KeychainStore.deleteCHAPSecret(for: targetID, owner: owner)
            reply(nil)
        } catch {
            reply(ISCSIError.nsError(from: error, context: "Removing the CHAP secret"))
        }
    }

    /// Store, then read back and compare. Both halves matter: the store's
    /// status is what says *why* a write was refused, and only an exact
    /// read-back proves the new secret is the one in force — a non-nil
    /// read-back was satisfied by the old secret surviving a failed rotation.
    static func storeSecret(_ secret: String, for targetID: String, owner: uid_t,
                            kind: KeychainStore.Kind, context: String) -> Error? {
        do {
            try storeVerified(secret, for: targetID, owner: owner, kind: kind)
            return nil
        } catch {
            return ISCSIError.nsError(from: error, context: context)
        }
    }

    /// `storeSecret`'s store and read-back, throwing the cause unwrapped.
    static func storeVerified(_ secret: String, for targetID: String, owner: uid_t,
                              kind: KeychainStore.Kind) throws {
        try KeychainStore.store(secret, for: targetID, owner: owner, kind: kind)
        guard KeychainStore.chapSecret(for: targetID, owner: owner, kind: kind) == secret else {
            throw KeychainStore.StoreFailure.notPersisted
        }
    }

    public func hasCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) {
        guard role == .full, KeychainStore.isValidTargetID(targetID) else { reply(false); return }
        reply(KeychainStore.chapSecret(for: targetID, owner: owner) != nil)
    }

    public func setMutualCHAPSecret(targetID: String, secret: String,
                                    reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Saving the mutual CHAP secret") { reply(denied); return }
        reply(Self.storeSecret(secret, for: targetID, owner: owner, kind: .mutual,
                               context: "Saving the mutual CHAP secret"))
    }

    public func deleteMutualCHAPSecret(targetID: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Removing the mutual CHAP secret") { reply(denied); return }
        guard KeychainStore.isValidTargetID(targetID) else {
            reply(ISCSIError.nsError(from: POSIXError(.EINVAL), context: "Removing the mutual CHAP secret"))
            return
        }
        do {
            try KeychainStore.deleteCHAPSecret(for: targetID, owner: owner, kind: .mutual)
            reply(nil)
        } catch {
            reply(ISCSIError.nsError(from: error, context: "Removing the mutual CHAP secret"))
        }
    }

    public func hasMutualCHAPSecret(targetID: String, reply: @escaping (Bool) -> Void) {
        guard role == .full, KeychainStore.isValidTargetID(targetID) else { reply(false); return }
        reply(KeychainStore.chapSecret(for: targetID, owner: owner, kind: .mutual) != nil)
    }

    // MARK: - Discovery and inspection

    public func discoverTargets(host: String, port: NSNumber, chapUser: String?,
                                chapSecret: String?, interfaceName: String?,
                                interfaceFallback: Bool,
                                reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Discovering targets at \(host)") { reply(nil, denied); return }
        guard let validPort = Self.validPort(port) else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EINVAL),
                                          context: "Discovering targets at \(host)"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                // Unlike login, this legitimately takes a secret from the
                // caller: discovery happens before a target is saved, so there
                // is no record to resolve against. Validated here so a bad
                // secret fails with a reason, not the portal's bare
                // "authentication failure".
                let chap: CHAP.Credentials? = try {
                    guard let chapUser, let chapSecret else { return nil }
                    return try CHAP.Credentials.validated(name: chapUser, secret: chapSecret)
                }()
                let found = try await core.discover(
                    host: host, port: validPort, chap: chap,
                    binding: InterfaceBinding.named(interfaceName, fallback: interfaceFallback))
                let info = found.map {
                    DiscoveredTargetInfo(targetIQN: $0.name, addresses: $0.addresses)
                }
                box.value(try JSONEncoder().encode(info), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error,
                                                  context: "Discovering targets at \(host)"))
            }
        }
    }

    public func discoverSubsystems(host: String, port: NSNumber, interfaceName: String?,
                                   interfaceFallback: Bool,
                                   reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Discovering NVMe subsystems at \(host)") { reply(nil, denied); return }
        guard let validPort = Self.validPort(port) else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EINVAL),
                                          context: "Discovering NVMe subsystems at \(host)"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let found = try await core.discoverSubsystems(
                    host: host, port: validPort,
                    binding: InterfaceBinding.named(interfaceName, fallback: interfaceFallback))
                let info = found.map {
                    DiscoveredTargetInfo(targetIQN: $0.name, addresses: $0.addresses)
                }
                box.value(try JSONEncoder().encode(info), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error,
                                                  context: "Discovering NVMe subsystems at \(host)"))
            }
        }
    }

    public func listUnits(host: String, port: NSNumber, targetIQN: String,
                          chapUser: String?, chapSecret: String?,
                          interfaceName: String?, interfaceFallback: Bool,
                          reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Listing the units of \(targetIQN)") { reply(nil, denied); return }
        guard let validPort = Self.validPort(port) else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EINVAL),
                                          context: "Listing the units of \(targetIQN)"))
            return
        }
        let box = SendableBox(reply)
        Task {
            var presented: ISCSIError.LoginIdentity?
            do {
                let chap = try await self.listingCredentials(
                    host: host, port: validPort, targetIQN: targetIQN,
                    chapUser: chapUser, chapSecret: chapSecret)
                presented = self.identity(targetIQN: targetIQN, chap: chap)
                let units = try await core.listUnits(
                    host: host, port: validPort, targetIQN: targetIQN, chap: chap,
                    binding: InterfaceBinding.named(interfaceName, fallback: interfaceFallback))
                box.value(try JSONEncoder().encode(units), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error,
                                                  context: "Listing the units of \(targetIQN)",
                                                  presentedAs: presented))
            }
        }
    }

    /// Which CHAP identity a unit listing presents. A secret typed into the
    /// sheet wins, validated as discovery validates one: the user is entering
    /// or changing it, and the sheet runs before Save. Otherwise the saved
    /// record for this name at this portal — whatever LUN it names, since the
    /// LUN is what the listing is for — lends its identity exactly as `login`
    /// resolves it, refusals included. No record and nothing typed is an
    /// unauthenticated session, which is what discovery already does.
    private func listingCredentials(host: String, port: UInt16, targetIQN: String,
                                    chapUser: String?, chapSecret: String?)
        async throws -> CHAP.Credentials? {
        if let chapUser, !chapUser.isEmpty, let chapSecret, !chapSecret.isEmpty {
            return try CHAP.Credentials.validated(name: chapUser, secret: chapSecret)
        }
        guard let record = await targets.record(host: host, port: port, targetIQN: targetIQN) else {
            return nil
        }
        return try await credentials(host: host, port: port, targetIQN: targetIQN,
                                     lun: record.lun).chap
    }

    public func testConnection(host: String, port: NSNumber, targetIQN: String,
                               lun: NSNumber,
                               reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Connecting to \(targetIQN)") { reply(nil, denied); return }
        guard let validPort = Self.validPort(port), let validLUN = Self.validLUN(lun) else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EINVAL),
                                          context: "Connecting to \(targetIQN)"))
            return
        }
        let box = SendableBox(reply)
        Task {
            var presented: ISCSIError.LoginIdentity?
            do {
                // Same credential resolution as login, deliberately: this is
                // the UI's "are these credentials right?" probe, and resolving
                // any differently would validate something the user never runs —
                // the interface pin included.
                let (record, chap) = try await self.credentials(
                    host: host, port: validPort,
                    targetIQN: targetIQN, lun: validLUN)
                presented = self.identity(targetIQN: targetIQN, chap: chap)
                // No flush policy: a probe lives milliseconds and stays
                // write-through rather than spinning up a flush timer.
                let handle = try await core.login(
                    host: host, port: validPort, targetIQN: targetIQN,
                    lun: validLUN, chap: chap, binding: record.interfaceBinding,
                    owner: self.owner,
                    validateConfiguration: { [targets = self.targets] in try await targets.validate(record) })
                // Always close, even when reading the capacity fails: a probe
                // must not leave a session behind.
                defer { Task { try? await self.core.logout(handle) } }

                let (blockSize, blockCount) = try await core.capacity(handle)
                let info = LUNInfo(lun: validLUN, blockSize: blockSize,
                                   blockCount: blockCount)
                box.value(try JSONEncoder().encode(info), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error,
                                                  context: "Connecting to \(targetIQN)",
                                                  presentedAs: presented))
            }
        }
    }

    public func removeAllData(reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Removing saved data") { reply(denied); return }
        let box = SendableBox(reply)
        Task {
            // Secrets first: the lists of what to delete live in the files we
            // are about to remove — so the files stay while any secret does,
            // and running this again can finish the job.
            var refused: [String] = []
            for target in await targets.all() {
                do { try KeychainStore.deleteAllSecrets(for: target.id, owner: owner) }
                catch { refused.append("\(target.displayName): \(error.localizedDescription)") }
            }
            for server in await servers.all() {
                do { try KeychainStore.deleteServerSecret(for: server.id, owner: owner) }
                catch { refused.append("\(server.title): \(error.localizedDescription)") }
            }
            guard refused.isEmpty else {
                DaemonLog.error("removeAllData: kept the target and server lists; the keychain "
                                + "refused " + refused.joined(separator: "; "))
                box.value(ISCSIError.nsError(
                    from: KeychainStore.StoreFailure.notRemoved(refused),
                    context: "Removing saved passwords"))
                return
            }
            do {
                // One directory holds both files; the server store's cache is
                // dropped once it is gone.
                try await targets.removeConfiguration { [account] in try account.remove() }
                await servers.removeConfiguration()
                DaemonLog.lifecycle("removeAllData: cleared \(account.directory.path)")
                box.value(nil)
            } catch {
                box.value(ISCSIError.nsError(from: error, context: "Removing saved data"))
            }
        }
    }

    public func otherAccountsWithData(reply: @escaping (NSNumber) -> Void) {
        guard role == .full else { reply(0); return }
        reply(NSNumber(value: account.otherAccountsWithTargets()))
    }

    public func listSessionsDetailed(reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Listing sessions") { reply(nil, denied); return }
        let box = SendableBox(reply)
        let uid = account.uid
        Task {
            do { box.value(try JSONEncoder().encode(await core.sessionDetails(forOwner: uid)), nil) }
            catch { box.value(nil, ISCSIError.nsError(from: error, context: "Listing sessions")) }
        }
    }

    // MARK: - Servers

    public func listServers(reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Reading saved servers") { reply(nil, denied); return }
        let box = SendableBox(reply)
        Task {
            do {
                // The whole migration: targets saved before servers existed
                // get theirs on the first listing after the update.
                let targets = await self.targets.all()
                let servers = try await self.servers.ensureServers(for: targets)
                box.value(try JSONEncoder().encode(servers), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error, context: "Reading saved servers"))
            }
        }
    }

    public func saveServer(_ data: Data, reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Saving the server") { reply(nil, denied); return }
        guard data.count <= Self.maxRecordPayloadBytes else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EMSGSIZE), context: "Saving the server"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let stored = try await save(JSONDecoder().decode(ServerRecord.self, from: data))
                box.value(try JSONEncoder().encode(stored), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error, context: "Saving the server"))
            }
        }
    }

    /// Insert or update a server, and when an edit changes its address, move
    /// its saved targets with it.
    ///
    /// Moving rewrites the targets' host and port, which changes their mount
    /// points (`MountpointTag` hashes the portal), so it runs only with every
    /// one of them reserved against login: a logged-in target refuses the
    /// whole save before anything is written. The server is written before
    /// its targets, and put back if they cannot follow. In the moment between
    /// the two writes a listing can find the targets with no server and make
    /// one at the old address, which is left empty; the other order would let
    /// it make one at the new address, and this server's save would then be
    /// refused as a merge.
    ///
    /// A change of protocol is refused before any of that (and again by
    /// `saveRefusingMerge`, in the turn that writes): it is not a move, and
    /// reserving the targets for one would only wait on them first.
    private func save(_ record: ServerRecord) async throws -> ServerRecord {
        let servers = self.servers
        let targets = self.targets
        let existing = await servers.all().first(where: { $0.id == record.id })
        if let existing, existing.isNVMe != record.isNVMe {
            throw ServerConfigurationError.protocolChanged(server: existing.title)
        }
        guard let existing, !Self.isSameAddress(existing, record) else {
            return try await servers.saveRefusingMerge(record)
        }
        let moving = await targets.all().filter { ServerMembership.owns(existing, $0) }
        return try await withTargetRemovals(of: moving) {
            // Reserving can wait seconds on a unit. What was read before must
            // still hold, or the rewrite could move a target nothing reserved.
            guard await servers.all().first(where: { $0.id == record.id }) == existing,
                  await targets.all().filter({ ServerMembership.owns(existing, $0) }) == moving
            else { throw ServerRemovalError.changed }

            let stored = try await servers.saveRefusingMerge(record)
            do {
                let moved = try await targets.rewritePortal(of: existing, toHost: record.host,
                                                            port: record.port)
                DaemonLog.lifecycle("moved \(existing.title) from \(existing.host):\(existing.port) "
                                    + "to \(record.host):\(record.port) with \(moved.count) "
                                    + "saved target(s)")
            } catch {
                do { try await servers.saveRefusingMerge(existing) } catch let restore {
                    DaemonLog.error("moving \(existing.title): its targets stayed at "
                                    + "\(existing.host):\(existing.port), and putting the "
                                    + "server back there failed: \(restore)")
                }
                throw error
            }
            return stored
        }
    }

    /// Whether an edit leaves a server where its targets are. The host is
    /// compared as `ServerMembership` compares it, so a change of case moves
    /// nothing and leaves every mount point alone.
    private static func isSameAddress(_ a: ServerRecord, _ b: ServerRecord) -> Bool {
        a.port == b.port && a.host.caseInsensitiveCompare(b.host) == .orderedSame
    }

    public func deleteServerIfUnchanged(_ data: Data, reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Removing the server") { reply(denied); return }
        guard data.count <= Self.maxRecordPayloadBytes else {
            reply(ISCSIError.nsError(from: POSIXError(.EMSGSIZE), context: "Removing the server"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                try await remove(JSONDecoder().decode(ServerRecord.self, from: data))
                box.value(nil)
            } catch {
                box.value(ISCSIError.nsError(from: error, context: "Removing the server"))
            }
        }
    }

    /// The server, every target it owns, and all their secrets. Each target
    /// goes as `remove(_:)` removes one, secrets before the record, and the
    /// server last, its secret before it: a keychain refusal anywhere leaves
    /// whatever names the refused secret in place, still under its server,
    /// and calling this again finishes the job.
    ///
    /// Reserving can wait seconds on a unit, and the server can be edited
    /// meanwhile without moving (its name, its discovery user). So the
    /// server is compared again with the targets, once all are reserved and
    /// before anything is deleted: found changed only by the last step, it
    /// would have cost every target and secret for a refusal.
    private func remove(_ expected: ServerRecord) async throws {
        let servers = self.servers
        let targets = self.targets
        let owner = self.owner
        guard await servers.all().first(where: { $0.id == expected.id }) == expected else {
            throw ServerRemovalError.changed
        }
        let owned = await targets.all().filter { ServerMembership.owns(expected, $0) }
        try await withTargetRemovals(of: owned) {
            guard await servers.all().first(where: { $0.id == expected.id }) == expected,
                  await targets.all().filter({ ServerMembership.owns(expected, $0) }) == owned
            else { throw ServerRemovalError.changed }
            for target in owned {
                try await targets.delete(expected: target) {
                    try KeychainStore.deleteAllSecrets(for: target.id, owner: owner)
                }
            }
            try await servers.delete(expected: expected) {
                try KeychainStore.deleteServerSecret(for: expected.id, owner: owner)
            }
        }
    }

    /// `core.withTargetRemoval` for every record at once: `operation` runs
    /// only once all are reserved, and a refusal of any one releases those
    /// already held, each by its own `defer` as the error unwinds.
    ///
    /// The core reserves a unit — the target name without case, and the LUN —
    /// not a record, and a second reservation of a unit waits on the first
    /// until it gives up as "in use". So each unit is reserved once, and units
    /// are always taken in the same order, so that two calls whose units
    /// overlap cannot each hold one the other is waiting for.
    private func withTargetRemovals<T: Sendable>(
        of records: [TargetRecord], operation: @Sendable () async throws -> T
    ) async throws -> T {
        let byUnit = Dictionary(records.map { (DaemonCore.UnitKey(targetIQN: $0.targetIQN,
                                                                  lun: $0.lun), $0) },
                                uniquingKeysWith: { first, _ in first })
        let ordered = byUnit.sorted { ($0.key.name, $0.key.unit) < ($1.key.name, $1.key.unit) }
            .map(\.value)
        let owner = self.owner
        let result = OSAllocatedUnfairLock<T?>(initialState: nil)
        try await Self.reserving(ordered[...], in: core, owner: owner) {
            let value = try await operation()
            result.withLock { $0 = value }
        }
        // Cannot be nil: `reserving` returns only after `operation` has, or
        // throws. Thrown rather than trapped all the same: this is a root
        // daemon serving every account's sessions.
        guard let value = result.withLock({ $0 }) else {
            DaemonLog.error("withTargetRemovals: the reserved operation returned without a result")
            throw ReservationError.noResult
        }
        return value
    }

    /// What `withTargetRemovals` throws if its operation ran and left no
    /// result, which nothing should be able to make happen.
    private enum ReservationError: Error, LocalizedError {
        case noResult
        var errorDescription: String? {
            "The background service could not finish the change: an internal step returned nothing."
        }
        var recoverySuggestion: String? { "Refresh and retry." }
    }

    private static func reserving(_ records: ArraySlice<TargetRecord>, in core: DaemonCore,
                                  owner: uid_t,
                                  operation: @Sendable () async throws -> Void) async throws {
        guard let first = records.first else { return try await operation() }
        try await core.withTargetRemoval(record: first, owner: owner) {
            try await reserving(records.dropFirst(), in: core, owner: owner, operation: operation)
        }
    }

    public func setServerCHAPSecret(serverID: String, secret: String,
                                    reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Saving the server's CHAP secret") { reply(denied); return }
        guard KeychainStore.isValidTargetID(serverID) else {
            reply(ISCSIError.nsError(from: POSIXError(.EINVAL), context: "Saving the server's CHAP secret"))
            return
        }
        let box = SendableBox(reply)
        let servers = self.servers
        let owner = self.owner
        Task {
            let context = "Saving the server's CHAP secret"
            // Only under a saved server: `removeAllData` finds server secrets
            // through the list, so one filed under any other id would outlive
            // uninstall.
            guard await servers.all().contains(where: { $0.id == serverID }) else {
                box.value(ISCSIError.nsError(from: ServerConfigurationError.unknownServer,
                                             context: context))
                return
            }
            do {
                // Read back and compared, as `storeSecret` does for a target's.
                try KeychainStore.storeServerSecret(secret, for: serverID, owner: owner)
                guard try KeychainStore.serverSecret(for: serverID, owner: owner) == secret else {
                    throw KeychainStore.StoreFailure.notPersisted
                }
                box.value(nil)
            } catch {
                box.value(ISCSIError.nsError(from: error, context: context))
            }
        }
    }

    public func deleteServerCHAPSecret(serverID: String, reply: @escaping (Error?) -> Void) {
        if let denied = checkFullAccess("Removing the server's CHAP secret") { reply(denied); return }
        guard KeychainStore.isValidTargetID(serverID) else {
            reply(ISCSIError.nsError(from: POSIXError(.EINVAL), context: "Removing the server's CHAP secret"))
            return
        }
        do {
            try KeychainStore.deleteServerSecret(for: serverID, owner: owner)
            reply(nil)
        } catch {
            reply(ISCSIError.nsError(from: error, context: "Removing the server's CHAP secret"))
        }
    }

    public func hasServerCHAPSecret(serverID: String, reply: @escaping (Bool) -> Void) {
        guard role == .full, KeychainStore.isValidTargetID(serverID) else { reply(false); return }
        let found: Bool
        do {
            found = try KeychainStore.serverSecret(for: serverID, owner: owner) != nil
        } catch {
            // The reply has no room for why, so the log keeps it. "No secret"
            // sends the user to enter one, which is also the way out of this.
            DaemonLog.auth("keychain read of the discovery secret for \(serverID): \(error)")
            found = false
        }
        reply(found)
    }

    public func discoverServer(id: String, reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Discovering targets") { reply(nil, denied); return }
        let box = SendableBox(reply)
        Task {
            var context = "Discovering targets"
            do {
                guard let server = await servers.all().first(where: { $0.id == id }) else {
                    throw ServerConfigurationError.unknownServer
                }
                let binding = InterfaceBinding.named(server.networkInterface,
                                                     fallback: server.interfaceFallback ?? false)
                let found: [DiscoveredTarget]
                if server.isNVMe {
                    context = "Discovering NVMe subsystems at \(server.host)"
                    found = try await core.discoverSubsystems(host: server.host, port: server.port,
                                                              binding: binding)
                } else {
                    context = "Discovering targets at \(server.host)"
                    found = try await core.discover(host: server.host, port: server.port,
                                                    chap: try discoveryCredentials(for: server),
                                                    binding: binding)
                }
                let info = found.map {
                    DiscoveredTargetInfo(targetIQN: $0.name, addresses: $0.addresses)
                }
                box.value(try JSONEncoder().encode(info), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error, context: context))
            }
        }
    }

    /// What a saved server presents for discovery, resolved as `credentials`
    /// resolves a target's: no user is unauthenticated, as configured, and a
    /// user whose secret is missing is refused rather than sent without one.
    private func discoveryCredentials(for server: ServerRecord) throws -> CHAP.Credentials? {
        guard let user = server.chapUser, !user.isEmpty else { return nil }
        guard let secret = try KeychainStore.serverSecret(for: server.id, owner: owner) else {
            throw ServerConfigurationError.secretMissing(user: user, server: server.title)
        }
        return try CHAP.Credentials.validated(name: user, secret: secret)
    }

    public func saveTarget(_ record: Data, fromServer serverID: String,
                           reply: @escaping (Data?, Error?) -> Void) {
        if let denied = checkFullAccess("Saving the target") { reply(nil, denied); return }
        guard record.count <= Self.maxRecordPayloadBytes else {
            reply(nil, ISCSIError.nsError(from: POSIXError(.EMSGSIZE), context: "Saving the target"))
            return
        }
        let box = SendableBox(reply)
        Task {
            do {
                let stored = try await save(JSONDecoder().decode(TargetRecord.self, from: record),
                                            fromServer: serverID)
                box.value(try JSONEncoder().encode(stored), nil)
            } catch {
                box.value(nil, ISCSIError.nsError(from: error, context: "Saving the target"))
            }
        }
    }

    /// Save a target its server offered, giving a record with no CHAP user
    /// the server's, and the server's secret with it, so that the client
    /// never holds it.
    ///
    /// The server's secret is read before anything is written, so a missing
    /// or refused one fails the save whole. Then the record, then the copy:
    /// the record is how removal finds a secret, so a copy written first and
    /// stranded by a failed save would wait under that id for whatever target
    /// is saved with it next. This way round a failed copy leaves a target
    /// naming a user with no secret saved, which login refuses with the way
    /// out (`DaemonAuthError.secretMissing`), and the call says why.
    private func save(_ record: TargetRecord, fromServer serverID: String) async throws
        -> TargetRecord {
        let owner = self.owner
        guard let server = await servers.all().first(where: { $0.id == serverID }) else {
            throw ServerConfigurationError.unknownServer
        }
        guard ServerMembership.owns(server, record) else {
            throw ServerConfigurationError.notOnServer(target: record.displayName,
                                                       server: server.title)
        }
        var incoming = record
        var inherited: String?
        // An empty user is no user: login treats it as unauthenticated.
        if incoming.chapUser?.isEmpty ?? true, let user = server.chapUser, !user.isEmpty {
            guard let secret = try KeychainStore.serverSecret(for: server.id, owner: owner) else {
                throw ServerConfigurationError.secretMissing(user: user, server: server.title)
            }
            incoming.chapUser = user
            inherited = secret
        }
        let stored = try await targets.save(incoming) { changedID in
            try KeychainStore.deleteAllSecrets(for: changedID, owner: owner)
        }
        if let inherited {
            try Self.storeVerified(inherited, for: stored.id, owner: owner, kind: .initiator)
        }
        return stored
    }
}

/// XPC listener delegate that hands each connection an ISCSIXPCService.
public final class ISCSIListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let core: DaemonCore
    private let root: ConfigurationRoot
    /// One of each per account for the daemon's life, shared by every
    /// connection from it, so that one actor serializes that account's
    /// writes to each file.
    private struct AccountStores {
        let targets: TargetStore
        let servers: ServerStore
    }
    private let stores = OSAllocatedUnfairLock(initialState: [uid_t: AccountStores]())
    private let adoption: LegacyConfigurationAdoption

    public init(core: DaemonCore, root: ConfigurationRoot = .system) {
        self.core = core
        self.root = root
        self.adoption = LegacyConfigurationAdoption(root: root)
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Before resume() and before anything is exported: once resumed the
        // peer can start calling, so a later check is a race it can win.
        guard ClientAuthorization.authorize(connection) else { return false }

        let iface = NSXPCInterface(with: ISCSIDaemonProtocol.self)
        // The kernel's record of the peer, which a client cannot influence.
        // Reading it is all that happens here: anything with an effect waits
        // for a message that has passed the requirement above.
        let account = root.account(connection.effectiveUserIdentifier)
        let mine = stores.withLock { stores in
            if let existing = stores[account.uid] { return existing }
            let made = AccountStores(targets: TargetStore(url: account.targetsURL),
                                     servers: ServerStore(url: account.serversURL))
            stores[account.uid] = made
            return made
        }
        let peerID = ClientAuthorization.signingIdentifier(for: connection)
        let role: ISCSIXPCService.ClientRole =
            (peerID == "me.herko.iSCSIInitiator.fsext") ? .volumeDataPlane : .full
        let service = ISCSIXPCService(core: core,
                                      account: account,
                                      adoption: adoption,
                                      targets: mine.targets, servers: mine.servers, role: role)
        connection.exportedInterface = iface
        connection.exportedObject = service
        // A dead peer surfaces here as invalidation; release its sessions so a
        // crashed client does not leak one. The service never holds the
        // connection, so this strong capture makes no cycle. Set before
        // resume(), so a connection that dies during setup is still cleaned.
        connection.invalidationHandler = { service.connectionInvalidated() }
        connection.resume()
        return true
    }
}
#endif
