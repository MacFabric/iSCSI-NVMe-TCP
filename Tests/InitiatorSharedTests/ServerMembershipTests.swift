//
//  ServerMembershipTests.swift
//
//  Which server a target belongs to is one rule, derived from the address and
//  the protocol, never stored on the target.
//

import Foundation
import Testing
@testable import InitiatorShared

@Suite("Which server a target belongs to")
struct ServerMembershipTests {
    static func iscsi(_ id: String, host: String = "nas.local", port: UInt16 = 3260,
                      chapUser: String? = nil, interface: String? = nil,
                      fallback: Bool? = nil) -> TargetRecord {
        TargetRecord(id: id, displayName: id, host: host, port: port,
                     targetIQN: "iqn.2026-08.me.herko:\(id)", chapUser: chapUser,
                     networkInterface: interface, interfaceFallback: fallback)
    }

    @Test func ownsIgnoresHostCase() {
        let server = ServerRecord(id: "s", host: "NAS.local", port: 3260, isNVMe: false)
        let target = TargetRecord(id: "t", displayName: "a", host: "nas.local",
                                  targetIQN: "iqn.2026-08.me.herko:a")
        #expect(ServerMembership.owns(server, target))
    }

    @Test func ownsRequiresSameProtocolAndPort() {
        let iscsi = ServerRecord(id: "s", host: "nas.local", port: 3260, isNVMe: false)
        let nvme = TargetRecord(id: "t", displayName: "a", host: "nas.local", port: 3260,
                                targetIQN: "nqn.2026-08.me.herko:a", lun: 1)
        let otherPort = TargetRecord(id: "u", displayName: "b", host: "nas.local", port: 3261,
                                     targetIQN: "iqn.2026-08.me.herko:b")
        #expect(!ServerMembership.owns(iscsi, nvme))
        #expect(!ServerMembership.owns(iscsi, otherPort))
    }

    @Test func impliedMakesOneServerPerAddressAndProtocol() {
        let targets = [
            Self.iscsi("a", host: "nas.local"),
            TargetRecord(id: "n", displayName: "n", host: "192.168.20.1", port: 4420,
                         targetIQN: "nqn.2026-08.me.herko:disk0", lun: 1),
            Self.iscsi("b", host: "NAS.local"),
        ]
        var next = 0
        let servers = ServerMembership.implied(by: targets, existing: []) {
            next += 1
            return "s\(next)"
        }
        #expect(servers.count == 2)
        #expect(servers.map(\.host) == ["nas.local", "192.168.20.1"])
        #expect(servers.map(\.port) == [3260, 4420])
        #expect(servers.map(\.isNVMe) == [false, true])
        #expect(servers.map(\.id) == ["s1", "s2"])
        #expect(servers.allSatisfy { $0.chapUser == nil })
    }

    @Test func impliedSkipsTargetsAnExistingServerOwns() {
        let existing = [ServerRecord(id: "s", host: "NAS.LOCAL", port: 3260, isNVMe: false)]
        let targets = [Self.iscsi("a"), Self.iscsi("b")]
        #expect(ServerMembership.implied(by: targets, existing: existing) { "x" }.isEmpty)
    }

    @Test func impliedCopiesInterfaceOnlyWhenAllTargetsAgree() {
        let agree = [Self.iscsi("a", interface: "en18", fallback: true),
                     Self.iscsi("b", interface: "en18", fallback: true)]
        let agreed = ServerMembership.implied(by: agree, existing: []) { "x" }
        #expect(agreed.first?.networkInterface == "en18")
        #expect(agreed.first?.interfaceFallback == true)

        let differ = [Self.iscsi("a", interface: "en18"), Self.iscsi("b")]
        let mixed = ServerMembership.implied(by: differ, existing: []) { "x" }
        #expect(mixed.first?.networkInterface == nil)
        #expect(mixed.first?.interfaceFallback == nil)
    }

    @Test func impliedNeverCopiesChapUser() {
        let targets = [Self.iscsi("a", chapUser: "x"), Self.iscsi("b", chapUser: "x")]
        let servers = ServerMembership.implied(by: targets, existing: []) { "x" }
        #expect(servers.count == 1)
        #expect(servers.first?.chapUser == nil)
    }

    // MARK: - The app's own grouping, for a daemon that keeps no servers

    static func nvme(_ id: String, host: String = "nas.local", port: UInt16 = 4420) -> TargetRecord {
        TargetRecord(id: id, displayName: id, host: host, port: port,
                     targetIQN: "nqn.2026-08.me.herko:\(id)", lun: 1)
    }

    @Test func localGroupingIsTheImpliedGrouping() {
        let targets = [Self.iscsi("a", host: "nas.local", interface: "en18", fallback: true),
                       Self.nvme("n", host: "192.168.20.1"),
                       Self.iscsi("b", host: "NAS.local", interface: "en18", fallback: true)]
        let local = ServerMembership.localGrouping(of: targets)
        let implied = ServerMembership.implied(by: targets, existing: []) { "x" }
        #expect(local.map(\.host) == implied.map(\.host))
        #expect(local.map(\.port) == implied.map(\.port))
        #expect(local.map(\.isNVMe) == implied.map(\.isNVMe))
        #expect(local.map(\.networkInterface) == implied.map(\.networkInterface))
        #expect(local.map(\.interfaceFallback) == implied.map(\.interfaceFallback))
        #expect(local.allSatisfy { $0.chapUser == nil })
    }

    /// Selection and expansion are kept by id, so the same targets must give
    /// the same ids on the next refresh, whichever spelling of the host comes
    /// first in the list then.
    @Test func localGroupingIDsSurviveReorderingAndHostCase() {
        let before = ServerMembership.localGrouping(
            of: [Self.iscsi("a", host: "NAS.local"), Self.iscsi("b", host: "nas.local"),
                 Self.nvme("n")])
        let after = ServerMembership.localGrouping(
            of: [Self.nvme("n"), Self.iscsi("b", host: "nas.local"),
                 Self.iscsi("a", host: "NAS.local")])
        #expect(before.count == 2)
        #expect(Set(before.map(\.id)) == Set(after.map(\.id)))
    }

    @Test func localGroupingIDsTellProtocolAndPortApart() {
        let servers = ServerMembership.localGrouping(
            of: [Self.iscsi("a", port: 3260), Self.iscsi("b", port: 3261),
                 Self.nvme("n", port: 3260)])
        #expect(servers.count == 3)
        #expect(Set(servers.map(\.id)).count == 3)
    }

    // MARK: - Stand-ins, for targets the listed servers miss

    /// A list read before the targets, or one that failed, misses servers:
    /// their targets are drawn under stand-ins, keyed as the app's own
    /// grouping keys them.
    @Test func standInsCoverOnlyTargetsNoListedServerOwns() {
        let listed = [ServerRecord(id: "6F1C…", host: "NAS.local", port: 3260, isNVMe: false)]
        let targets = [Self.iscsi("a"), Self.iscsi("b", host: "backup.lan"),
                       Self.nvme("n"), Self.iscsi("c", host: "backup.lan")]

        let standIns = ServerMembership.standIns(for: targets, missingFrom: listed)

        #expect(standIns.map(\.host) == ["backup.lan", "nas.local"])
        #expect(standIns.map(\.isNVMe) == [false, true])
        let grouped = ServerMembership.localGrouping(of: targets)
        #expect(Set(standIns.map(\.id)).isSubset(of: Set(grouped.map(\.id))))
        #expect(standIns.allSatisfy { server in targets.contains { ServerMembership.owns(server, $0) } })
    }

    @Test func noStandInsWhenTheListedServersOwnEveryTarget() {
        let listed = [ServerRecord(id: "a", host: "nas.local", port: 3260, isNVMe: false),
                      ServerRecord(id: "b", host: "nas.local", port: 4420, isNVMe: true)]
        #expect(ServerMembership.standIns(for: [Self.iscsi("a"), Self.nvme("n")],
                                          missingFrom: listed).isEmpty)
    }

    /// With no list at all, the stand-ins are the app's whole grouping, ids
    /// and all: what the window draws against a daemon that keeps no servers.
    @Test func standInsForNoListedServerAreTheLocalGrouping() {
        let targets = [Self.iscsi("a"), Self.nvme("n", host: "192.168.20.1"),
                       Self.iscsi("b", host: "NAS.local")]
        #expect(ServerMembership.standIns(for: targets, missingFrom: [])
                == ServerMembership.localGrouping(of: targets))
    }

    @Test func titleFallsBackToHost() {
        #expect(ServerRecord(id: "s", host: "nas.local", port: 3260, isNVMe: false).title == "nas.local")
        #expect(ServerRecord(id: "s", displayName: "", host: "nas.local", port: 3260, isNVMe: false).title == "nas.local")
        #expect(ServerRecord(id: "s", displayName: "Attic", host: "nas.local", port: 3260, isNVMe: false).title == "Attic")
    }

    @Test func decodesWithOnlyRequiredKeys() throws {
        let json = Data(#"{"id":"s","host":"h","port":3260,"isNVMe":false}"#.utf8)
        let server = try JSONDecoder().decode(ServerRecord.self, from: json)
        #expect(server == ServerRecord(id: "s", host: "h", port: 3260, isNVMe: false))
    }
}
