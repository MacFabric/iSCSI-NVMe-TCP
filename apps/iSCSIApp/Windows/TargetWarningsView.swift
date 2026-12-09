//
//  TargetWarningsView.swift
//  What a target's detail pane says needs attention: why it did not attach
//  at login, a blank or unreadable disk, locked volumes, an "Attach at
//  login" that will not happen, a target its server no longer lists, a CHAP
//  user with no secret saved, and credentials other than the server's.
//

import AppKit
import ServiceManagement
import SwiftUI
import InitiatorShared
import iSCSIKit

struct TargetWarningsView: View {
    @ObservedObject var model: AppModel
    let node: SidebarTree.TargetNode
    let server: SidebarTree.ServerNode
    /// For the missing secret's Edit…, the same sheet the pane's own opens.
    @Binding var sheet: MainWindow.Sheet?
    /// Use These Credentials asks before it replaces a saved secret.
    @State private var confirmingCredentials = false
    /// Whether the daemon holds a CHAP secret, and for which target: an
    /// answer about the target selected before is no answer. nil while not
    /// asked, without a user, or when the daemon did not answer, none of
    /// which is reason to warn.
    @State private var secretAnswer: (targetID: String, hasSecret: Bool)?
    private var secretIsMissing: Bool {
        guard let record, let secretAnswer else { return false }
        return secretAnswer.targetID == record.id && !secretAnswer.hasSecret
    }

    private var record: TargetRecord? { node.record }
    private var row: AppModel.Row? {
        guard let record else { return nil }
        return model.rows.first { $0.id == record.id }
    }
    /// The word the after-attach explanations use.
    private var unit: String { server.record.isNVMe ? String(localized: "namespace") : "LUN" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Only while not attached: a warning about a disk that is plainly
            // there would be stale.
            if let row, !row.isAttached, let failure = row.autoAttachFailure {
                DetailWarning(title: String(localized: "Could not attach at login"),
                              message: failure.message, suggestion: failure.suggestion)
            }
            if let attachment = row?.attachment, let record {
                diskWarnings(attachment, record: record)
            }
            if let record, record.autoAttach, model.loginItemStatus != .enabled {
                LoginItemBanner(model: model)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            if node.isNoLongerOffered {
                DetailWarning(
                    title: server.record.isNVMe
                        ? String(localized: "“\(server.record.title)” no longer lists this subsystem")
                        : String(localized: "“\(server.record.title)” no longer lists this target"),
                    message: String(localized: "It may have been removed or renamed on the storage device, or this Mac may no longer be allowed to see it."),
                    suggestion: String(localized: "Its settings stay here until you remove it."))
            }
            if let record, secretIsMissing, Self.signsInWithCHAP(record) {
                DetailWarning(
                    title: String(localized: "No CHAP secret is saved"),
                    message: String(localized: "“\(record.displayName)” signs in as “\(record.chapUser ?? "")”, but no secret is saved for it on this Mac, so attaching it will fail. Changing a target's address, port or name deletes its secret."),
                    suggestion: String(localized: "Edit it and type the secret.")
                ) {
                    Button(String(localized: "Edit…")) { sheet = .editTarget(record) }
                        .disabled(row?.isBusy == true)
                }
            }
            if let record { credentialsOffer(record) }
        }
        .task(id: SecretCheck(record: record, reads: model.targetListReads)) {
            await checkSecret()
        }
    }

    /// What the secret check reruns on: another record, an edit to this one,
    /// or any read of the target list, which every save ends with.
    private struct SecretCheck: Equatable {
        let record: TargetRecord?
        let reads: Int
    }

    private static func signsInWithCHAP(_ record: TargetRecord) -> Bool {
        !record.isNVMe && !(record.chapUser ?? "").isEmpty
    }

    private func checkSecret() async {
        guard let record, Self.signsInWithCHAP(record) else {
            secretAnswer = nil
            return
        }
        let id = record.id
        guard let has = try? await DaemonConnection.hasCHAPSecret(targetID: id),
              !Task.isCancelled else { return }
        secretAnswer = (id, has)
    }

    /// Attached with nothing mounted. Blank — how every brand-new LUN looks
    /// — is a normal outcome, not a failure. Anything else may be data
    /// macOS cannot mount (ext4, ZFS, a still-checking volume), so it is
    /// never met with advice to erase. Volumes that are listed but not
    /// mounted are neither: someone unmounted them, and their rows say so.
    @ViewBuilder
    private func diskWarnings(_ attachment: Attachment, record: TargetRecord) -> some View {
        let locked = lockedNames(attachment)
        if attachment.mountedNothing, locked.isEmpty, let device = attachment.device {
            if attachment.isBlank == true {
                DetailWarning(
                    .note,
                    title: String(localized: "“\(record.displayName)” is connected but not formatted"),
                    message: String(localized: "The \(unit) is attached as \(device) and has no filesystem on it yet, which is normal for a new \(unit)."),
                    suggestion: String(localized: "Open Disk Utility, select it, and erase it as APFS or ExFAT. It will mount by itself afterwards."))
            } else if attachment.volumes.isEmpty {
                DetailWarning(
                    title: String(localized: "“\(record.displayName)” is connected, but nothing mounted"),
                    message: String(localized: "The \(unit) is attached as \(device), and it is not empty, but macOS did not mount a volume from it. It may use a filesystem macOS cannot read, be encrypted and locked, or still be checking."),
                    suggestion: String(localized: "Disk Utility shows what is on it. Do not erase it unless you mean to delete what it holds."))
            }
        }
        // Worded as Mount words a locked volume it could not unlock.
        ForEach(locked, id: \.self) { name in
            let error = VolumeError.locked(name)
            DetailWarning(.todo, title: error.errorDescription ?? name,
                          suggestion: error.recoverySuggestion)
        }
    }

    /// Locked volumes by name, once each: the ones the attach found when
    /// nothing mounted, and the ones the volume list marks. None for a raw
    /// device, which mounts nothing on purpose and unlocks nothing either.
    private func lockedNames(_ attachment: Attachment) -> [String] {
        guard !attachment.isRawDevice else { return [] }
        var seen = Set<String>()
        return (attachment.lockedVolumes + attachment.volumes.filter(\.isLocked).map(\.name))
            .filter { seen.insert($0).inserted }
    }

    /// Saved with other credentials than the ones its server lists targets
    /// with: without this, the credentials that list the target go nowhere,
    /// and the next attach goes out with no CHAP, or the wrong user, and is
    /// refused. Saving it from the server again gives it the server's user
    /// and secret; the secret goes from the daemon to the daemon and never
    /// reaches this app.
    @ViewBuilder
    private func credentialsOffer(_ record: TargetRecord) -> some View {
        if model.isEditable(server.record), !record.isNVMe,
           let user = server.record.chapUser, !user.isEmpty, record.chapUser != user {
            DetailWarning(
                .todo,
                title: record.chapUser == nil
                    ? String(localized: "Saved without CHAP")
                    : String(localized: "Saved with another CHAP user"),
                message: record.chapUser.map {
                    String(localized: "“\(server.record.title)” lists its targets as “\(user)”, and this target signs in as “\($0)”.")
                } ?? String(localized: "“\(server.record.title)” lists its targets as “\(user)”, and this target signs in without CHAP.")
            ) {
                // Asked first: the daemon copies the server's secret over
                // the target's own and the old one is not kept, and the two
                // pairs differ on purpose on many targets.
                Button(String(localized: "Use These Credentials…")) {
                    confirmingCredentials = true
                }
                .disabled(row?.isBusy == true)
                .alert(String(localized: "Replace the credentials saved for “\(record.displayName)”?"),
                       isPresented: $confirmingCredentials) {
                    Button(String(localized: "Replace"), role: .destructive) {
                        var cleared = record
                        cleared.chapUser = nil
                        Task { await model.save(cleared, secret: nil, fromServer: server.record) }
                    }
                    Button(String(localized: "Cancel"), role: .cancel) {}
                } message: {
                    Text(String(localized: "The target will sign in as “\(user)”, with the secret “\(server.record.title)” lists its targets with. The secret saved for it now is not kept, and getting it back means typing it again. Targets often use other credentials than discovery on purpose: if this one attaches as it is, leave it."))
                }
            }
        }
    }
}

/// A target is marked "Attach at login" but the app will not be launched at
/// login. A checked box that silently does nothing is the failure this exists
/// to prevent. Styled like the menu's setup banner: something to do, not an
/// error.
private struct LoginItemBanner: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
            Text(text).font(.callout)
            Spacer()
            Button(buttonTitle, action: act)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }

    private var text: String {
        if !LoginItem.canRegisterFromHere {
            return String(localized: "Attach at login needs the app in /Applications.")
        }
        if model.loginItemStatus == .requiresApproval {
            return String(localized: "Attach at login is turned off in System Settings.")
        }
        return String(localized: "iSCSI/NVMe/TCP Initiator is not set to open at login, so nothing will attach.")
    }

    private var buttonTitle: String {
        if !LoginItem.canRegisterFromHere { return String(localized: "Show in Finder") }
        if model.loginItemStatus == .requiresApproval { return String(localized: "Open Login Items…") }
        return String(localized: "Turn On")
    }

    private func act() {
        if !LoginItem.canRegisterFromHere {
            Task { await InstallLocation().perform() }
        } else if model.loginItemStatus == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            model.turnOnLoginItem()
        }
    }
}
