import ArgumentParser
import Darwin
import Foundation
import InitiatorShared
import iSCSIKit

struct NVMeAttach: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attach",
        abstract: "Expose a namespace as /dev/diskN using the installed FSKit extension.",
        discussion: "First save the host, port, subsystem NQN and namespace ID with nvme add or the iSCSI/NVMe/TCP Initiator app. The daemon uses that record to log in."
    )

    @OptionGroup var namespace: NVMeNamespaceOptions

    func run() throws {
        try namespace.withVolume(attach)
    }

    private func attach(resource: URL, volume: URL) throws {
        let mounts = try namespaceMounts()
        if let other = AutoAttachRun.otherMount(ofTarget: namespace.subsystem, lun: UInt64(namespace.nsid),
                                                mounts: mounts, except: volume.path) {
            throw NamespaceError("Namespace is already mounted at \(other.on). Detach it there first.")
        }
        let existingMount = mounts.first { $0.on == volume.path }
        if let existingMount, !namespaceMountMatches(existingMount, volume: volume, resource: resource) {
            throw NamespaceError("Unexpected mount at \(volume.path).")
        }
        let wasMounted = existingMount != nil
        let image = namespaceImage(in: volume)
        let imagePath = image.path
        let device = try namespaceDevice(image: imagePath)
        switch ImageAttachPlan.decide(fskitWasMounted: wasMounted, existingDevice: device) {
        case .reuse(let disk):
            print(disk)
            FileHandle.standardError.write(Data("Backing mount: \(volume.path)\n".utf8))
            return
        case .replaceStale:
            try detachNamespaceDevice(image: imagePath)
        case .attach: break
        }
        if !wasMounted {
            if mkdir(volume.path, 0o700) != 0 {
                let attributes = try FileManager.default.attributesOfItem(atPath: volume.path)
                let empty = try FileManager.default.contentsOfDirectory(atPath: volume.path).isEmpty
                guard NamespaceLifecycle.canReuseDirectory(
                    isDirectory: attributes[.type] as? FileAttributeType == .typeDirectory,
                    isSymbolicLink: attributes[.type] as? FileAttributeType == .typeSymbolicLink,
                    isEmpty: empty) else { throw NamespaceError("Mountpoint is not an empty directory: \(volume.path)") }
            }
        }
        do {
            if !wasMounted {
                try runNamespaceCommand("/sbin/mount", ["-F", "-t", "iSCSI", resource.absoluteString, volume.path])
            }
            let file = try FileHandle(forReadingFrom: image)
            defer { try? file.close() }
            let prefix = try file.read(upToCount: PartitionTableProbe.prefixLength) ?? Data()
            var stats = statfs()
            let size = statfs(volume.path, &stats) == 0 ? Int(stats.f_bsize) : nil
            var args = ["attach", "-nomount", "-noverify", "-imagekey", "diskimage-class=CRawDiskImage"]
            if let block = PartitionTableProbe.attachBlockSize(prefix: prefix, lunBlockSize: size) {
                args += ["-blocksize", String(block)]
            }
            try runNamespaceCommand("/usr/bin/hdiutil", args + [image.path],
                                    output: .discardStdoutAndForwardStderr { data in
                FileHandle.standardError.write(Self.filteredAttachStderr(data))
            })
            guard let disk = try namespaceDevice(image: imagePath) else {
                throw NamespaceError("Attachment completed without a whole-disk device.")
            }
            print(disk)
            FileHandle.standardError.write(Data("Backing mount: \(volume.path)\n".utf8))
        } catch {
            // A failed attach may still have created a disk. Keep its backing
            // mount if cleanup cannot establish that the disk is gone.
            do {
                try detachNamespaceDevice(image: imagePath)
                if !wasMounted {
                    // mount can establish the volume before returning an error
                    // or being terminated. Inspect the current mount table.
                    if let mount = try namespaceMounts().first(where: { $0.on == volume.path }) {
                        guard namespaceMountMatches(mount, volume: volume, resource: resource) else {
                            throw NamespaceError("Unexpected mount during cleanup at \(volume.path).")
                        }
                        try unmountNamespace(volume.path)
                    }
                }
                if !wasMounted { _ = rmdir(volume.path) }
            } catch {
                FileHandle.standardError.write(Data("Cleanup failed: \(error.localizedDescription)\n".utf8))
            }
            throw error
        }
    }

    // Match a whole line without decoding or normalizing other diagnostics.
    static func filteredAttachStderr(_ data: Data) -> Data {
        let warning = Data("hdiutil: WARNING: 'hdiutil attach -nomount ...' is deprecated. Please use 'diskutil image attach --noMount ...' instead.".utf8)
        var result = Data()
        var remaining = data[...]
        while !remaining.isEmpty {
            let line = remaining.prefix { $0 != 0x0a }
            let bytes = remaining.prefix(line.count + 1)
            if line != warning { result.append(bytes) }
            remaining = remaining.dropFirst(bytes.count)
        }
        return result
    }
}
