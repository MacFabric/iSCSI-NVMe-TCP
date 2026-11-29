//
//  TargetDetailView.swift
//  A target on the right of the main window, saved or only offered: a
//  header in Disk Utility's manner, a grid of its settings, what needs
//  attention (`TargetWarningsView`), and while there is a session, the
//  connection facts the Sessions screen used to show
//  (`TargetConnectionView`). Also the detail of an attached disk no target
//  accounts for, and Remove…'s confirmation, which the sidebar shares.
//

import AppKit
import InitiatorShared
import iSCSIKit
import SwiftUI

struct TargetDetailView: View {
    @ObservedObject var model: AppModel
    let node: SidebarTree.TargetNode
    let server: SidebarTree.ServerNode
    @Binding var sheet: MainWindow.Sheet?
    @State private var removing: TargetRecord?
    @State private var showsConnection = false

    private var record: TargetRecord? { node.record }
    private var row: AppModel.Row? {
        guard let record else { return nil }
        return model.rows.first { $0.id == record.id }
    }
    private var isNVMe: Bool { server.record.isNVMe }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                Divider()
                if let record {
                    facts(record)
                } else if let offered = node.offered {
                    offeredFacts(offered)
                }
                TargetWarningsView(model: model, node: node, server: server)
                if let session = row?.session {
                    DisclosureGroup(isExpanded: $showsConnection) {
                        TargetConnectionView(session: session, attachment: row?.attachment)
                            .padding(.top, 8)
                    } label: {
                        HStack(spacing: 10) {
                            Text(String(localized: "Connection"))
                            // On the label, not only inside: a session that
                            // has silently rebuilt itself several times is the
                            // most useful thing to notice about a connection
                            // that "feels slow", and nobody would think to
                            // open the group to look for it.
                            if session.recoveryCount > 0 {
                                Label(String(localized: "recovered \(session.recoveryCount)×"),
                                      systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { buttons }
        .confirmingTargetRemoval(of: $removing, model: model)
    }

    // MARK: - Header

    private var header: some View {
        DetailHeader(symbol: "externaldrive.fill", isDimmed: !node.isAttached, title: node.title) {
            Text(record?.targetIQN ?? node.offered?.targetIQN ?? "")
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text(stateLine)
                .lineLimit(2)
        } trailing: {
            if let bytes = row?.session?.byteCount {
                CapacityBox(bytes: bytes)
            }
        }
    }

    /// Says the most useful true thing available: where it is mounted if it
    /// is, why it did not attach at login, its device if connected, and
    /// otherwise where it lives. The wording the Targets screen's rows had.
    private var stateLine: String {
        guard let record, let row else {
            return String(localized: "Offered by “\(server.record.title)”, not saved on this Mac")
        }
        let failure = row.isAttached ? nil : row.autoAttachFailure
        if let path = row.volumePath { return path }
        if let attachment = row.attachment, attachment.isRawDevice,
           let node = attachment.rawDeviceNode {
            return String(localized: "raw device \(node) — nothing mounted")
        }
        if let failure { return String(localized: "Could not attach at login — \(failure.message)") }
        if let attachment = row.attachment, let device = attachment.device {
            if let locked = attachment.lockedVolumes.first {
                return String(localized: "connected as \(device) — “\(locked)” is encrypted and locked")
            }
            return attachment.isBlank == true
                ? String(localized: "connected as \(device) — not formatted yet")
                : String(localized: "connected as \(device) — no volume mounted")
        }
        if let bytes = row.session?.byteCount {
            return "\(record.host) — "
                 + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        }
        return "\(record.host):\(record.port) · \(record.isNVMe ? "NSID" : "LUN") \(record.lun)"
    }

    // MARK: - Facts

    private func facts(_ record: TargetRecord) -> some View {
        let attachment = row?.attachment
        return Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                DetailGrid.label(String(localized: "Address:"))
                DetailGrid.value("\(record.host):\(record.port)")
                DetailGrid.label(isNVMe ? String(localized: "Namespace ID:") : String(localized: "LUN:"))
                DetailGrid.value(String(record.lun))
            }
            GridRow {
                DetailGrid.label(String(localized: "Network:"))
                DetailGrid.value(networkText(record))
                DetailGrid.label(String(localized: "Commit writes:"))
                DetailGrid.value(writesText(record))
            }
            GridRow {
                DetailGrid.label(String(localized: "At login:"))
                DetailGrid.value(record.autoAttach ? String(localized: "Attaches") : String(localized: "Doesn't attach"))
                DetailGrid.label(String(localized: "Local cache:"))
                DetailGrid.value(record.localCacheBytes > 0
                                 ? "\(record.localCacheGB ?? 0) GB" : String(localized: "Off"))
            }
            GridRow {
                DetailGrid.label(String(localized: "Sign-in:"))
                DetailGrid.value(signInText(record))
                DetailGrid.label(String(localized: "Device:"))
                DetailGrid.value(attachment?.device ?? "—", monospaced: attachment?.device != nil)
            }
            if attachment?.isRawDevice == true, let raw = attachment?.rawDeviceNode {
                GridRow {
                    DetailGrid.label(String(localized: "Raw device:"))
                    DetailGrid.value(raw, monospaced: true)
                }
            }
        }
    }

    private func networkText(_ record: TargetRecord) -> String {
        guard let name = record.interfaceBinding?.name else { return String(localized: "Automatic") }
        return record.interfaceFallback == true
            ? String(localized: "\(name), or another when it is unavailable")
            : name
    }

    /// The target editor's Commit writes choices, shortened.
    private func writesText(_ record: TargetRecord) -> String {
        switch record.flushIntervalSeconds {
        case nil: return String(localized: "On every write")
        case 0?: return String(localized: "Never")
        case 1?: return String(localized: "Every second")
        case let seconds?: return String(localized: "Every \(seconds) seconds")
        }
    }

    private func signInText(_ record: TargetRecord) -> String {
        if record.isNVMe { return String(localized: "By this Mac's host NQN") }
        guard let user = record.chapUser, !user.isEmpty else { return String(localized: "No CHAP") }
        return String(localized: "CHAP (\(user))")
    }

    /// What the server reported, for a target not saved yet.
    private func offeredFacts(_ offered: DiscoveredTargetInfo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    DetailGrid.label(String(localized: "Address:"))
                    DetailGrid.value("\(server.record.host):\(server.record.port)")
                }
                if !offered.addresses.isEmpty {
                    GridRow {
                        DetailGrid.label(String(localized: "Listed at:"))
                        DetailGrid.value(offered.addresses.joined(separator: ", "))
                    }
                }
            }
            Text(String(localized: "Not saved on this Mac. Attach saves it with the server's network and sign-in settings, then attaches it; Edit… lets you choose its settings first."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Buttons

    private var buttons: some View {
        DetailButtons {
            if let record {
                Button(String(localized: "Remove…")) { removing = record }
                    // Not mid-attach: `AppModel.delete` refuses then, and a
                    // button that does nothing when clicked is worse than a
                    // disabled one.
                    .disabled(row?.isBusy == true)
                Button(String(localized: "Edit…")) { sheet = .editTarget(record) }
            } else if let offered = node.offered {
                Button(String(localized: "Edit…")) { sheet = .adoptAndEdit(offered, server.record) }
            }
        }
    }
}

extension View {
    /// Asks before `AppModel.delete`, saying what goes.
    func confirmingTargetRemoval(of target: Binding<TargetRecord?>, model: AppModel) -> some View {
        modifier(TargetRemovalConfirmation(model: model, target: target))
    }
}

private struct TargetRemovalConfirmation: ViewModifier {
    @ObservedObject var model: AppModel
    @Binding var target: TargetRecord?

    func body(content: Content) -> some View {
        content.alert(target.map { String(localized: "Remove “\($0.displayName)”?") } ?? "",
                      isPresented: Binding(get: { target != nil },
                                           set: { if !$0 { target = nil } }),
                      presenting: target) { target in
            Button(String(localized: "Remove"), role: .destructive) {
                Task { await model.delete(target) }
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: { target in
            Text(removalMessage(for: target))
        }
    }

    /// Removing a mounted target ejects it first (`AppModel.delete`), so the
    /// confirmation says so in the same words as Detach's; otherwise it says
    /// what goes, which includes a stored CHAP secret.
    private func removalMessage(for target: TargetRecord) -> String {
        let mounted = model.rows.first { $0.id == target.id }?.attachment != nil
        if mounted {
            return String(localized: "Its volume is still mounted and will be ejected first; anything still using files on it — a running virtual machine, an open document — should be shut down before continuing.")
        }
        return target.chapUser == nil
            ? String(localized: "Its settings are removed from this Mac. Nothing on the target changes.")
            : String(localized: "Its settings and saved CHAP secret are removed from this Mac. Nothing on the target changes.")
    }
}

// MARK: - Other attached disks

/// A disk this app attached that no target accounts for any more: attached
/// under a target's earlier address, name or LUN, or for a target since
/// removed. Detach is the one thing to do with it.
struct OrphanDetailView: View {
    @ObservedObject var model: AppModel
    let orphan: AttachmentSummary

    private var attachment: Attachment? { model.orphans.first { $0.tag == orphan.tag } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailHeader(symbol: "externaldrive.badge.questionmark", title: orphan.title) {
                    if let attachment { Text(Self.subtitle(attachment)).lineLimit(2) }
                }
                Divider()
                if let attachment {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                        GridRow {
                            DetailGrid.label(String(localized: "Device:"))
                            DetailGrid.value(attachment.device ?? "—", monospaced: attachment.device != nil)
                        }
                        if !attachment.volumePaths.isEmpty {
                            GridRow {
                                DetailGrid.label(String(localized: "Mounted at:"))
                                DetailGrid.value(attachment.volumePaths.joined(separator: ", "))
                            }
                        }
                    }
                }
                Text(String(localized: "Attached under a target's earlier address, name or LUN, or for a target that has since been removed."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DetailButtons {
                if model.busy.contains(orphan.tag) {
                    ProgressView().controlSize(.small)
                } else if let attachment {
                    // Its click is the consent; one still in use is asked
                    // about on its own.
                    Button(String(localized: "Detach")) { Task { await model.detachOrphan(attachment) } }
                }
            }
        }
    }

    /// What it was attached as, from its mount source.
    private static func subtitle(_ orphan: Attachment) -> String {
        guard let unit = orphan.mountSource.flatMap(AutoAttachRun.mountedUnit) else {
            return orphan.hiddenPath
        }
        let what = orphan.volumePaths.isEmpty
            ? "\(unit.name) \(unit.isNVMe ? String(localized: "namespace") : "LUN") \(unit.unit)"
            : orphan.volumePaths.joined(separator: ", ")
        return "\(what) — \(unit.portal)"
    }
}
