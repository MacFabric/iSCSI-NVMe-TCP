import ArgumentParser
import iSCSIDaemon
import Foundation
import InitiatorShared
import iSCSIKit

struct NVMeAdd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Add a namespace target online through iscsid.",
        discussion: "Requires a Developer ID signed iscsictl and a daemon that allows it."
    )

    @OptionGroup var namespace: NVMeNamespaceOptions
    @Option(help: "Display name for a newly saved target.") var name: String?

    func run() throws {
        try namespace.validate()
        let records = try namespaceTargets()
        if let existing = NamespaceLifecycle.record(in: records, host: namespace.host,
                                                     port: namespace.port,
                                                     subsystem: namespace.subsystem,
                                                     nsid: UInt64(namespace.nsid)) {
            print("Target already saved: \(existing.id)")
            if name != nil {
                FileHandle.standardError.write(Data("--name applies only to new targets. The existing name was preserved.\n".utf8))
            }
            return
        }
        let record = TargetRecord(id: UUID().uuidString, displayName: name ?? namespace.subsystem,
                                  host: namespace.host, port: namespace.port,
                                  targetIQN: namespace.subsystem, lun: UInt64(namespace.nsid))
        let encoded = try JSONEncoder().encode(record)
        let data = try namespaceRequest { proxy, finish in
            proxy.saveTarget(encoded, reply: finish)
        }
        let saved = try JSONDecoder().decode(TargetRecord.self, from: data)
        print("Target added: \(saved.id)")
    }
}

struct NVMeList: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List saved namespace targets for the current user."
    )

    func run() throws {
        for line in try Self.table(for: namespaceTargets()) { print(line) }
    }

    static func table(for records: [TargetRecord]) throws -> [String] {
        let header = ["HOST", "PORT", "SUBSYSTEM", "NSID", "DEVICE"]
        let rows = try [header] + records.filter(\.isNVMe).map { try Self.row(for: $0) }
        let widths = header.indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            let fields = row.enumerated().map { column, value in
                guard column < row.count - 1 else { return value }
                return value + String(repeating: " ", count: widths[column] - value.count)
            }
            return fields.joined(separator: "  ")
        }
    }

    static func row(for record: TargetRecord, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                    images: () throws -> [[String: Any]] = namespaceImages,
                    mounts: () throws -> [MountTableEntry] = namespaceMounts) throws -> [String] {
        let volume = namespaceVolume(for: record, home: home)
        let fields = [record.host, String(record.port), record.targetIQN, String(record.lun)]
        return try withNamespaceReadLock(at: volume) {
            let image = namespaceImage(in: volume)
            guard let device = NamespaceLifecycle.device(in: try images(), imagePath: image.path) else {
                return fields + ["-"]
            }
            let resource = MountResourceURL.make(host: record.host, port: record.port,
                                                 target: record.targetIQN, lun: record.lun)
            func hasBackingMount() throws -> Bool {
                guard let resource else { return false }
                return try mounts().contains { namespaceMountMatches($0, volume: volume, resource: resource) }
            }
            if try hasBackingMount() { return fields + [device] }

            // External tools can reattach the image and reuse the same disk number.
            guard let current = NamespaceLifecycle.device(in: try images(), imagePath: image.path) else {
                return fields + ["-"]
            }
            let currentMounted = try hasBackingMount()
            return fields + [currentMounted ? current : current + " (stale)"]
        }
    }
}

struct NVMeRemove: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove a saved namespace target through iscsid.",
        discussion: "Requires a Developer ID signed iscsictl and a daemon that allows it. This only removes configuration; detach an attached namespace with nvme detach first."
    )

    @OptionGroup var namespace: NVMeNamespaceOptions

    func run() throws {
        try namespace.validate()
        let records = try namespaceTargets()
        guard let record = NamespaceLifecycle.record(in: records, host: namespace.host,
                                                       port: namespace.port,
                                                       subsystem: namespace.subsystem,
                                                       nsid: UInt64(namespace.nsid)) else {
            print("Target is not saved.")
            return
        }
        let removed = try Self.removeIfStillSaved(record, volume: namespaceVolume(for: record))
        print(removed ? "Target removed: \(record.id)" : "Target is not saved.")
    }

    static func removeIfStillSaved(_ expected: TargetRecord, volume: URL,
                                   targets: () throws -> [TargetRecord] = namespaceTargets,
                                   remove: (TargetRecord, URL) throws -> Void = { try Self.remove(record: $0, volume: $1) }) throws -> Bool {
        try withNamespaceWriteLock(at: volume) {
            let records = try targets()
            let sameID = records.filter { $0.id == expected.id }
            guard sameID.count <= 1 else { throw TargetRemovalError.duplicateID }
            if let current = sameID.first {
                guard current == expected else { throw TargetRemovalError.changed }
                try remove(expected, volume)
                return true
            }
            guard NamespaceLifecycle.record(in: records, host: expected.host, port: expected.port,
                                            subsystem: expected.targetIQN, nsid: expected.lun) == nil
            else { throw TargetRemovalError.changed }
            return false
        }
    }

    /// Called while holding the namespace lock. Inject I/O so refusal and
    /// error paths can be tested without a mounted disk or a live daemon.
    static func remove(
        record: TargetRecord, volume: URL,
        mounts: () throws -> [MountTableEntry] = namespaceMounts,
        device: (String) throws -> String? = { try namespaceDevice(image: $0) },
        delete: (TargetRecord) throws -> Void = { try deleteSavedRecord($0) }
    ) throws {
        let entries = try mounts()
        let mounted = entries.contains { $0.on == volume.path } ||
            AutoAttachRun.otherMount(ofTarget: record.targetIQN, lun: record.lun,
                                     mounts: entries, except: volume.path) != nil
        guard !mounted else {
            throw NamespaceError("Device is in use; cannot remove namespace. Run nvme detach first.")
        }
        let disk = try device(namespaceImage(in: volume).path)
        guard !NamespaceLifecycle.isAttached(mounted: mounted, device: disk) else {
            throw NamespaceError("Device is in use; cannot remove namespace. Run nvme detach first.")
        }
        try delete(record)
    }

    static func deleteSavedRecord(_ record: TargetRecord, request: (Data) throws -> Void = { encoded in
        _ = try namespaceRequest { proxy, finish in
            proxy.deleteTargetIfUnchanged(encoded) { error in finish(nil, error) }
        }
    }) throws {
        let encoded = try JSONEncoder().encode(record)
        do {
            try request(encoded)
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain || error is NamespaceError {
                throw NamespaceError("Removal result could not be confirmed: \(error.localizedDescription) Refresh saved targets or retry nvme remove. A compatible updated daemon is required.")
            }
            throw error
        }
    }

}
