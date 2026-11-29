//
//  ServerDetailView.swift
//  A saved server on the right of the main window: where it is, what it
//  offers or why it could not be asked, and the name this Mac presents to
//  it. Also Remove Server…'s confirmation, which the sidebar shares.
//

import AppKit
import InitiatorShared
import iSCSIKit
import SwiftUI

struct ServerDetailView: View {
    @ObservedObject var model: AppModel
    let server: SidebarTree.ServerNode
    @Binding var sheet: MainWindow.Sheet?
    @State private var removing: ServerRecord?
    /// This Mac's iSCSI initiator name or NVMe host NQN, from the daemon:
    /// the IQN follows the computer name as it was when the daemon started,
    /// and only the daemon knows that. nil until known, or on a daemon too
    /// old to say.
    @State private var hostIdentity: String?

    private var record: ServerRecord { server.record }
    private var protocolName: String { record.isNVMe ? "NVMe/TCP" : "iSCSI" }
    private var savedTargets: [TargetRecord] { ServerRemoval.targets(of: record, model: model) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailHeader(symbol: "server.rack", title: record.title) {
                    Text(verbatim: "\(record.host):\(record.port)")
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                    Text(verbatim: protocolName)
                }
                Divider()
                offers
                facts
                identity
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { buttons }
        .confirmingServerRemoval(of: $removing, model: model)
        .task(id: record.isNVMe) { await readHostIdentity() }
    }

    // MARK: - What it offers

    /// The last answer to "what do you offer", in words.
    @ViewBuilder
    private var offers: some View {
        switch server.state {
        case .unknown:
            if model.isEditable(record) {
                HStack(spacing: 8) {
                    Text(String(localized: "Not asked what it offers yet."))
                    Button(String(localized: "Ask Now")) { discover() }
                }
            } else if !model.serversAreEditable {
                Text(String(localized: "The background service is from an older version, so this server can't be asked what it offers. Its saved targets are listed regardless."))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // A stand-in (`AppModel.displayedServers`).
                Text(AppModel.standInExplanation)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .asking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(String(localized: "Asking what it offers…"))
            }
        case .offered(let list):
            Text(offeredSummary(list.count))
        case .failed(let message):
            DetailWarning(title: String(localized: "Couldn't ask what it offers"), message: message) {
                Button(String(localized: "Retry")) { discover() }
            }
        }
    }

    private func offeredSummary(_ count: Int) -> String {
        switch (count, record.isNVMe) {
        case (0, false): return String(localized: "Offers no targets to this Mac.")
        case (0, true): return String(localized: "Offers no subsystems to this Mac.")
        case (1, false): return String(localized: "Offers 1 target.")
        case (1, true): return String(localized: "Offers 1 subsystem.")
        case (_, false): return String(localized: "Offers \(count) targets.")
        case (_, true): return String(localized: "Offers \(count) subsystems.")
        }
    }

    private func discover() {
        Task { await model.discover(record.id) }
    }

    // MARK: - Facts

    private var facts: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            GridRow {
                DetailGrid.label(String(localized: "Address:"))
                DetailGrid.value("\(record.host):\(record.port)")
            }
            GridRow {
                DetailGrid.label(String(localized: "Protocol:"))
                DetailGrid.value(protocolName)
            }
            GridRow {
                DetailGrid.label(String(localized: "Network:"))
                DetailGrid.value(networkText)
            }
            if !record.isNVMe {
                GridRow {
                    DetailGrid.label(String(localized: "Discovery sign-in:"))
                    DetailGrid.value(record.chapUser.flatMap { $0.isEmpty ? nil : $0 }
                        .map { String(localized: "CHAP (\($0))") } ?? String(localized: "None"))
                }
            }
            GridRow {
                DetailGrid.label(String(localized: "Saved here:"))
                DetailGrid.value(savedTargets.isEmpty
                                 ? String(localized: "Nothing yet")
                                 : ListFormatter.localizedString(byJoining: savedTargets.map(\.displayName)))
            }
        }
    }

    private var networkText: String {
        guard let name = record.networkInterface else { return String(localized: "Automatic") }
        return record.interfaceFallback == true
            ? String(localized: "\(name), or another when it is unavailable")
            : name
    }

    // MARK: - This Mac's name

    /// As the target editor's Access section shows it: both protocols let a
    /// device admit this Mac by the name it presents.
    private var identity: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(record.isNVMe ? String(localized: "This Mac's host NQN")
                                   : String(localized: "This Mac's initiator IQN"))
                Spacer()
                Text(hostIdentity ?? "—")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                if let hostIdentity {
                    Button(String(localized: "Copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(hostIdentity, forType: .string)
                    }
                    .buttonStyle(.link)
                }
            }
            Text(record.isNVMe
                 ? String(localized: "Add it to the subsystem's allowed hosts on the storage device, or allow any host there. Namespace IDs start at 1.")
                 : String(localized: "Add it to the target's allowed initiators on the storage device, or allow any initiator there. It follows this Mac's name, so renaming the Mac changes it."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// What the daemon last said, at once, and asked again only when that
    /// did not include the name.
    private func readHostIdentity() async {
        func name(in info: DaemonInfo?) -> String? {
            record.isNVMe ? info?.hostNQN : info?.initiatorName
        }
        hostIdentity = name(in: DaemonConnection.knownInfo)
        guard hostIdentity == nil, let info = try? await DaemonConnection.info() else { return }
        hostIdentity = name(in: info)
    }

    // MARK: - Buttons

    private var buttons: some View {
        DetailButtons {
            if model.isEditable(record) && !ServerRemoval.isAllowed(record, model: model) {
                Text(String(localized: "Detach its targets to remove it."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button(String(localized: "Remove Server…")) { removing = record }
                .disabled(!ServerRemoval.isAllowed(record, model: model))
            // A stand-in's reason is in the pane above.
            Button(String(localized: "Edit…")) { sheet = .editServer(record) }
                .disabled(!model.isEditable(record))
                .help(model.serversAreEditable ? ""
                      : String(localized: "The background service needs updating before servers can be edited. Open Setup to reinstall it."))
        }
    }
}

/// The rules Remove Server… is offered by, shared by the sidebar's context
/// menu and the server's detail pane. `AppModel.removeServer` enforces the
/// same ones.
@MainActor
enum ServerRemoval {
    /// The saved targets that go with it.
    static func targets(of server: ServerRecord, model: AppModel) -> [TargetRecord] {
        model.targets.filter { ServerMembership.owns(server, $0) }
    }

    /// Not against a daemon too old to keep servers, not for a stand-in the
    /// daemon did not list (`AppModel.isEditable`), and not while any of
    /// its targets has an attachment, any layer of one, or an operation in
    /// flight: removing the record of a volume still up leaves nothing that
    /// can detach it.
    static func isAllowed(_ server: ServerRecord, model: AppModel) -> Bool {
        model.isEditable(server) && !targets(of: server, model: model).contains { target in
            model.busy.contains(target.id)
                || model.attachments.attachments.contains { $0.targetID == target.id }
        }
    }
}

extension View {
    /// Asks before `AppModel.removeServer`, naming the saved targets that
    /// go with the server. Setting `server` starts it: the lists are read
    /// again first, so that the targets named are the ones the daemon will
    /// remove — one saved since the last read (`iscsictl nvme add`, another
    /// window) goes too — and the question is asked only of a server still
    /// listed that may still be removed.
    func confirmingServerRemoval(of server: Binding<ServerRecord?>, model: AppModel) -> some View {
        modifier(ServerRemovalConfirmation(model: model, server: server))
    }
}

private struct ServerRemovalConfirmation: ViewModifier {
    @ObservedObject var model: AppModel
    /// What Remove Server… asked to remove, until the lists are read again.
    @Binding var server: ServerRecord?
    /// The server as listed after that read: what the question names, and
    /// what is removed.
    @State private var confirming: ServerRecord?

    func body(content: Content) -> some View {
        content
            .task(id: server?.id) {
                guard let requested = server else { return }
                // A failure is presented by the read itself.
                let read = await model.rereadTargetList()
                // Replaced by another server's Remove meanwhile: that one asks.
                guard server?.id == requested.id else { return }
                if read, let current = model.servers.first(where: { $0.id == requested.id }),
                   ServerRemoval.isAllowed(current, model: model) {
                    confirming = current
                }
                server = nil
            }
            .confirmationDialog(
                confirming.map { String(localized: "Remove “\($0.title)”?") } ?? "",
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible,
                presenting: confirming
            ) { server in
                Button(removeTitle(server), role: .destructive) {
                    Task { await model.removeServer(server) }
                }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: { server in
                Text(message(server))
            }
    }

    private func removeTitle(_ server: ServerRecord) -> String {
        let count = ServerRemoval.targets(of: server, model: model).count
        switch count {
        case 0: return String(localized: "Remove Server")
        case 1: return String(localized: "Remove Server and Its Target")
        default: return String(localized: "Remove Server and \(count) Targets")
        }
    }

    /// What goes, which includes stored CHAP secrets.
    private func message(_ server: ServerRecord) -> String {
        let targets = ServerRemoval.targets(of: server, model: model)
        guard !targets.isEmpty else {
            return String(localized: "Its settings are removed from this Mac. Nothing on the storage device changes.")
        }
        let names = ListFormatter.localizedString(byJoining: targets.map {
            String(localized: "“\($0.displayName)”")
        })
        return String(localized: "Its saved targets are removed with it, with their settings and saved CHAP secrets: \(names). Nothing on the storage device changes.")
    }
}
