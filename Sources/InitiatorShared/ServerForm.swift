//
//  ServerForm.swift
//
//  The server editor's fields as typed, and the record and discovery secret
//  they save as. The secret is not one of the fields: it is typed, handed to
//  the save and never kept, so nothing that holds the rest — or prints it —
//  holds the secret too.
//

import Foundation
import iSCSIKit

public struct ServerForm: Equatable, Sendable {
    public var name: String
    public var host: String
    public var port: String
    public var isNVMe: Bool
    /// Ignored for NVMe/TCP, which has no CHAP.
    public var chapUser: String
    /// nil: Automatic, macOS routing chooses.
    public var networkInterface: String?
    /// Prefer (true) or strict (false); stored only with an interface chosen.
    public var interfaceFallback: Bool

    public init(name: String = "", host: String, port: String, isNVMe: Bool,
                chapUser: String = "", networkInterface: String? = nil,
                interfaceFallback: Bool = false) {
        self.name = name
        self.host = host
        self.port = port
        self.isNVMe = isNVMe
        self.chapUser = chapUser
        self.networkInterface = networkInterface
        self.interfaceFallback = interfaceFallback
    }

    /// A saved server's fields, for Edit Server.
    public init(editing server: ServerRecord) {
        self.init(name: server.displayName ?? "", host: server.host, port: String(server.port),
                  isNVMe: server.isNVMe, chapUser: server.chapUser ?? "",
                  networkInterface: server.networkInterface,
                  interfaceFallback: server.interfaceFallback ?? false)
    }

    /// The address in the spelling a record must hold (`TargetPortal.host(typed:)`).
    public var normalizedHost: String { TargetPortal.host(typed: host) }

    public var hasAddress: Bool { !normalizedHost.isEmpty }

    private var trimmedUser: String { chapUser.trimmingCharacters(in: .whitespaces) }

    /// The record these fields save as, under `id`. A port left empty, or
    /// not a port, is the protocol's default, as the Discover screen took
    /// it.
    public func record(id: String, defaultPort: UInt16) -> ServerRecord {
        let name = name.trimmingCharacters(in: .whitespaces)
        let typedPort = UInt16(port.trimmingCharacters(in: .whitespaces)).flatMap { $0 == 0 ? nil : $0 }
        return ServerRecord(
            id: id,
            displayName: name.isEmpty ? nil : name,
            host: normalizedHost,
            port: typedPort ?? defaultPort,
            isNVMe: isNVMe,
            chapUser: isNVMe || trimmedUser.isEmpty ? nil : trimmedUser,
            networkInterface: networkInterface,
            interfaceFallback: networkInterface == nil ? nil : interfaceFallback)
    }

    /// What the save is given for the discovery secret, from what was typed:
    /// nil leaves the stored one, and with no CHAP user the save deletes it,
    /// as a target with no user keeps no secret.
    public func secretToSave(typed: String) -> String? {
        guard !isNVMe, !trimmedUser.isEmpty, !typed.isEmpty else { return nil }
        return typed
    }

    /// A typed secret under the 12 bytes RFC 7143 §12.1.1 sets as the floor.
    /// A target says only "authentication failure" to a short one, and this
    /// secret is the one a target saved from this server is given.
    public func secretTooShort(typed: String) -> Bool {
        secretToSave(typed: typed).map { $0.utf8.count < 12 } ?? false
    }

    /// A CHAP user with no secret, typed or saved: what fails at the device
    /// with nothing on screen saying why.
    public func credentialIncomplete(typedSecret: String, hasStoredSecret: Bool) -> Bool {
        !isNVMe && !trimmedUser.isEmpty && typedSecret.isEmpty && !hasStoredSecret
    }

    /// What Cancel in Add Server takes away again: the server listed under
    /// `id`, the one the sheet sent its new server under — so one the sheet
    /// created, since a save at a saved server's address keeps that server's
    /// id — and only while no saved target is at its address. nil: Cancel
    /// leaves what is saved alone.
    ///
    /// The daemon's delete is the server with every target it owns and their
    /// secrets, so `servers` and `targets` must be read afresh: a target
    /// saved there while the sheet was open (`iscsictl nvme add`, say) would
    /// otherwise go with the server, unasked.
    public static func serverCancelRemoves(createdUnder id: String, servers: [ServerRecord],
                                           targets: [TargetRecord]) -> ServerRecord? {
        guard let created = servers.first(where: { $0.id == id }),
              !targets.contains(where: { ServerMembership.owns(created, $0) })
        else { return nil }
        return created
    }
}
