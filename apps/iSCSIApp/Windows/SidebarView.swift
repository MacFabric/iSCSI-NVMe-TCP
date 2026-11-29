//
//  SidebarView.swift
//  The main window's outline: a heading per protocol, a server per row
//  under it, the server's targets under that, and an attached target's
//  volumes under the target — then any attached disk no target accounts
//  for. Gray is not attached, or not mounted, as in Disk Utility.
//

import AppKit
import InitiatorShared
import iSCSIKit
import SwiftUI

struct SidebarView: View {
    @ObservedObject var model: AppModel
    @Binding var selection: SidebarID?
    @Binding var sheet: MainWindow.Sheet?
    /// The expanded servers' ids, one per line; nil until the first time
    /// one is expanded or collapsed, which shows every server expanded:
    /// after updating, the targets people had are where they can see them.
    @AppStorage(Self.expandedServersKey) private var expandedServerList: String?
    private static let expandedServersKey = "SidebarExpandedServers"

    /// Shows a server's targets, without asking it anything: for a server
    /// just added, which has been asked already. With nothing stored, every
    /// server is expanded, this one included.
    static func expand(serverID: String, in defaults: UserDefaults = .standard) {
        guard let stored = defaults.string(forKey: expandedServersKey) else { return }
        var ids = Set(stored.split(separator: "\n").map(String.init))
        guard ids.insert(serverID).inserted else { return }
        defaults.set(ids.sorted().joined(separator: "\n"), forKey: expandedServersKey)
    }

    /// Attached targets whose volumes are hidden. Open by default, as Disk
    /// Utility shows a disk's volumes; not remembered across launches.
    @State private var collapsedTargets: Set<SidebarID> = []
    @State private var removingTarget: TargetRecord?
    @State private var removingServer: ServerRecord?

    init(model: AppModel, selection: Binding<SidebarID?>, sheet: Binding<MainWindow.Sheet?>) {
        self.model = model
        _selection = selection
        _sheet = sheet
    }

    var body: some View {
        let tree = model.tree
        let commands = SidebarCommands(model: model, tree: tree)
        List(selection: $selection) {
            ForEach(tree.sections, id: \.kind) { section in
                Section {
                    ForEach(section.servers) { server in
                        serverGroup(server, commands: commands)
                    }
                } header: {
                    Text(verbatim: section.kind == .nvme ? "NVMe/TCP" : "iSCSI")
                }
            }
            if !tree.orphans.isEmpty {
                Section(String(localized: "Other Attached Disks")) {
                    ForEach(tree.orphans, id: \.tag) { orphan in
                        let id = SidebarID.orphan(tag: orphan.tag)
                        OrphanRow(model: model, orphan: orphan, commands: commands)
                            .contextMenu {
                                if commands.available(for: id).detach {
                                    Button(String(localized: "Detach")) { commands.detach(id) }
                                }
                            }
                            .tag(id)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) { addBar }
        .confirmingTargetRemoval(of: $removingTarget, model: model)
        .confirmingServerRemoval(of: $removingServer, model: model)
    }

    // MARK: - Servers

    private func serverGroup(_ server: SidebarTree.ServerNode, commands: SidebarCommands) -> some View {
        DisclosureGroup(isExpanded: expansion(of: server.record.id)) {
            ForEach(server.targets) { target in
                targetItem(target, in: server, commands: commands)
            }
        } label: {
            ServerRow(server: server)
                .contextMenu { serverMenu(server) }
        }
        .tag(server.id)
    }

    private var expandedServers: Set<String>? {
        expandedServerList.map { Set($0.split(separator: "\n").map(String.init)) }
    }

    /// Expanding a server nobody has asked yet asks it; collapsing never
    /// cancels an ask.
    private func expansion(of serverID: String) -> Binding<Bool> {
        Binding(
            get: { expandedServers?.contains(serverID) ?? true },
            set: { expand in
                let shown = model.displayedServers.map(\.id)
                var ids = expandedServers ?? Set(shown)
                if expand { ids.insert(serverID) } else { ids.remove(serverID) }
                // A removed server is not worth remembering.
                ids.formIntersection(shown)
                expandedServerList = ids.sorted().joined(separator: "\n")
                if expand, (model.discovery[serverID] ?? .unknown) == .unknown {
                    Task { await model.discover(serverID) }
                }
            })
    }

    @ViewBuilder
    private func serverMenu(_ server: SidebarTree.ServerNode) -> some View {
        // Not on a stand-in for a server the daemon did not list.
        Button(String(localized: "Refresh")) {
            Task { await model.discover(server.record.id) }
        }
        .disabled(!model.isEditable(server.record) || server.state.isAsking)
        Button(String(localized: "Edit Server…")) { sheet = .editServer(server.record) }
            .disabled(!model.isEditable(server.record))
        Button(String(localized: "Remove Server…"), role: .destructive) {
            removingServer = server.record
        }
        .disabled(!ServerRemoval.isAllowed(server.record, model: model))
    }

    // MARK: - Targets and volumes

    @ViewBuilder
    private func targetItem(_ target: SidebarTree.TargetNode, in server: SidebarTree.ServerNode,
                            commands: SidebarCommands) -> some View {
        let row = TargetRow(model: model, node: target, commands: commands)
            .contextMenu { targetMenu(target, in: server, commands: commands) }
        if target.volumes.isEmpty {
            row.tag(target.id)
        } else {
            DisclosureGroup(isExpanded: expansion(ofTarget: target.id)) {
                ForEach(target.volumes) { volume in
                    let id = SidebarID.volume(tag: target.attachment?.tag ?? "", device: volume.device)
                    VolumeRow(volume: volume)
                        .contextMenu { volumeMenu(id, commands: commands) }
                        .tag(id)
                }
            } label: {
                row
            }
            .tag(target.id)
        }
    }

    private func expansion(ofTarget id: SidebarID) -> Binding<Bool> {
        Binding(get: { !collapsedTargets.contains(id) },
                set: { expand in
                    if expand { collapsedTargets.remove(id) } else { collapsedTargets.insert(id) }
                })
    }

    /// The toolbar's actions that apply, then the rest. Items that do not
    /// apply are left out rather than dimmed, as context menus do.
    @ViewBuilder
    private func targetMenu(_ node: SidebarTree.TargetNode, in server: SidebarTree.ServerNode,
                            commands: SidebarCommands) -> some View {
        let actions = commands.available(for: node.id)
        if actions.attach {
            Button(String(localized: "Attach")) { commands.attach(node.id) }
            if node.record == nil {
                Button(String(localized: "Attach as a Raw Device")) {
                    commands.attach(node.id, asRawDevice: true)
                }
            }
        }
        if actions.mount {
            Button(String(localized: "Mount")) { commands.mount(node.id) }
        }
        if actions.unmount {
            Button(String(localized: "Unmount")) { commands.unmount(node.id) }
        }
        if actions.detach {
            Button(String(localized: "Detach")) { commands.detach(node.id) }
        }
        if actions != ToolbarActions() { Divider() }
        if commands.revealablePath(node.id) != nil {
            Button(String(localized: "Reveal in Finder")) { commands.reveal(node.id) }
        }
        if let record = node.record {
            Button(String(localized: "Edit…")) { sheet = .editTarget(record) }
            // Not mid-attach: `AppModel.delete` refuses then, and an item
            // that does nothing when chosen is worse than a disabled one.
            Button(String(localized: "Remove…"), role: .destructive) { removingTarget = record }
                .disabled(model.busy.contains(record.id))
        } else if let offered = node.offered {
            Button(String(localized: "Edit…")) { sheet = .adoptAndEdit(offered, server.record) }
        }
    }

    @ViewBuilder
    private func volumeMenu(_ id: SidebarID, commands: SidebarCommands) -> some View {
        let actions = commands.available(for: id)
        if actions.mount {
            Button(String(localized: "Mount")) { commands.mount(id) }
        }
        if actions.unmount {
            Button(String(localized: "Unmount")) { commands.unmount(id) }
        }
        if commands.revealablePath(id) != nil {
            Button(String(localized: "Reveal in Finder")) { commands.reveal(id) }
        }
    }

    // MARK: - Adding

    /// The + at the foot of the sidebar.
    private var addBar: some View {
        HStack(spacing: 0) {
            Menu {
                AddMenuItems(model: model) { sheet = $0 }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(String(localized: "Add a server or a target"))
            .accessibilityLabel(String(localized: "Add"))
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

/// Add iSCSI Server…, Add NVMe/TCP Server… and Add Target Manually…: the
/// sidebar's + menu, the File menu, and the empty window's Add Server menu.
struct AddMenuItems: View {
    @ObservedObject var model: AppModel
    /// Shows a sheet in the main window; nil when there is none to show it in.
    let present: ((MainWindow.Sheet) -> Void)?
    var withShortcut = false

    var body: some View {
        let refusal = Self.whyServersCannotBeAdded(model)
        Button(String(localized: "Add iSCSI Server…")) { present?(.addServer(nvme: false)) }
            .keyboardShortcut(withShortcut ? KeyboardShortcut("n") : nil)
            .disabled(present == nil || refusal != nil)
            .help(refusal ?? "")
        Button(String(localized: "Add NVMe/TCP Server…")) { present?(.addServer(nvme: true)) }
            .disabled(present == nil || refusal != nil)
            .help(refusal ?? "")
        Divider()
        // Works against any daemon: a target is saved by a call every one
        // of them has.
        Button(String(localized: "Add Target Manually…")) { present?(.addTarget) }
            .disabled(present == nil || !model.isReady)
            .help(model.isReady ? "" : String(localized: "Finish setup before adding targets"))
    }

    /// Why Add Server is disabled, or nil when it is not. Explaining a
    /// disabled control beats leaving the user to guess.
    static func whyServersCannotBeAdded(_ model: AppModel) -> String? {
        if !model.isReady { return String(localized: "Finish setup before adding servers") }
        guard !model.serversAreEditable else { return nil }
        // Until the first read, `serversAreEditable` is false for every
        // daemon; only after it does false mean an old one.
        return model.hasReadTargets
            ? String(localized: "The background service needs updating before servers can be added. Open Setup to reinstall it.")
            : String(localized: "Reading your servers…")
    }
}

// MARK: - Rows

private struct ServerRow: View {
    let server: SidebarTree.ServerNode

    var body: some View {
        HStack(spacing: 6) {
            Label(server.record.title, systemImage: "server.rack")
                .lineLimit(1)
            Spacer(minLength: 4)
            switch server.state {
            case .asking:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(String(localized: "Asking what it offers"))
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(message)
                    .accessibilityLabel(String(localized: "Couldn't ask what it offers: \(message)"))
            case .unknown, .offered:
                EmptyView()
            }
        }
    }
}

private struct TargetRow: View {
    @ObservedObject var model: AppModel
    let node: SidebarTree.TargetNode
    let commands: SidebarCommands

    private var isBusy: Bool { node.record.map { model.busy.contains($0.id) } ?? false }

    /// Only while not attached: a warning about a disk that is plainly
    /// there would be stale.
    private var failure: PresentableError? {
        guard !node.isAttached, let id = node.record?.id else { return nil }
        return model.autoAttachFailures[id]
    }

    var body: some View {
        HStack(spacing: 6) {
            Label(node.title, systemImage: "externaldrive")
                .lineLimit(1)
                .dimmed(!node.isAttached)
                .accessibilityValue(node.isAttached ? String(localized: "attached")
                                                    : String(localized: "not attached"))
            Spacer(minLength: 4)
            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(String(localized: "Working"))
            } else {
                if let failure {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .help([failure.message, failure.suggestion].compactMap { $0 }
                            .joined(separator: "\n\n"))
                        .accessibilityLabel(String(localized: "Could not attach at login — \(failure.message)"))
                }
                // Offered exactly when the toolbar's Detach is: any layer
                // up is something to detach, a half-finished attach as much
                // as a disk with volumes on it, whether setup is ready or not.
                if commands.available(for: node.id).detach {
                    Button {
                        commands.detach(node.id)
                    } label: {
                        Image(systemName: "eject.fill")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Detach “\(node.title)”"))
                    .accessibilityLabel(String(localized: "Detach “\(node.title)”"))
                }
            }
        }
    }
}

private struct VolumeRow: View {
    let volume: VolumeInfo

    var body: some View {
        HStack(spacing: 6) {
            Label(volume.name, systemImage: "internaldrive")
                .lineLimit(1)
                .dimmed(!volume.isMounted)
                .accessibilityValue(volume.isMounted ? String(localized: "mounted")
                                                     : String(localized: "not mounted"))
            Spacer(minLength: 4)
            if volume.isLocked {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.secondary)
                    .help(String(localized: "Encrypted and locked"))
                    .accessibilityLabel(String(localized: "Locked"))
            }
        }
    }
}

/// A disk this app attached that no target accounts for any more: the
/// target was edited while attached, or removed. Shown so it can be
/// detached; its eject button is the consent, and one still in use is
/// asked about on its own.
private struct OrphanRow: View {
    @ObservedObject var model: AppModel
    let orphan: AttachmentSummary
    let commands: SidebarCommands

    var body: some View {
        HStack(spacing: 6) {
            Label(orphan.title, systemImage: "externaldrive.badge.questionmark")
                .lineLimit(1)
                .accessibilityValue(String(localized: "attached"))
            Spacer(minLength: 4)
            if model.busy.contains(orphan.tag) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(String(localized: "Working"))
            } else if commands.available(for: .orphan(tag: orphan.tag)).detach {
                Button {
                    commands.detach(.orphan(tag: orphan.tag))
                } label: {
                    Image(systemName: "eject.fill")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Detach “\(orphan.title)”"))
                .accessibilityLabel(String(localized: "Detach “\(orphan.title)”"))
            }
        }
    }
}

private extension View {
    /// Gray, as Disk Utility shows a disk that is not attached or a volume
    /// that is not mounted.
    @ViewBuilder
    func dimmed(_ isDimmed: Bool) -> some View {
        if isDimmed {
            foregroundStyle(.secondary)
        } else {
            self
        }
    }
}
