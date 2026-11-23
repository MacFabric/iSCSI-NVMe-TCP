//
//  SessionsView.swift
//  The diagnostic screen.
//
//  Everything shown here already existed inside the daemon and had never
//  crossed XPC, which meant a bug report could say "it felt slow" and nothing
//  more. Negotiated parameters, recovery count and write-cache state are what
//  turn that into a report someone can act on, and they cost nothing to send.
//

import SwiftUI
import InitiatorShared
import iSCSIKit

struct SessionsView: View {
    @ObservedObject var model: AppModel
    @State private var selected: SessionInfo.ID?
    @AppStorage(TrafficChartSettings.showsKey) private var showsTrafficChart = true

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if model.sessions.isEmpty {
                    ContentUnavailableView(String(localized: "No Active Sessions"), systemImage: "bolt.horizontal",
                                           description: Text(String(localized: "Attach a target to open a session.")))
                } else {
                    List(model.sessions, selection: $selected) { session in
                        SessionSummary(session: session)
                            .tag(session.id)
                    }
                }
            }
            .frame(maxHeight: .infinity)
            // At the bottom, as in Activity Monitor, and there with no
            // session too: traffic from a detach a minute ago still counts.
            if showsTrafficChart {
                Divider()
                TrafficPanel(monitor: model.traffic)
            }
        }
        .navigationTitle(String(localized: "Sessions"))
        .inspector(isPresented: .constant(selected != nil)) {
            if let session = model.sessions.first(where: { $0.id == selected }) {
                SessionDetail(session: session,
                              attachment: model.rows.first {
                                  $0.target.targetIQN == session.targetIQN && $0.target.lun == session.lun
                              }?.attachment)
            }
        }
    }
}

private struct SessionSummary: View {
    let session: SessionInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(session.targetIQN)
                .font(.system(.body, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
            HStack(spacing: 10) {
                Label("\(session.isNVMe ? "NSID" : "LUN") \(session.lun)", systemImage: "number")
                if let bytes = session.byteCount {
                    Label(ByteCountFormatter.string(fromByteCount: Int64(bytes),
                                                    countStyle: .file),
                          systemImage: "internaldrive")
                }
                // Surfaced in the summary, not buried in the detail pane: a
                // session that has silently rebuilt itself several times is the
                // single most useful thing to notice about a connection that
                // "feels slow", and nobody would think to go looking for it.
                if session.recoveryCount > 0 {
                    Label("recovered \(session.recoveryCount)×",
                          systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

private struct SessionDetail: View {
    let session: SessionInfo
    /// What this Mac made of the session's disk, when the app attached it.
    let attachment: Attachment?

    /// How the disk is presented: as a raw device, as volumes, or as a disk
    /// with nothing mounted.
    private var attachedAs: String {
        guard let attachment, attachment.device != nil else {
            return String(localized: "Not attached as a disk")
        }
        if attachment.isRawDevice { return String(localized: "Raw device, nothing mounted") }
        return attachment.volumePaths.isEmpty
            ? String(localized: "Disk, nothing mounted")
            : String(localized: "Volumes in Finder")
    }

    /// "en18", "en0 (fell back from en18)", or "—" when the daemon cannot say.
    private var interfaceText: String {
        guard let name = session.interfaceName else { return "—" }
        guard let from = session.interfaceFallbackFrom else { return name }
        return String(localized: "\(name) (fell back from \(from))")
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                group(String(localized: "Device")) {
                    row(session.isNVMe ? String(localized: "Subsystem") : String(localized: "Target"), session.targetIQN)
                    row(session.isNVMe ? String(localized: "Namespace ID") : String(localized: "LUN"), String(session.lun))
                    if let size = session.blockSize { row(String(localized: "Block size"), String(localized: "\(size) bytes")) }
                    if let count = session.blockCount { row(String(localized: "Blocks"), String(count)) }
                    if let bytes = session.byteCount {
                        row(String(localized: "Capacity"), ByteCountFormatter.string(
                            fromByteCount: Int64(bytes), countStyle: .file))
                    }
                }

                group(String(localized: "On this Mac")) {
                    row(String(localized: "Attached as"), attachedAs)
                    if let attachment, let device = attachment.device {
                        row(String(localized: "Engine"), attachment.engine?.displayName ?? "—")
                        row(String(localized: "Device"),
                            attachment.isRawDevice ? attachment.rawDeviceNode ?? device : device)
                        if !attachment.volumePaths.isEmpty {
                            row(String(localized: "Mounted at"),
                                attachment.volumePaths.joined(separator: "\n"))
                        }
                    }
                }

                group(String(localized: "Network")) {
                    row(String(localized: "Interface"), interfaceText)
                }

                group(String(localized: "Durability")) {
                    row(String(localized: "Write cache"), session.writeCacheEnabled.map {
                        $0 ? String(localized: "Enabled on the target") : String(localized: "Disabled on the target")
                    } ?? String(localized: "Not reported"))
                    row(String(localized: "Write-through"), session.writeThrough ? String(localized: "On (FUA on every write)") : String(localized: "Off"))
                    row(String(localized: "Session recoveries"), String(session.recoveryCount))
                }
                // The combination that quietly risks data, spelled out rather
                // than left to be inferred from two rows above: a target caching
                // writes while we do not force them through, on a path that
                // never receives a flush.
                if session.writeCacheEnabled == true && !session.writeThrough {
                    Label(String(localized: "This target caches writes and write-through is off. Data acknowledged as written may not survive a power loss."),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                group(String(localized: "Negotiated")) {
                    ForEach(session.negotiated.keys.sorted(), id: \.self) { key in
                        row(key, session.negotiated[key] ?? "")
                    }
                }
            }
            .padding()
        }
        .inspectorColumnWidth(min: 280, ideal: 340)
    }

    @ViewBuilder
    private func group(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 150, alignment: .leading)
            Text(value)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(.caption, design: .monospaced))
    }
}
