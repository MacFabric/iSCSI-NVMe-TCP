//
//  XPCServiceTests.swift
//
//  `ISCSIXPCService` is the whole surface the app and the FSKit extension
//  reach the daemon through. It decides which credentials a login uses and
//  which caller may touch which session — the only thing between a
//  compromised client and someone else's volume.
//
//  No XPC connection involved: the service is a plain object with reply
//  blocks, driven directly.
//

import Foundation
import Security
import Testing
@testable import iSCSIDaemon
@testable import InitiatorShared
@testable import iSCSIKit
import iSCSIMockTarget
import NVMeMockTarget

@Suite("XPC service surface")
struct XPCServiceTests {

    private static let targetIQN = "iqn.2026-08.test.example:disk0"

    /// A daemon core backed by MockTarget over MemoryPipe, plus a TargetStore
    /// in a fresh temp file so nothing leaks between tests. `unitClaimWait`
    /// is how long a removal waits on a unit in use before refusing.
    private func makeCore(
        targetConfig: MockTargetConfig = MockTargetConfig(),
        unitClaimWait: Duration = .seconds(10),
        tune: (inout TargetRecord) -> Void = { _ in }
    ) async throws -> (DaemonCore, HarnessBox, TargetStore, TargetRecord) {
        let disk = RAMDisk()
        let harnesses = HarnessBox()
        let core = DaemonCore(initiatorName: "iqn.test:initiator",
                              unitClaimWait: unitClaimWait) { _, _, _ in
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            let target = MockTarget(config: targetConfig, disk: disk,
                                    transport: targetSide)
            harnesses.add(Task { await target.run() })
            return initiatorSide
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("targets.json")
        let store = TargetStore(url: url)
        var record = TargetRecord(id: UUID().uuidString, displayName: "Mock",
                                  host: "mock", port: 3260,
                                  targetIQN: Self.targetIQN, lun: 0)
        tune(&record)
        try await store.save(record)
        return (core, harnesses, store, record)
    }

    private func login(_ service: ISCSIXPCService, lun: UInt64 = 0) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            service.login(host: "mock", port: 3260, targetIQN: Self.targetIQN,
                          lun: NSNumber(value: lun)) { handle, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: handle!) }
            }
        }
    }

    private func loginResult(_ service: ISCSIXPCService,
                             host: String = "mock",
                             targetIQN: String = XPCServiceTests.targetIQN)
        async -> (String?, Error?) {
        await withCheckedContinuation { continuation in
            service.login(host: host, port: 3260, targetIQN: targetIQN, lun: 0) {
                continuation.resume(returning: ($0, $1))
            }
        }
    }

    // MARK: - Credential resolution
    //
    // The branch that decides what a login authenticates as. A nil here is not
    // "no preference", it is "log in unauthenticated" — so every way of
    // *failing* to resolve credentials has to be an error rather than a nil.

    @Test("a target with no CHAP user logs in unauthenticated")
    func noCredentialsConfiguredLogsInAnyway() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)
        let (handle, error) = await loginResult(service)
        #expect(error == nil)
        #expect(handle != nil)
    }

    /// The failure this guards is invisible from every layer above: a record
    /// that names a CHAP user but whose secret cannot be found must not fall
    /// back to an unauthenticated session that looks identical to a good one.
    @Test("a CHAP user with no stored secret fails the login instead of downgrading")
    func missingSecretIsAnErrorNotADowngrade() async throws {
        let (core, _harness, store, _) = try await makeCore { $0.chapUser = "someone" }
        let service = ISCSIXPCService(core: core, targets: store)
        let (handle, error) = await loginResult(service)
        #expect(handle == nil)
        #expect(error != nil)
        #expect("\(error!)".contains("CHAP") || "\(error!)".contains("secret"),
                "the error should name the missing secret, got: \(error!)")
    }

    /// The daemon's own refusals are worded to name the fix; the wording is
    /// worth nothing if only the description survives the XPC crossing.
    @Test("a missing secret reaches the app with its way out")
    func missingSecretKeepsRecoverySuggestion() async throws {
        let fake = FakeKeychain()
        let previous = KeychainStore.backend
        KeychainStore.backend = fake
        defer { KeychainStore.backend = previous }

        let (core, _harness, store, _) = try await makeCore { $0.chapUser = "someone" }
        let service = ISCSIXPCService(core: core, targets: store)
        let (_, error) = await loginResult(service)
        let recovery = (error as NSError?)?.localizedRecoverySuggestion ?? ""
        #expect(recovery.contains("enter its CHAP secret"), "got: \(recovery)")
    }

    @Test("logging in to a target the daemon has no record of is refused")
    func unknownTargetIsRefused() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)
        let (handle, error) = await loginResult(service, targetIQN: "iqn.2026-08.test.example:nope")
        #expect(handle == nil)
        #expect(error != nil)
    }

    /// While `CHAP.mutualIsOffered` is false, a record that still names a
    /// mutual user must be ignored — the UI to clear it is gone, so a login
    /// that insisted on mutual would be unfixable from the app.
    @Test func aStoredMutualUserIsIgnoredWhileMutualIsSwitchedOff() async throws {
        let fake = FakeKeychain()
        let previous = KeychainStore.backend
        KeychainStore.backend = fake
        defer { KeychainStore.backend = previous }

        // One-way CHAP only — the configuration the gate keeps working.
        var targetConfig = MockTargetConfig()
        targetConfig.requireChap = true
        targetConfig.chapUser = "initiator-user"
        targetConfig.chapSecret = "initiator-secret-long"
        let (core, _harness, store, record) = try await makeCore(targetConfig: targetConfig) {
            $0.chapUser = "initiator-user"
            $0.mutualChapUser = "peer-user"      // named, with no secret stored
        }
        try KeychainStore.store("initiator-secret-long", for: record.id, owner: testOwner, kind: .initiator)

        let service = ISCSIXPCService(core: core, targets: store)
        let (handle, error) = await loginResult(service)

        #expect(CHAP.mutualIsOffered == false, "this test describes the switched-off state")
        #expect(error == nil, "a stored mutual user must not fail the login while mutual is off")
        #expect(handle != nil)
    }

    // MARK: - Handle scoping
    //
    // Handles are connection-scoped. Every session-keyed call checks that the
    // caller opened the handle it is naming; these assert it on each one,
    // because the check is per-method and a new method can silently omit it.

    @Test("every session-scoped call refuses a handle the caller does not own")
    func sessionScopedCallsAreOwnershipChecked() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let owner = ISCSIXPCService(core: core, targets: store)
        let stranger = ISCSIXPCService(core: core, targets: store)
        let handle = try await login(owner)

        await confirmation("each call is refused", expectedCount: 6) { refused in
            await withCheckedContinuation { c in
                stranger.localCacheBytes(session: handle) { _, e in
                    if e != nil { refused() }; c.resume()
                }
            }
            await withCheckedContinuation { c in
                stranger.capacity(session: handle) { _, _, e in
                    if e != nil { refused() }; c.resume()
                }
            }
            await withCheckedContinuation { c in
                stranger.read(session: handle, offset: 0, length: 512) { _, e in
                    if e != nil { refused() }; c.resume()
                }
            }
            await withCheckedContinuation { c in
                stranger.write(session: handle, offset: 0, data: Data(count: 512)) { e in
                    if e != nil { refused() }; c.resume()
                }
            }
            await withCheckedContinuation { c in
                stranger.flush(session: handle) { e in
                    if e != nil { refused() }; c.resume()
                }
            }
            await withCheckedContinuation { c in
                stranger.logout(session: handle) { e in
                    if e != nil { refused() }; c.resume()
                }
            }
        }
    }

    /// The other half: the owner is not locked out by its own check.
    @Test("the session's owner can use it")
    func ownerIsNotLockedOut() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)
        let handle = try await login(service)

        let (blockSize, blockCount, error) = await withCheckedContinuation { c in
            service.capacity(session: handle) { c.resume(returning: ($0, $1, $2)) }
        }
        #expect(error == nil)
        #expect(blockSize.intValue > 0)
        #expect(blockCount.intValue > 0)
    }

    // MARK: - Block I/O across the boundary

    @Test("a write is readable back through the same surface")
    func writeThenReadRoundTrips() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)
        let handle = try await login(service)
        let payload = Data((0 ..< 4096).map { UInt8($0 & 0xFF) })

        let writeError = await withCheckedContinuation { c in
            service.write(session: handle, offset: 8192, data: payload) { c.resume(returning: $0) }
        }
        #expect(writeError == nil)

        let (data, readError) = await withCheckedContinuation { c in
            service.read(session: handle, offset: 8192, length: 4096) { c.resume(returning: ($0, $1)) }
        }
        #expect(readError == nil)
        #expect(data == payload)
    }

    // MARK: - Replies that cross as encoded DTOs
    //
    // These all reply with `Data` holding JSON. A decode failure here is a
    // feature that silently does nothing in the app, so each is decoded rather
    // than merely checked non-nil.

    @Test("logout releases the handle in the core")
    func logoutReleasesTheHandle() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)
        let handle = try await login(service)
        #expect(await core.sessionHandles().contains(handle))

        _ = await withCheckedContinuation { c in
            service.logout(session: handle) { c.resume(returning: $0) }
        }
        #expect(await !core.sessionHandles().contains(handle))
    }

    @Test("listSessionsDetailed decodes and carries the negotiated parameters")
    func sessionDetailsDecode() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)
        let handle = try await login(service)

        let (data, error) = await withCheckedContinuation { c in
            service.listSessionsDetailed { c.resume(returning: ($0, $1)) }
        }
        #expect(error == nil)
        let infos = try JSONDecoder().decode([SessionInfo].self, from: #require(data))
        let mine = try #require(infos.first { $0.handle == handle })
        #expect(!mine.negotiated.isEmpty,
                "the diagnostics pane exists to show these; empty means nothing to show")
    }

    // MARK: - The target store, over XPC

    @Test("a saved target comes back in the listing and is gone after deletion")
    func targetCRUDRoundTrips() async throws {
        let (core, _harness, store, existing) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)

        let fresh = TargetRecord(id: UUID().uuidString, displayName: "Second",
                                 host: "elsewhere", port: 3260,
                                 targetIQN: "iqn.2026-08.test.example:disk1", lun: 0)
        let (savedData, saveError) = await withCheckedContinuation { c in
            service.saveTarget((try? JSONEncoder().encode(fresh)) ?? Data()) {
                c.resume(returning: ($0, $1))
            }
        }
        #expect(saveError == nil)
        #expect(savedData != nil)

        var listed = try JSONDecoder().decode(
            [TargetRecord].self,
            from: #require(await withCheckedContinuation { c in
                service.listTargets { data, _ in c.resume(returning: data) }
            }))
        #expect(listed.contains { $0.id == fresh.id })
        #expect(listed.contains { $0.id == existing.id })

        let deleteError = await withCheckedContinuation { c in
            service.deleteTarget(id: fresh.id) { c.resume(returning: $0) }
        }
        #expect(deleteError == nil)

        listed = try JSONDecoder().decode(
            [TargetRecord].self,
            from: #require(await withCheckedContinuation { c in
                service.listTargets { data, _ in c.resume(returning: data) }
            }))
        #expect(!listed.contains { $0.id == fresh.id })
    }

    // `removeAllData` runs against a `ConfigurationRoot` in a temporary
    // directory (below, and in UserConfigurationTests), never the real
    // /Library/Application Support path.

    // MARK: - Discovery credential validation
    //
    // Discovery is the one call that takes a secret from its caller (no
    // target record exists yet); it validates so a too-short secret fails
    // here, not as an unexplained portal "authentication failure".

    // The LUN picker. A listing for a portal with no saved record runs
    // unauthenticated, like discovery — the sheet runs before Save. A record
    // that names a CHAP user it has no secret for refuses, like login: the
    // listing must not quietly become the unauthenticated session a stranger
    // could have opened.
    @Test("listing the units of an unsaved target runs unauthenticated, like discovery")
    func listUnitsWithoutARecord() async throws {
        var config = MockTargetConfig()
        config.luns = [1]
        let (core, _harness, store, _) = try await makeCore(targetConfig: config)
        let service = ISCSIXPCService(core: core, targets: store)
        let (data, error) = await withCheckedContinuation { c in
            service.listUnits(host: "elsewhere", port: 3260, targetIQN: Self.targetIQN,
                              chapUser: nil, chapSecret: nil,
                              interfaceName: nil, interfaceFallback: false) {
                c.resume(returning: ($0, $1))
            }
        }
        #expect(error == nil)
        let units = try JSONDecoder().decode([LUNInfo].self, from: data ?? Data())
        #expect(units.map(\.lun) == [1])
        #expect(units.first?.blockCount != nil, "each unit carries its geometry")
    }

    @Test("listing units through a record whose CHAP secret is missing is refused")
    func listUnitsRefusesAMissingSecret() async throws {
        let (core, _harness, store, _) = try await makeCore { $0.chapUser = "someone" }
        let service = ISCSIXPCService(core: core, targets: store)
        let (data, error) = await withCheckedContinuation { c in
            service.listUnits(host: "mock", port: 3260, targetIQN: Self.targetIQN,
                              chapUser: nil, chapSecret: nil,
                              interfaceName: nil, interfaceFallback: false) {
                c.resume(returning: ($0, $1))
            }
        }
        #expect(data == nil)
        let description = error.map { ($0 as NSError).localizedDescription } ?? ""
        #expect(description.contains("no CHAP secret"), Comment(rawValue: description))
    }

    @Test("discovery refuses a secret shorter than the RFC floor before connecting")
    func discoveryValidatesSecretLength() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)

        let (data, error) = await withCheckedContinuation { c in
            service.discoverTargets(host: "mock", port: 3260,
                                    chapUser: "someone", chapSecret: "tooshort",
                                    interfaceName: nil, interfaceFallback: false) {
                c.resume(returning: ($0, $1))
            }
        }
        #expect(data == nil)
        #expect(error != nil, "an 8-character secret must be refused locally")
    }

    // A client that dies mid-session (the FSKit extension terminated by
    // RunningBoard, the app force-quit) never calls logout. Its XPC
    // connection invalidates instead, and that must release everything the
    // connection owned — or the session leaks: a live controller, a periodic
    // flush timer, and a registry entry no one can reach to log out.
    @Test("a dropped connection releases the sessions it owned")
    func invalidationReleasesOwnedSessions() async throws {
        let (core, harness, store, _) = try await makeCore()
        defer { harness.cancelAll() }
        let service = ISCSIXPCService(core: core, targets: store)
        let handle = try await login(service)
        #expect(await core.sessionHandles() == [handle])

        service.connectionInvalidated()

        #expect(await eventually { await core.sessionHandles().isEmpty })
    }

    // Invalidation is scoped to the connection that dropped: one client
    // dying must not tear down another client's session — the same ownership
    // boundary `checkOwned` enforces on every call.
    @Test("a dropped connection leaves another connection's sessions alone")
    func invalidationIsScopedToItsOwnConnection() async throws {
        // Two units: a unit carries one filesystem session at a time
        // (`DaemonCore.claimedUnits`), so two clients cannot share LUN 0.
        var targetConfig = MockTargetConfig()
        targetConfig.luns = [0, 1]
        let (core, harness, store, record) = try await makeCore(targetConfig: targetConfig)
        defer { harness.cancelAll() }
        var second = record
        second.id = UUID().uuidString
        second.lun = 1
        try await store.save(second)
        let owner = ISCSIXPCService(core: core, targets: store)
        let bystander = ISCSIXPCService(core: core, targets: store)
        let kept = try await login(bystander, lun: 1)
        let doomed = try await login(owner)
        #expect(await Set(core.sessionHandles()) == [kept, doomed])

        owner.connectionInvalidated()

        #expect(await eventually { await core.sessionHandles() == [kept] })
    }

    // A client that dies while its login is still connecting: the
    // invalidation releases what it can see, which is nothing yet. Before
    // the `invalidated` flag the login then claimed its handle on the dead
    // connection, and the session — and the unit it holds — lived until the
    // daemon restarted: every later attach of that LUN was refused.
    @Test("a login that finishes after its connection dropped is logged out, not leaked")
    func loginFinishingAfterInvalidationIsReleased() async throws {
        let disk = RAMDisk()
        let harnesses = HarnessBox()
        defer { harnesses.cancelAll() }
        let gate = ConnectGate()
        let core = DaemonCore(initiatorName: "iqn.test:initiator") { _, _, _ in
            await gate.pass()
            let (initiatorSide, targetSide) = MemoryPipe.pair()
            let target = MockTarget(config: MockTargetConfig(), disk: disk, transport: targetSide)
            harnesses.add(Task { await target.run() })
            return initiatorSide
        }
        let store = TargetStore(url: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("targets.json"))
        try await store.save(TargetRecord(id: UUID().uuidString, displayName: "Mock",
                                          host: "mock", port: 3260,
                                          targetIQN: Self.targetIQN, lun: 0))
        let service = ISCSIXPCService(core: core, targets: store)

        async let outcome = loginResult(service)
        #expect(await eventually { await gate.isHeld })
        service.connectionInvalidated()
        await gate.open()
        let (handle, error) = await outcome

        #expect(handle == nil)
        #expect(error != nil)
        #expect(await eventually { await core.sessionHandles().isEmpty })
        // And the unit is free: a new client can attach it.
        let next = ISCSIXPCService(core: core, targets: store)
        _ = try await login(next)
    }

    // The identities the app shows for ACL setup must be the ones the core
    // puts on the wire, not a copy something else has to keep in step.
    @Test("daemonInfo decodes and carries the core's initiator name")
    func daemonInfoDecodes() async throws {
        let (core, _harness, store, _) = try await makeCore()
        let service = ISCSIXPCService(core: core, targets: store)
        let (data, error) = await withCheckedContinuation { c in
            service.daemonInfo { c.resume(returning: ($0, $1)) }
        }
        #expect(error == nil)
        let info = try JSONDecoder().decode(DaemonInfo.self, from: try #require(data))
        #expect(info.initiatorName == "iqn.test:initiator")
        // Wiring only: the rule (an .app reports its path, anything else nil)
        // is unit-tested in SetupAuditTests.
        #expect(info.bundlePath == DaemonPlacement.bundlePath(ofBundleAt: Bundle.main.bundleURL))
    }

    // MARK: - Servers
    //
    // A server is an address targets are discovered at, and a target belongs
    // to one by `ServerMembership.owns` and nothing stored. Every test that
    // reaches a secret swaps in the fake keychain first.

    private func withFakeKeychain(_ body: (FakeKeychain) async throws -> Void) async rethrows {
        let fake = FakeKeychain()
        let previous = KeychainStore.backend
        KeychainStore.backend = fake
        defer { KeychainStore.backend = previous }
        try await body(fake)
    }

    private func call(_ body: (@escaping (Data?, Error?) -> Void) -> Void) async -> (Data?, Error?) {
        await withCheckedContinuation { c in body { c.resume(returning: ($0, $1)) } }
    }

    private func reply(_ body: (@escaping (Error?) -> Void) -> Void) async -> Error? {
        await withCheckedContinuation { c in body { c.resume(returning: $0) } }
    }

    private func answer(_ body: (@escaping (Bool) -> Void) -> Void) async -> Bool {
        await withCheckedContinuation { c in body { c.resume(returning: $0) } }
    }

    private func servers(_ service: ISCSIXPCService) async throws -> [ServerRecord] {
        let (data, error) = await call { service.listServers(reply: $0) }
        if let error { throw error }
        return try JSONDecoder().decode([ServerRecord].self, from: try #require(data))
    }

    private func targets(_ service: ISCSIXPCService) async throws -> [TargetRecord] {
        let (data, error) = await call { service.listTargets(reply: $0) }
        if let error { throw error }
        return try JSONDecoder().decode([TargetRecord].self, from: try #require(data))
    }

    private func save(_ server: ServerRecord, _ service: ISCSIXPCService) async throws
        -> (ServerRecord?, Error?) {
        let encoded = try JSONEncoder().encode(server)
        let (data, error) = await call { service.saveServer(encoded, reply: $0) }
        return (try data.map { try JSONDecoder().decode(ServerRecord.self, from: $0) }, error)
    }

    private func save(_ target: TargetRecord, fromServer id: String,
                      _ service: ISCSIXPCService) async throws -> (TargetRecord?, Error?) {
        let encoded = try JSONEncoder().encode(target)
        let (data, error) = await call { service.saveTarget(encoded, fromServer: id, reply: $0) }
        return (try data.map { try JSONDecoder().decode(TargetRecord.self, from: $0) }, error)
    }

    private func delete(_ server: ServerRecord, _ service: ISCSIXPCService) async throws -> Error? {
        let encoded = try JSONEncoder().encode(server)
        return await reply { service.deleteServerIfUnchanged(encoded, reply: $0) }
    }

    private func discover(_ id: String, _ service: ISCSIXPCService) async throws
        -> ([DiscoveredTargetInfo]?, Error?) {
        let (data, error) = await call { service.discoverServer(id: id, reply: $0) }
        return (try data.map { try JSONDecoder().decode([DiscoveredTargetInfo].self, from: $0) }, error)
    }

    private func describe(_ error: Error?) -> String {
        error.map { ($0 as NSError).localizedDescription } ?? "no error"
    }

    private func temporaryFile(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(name)
    }

    /// A second target on the server `makeCore` saved, at LUN 1.
    private func secondUnit(of record: TargetRecord, in store: TargetStore) async throws -> TargetRecord {
        var second = record
        second.id = UUID().uuidString
        second.displayName = "Mock LUN 1"
        second.lun = 1
        return try await store.save(second)
    }

    /// Two units, so one can be logged in while the other is free.
    private var twoUnits: MockTargetConfig {
        var config = MockTargetConfig()
        config.luns = [0, 1]
        return config
    }

    // The migration: the first listing after an update gives every saved
    // address its server, and listing again finds it rather than minting another.
    @Test func listServersCreatesOneServerPerSavedAddress() async throws {
        let (core, harness, store, first) = try await makeCore()
        defer { harness.cancelAll() }
        let second = try await secondUnit(of: first, in: store)
        let service = ISCSIXPCService(core: core, targets: store)

        let listed = try await servers(service)
        #expect(listed.count == 1)
        let server = try #require(listed.first)
        #expect(ServerMembership.owns(server, first))
        #expect(ServerMembership.owns(server, second))
        #expect(try await servers(service).map(\.id) == [server.id])
    }

    @Test func savingATargetAtANewAddressCreatesItsServer() async throws {
        let (core, harness, store, _) = try await makeCore()
        defer { harness.cancelAll() }
        let serverStore = ServerStore(url: temporaryFile("servers.json"))
        let service = ISCSIXPCService(core: core, targets: store, servers: serverStore)
        let elsewhere = TargetRecord(id: UUID().uuidString, displayName: "Elsewhere",
                                     host: "elsewhere", port: 3261,
                                     targetIQN: "iqn.2026-08.test.example:disk1", lun: 0)

        let (_, error) = await call {
            service.saveTarget((try? JSONEncoder().encode(elsewhere)) ?? Data(), reply: $0)
        }

        #expect(error == nil)
        // Read from the store, not through listServers, which would create it.
        #expect(await serverStore.all().contains { ServerMembership.owns($0, elsewhere) })
    }

    @Test func discoverServerUsesTheStoredSecret() async throws {
        try await withFakeKeychain { _ in
            var config = MockTargetConfig()
            config.requireChap = true
            config.chapUser = "discovery-user"
            config.chapSecret = "discovery-secret"
            config.discoveryTargets = [(name: Self.targetIQN, addresses: ["mock:3260,1"])]
            let (core, harness, store, _) = try await makeCore(targetConfig: config)
            defer { harness.cancelAll() }
            let service = ISCSIXPCService(core: core, targets: store)
            var server = try #require(try await servers(service).first)
            server.chapUser = "discovery-user"
            server = try #require(try await save(server, service).0)
            #expect(await reply {
                service.setServerCHAPSecret(serverID: server.id, secret: "discovery-secret", reply: $0)
            } == nil)
            #expect(await answer { service.hasServerCHAPSecret(serverID: server.id, reply: $0) })

            let (found, error) = try await discover(server.id, service)
            #expect(error == nil, Comment(rawValue: describe(error)))
            #expect(found?.map(\.targetIQN) == [Self.targetIQN])

            // A user with no secret is refused here, not sent unauthenticated.
            #expect(await reply { service.deleteServerCHAPSecret(serverID: server.id, reply: $0) } == nil)
            #expect(await !answer { service.hasServerCHAPSecret(serverID: server.id, reply: $0) })
            let (none, refused) = try await discover(server.id, service)
            #expect(none == nil)
            #expect(describe(refused).contains("no CHAP secret"), Comment(rawValue: describe(refused)))
        }
    }

    /// Uninstall finds server secrets through the list, so a secret filed
    /// under an id no server has would outlive it.
    @Test func aServerSecretIsRefusedForAnUnknownServer() async throws {
        let fake = FakeKeychain()
        let previous = KeychainStore.backend
        KeychainStore.backend = fake
        defer { KeychainStore.backend = previous }
        let (core, harness, store, _) = try await makeCore()
        defer { harness.cancelAll() }
        let service = ISCSIXPCService(core: core, targets: store)

        let error = await reply {
            service.setServerCHAPSecret(serverID: "no-such-server", secret: "discovery-secret",
                                        reply: $0)
        }

        #expect(describe(error).contains("no longer saved"), Comment(rawValue: describe(error)))
        #expect(fake.count == 0)
    }

    @Test func discoverServerRejectsAnUnknownID() async throws {
        let (core, harness, store, _) = try await makeCore()
        defer { harness.cancelAll() }
        let service = ISCSIXPCService(core: core, targets: store)
        let (found, error) = try await discover("no-such-server", service)
        #expect(found == nil)
        #expect(describe(error).contains("no longer saved"), Comment(rawValue: describe(error)))
    }

    @Test func saveTargetFromServerCopiesTheSecret() async throws {
        try await withFakeKeychain { _ in
            var config = twoUnits
            config.requireChap = true
            config.chapUser = "chap-user"
            config.chapSecret = "chap-secret-long"
            let (core, harness, store, _) = try await makeCore(targetConfig: config)
            defer { harness.cancelAll() }
            let service = ISCSIXPCService(core: core, targets: store)
            var server = try #require(try await servers(service).first)
            server.chapUser = "chap-user"
            server = try #require(try await save(server, service).0)
            #expect(await reply {
                service.setServerCHAPSecret(serverID: server.id, secret: "chap-secret-long", reply: $0)
            } == nil)

            let offered = TargetRecord(id: UUID().uuidString, displayName: "Adopted",
                                       host: "mock", port: 3260, targetIQN: Self.targetIQN, lun: 1)
            let (stored, error) = try await save(offered, fromServer: server.id, service)

            #expect(error == nil, Comment(rawValue: describe(error)))
            let adopted = try #require(stored)
            #expect(adopted.chapUser == "chap-user")
            #expect(try await targets(service).first { $0.id == adopted.id }?.chapUser == "chap-user")
            #expect(await answer { service.hasCHAPSecret(targetID: adopted.id, reply: $0) })
            _ = try await login(service, lun: 1)
        }
    }

    @Test func saveTargetFromServerLeavesTheRecordsOwnCHAPUserAlone() async throws {
        try await withFakeKeychain { _ in
            let (core, harness, store, _) = try await makeCore(targetConfig: twoUnits)
            defer { harness.cancelAll() }
            let service = ISCSIXPCService(core: core, targets: store)
            var server = try #require(try await servers(service).first)
            server.chapUser = "discovery-user"
            server = try #require(try await save(server, service).0)
            #expect(await reply {
                service.setServerCHAPSecret(serverID: server.id, secret: "discovery-secret", reply: $0)
            } == nil)

            var offered = TargetRecord(id: UUID().uuidString, displayName: "Own",
                                       host: "mock", port: 3260, targetIQN: Self.targetIQN, lun: 1)
            offered.chapUser = "its-own-user"
            let (stored, error) = try await save(offered, fromServer: server.id, service)

            #expect(error == nil, Comment(rawValue: describe(error)))
            #expect(stored?.chapUser == "its-own-user")
            #expect(await !answer { service.hasCHAPSecret(targetID: offered.id, reply: $0) })
        }
    }

    @Test func saveTargetFromServerRefusesATargetTheServerDoesNotOwn() async throws {
        try await withFakeKeychain { _ in
            let (core, harness, store, _) = try await makeCore()
            defer { harness.cancelAll() }
            let service = ISCSIXPCService(core: core, targets: store)
            let server = try #require(try await servers(service).first)
            let before = try await targets(service)

            let elsewhere = TargetRecord(id: UUID().uuidString, displayName: "Elsewhere",
                                         host: "elsewhere", port: 3260,
                                         targetIQN: Self.targetIQN, lun: 0)
            let otherProtocol = TargetRecord(id: UUID().uuidString, displayName: "NVMe",
                                             host: "mock", port: 3260,
                                             targetIQN: "nqn.2026-08.test.example:disk0", lun: 1)
            for (record, serverID) in [(elsewhere, server.id), (otherProtocol, server.id),
                                       (before[0], "no-such-server")] {
                let (stored, error) = try await save(record, fromServer: serverID, service)
                #expect(stored == nil)
                #expect(error != nil, "\(record.displayName) under \(serverID) must be refused")
            }
            #expect(try await targets(service) == before)
        }
    }

    // Two servers become one only by removing one; an edit that would fuse
    // them silently would leave one of their discovery secrets under an id
    // nothing names.
    @Test func editingAServerOntoAnotherIsRefused() async throws {
        let (core, harness, store, _) = try await makeCore()
        defer { harness.cancelAll() }
        let elsewhere = try await store.save(TargetRecord(
            id: UUID().uuidString, displayName: "Elsewhere", host: "elsewhere", port: 3260,
            targetIQN: "iqn.2026-08.test.example:disk1", lun: 0))
        let service = ISCSIXPCService(core: core, targets: store)
        let before = try await servers(service)
        let targetsBefore = try await targets(service)
        #expect(before.count == 2)

        var moving = try #require(before.first { ServerMembership.owns($0, elsewhere) })
        moving.host = "MOCK"
        let (stored, error) = try await save(moving, service)

        #expect(stored == nil)
        #expect(describe(error).contains("already"), Comment(rawValue: describe(error)))
        #expect(try await servers(service) == before)
        #expect(try await targets(service) == targetsBefore)
    }

    /// Not an edit: a new record at a saved address is that server.
    @Test func aNewServerAtASavedAddressTakesTheSavedID() async throws {
        let (core, harness, store, _) = try await makeCore()
        defer { harness.cancelAll() }
        let service = ISCSIXPCService(core: core, targets: store)
        let existing = try #require(try await servers(service).first)

        let (stored, error) = try await save(ServerRecord(id: UUID().uuidString, displayName: "Named",
                                                          host: "MOCK", port: 3260, isNVMe: false),
                                             service)

        #expect(error == nil, Comment(rawValue: describe(error)))
        #expect(stored?.id == existing.id)
        #expect(try await servers(service).map(\.displayName) == ["Named"])
    }

    @Test func movingAServerMovesItsTargets() async throws {
        let (core, harness, store, first) = try await makeCore(targetConfig: twoUnits)
        defer { harness.cancelAll() }
        let second = try await secondUnit(of: first, in: store)
        let service = ISCSIXPCService(core: core, targets: store)
        var server = try #require(try await servers(service).first)

        server.port = 3270
        let (moved, error) = try await save(server, service)

        #expect(error == nil, Comment(rawValue: describe(error)))
        #expect(moved == server)
        let listed = try await targets(service)
        #expect(Set(listed.map(\.id)) == [first.id, second.id], "ids, and so secrets, are kept")
        #expect(listed.allSatisfy { $0.host == "mock" && $0.port == 3270 })
        #expect(try await servers(service) == [server])
    }

    /// The core reserves a unit, not a record, so two records naming one unit
    /// (the IQN compares without case there) are one reservation. Taking it
    /// twice would wait on itself and refuse the move as "in use".
    @Test func movingAServerWhoseTargetsShareAUnitDoesNotWaitOnItself() async throws {
        let (core, harness, store, first) = try await makeCore(unitClaimWait: .milliseconds(300))
        defer { harness.cancelAll() }
        var twin = first
        twin.id = UUID().uuidString
        twin.targetIQN = Self.targetIQN.uppercased()
        try await store.save(twin)
        let service = ISCSIXPCService(core: core, targets: store)
        var server = try #require(try await servers(service).first)

        server.port = 3270
        let (_, error) = try await save(server, service)

        #expect(error == nil, Comment(rawValue: describe(error)))
        #expect(try await targets(service).map(\.port) == [3270, 3270])
    }

    @Test func movingAServerIsRefusedWhileATargetIsLoggedIn() async throws {
        let (core, harness, store, first) = try await makeCore(targetConfig: twoUnits,
                                                                unitClaimWait: .milliseconds(300))
        defer { harness.cancelAll() }
        _ = try await secondUnit(of: first, in: store)
        let service = ISCSIXPCService(core: core, targets: store)
        let before = try await servers(service)
        let targetsBefore = try await targets(service)
        // LUN 1 is reserved after LUN 0, so the refusal comes with LUN 0 held.
        let handle = try await login(service, lun: 1)

        var server = try #require(before.first)
        server.port = 3270
        let (stored, error) = try await save(server, service)

        #expect(stored == nil)
        #expect(describe(error).contains("in use"), Comment(rawValue: describe(error)))
        #expect(try await targets(service) == targetsBefore)
        #expect(try await servers(service) == before)
        // LUN 0's reservation went with the refusal: it can be attached now.
        let other = try await login(service, lun: 0)
        for session in [handle, other] {
            #expect(await reply { service.logout(session: session, reply: $0) } == nil)
        }
        let (_, retried) = try await save(server, service)
        #expect(retried == nil, Comment(rawValue: describe(retried)))
    }

    @Test func deletingAServerDeletesItsTargetsAndSecrets() async throws {
        try await withFakeKeychain { _ in
            let (core, harness, store, first) = try await makeCore(targetConfig: twoUnits)
            defer { harness.cancelAll() }
            let second = try await secondUnit(of: first, in: store)
            let elsewhere = try await store.save(TargetRecord(
                id: UUID().uuidString, displayName: "Elsewhere", host: "elsewhere", port: 3260,
                targetIQN: "iqn.2026-08.test.example:disk1", lun: 0))
            let service = ISCSIXPCService(core: core, targets: store)
            for target in [first, second, elsewhere] {
                #expect(await reply {
                    service.setCHAPSecret(targetID: target.id, secret: "secret-of-\(target.id)", reply: $0)
                } == nil)
            }
            var server = try #require(try await servers(service).first { ServerMembership.owns($0, first) })
            server.chapUser = "discovery-user"
            server = try #require(try await save(server, service).0)
            #expect(await reply {
                service.setServerCHAPSecret(serverID: server.id, secret: "discovery-secret", reply: $0)
            } == nil)

            let error = try await delete(server, service)

            #expect(error == nil, Comment(rawValue: describe(error)))
            #expect(try await targets(service).map(\.id) == [elsewhere.id])
            for target in [first, second] {
                #expect(await !answer { service.hasCHAPSecret(targetID: target.id, reply: $0) })
            }
            #expect(await answer { service.hasCHAPSecret(targetID: elsewhere.id, reply: $0) })
            #expect(await !answer { service.hasServerCHAPSecret(serverID: server.id, reply: $0) })
            #expect(try await !servers(service).contains { $0.id == server.id })
        }
    }

    @Test func deletingAServerIsRefusedWhileATargetIsLoggedIn() async throws {
        try await withFakeKeychain { _ in
            let (core, harness, store, first) = try await makeCore(targetConfig: twoUnits,
                                                                    unitClaimWait: .milliseconds(300))
            defer { harness.cancelAll() }
            let second = try await secondUnit(of: first, in: store)
            let service = ISCSIXPCService(core: core, targets: store)
            for target in [first, second] {
                #expect(await reply {
                    service.setCHAPSecret(targetID: target.id, secret: "secret-of-\(target.id)", reply: $0)
                } == nil)
            }
            var server = try #require(try await servers(service).first)
            server.chapUser = "discovery-user"
            server = try #require(try await save(server, service).0)
            #expect(await reply {
                service.setServerCHAPSecret(serverID: server.id, secret: "discovery-secret", reply: $0)
            } == nil)
            let targetsBefore = try await targets(service)
            let handle = try await login(service, lun: 1)

            let error = try await delete(server, service)

            #expect(describe(error).contains("in use"), Comment(rawValue: describe(error)))
            #expect(try await targets(service) == targetsBefore)
            for target in [first, second] {
                #expect(await answer { service.hasCHAPSecret(targetID: target.id, reply: $0) })
            }
            #expect(await answer { service.hasServerCHAPSecret(serverID: server.id, reply: $0) })
            #expect(try await servers(service) == [server])
            let other = try await login(service, lun: 0)
            for session in [handle, other] {
                #expect(await reply { service.logout(session: session, reply: $0) } == nil)
            }
        }
    }

    /// A delete waits for the server's targets to be free, and the server
    /// can be edited meanwhile without moving. Then nothing may go: deleting
    /// the targets and their secrets and only then finding the server
    /// changed is an irreversible partial delete reported as "changed".
    @Test func deletingAServerEditedWhileItWaitsDeletesNothing() async throws {
        try await withFakeKeychain { _ in
            let (core, harness, store, first) = try await makeCore()
            defer { harness.cancelAll() }
            let service = ISCSIXPCService(core: core, targets: store)
            #expect(await reply {
                service.setCHAPSecret(targetID: first.id, secret: "secret-of-first", reply: $0)
            } == nil)
            var server = try #require(try await servers(service).first)
            server.chapUser = "discovery-user"
            server = try #require(try await save(server, service).0)
            #expect(await reply {
                service.setServerCHAPSecret(serverID: server.id, secret: "discovery-secret", reply: $0)
            } == nil)
            let targetsBefore = try await targets(service)
            // Held, so the delete waits on LUN 0 (up to `unitClaimWait`, 10 s).
            let handle = try await login(service, lun: 0)

            let encoded = try JSONEncoder().encode(server)
            let deletion = Task { await self.reply { service.deleteServerIfUnchanged(encoded, reply: $0) } }
            // Past its first check, and waiting.
            try await Task.sleep(for: .milliseconds(500))
            var renamed = server
            renamed.displayName = "Renamed meanwhile"
            let (_, renameError) = try await save(renamed, service)
            #expect(renameError == nil, Comment(rawValue: describe(renameError)))
            #expect(await reply { service.logout(session: handle, reply: $0) } == nil)
            let error = await deletion.value

            #expect(describe(error).contains("changed"), Comment(rawValue: describe(error)))
            #expect(try await targets(service) == targetsBefore)
            #expect(await answer { service.hasCHAPSecret(targetID: first.id, reply: $0) })
            #expect(await answer { service.hasServerCHAPSecret(serverID: server.id, reply: $0) })
            #expect(try await servers(service) == [renamed])
        }
    }

    /// The protocol is part of what a server is: flipping it would leave
    /// its targets owned by nothing, and an address change with it would
    /// move them under a server of the other protocol.
    @Test func aSavedServersProtocolCannotChange() async throws {
        let (core, harness, store, _) = try await makeCore()
        defer { harness.cancelAll() }
        let service = ISCSIXPCService(core: core, targets: store)
        let before = try await servers(service)
        let targetsBefore = try await targets(service)
        let original = try #require(before.first)

        var flipped = original
        flipped.isNVMe = true
        var flippedAndMoved = flipped
        flippedAndMoved.port = 4420
        for edit in [flipped, flippedAndMoved] {
            let (stored, error) = try await save(edit, service)

            #expect(stored == nil)
            #expect(describe(error).contains("protocol"), Comment(rawValue: describe(error)))
            #expect(try await targets(service) == targetsBefore)
            #expect(try await servers(service) == before)
        }
    }

    /// The server names a discovery user and its secret is missing: the
    /// target is not saved naming a user it has no secret for.
    @Test func saveTargetFromServerWithoutItsSecretSavesNothing() async throws {
        try await withFakeKeychain { _ in
            let (core, harness, store, _) = try await makeCore(targetConfig: twoUnits)
            defer { harness.cancelAll() }
            let service = ISCSIXPCService(core: core, targets: store)
            var server = try #require(try await servers(service).first)
            server.chapUser = "discovery-user"
            server = try #require(try await save(server, service).0)
            let before = try await targets(service)

            let offered = TargetRecord(id: UUID().uuidString, displayName: "Adopted",
                                       host: "mock", port: 3260, targetIQN: Self.targetIQN, lun: 1)
            let (stored, error) = try await save(offered, fromServer: server.id, service)

            #expect(stored == nil)
            #expect(describe(error).contains("no CHAP secret"), Comment(rawValue: describe(error)))
            #expect(try await targets(service) == before)
            #expect(await !answer { service.hasCHAPSecret(targetID: offered.id, reply: $0) })
        }
    }

    /// Uninstall: a server's secret goes with it, and while the keychain
    /// refuses one, the list that names it stays so the call can be repeated.
    @Test func removeAllDataRemovesServersAndTheirSecrets() async throws {
        let fake = FakeKeychain()
        let previous = KeychainStore.backend
        KeychainStore.backend = fake
        defer { KeychainStore.backend = previous }
        let root = ConfigurationRoot(url: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true))
        let account = root.account(testOwner)
        let core = DaemonCore(initiatorName: "iqn.test:initiator") { _, _, _ in
            throw TransportError.connectFailed("no target in this test")
        }
        let service = ISCSIXPCService(core: core, account: account,
                                      adoption: LegacyConfigurationAdoption(root: root))
        let server = try #require(try await save(ServerRecord(
            id: UUID().uuidString, host: "nas.local", port: 3260, isNVMe: false,
            chapUser: "discovery-user"), service).0)
        #expect(await reply {
            service.setServerCHAPSecret(serverID: server.id, secret: "discovery-secret", reply: $0)
        } == nil)

        fake.removeStatus = errSecAuthFailed
        let refused = await reply { service.removeAllData(reply: $0) }
        #expect(refused != nil)
        #expect(FileManager.default.fileExists(atPath: account.serversURL.path))
        #expect(try await servers(service) == [server])

        fake.removeStatus = nil
        let error = await reply { service.removeAllData(reply: $0) }
        #expect(error == nil, Comment(rawValue: describe(error)))
        #expect(!FileManager.default.fileExists(atPath: account.directory.path))
        #expect(try KeychainStore.serverSecret(for: server.id, owner: testOwner) == nil)
        #expect(try await servers(service).isEmpty)
    }
}
