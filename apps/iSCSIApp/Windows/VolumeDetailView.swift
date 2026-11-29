//
//  VolumeDetailView.swift
//  One volume of an attached disk on the right of the main window.
//
//  Size, free space and format come from the mounted volume itself
//  (`URLResourceValues`), never from `VolumeInfo`: its size is the APFS
//  container's for an APFS volume, and its file system is unknown for
//  ExFAT, FAT, NTFS and a file system on the whole disk. An unmounted
//  volume shows only what `VolumeInfo` honestly has.
//

import AppKit
import InitiatorShared
import SwiftUI

struct VolumeDetailView: View {
    let volume: VolumeInfo
    /// The target whose disk the volume is on.
    let owner: SidebarTree.TargetNode
    /// Read from the mount point; nil while unmounted or not read yet.
    @State private var usage: Usage?

    /// What the mounted volume says of itself.
    struct Usage: Equatable, Sendable {
        var total: Int64?
        var available: Int64?
        var format: String?
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailHeader(symbol: "internaldrive", isDimmed: !volume.isMounted, title: volume.name) {
                    Text(volume.mountPoint.map { String(localized: "Mounted at \($0)") }
                         ?? String(localized: "Not mounted"))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(String(localized: "On “\(owner.title)”"))
                }
                Divider()
                if volume.isMounted, let total = usage?.total, let available = usage?.available,
                   total > 0 {
                    usageBar(total: total, available: available)
                }
                facts
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DetailButtons {
                if let mountPoint = volume.mountPoint {
                    Button(String(localized: "Reveal in Finder")) {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: mountPoint)
                    }
                }
            }
        }
        .task(id: volume.mountPoint) {
            usage = await Self.usage(at: volume.mountPoint)
        }
    }

    private var facts: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                DetailGrid.label(String(localized: "Mount point:"))
                DetailGrid.value(volume.mountPoint ?? String(localized: "Not mounted"))
            }
            if let format = volume.isMounted ? usage?.format ?? volume.fileSystem : volume.fileSystem {
                GridRow {
                    DetailGrid.label(String(localized: "File system:"))
                    DetailGrid.value(format)
                }
            }
            GridRow {
                DetailGrid.label(String(localized: "Device:"))
                DetailGrid.value(volume.device.hasPrefix("/dev/") ? volume.device : "/dev/\(volume.device)",
                                 monospaced: true)
            }
            if volume.isLocked {
                GridRow {
                    DetailGrid.label(String(localized: "Encryption:"))
                    DetailGrid.value(String(localized: "Encrypted and locked"))
                }
            }
        }
    }

    /// Used and free, as Disk Utility draws a volume's.
    private func usageBar(total: Int64, available: Int64) -> some View {
        let used = max(0, total - available)
        func size(_ bytes: Int64) -> String {
            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        return VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(used), total: Double(total))
                .accessibilityLabel(String(localized: "Space used"))
                .accessibilityValue(String(localized: "\(size(used)) of \(size(total))"))
            HStack {
                Text(String(localized: "Used: \(size(used))"))
                Spacer()
                Text(String(localized: "Free: \(size(available))"))
                Spacer()
                Text(String(localized: "Capacity: \(size(total))"))
            }
            .font(.callout)
            .monospacedDigit()
        }
    }

    /// Off the main actor: the volume sits on a disk served over the
    /// network, and a target that has stopped answering can hold a
    /// `statfs` on it for as long as the connection takes to time out.
    private static func usage(at path: String?) async -> Usage? {
        guard let path else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let values = try? URL(fileURLWithPath: path, isDirectory: true).resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
                .volumeLocalizedFormatDescriptionKey,
            ])
            // "For important usage" is what Finder shows for APFS, with
            // purgeable space counted free; on ExFAT, FAT and HFS+ it can be
            // nil or 0, which would draw the volume full. There the plain
            // free space is the answer.
            let important = values?.volumeAvailableCapacityForImportantUsage
            let available = important.flatMap { $0 > 0 ? $0 : nil }
                ?? values?.volumeAvailableCapacity.map(Int64.init)
            return Usage(total: values?.volumeTotalCapacity.map(Int64.init),
                         available: available,
                         format: values?.volumeLocalizedFormatDescription)
        }.value
    }
}
