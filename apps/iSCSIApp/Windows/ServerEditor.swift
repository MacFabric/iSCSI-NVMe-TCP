//
//  ServerEditor.swift
//  The sheet that adds or edits a saved server: its name, address, port,
//  network interface and, for iSCSI, the CHAP credentials it is asked for
//  its list with — the fields of the old Discover screen, with its
//  remembered last portal.
//
//  Add saves the server and asks it what it offers before closing. When the
//  ask fails the sheet stays, with the reason inline and the fields to fix
//  in front of the user, as Discover showed a failed search; Add Anyway then
//  keeps the server as saved, and Cancel takes it away again — unless a
//  target has been saved at its address meanwhile, which would go with it.
//  Edit saves, closes, and asks with the sidebar showing it.
//

import SwiftUI
import InitiatorShared
import iSCSIKit

struct ServerEditor: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    /// nil: adding one.
    private let existing: ServerRecord?
    /// Called with the server as stored when Add closes the sheet, so the
    /// window can expand and select it.
    private let onAdded: (ServerRecord) -> Void

    /// The id a new server is sent under, made for this sheet. The daemon
    /// stores a new record under the id it was sent, or — at the address of
    /// a server already saved — under that server's id, keeping nothing
    /// under this one. So a server listed under it is one this sheet
    /// created, and only such a server is removed by Cancel.
    @State private var newID = UUID().uuidString
    @State private var form: ServerForm
    /// Typed, handed to the save and nothing else, and gone with the sheet.
    /// A stored secret is never read back: the daemon says only whether
    /// there is one.
    @State private var chapSecret = ""
    @State private var hasStoredSecret = false

    @State private var phase = Phase.editing
    /// Why the last save or ask failed, in the Discover screen's words.
    @State private var failure: String?
    /// The server as this sheet last stored it.
    @State private var saved: ServerRecord?
    /// The fields as they were saved when the ask that followed failed.
    /// While they still say that, the button is Add Anyway.
    @State private var unansweredForm: ServerForm?
    /// The save and ask under way, for Cancel to stop while it asks.
    @State private var work: Task<Void, Never>?

    private enum Phase { case editing, saving, asking }

    /// `nvme` is the protocol a new server is added under; an existing
    /// server's is its own.
    init(model: AppModel, server: ServerRecord?, nvme: Bool,
         onAdded: @escaping (ServerRecord) -> Void = { _ in }) {
        self.model = model
        existing = server
        self.onAdded = onAdded
        // A new server starts at the last address that answered for its
        // protocol; an existing one always shows its own.
        _form = State(initialValue: server.map(ServerForm.init(editing:))
            ?? ServerForm(host: LastPortal.suggestedHost(nvme: nvme),
                          port: String(LastPortal.port(nvme: nvme)), isNVMe: nvme))
    }

    private var defaultPort: UInt16 { LastPortal.defaultPort(nvme: form.isNVMe) }

    /// The record the fields save as. A new server goes under the id this
    /// sheet stored it under, once it has: the daemon's, when it answered
    /// with a saved server's.
    private var draft: ServerRecord {
        form.record(id: existing?.id ?? saved?.id ?? newID, defaultPort: defaultPort)
    }

    private var isWorking: Bool { phase != .editing }

    /// Moving a server moves its saved targets, which changes the mount
    /// points their volumes are found by (`MountpointTag`). So its address
    /// and port are fixed while any of them is attached, or has an attach
    /// or detach under way. `AppModel.saveServer` holds the same rule, and
    /// against another account's sessions too.
    private var addressLocked: Bool {
        guard let existing else { return false }
        return model.targets.contains { target in
            ServerMembership.owns(existing, target)
                && (model.busy.contains(target.id)
                    || model.attachments.attachments.contains { $0.targetID == target.id })
        }
    }

    /// Another saved server at the address typed. Adding it again would
    /// overwrite that one's settings — the daemon stores a new record at a
    /// saved server's address as that server — and moving a server onto
    /// another's is refused, so neither is offered.
    private var sameAsAnother: ServerRecord? {
        let draft = draft
        return model.servers.first { $0.id != draft.id && ServerMembership.isSameServer($0, draft) }
    }

    private var offersAddAnyway: Bool {
        existing == nil && saved != nil && unansweredForm == form && chapSecret.isEmpty
    }

    /// The server stored is a new one, not a saved server the daemon
    /// matched by its address: what Cancel takes away.
    private var createdHere: Bool { existing == nil && saved?.id == newID }

    private var canSubmit: Bool {
        // An existing server only as the daemon listed it, never a stand-in.
        model.serversAreEditable && (existing.map(model.isEditable) ?? true)
            && !isWorking && form.hasAddress && sameAsAnother == nil
            && !form.secretTooShort(typed: chapSecret)
            && !form.credentialIncomplete(typedSecret: chapSecret, hasStoredSecret: hasStoredSecret)
    }

    private var primaryTitle: String {
        if existing != nil { return String(localized: "Save") }
        return offersAddAnyway ? String(localized: "Add Anyway") : String(localized: "Add")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            fields
            Divider()
            footer
        }
        .frame(width: 460)
        .task {
            guard let existing, !existing.isNVMe else { return }
            hasStoredSecret = (try? await DaemonConnection.hasServerCHAPSecret(serverID: existing.id))
                ?? false
        }
    }

    private var fields: some View {
        Form {
            Section {
                // Shown, not offered: the other protocol is another server,
                // added from its own menu item.
                LabeledContent(String(localized: "Protocol")) {
                    Text(verbatim: form.isNVMe ? "NVMe/TCP" : "iSCSI").bold()
                }
                TextField(String(localized: "Name"), text: $form.name,
                          prompt: Text(String(localized: "Optional")))
                Group {
                    TextField(String(localized: "Address"), text: $form.host,
                              prompt: Text(verbatim: "nas.local"))
                    TextField(String(localized: "Port"), text: $form.port,
                              prompt: Text(verbatim: String(defaultPort)))
                }
                .disabled(addressLocked)
                if addressLocked {
                    Text(String(localized: "Detach its targets to change the address or port."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let other = sameAsAnother {
                    Text(String(localized: "“\(other.title)” is already saved at this address."))
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } footer: {
                if form.isNVMe {
                    Text(String(localized: "NVMe/TCP subsystems list themselves to any host that can reach the port. Whether this Mac may attach is decided per subsystem by its host NQN, shown when you edit the target."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Section {
                InterfacePicker(name: $form.networkInterface, fallback: $form.interfaceFallback)
            } header: {
                Text(String(localized: "Network"))
            } footer: {
                Text(String(localized: "Used to ask the server what it offers, and given to each target added from it."))
                    .font(.caption).foregroundStyle(.secondary)
            }

            if !form.isNVMe {
                Section {
                    TextField(String(localized: "CHAP user"), text: $form.chapUser)
                    SecureField(String(localized: "CHAP secret"), text: $chapSecret,
                                prompt: hasStoredSecret
                                    ? Text(String(localized: "Saved — type to replace")) : nil)
                    // The floor RFC 7143 §12.1.1 sets, enforced as the target
                    // editor enforces it: a target saved from this server is
                    // given this secret.
                    Text(String(localized: "Secrets must be at least 12 characters."))
                        .font(.caption)
                        .foregroundStyle(form.secretTooShort(typed: chapSecret)
                                         ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                } header: {
                    Text(String(localized: "Authentication (optional)"))
                } footer: {
                    Text(String(localized: "Some devices require credentials before they will list their targets. Leave these empty if yours does not."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(isWorking)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure {
                // Inline rather than in an alert: the fix is usually one of
                // the fields above.
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if offersAddAnyway {
                    Text(createdHere
                         ? String(localized: "It is saved. Add Anyway keeps it, to be asked again later; Cancel removes it.")
                         : String(localized: "It was saved already, and stays saved either way."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                switch phase {
                case .editing:
                    EmptyView()
                case .saving:
                    progress(String(localized: "Saving…"))
                case .asking:
                    progress(String(localized: "Asking what it offers…"))
                }
                Spacer()
                // Not while saving: what Cancel removes is not known until
                // the save has answered. While asking it is, and an ask of
                // an address that does not answer can take a while.
                Button(String(localized: "Cancel"), action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(phase == .saving)
                Button(primaryTitle, action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(12)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    // MARK: - Actions

    private func submit() {
        if offersAddAnyway, let saved {
            close(showing: saved)
        } else if existing == nil {
            add()
        } else {
            save()
        }
    }

    /// Saves, then asks; closes only once the server has answered.
    private func add() {
        let sent = draft
        let asked = form
        let secret = form.secretToSave(typed: chapSecret)
        failure = nil
        unansweredForm = nil
        phase = .saving
        work = Task {
            switch await model.saveServer(sent, secret: secret) {
            case .failure(let error):
                phase = .editing
                failure = Self.inline(error)
            case .success(let stored):
                saved = stored
                keepTrackOfSecret(sent: secret, user: stored.chapUser)
                phase = .asking
                await model.discover(stored.id)
                // Cancelled: the user took it away while it was asked.
                guard !Task.isCancelled else { return }
                if case .failed(let message)? = model.discovery[stored.id] {
                    phase = .editing
                    failure = message
                    unansweredForm = asked
                } else {
                    close(showing: stored)
                }
            }
        }
    }

    /// Saves and closes; the ask that follows shows in the sidebar.
    private func save() {
        let sent = draft
        let secret = form.secretToSave(typed: chapSecret)
        failure = nil
        phase = .saving
        work = Task {
            switch await model.saveServer(sent, secret: secret) {
            case .failure(let error):
                phase = .editing
                failure = Self.inline(error)
            case .success(let stored):
                dismiss()
                // After the sheet has gone: nothing cancels this task.
                await model.discover(stored.id)
            }
        }
    }

    /// After a save that stayed open: what is now stored, so the field
    /// empties and the next save sends no secret unless one is typed again.
    private func keepTrackOfSecret(sent secret: String?, user: String?) {
        if secret != nil {
            hasStoredSecret = true
        } else if user == nil {
            // No user keeps no secret: the save deleted any there was.
            hasStoredSecret = false
        }
        chapSecret = ""
    }

    /// Takes away the server this sheet created, if any — never one that
    /// was there before, which a save at its address updates rather than
    /// adds — and only while it owns no saved target (`ServerForm
    /// .serverCancelRemoves`). Removing a server removes its targets and
    /// their secrets, so the lists are read again first: a target saved at
    /// its address while the sheet was open stays, and so does the server.
    private func cancel() {
        work?.cancel()
        if createdHere {
            let id = newID
            Task {
                // Unread is unknown: the server stays.
                guard await model.rereadTargetList(),
                      let created = ServerForm.serverCancelRemoves(
                        createdUnder: id, servers: model.servers, targets: model.targets)
                else { return }
                await model.removeServer(created)
            }
        }
        dismiss()
    }

    private func close(showing server: ServerRecord) {
        onAdded(server)
        dismiss()
    }

    /// As Discover worded a failure inline: what happened, then what to do.
    private static func inline(_ error: PresentableError) -> String {
        [error.message, error.suggestion].compactMap { $0 }.joined(separator: " ")
    }
}
