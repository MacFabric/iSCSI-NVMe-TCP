//
//  ServerRecord.swift
//
//  A saved storage server: an address the user discovers targets at. A target
//  belongs to a server by `ServerMembership.owns` and by nothing stored, so
//  `TargetRecord` gains no key and `MountpointTag` is untouched.
//

import Foundation

public struct ServerRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    /// nil or empty: `title` is the host.
    public var displayName: String?
    public var host: String
    public var port: UInt16
    public var isNVMe: Bool
    /// Discovery CHAP username; always nil for NVMe.
    public var chapUser: String?
    public var networkInterface: String?
    public var interfaceFallback: Bool?

    public init(id: String, displayName: String? = nil, host: String, port: UInt16,
                isNVMe: Bool, chapUser: String? = nil,
                networkInterface: String? = nil, interfaceFallback: Bool? = nil) {
        self.id = id
        self.displayName = displayName
        self.host = host
        self.port = port
        self.isNVMe = isNVMe
        self.chapUser = chapUser
        self.networkInterface = networkInterface
        self.interfaceFallback = interfaceFallback
    }

    public var title: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return host
    }
}

public enum ServerMembership {
    /// Same protocol, same port, host equal ignoring case.
    public static func owns(_ server: ServerRecord, _ target: TargetRecord) -> Bool {
        server.isNVMe == target.isNVMe
            && server.port == target.port
            && server.host.caseInsensitiveCompare(target.host) == .orderedSame
    }

    public static func isSameServer(_ a: ServerRecord, _ b: ServerRecord) -> Bool {
        a.isNVMe == b.isNVMe
            && a.port == b.port
            && a.host.caseInsensitiveCompare(b.host) == .orderedSame
    }

    /// One new server per distinct (protocol, host, port) among `targets`
    /// that no server in `existing` owns, in first-appearance order.
    /// `networkInterface`/`interfaceFallback` are copied only when every
    /// target of that server agrees. `chapUser` is always nil.
    public static func implied(by targets: [TargetRecord], existing: [ServerRecord],
                               makeID: () -> String) -> [ServerRecord] {
        var made: [ServerRecord] = []
        var groups: [[TargetRecord]] = []
        for target in targets where !existing.contains(where: { owns($0, target) }) {
            if let index = made.firstIndex(where: { owns($0, target) }) {
                groups[index].append(target)
            } else {
                made.append(ServerRecord(id: makeID(), host: target.host, port: target.port,
                                         isNVMe: target.isNVMe))
                groups.append([target])
            }
        }
        for index in made.indices {
            let group = groups[index]
            if let first = group.first,
               group.allSatisfy({ $0.networkInterface == first.networkInterface
                                  && $0.interfaceFallback == first.interfaceFallback }) {
                made[index].networkInterface = first.networkInterface
                made[index].interfaceFallback = first.interfaceFallback
            }
        }
        return made
    }

    /// The servers the app groups `targets` into itself, read-only, for a
    /// daemon too old to keep any (`DaemonCapabilities.answersServers`): the
    /// `implied` grouping, each id derived from the protocol, the host
    /// lowercased and the port. So the same targets give the same ids on the
    /// next refresh, in whatever order and host spelling they come, and a
    /// selection or an expanded row survives it. A daemon's ids are UUIDs,
    /// so none of these can be mistaken for one.
    public static func localGrouping(of targets: [TargetRecord]) -> [ServerRecord] {
        standIns(for: targets, missingFrom: [])
    }

    /// Display-only servers for the saved targets no server in `listed`
    /// owns, keyed as `localGrouping` keys them: what the window draws such
    /// targets under, so that none is hidden — an attached one with its
    /// Detach least of all. `listed` misses them when the server list failed
    /// while the targets were read, or was read before them, and is empty
    /// against a daemon too old to keep servers, where these are the whole
    /// `localGrouping`. Never to be sent to the daemon: it knows none of
    /// these ids, and it stores a new server under the id it is sent.
    public static func standIns(for targets: [TargetRecord],
                                missingFrom listed: [ServerRecord]) -> [ServerRecord] {
        implied(by: targets, existing: listed) { "" }.map { server in
            var keyed = server
            keyed.id = (server.isNVMe ? "nvme://" : "iscsi://")
                + "\(server.host.lowercased()):\(server.port)"
            return keyed
        }
    }
}
