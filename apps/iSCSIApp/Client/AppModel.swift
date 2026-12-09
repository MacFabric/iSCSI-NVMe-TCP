//
//  AppModel.swift
//  The state the whole app renders, and the only place that mutates it.
//
//  Nothing here polls. Every refresh is triggered by something that actually
//  happened — a user action, returning to the foreground, or an operation
//  completing. A 2-second timer would be wrong nearly every time it fired and
//  would keep a root daemon's XPC service busy for a machine sitting idle.
//

import Combine
import Foundation
import ServiceManagement
import SwiftUI
import InitiatorShared
import iSCSIKit

@MainActor
final class AppModel: ObservableObject {
    let setup = SetupCoordinator()
    let attachments = AttachmentManager()
    let updates = UpdateController()
    /// The Traffic window's chart, sampling while Settings has it on.
    let traffic = TrafficMonitor()

    private var cancellables: Set<AnyCancellable> = []

    init() {
        // Answered from live state: the window between "downloaded" and
        // "installing" is exactly when someone attaches. *Anything* counts —
        // a blank LUN attached as a raw device that Disk Utility is erasing,
        // the FSKit volume alone, an attach or detach still in flight — not
        // only a mounted filesystem: an update replaces the extension serving
        // every one of them.
        //
        // The mount table decides, not only the attachment list: that list
        // is this account's alone, empty until the first reconcile, and was
        // never filled while setup reported anything unsatisfied — which is
        // what a relaunch after an update often reports. Another account's
        // volume is served by the same extension.
        updates.isAnythingAttached = { [weak self] in
            guard let self else { return false }
            return !attachments.attachments.isEmpty || !busy.isEmpty
                || !AppReplacement.mountsItWouldDisconnect(AttachmentManager.mountTable()).isEmpty
        }
        updates.attachedVolumeNames = { [weak self] in
            guard let self else { return [] }
            let listed = rows.filter { $0.attachment != nil }.map { row in
                row.volumePath.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? row.target.displayName
            } + orphans.map(Self.orphanTitle)
            let ownRoot = AttachmentManager.cacheRoot.path + "/"
            let mounted = AppReplacement.mountsItWouldDisconnect(AttachmentManager.mountTable())
            // Another account's by whose they are; this account's own only
            // when the list has not caught up with them.
            let unlisted = mounted.filter { !$0.on.hasPrefix(ownRoot) || listed.isEmpty }
            return listed + unlisted.map(FSKitRestart.describe)
        }
        updates.detachEverything = { [weak self] in
            // "Detach and Install" was the consent to eject; a volume
            // something is still using is asked about on its own.
            await self?.detachAll()
        }

        // Watching the attachment list covers every way a volume goes away,
        // Finder ejects included. Deferred a runloop turn on purpose:
        // @Published fires on willSet, so a synchronous sink would see the old
        // list and leave the update stuck.
        attachments.$attachments.map { _ in () }
            .merge(with: $busy.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.updates.installPendingUpdateIfReady() }
            }
            .store(in: &cancellables)

        // Read the targets the moment setup turns ready, whoever ran the
        // check. `refresh` reads them only when its own pass ends ready, and
        // Settings' Setup tab checks on its own — when it appears, on Re-check,
        // after each step's button — so a launch that started not ready used
        // to finish green with an empty Targets pane, until the next return
        // to the foreground or a save. On a launch that is ready at once,
        // this and `refresh` both read; the reads are idempotent.
        setup.$reports
            .map(SetupCoordinator.isReady)
            .removeDuplicates()
            .filter { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Unreported: a failure here is reported by the next
                    // refresh, which every return to the foreground runs.
                    Task { await self.readTargets(reportingErrors: false) }
                }
            }
            .store(in: &cancellables)

        // Views read setup through this model (`isReady`, the window's Setup
        // banner, Setup opening by itself), and observe only this model.
        // Without passing its changes on, they redrew when something here
        // happened to change too.
        setup.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // The same for the attachment list, which `tree` and `rows` read: a
        // Finder eject changes it and nothing here.
        attachments.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    @Published private(set) var targets: [TargetRecord] = []
    /// Counts reads of the target list. A secret can change with the record
    /// left as it was (a new secret typed and nothing else), so what shows
    /// whether a target's secret is saved (`TargetWarningsView`) asks again
    /// on this and not on the record alone. Every save reads the list after
    /// its secret calls.
    @Published private(set) var targetListReads = 0
    /// The saved servers as the daemon last listed them, read in the same
    /// pass as `targets`: the only servers ever sent back to it. Empty
    /// against a daemon too old to keep any, and until a list succeeds. The
    /// window draws `displayedServers`.
    @Published private(set) var servers: [ServerRecord] = []
    /// Each server's last answer to "what do you offer", by server id. In
    /// memory only, and asked only on request (`discover`, `discoverAll`):
    /// never on a timer, never on coming to the front.
    @Published private(set) var discovery: [String: DiscoveryState] = [:]
    /// The ask whose answer `discovery` is waiting for, per server: of two
    /// asks of one server in flight, only the later one's answer is kept.
    private var discoveryAsks: [String: UUID] = [:]
    /// Whether the daemon is known to answer the server calls
    /// (`DaemonCapabilities.answersServers` of the `DaemonInfo` it last gave).
    /// False against a daemon older than build 60, where servers are grouped
    /// here, read-only, and nothing is asked of them; false too until the
    /// daemon has said what it is. Not whether the last list succeeded: a
    /// failed list is reported as itself.
    @Published private(set) var serversAreEditable = false

    /// The servers the window draws: `servers`, then a stand-in for each
    /// saved target none of them owns (`ServerMembership.standIns`), so that
    /// no saved target is hidden — an attached one with its Detach least of
    /// all. Against a daemon too old to keep servers the stand-ins are all
    /// there is; with a current one they cover a server list that failed, or
    /// was read before the targets, until the next list succeeds. Display
    /// only (`isEditable`).
    var displayedServers: [ServerRecord] {
        servers + ServerMembership.standIns(for: targets, missingFrom: servers)
    }

    /// Whether `server` can be asked what it offers, edited or removed: the
    /// daemon answers the server calls and listed it. A stand-in cannot. The
    /// daemon knows none of their ids, and it would store a server sent
    /// under one as a new server.
    func isEditable(_ server: ServerRecord) -> Bool {
        serversAreEditable && servers.contains { $0.id == server.id }
    }

    /// What the window's sidebar draws.
    var tree: SidebarTree {
        SidebarTree.build(servers: displayedServers, targets: targets, discovery: discovery,
                          attachments: attachments.attachments.map(\.summary))
    }
    /// Target reads under way: a whole `refresh`, its setup pass included —
    /// at launch that pass is most of the wait — or a read after setup
    /// turned ready. Counted, because they overlap.
    @Published private var targetReadsInFlight = 0
    var isLoadingTargets: Bool { targetReadsInFlight > 0 }
    /// The list has been read at least once since launch. Until then an
    /// empty `targets` means "not read yet", not "no targets".
    @Published private(set) var hasReadTargets = false

    /// Nothing to show in the window *yet*: the list has not been read, and a
    /// read — or the setup check before it — is under way or has not started.
    /// The empty window shows progress for this rather than "Finish setup
    /// first", which would be a claim nobody has checked.
    var isAwaitingFirstRead: Bool {
        !hasReadTargets && (isLoadingTargets || setup.isWorking || setup.reports.isEmpty)
    }
    @Published private(set) var sessions: [SessionInfo] = []
    /// Target ids with an operation in flight, so rows can show progress and
    /// refuse a second click without a modal.
    @Published private(set) var busy: Set<String> = []
    @Published var lastError: PresentableError?
    /// Set when Detach was pressed while the volume is still mounted: the UI
    /// asks first, because a mounted volume can have live writers.
    /// Explicitly-labelled eject paths skip the question — their click is the
    /// consent to eject. Neither is consent to *force*: a volume still in use
    /// is asked about separately (`ForceEjectPrompt`).
    @Published var pendingDetach: TargetRecord?
    /// A request to show the main window. Set by the app delegate and the
    /// auto-attach run; `MenuBarLabel` opens the window and clears it.
    @Published var wantsMainWindow = false
    /// Whether that request is someone's launch or reopen, which takes the
    /// focus the way any app's does. The auto-attach run's does not: it ends
    /// at a moment nobody chose, perhaps mid-sentence in another app.
    var mainWindowTakesFocus = false
    /// A request to show Setup: Settings, on its Setup tab. Set by
    /// `showSetup`; `MenuBarLabel` opens Settings and clears it, because
    /// `openSettings` exists only inside a view, and the label is the one
    /// view that is there with no window open.
    @Published var wantsSetup = false
    /// Marked targets the login-time run could not attach, by target id. Set
    /// when the run ends; cleared for a target once it attaches by any path, or
    /// when the user removes it or unchecks it.
    @Published private(set) var autoAttachFailures: [String: PresentableError] = [:]
    /// Whether the app will be launched at login, which is what makes the
    /// "Attach at login" boxes do anything. Re-read on every refresh, so
    /// turning it off in System Settings shows up on returning to the app.
    @Published private(set) var loginItemStatus: SMAppService.Status = .notRegistered

    lazy var autoAttacher = AutoAttacher(model: self)

    var isReady: Bool { setup.isReady }

    /// Shows Setup, for the menu bar's "Finish setting up", which may be
    /// clicked with no window open. Always a click, so it takes the focus.
    /// The main window opens Setup itself (`SettingsTab.openSetup`), by
    /// hand and by itself, with an `openSettings` of its own.
    func showSetup() {
        wantsSetup = true
    }

    /// The app was launched as a login item: attach what is marked, with
    /// nothing on screen. Sparkle waits for the run — an update alert is a
    /// window.
    func beginLoginLaunch() {
        autoAttacher.start { [weak self] in self?.updates.start() }
    }

    func recordAutoAttachFailures(_ failures: [String: PresentableError]) {
        autoAttachFailures.merge(failures) { _, new in new }
    }

    func clearAutoAttachFailure(for id: String) {
        autoAttachFailures[id] = nil
    }

    /// Marks a target busy for the duration of `work`, so its row shows
    /// progress and refuses a second click.
    func withBusy<T>(_ id: String, _ work: () async throws -> T) async rethrows -> T {
        busy.insert(id)
        defer { busy.remove(id) }
        return try await work()
    }

    /// Every configured target with whatever is currently true about it.
    struct Row: Identifiable {
        let target: TargetRecord
        let attachment: Attachment?
        let session: SessionInfo?
        let isBusy: Bool
        /// Why this marked target is not attached after the login-time run.
        let autoAttachFailure: PresentableError?
        var id: String { target.id }

        /// The disk exists, whether or not anything of it is mounted.
        var isAttached: Bool { attachment?.isAttached ?? false }
        var volumePath: String? { attachment?.volumePaths.first }
    }

    var rows: [Row] {
        targets.map { target in
            Row(target: target,
                attachment: attachments.attachments.first { $0.targetID == target.id },
                session: sessions.first { $0.targetIQN == target.targetIQN
                                          && $0.lun == target.lun },
                isBusy: busy.contains(target.id),
                autoAttachFailure: autoAttachFailures[target.id])
        }
    }

    /// The one entry point. Called at launch and on every return to the
    /// foreground, because all of this can change without the app being told:
    /// the user can eject in Finder, the daemon can be denied in System
    /// Settings, a session can drop.
    ///
    /// Returns whether the target list was read. The login-time run passes
    /// `reportingErrors: false`: a daemon that is not answering yet a few
    /// seconds after login is expected there, not something to alert about.
    @discardableResult
    func refresh(reportingErrors: Bool = true) async -> Bool {
        targetReadsInFlight += 1
        defer { targetReadsInFlight -= 1 }
        loginItemStatus = LoginItem.status
        await setup.checkAll()
        guard setup.isReady else {
            sessions = []
            // What is mounted is still worth knowing: Detach All, the update
            // gate and Uninstall all read this list, and a relaunch after an
            // update often finds setup unsatisfied with volumes still up.
            // Without targets they show as orphans, which can be detached.
            await attachments.reconcile(targets: targets, operationsInFlight: busy)
            return false
        }
        return await readTargets(reportingErrors: reportingErrors)
    }

    /// The daemon's half of `refresh`, for when setup is already known to be
    /// ready: the targets and their servers, the sessions, and what is mounted.
    @discardableResult
    private func readTargets(reportingErrors: Bool) async -> Bool {
        targetReadsInFlight += 1
        defer { targetReadsInFlight -= 1 }
        do {
            // Servers before `hasReadTargets`: until they are read too, a
            // window drawing the tree would show the targets under no server
            // and say the daemon keeps none.
            try await readTargetList(reportingErrors: reportingErrors)
            hasReadTargets = true
            sessions = try await DaemonConnection.sessions()
            await attachments.reconcile(targets: targets, operationsInFlight: busy)
            for attachment in attachments.attachments where attachment.device != nil {
                autoAttachFailures[attachment.targetID] = nil
            }
            return true
        } catch {
            if reportingErrors { present(error, doing: String(localized: "Reading your targets")) }
            return false
        }
    }

    /// The saved targets, then the servers they sit under. Always the two
    /// together: the tree draws a target under its server, and saving a
    /// target at a new address is what makes the daemon add one.
    private func readTargetList(reportingErrors: Bool = true) async throws {
        targets = try await DaemonConnection.listTargets()
        targetListReads += 1
        await readServers(reportingErrors: reportingErrors)
    }

    /// The saved targets and servers read again now, for a question that
    /// names them or a decision that rests on them: Remove Server…'s
    /// confirmation, Add Server's Cancel. false, with why presented, when
    /// the targets could not be read; a failed server list is presented on
    /// its own and leaves the servers last read.
    @discardableResult
    func rereadTargetList() async -> Bool {
        do {
            try await readTargetList()
            return true
        } catch {
            present(error, doing: String(localized: "Reading your targets"))
            return false
        }
    }

    /// The servers: the daemon's when it keeps them, otherwise none, and
    /// the window groups the targets itself, read-only (`displayedServers`).
    /// A failure is reported on its own and fails nothing else: the targets
    /// attach without their servers, and the login-time run waits on the
    /// target read. A failed list leaves the servers last read, and the
    /// window draws any target they miss under a stand-in.
    private func readServers(reportingErrors: Bool) async {
        do {
            // Fetched when Setup has not asked yet: the gate on the server
            // calls reads what this leaves behind.
            let answersServers = DaemonCapabilities.answersServers(
                try await DaemonConnection.currentInfo())
            serversAreEditable = answersServers
            if answersServers {
                let listed = try await DaemonConnection.listServers()
                servers = listed
                // An answer is kept only for a server still saved.
                let saved = Set(listed.map(\.id))
                discovery = discovery.filter { saved.contains($0.key) }
                discoveryAsks = discoveryAsks.filter { saved.contains($0.key) }
            } else {
                // None of the daemon's: the stand-ins `displayedServers`
                // adds are the whole grouping. Kept out of `servers`, so a
                // daemon updated while the app runs, whose first list then
                // fails, is never sent one of them.
                servers = []
                discovery = [:]
                discoveryAsks = [:]
            }
        } catch {
            // Whatever the daemon last said of itself: unknown, when it has
            // said nothing, is not known to answer.
            serversAreEditable = DaemonCapabilities.answersServers(DaemonConnection.knownInfo)
            if reportingErrors { present(error, doing: String(localized: "Reading your servers")) }
        }
    }

    // MARK: - Servers

    /// Asks a saved server what it offers. Saved targets show regardless;
    /// this adds the ones not saved, and marks the saved ones it no longer
    /// lists. Nothing is asked of a daemon too old to keep servers.
    func discover(_ serverID: String) async {
        guard serversAreEditable, let server = servers.first(where: { $0.id == serverID })
        else { return }
        let ask = UUID()
        discoveryAsks[serverID] = ask
        // The last answer's rows stay while this one is out, so that asking
        // again takes away no offered row, or a selection of one.
        discovery[serverID] = .asking(previous: discovery[serverID]?.offeredList)
        let answer: DiscoveryState
        do {
            answer = .offered(try await DaemonConnection.discoverServer(id: serverID))
        } catch {
            // Worded as the Discover screen worded a failed search.
            let details = LocalizedStorageError.details(error as NSError)
            answer = .failed(message: [details.message, details.suggestion]
                .compactMap { $0 }.joined(separator: " "))
        }
        // A later ask of this server, or its removal, has made this answer
        // stale: drop it.
        guard discoveryAsks[serverID] == ask else { return }
        discoveryAsks[serverID] = nil
        guard servers.contains(where: { $0.id == serverID }) else {
            discovery[serverID] = nil
            return
        }
        discovery[serverID] = answer
        if case .offered = answer {
            // An address that answered is worth suggesting for the next one.
            LastPortal.remember(host: server.host, port: server.port, nvme: server.isNVMe)
        }
    }

    /// Asks every saved server at once. Each answer lands as it arrives, so
    /// a server that is slow or unreachable delays no other.
    func discoverAll() async {
        guard serversAreEditable else { return }
        let ids = servers.map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask { await self.discover(id) }
            }
        }
    }

    /// Saves a server and its discovery secret, then reads the lists again:
    /// an address change moves the server's saved targets with it. Returns
    /// the server as stored — a new one at a saved server's address takes
    /// that server's id — or why it was not, which is **not** presented: the
    /// server editor shows it inline, with the fields to fix still in front
    /// of the user, where an alert from the window would wait behind the
    /// editor's sheet. A failure after the server itself was saved (its
    /// secret) leaves it saved and listed.
    ///
    /// `secret`: nil leaves the stored one, "" deletes it. A server with no
    /// CHAP user keeps no secret, as a target with none keeps none: re-adding
    /// the user later must not silently bring back a removed credential.
    func saveServer(_ server: ServerRecord,
                    secret: String?) async -> Result<ServerRecord, PresentableError> {
        let doing = String(localized: "Saving “\(server.title)”")
        // A stand-in is never offered for editing (`isEditable`); this is the
        // same rule for anything that gets past that. A new server's id is
        // the editor's own, and no stand-in has it.
        if !servers.contains(where: { $0.id == server.id }),
           displayedServers.contains(where: { $0.id == server.id }) {
            return .failure(PresentableError(title: doing, message: Self.standInExplanation,
                                             suggestion: nil))
        }
        // The editor locks the address while a target of the server is in
        // use; this is the same rule for anything that gets past it. Moving
        // the server rewrites its targets' address, which is what the app
        // finds their mounted volumes by (`MountpointTag`). The daemon
        // refuses while any is logged in; this says which, and why.
        if let old = servers.first(where: { $0.id == server.id }),
           !ServerMembership.isSameServer(old, server) {
            await refreshSessions()
            let inUse = rows.filter {
                ServerMembership.owns(old, $0.target) && ($0.attachment != nil || $0.session != nil)
            }
            if !inUse.isEmpty {
                return .failure(PresentableError(
                    title: String(localized: "“\(old.title)” has targets in use"),
                    message: String(localized: "Its address and port can't change while these are attached: \(Self.quotedNames(inUse.map(\.target))). Moving a server moves its targets, and the app finds their mounted volumes by their address."),
                    suggestion: String(localized: "Detach them, then edit the server. Nothing was saved.")))
            }
        }
        let stored: ServerRecord
        do {
            stored = try await DaemonConnection.saveServer(server)
        } catch {
            return .failure(Self.presentable(error, title: doing))
        }
        var failure: Error?
        do {
            if let secret, !secret.isEmpty {
                try await DaemonConnection.setServerCHAPSecret(serverID: stored.id, secret: secret)
            } else if secret != nil {
                try await DaemonConnection.deleteServerCHAPSecret(serverID: stored.id)
            } else if stored.chapUser?.isEmpty ?? true {
                try? await DaemonConnection.deleteServerCHAPSecret(serverID: stored.id)
            }
        } catch {
            failure = error
        }
        // Whatever was saved, even when its secret then failed.
        await readTargets(reportingErrors: true)
        if let failure { return .failure(Self.presentable(failure, title: doing)) }
        return .success(stored)
    }

    /// Removes a server, every saved target it owns and all their secrets,
    /// once the window has confirmed it with the user. `server` is the record
    /// as listed: the daemon refuses one that has changed since.
    ///
    /// Refused while any of its targets has an attachment, any layer of one,
    /// or an operation in flight: removing the record of a volume still up
    /// leaves nothing that can detach it.
    func removeServer(_ server: ServerRecord) async {
        let doing = String(localized: "Removing “\(server.title)”")
        guard serversAreEditable else {
            present(DaemonConnection.needsNewerDaemon, doing: doing)
            return
        }
        // Never offered for a stand-in (`isEditable`): the daemon would
        // refuse an id it does not know, as changed.
        guard servers.contains(where: { $0.id == server.id }) else {
            lastError = PresentableError(title: doing, message: Self.standInExplanation,
                                         suggestion: nil)
            return
        }
        let owned = targets.filter { ServerMembership.owns(server, $0) }
        let inUse = owned.filter { target in
            busy.contains(target.id)
                || attachments.attachments.contains { $0.targetID == target.id }
        }
        guard inUse.isEmpty else {
            lastError = PresentableError(
                title: String(localized: "“\(server.title)” has targets in use"),
                message: String(localized: "Removing a server removes its saved targets, and these are attached: \(Self.quotedNames(inUse))."),
                suggestion: String(localized: "Detach them, then remove the server. Nothing was removed."))
            return
        }
        for target in owned {
            autoAttacher.cancel(targetID: target.id)
            clearAutoAttachFailure(for: target.id)
        }
        var failure: Error?
        do {
            try await DaemonConnection.deleteServer(server)
            discovery[server.id] = nil
            discoveryAsks[server.id] = nil
        } catch {
            failure = error
        }
        // After a refusal too: the daemon can have removed some targets
        // before it stopped, and "refresh and retry" is its own advice.
        await refresh()
        await syncLoginItem(savedIsMarked: nil)
        // Last, so that nothing the refresh reports hides why.
        if let failure { present(failure, doing: doing) }
    }

    /// Saves a target its server offered and returns the record as stored,
    /// or nil when the save failed, which is presented. The record is the one
    /// Add on the Discover screen made: named for the part of its name after
    /// the last colon, at the server's address, LUN 0 or namespace 1 (NSID 0
    /// is reserved), with the server's interface choice. No CHAP user: the
    /// daemon gives it the server's and copies the server's secret to it, so
    /// the secret never reaches the app.
    func adopt(_ offered: DiscoveredTargetInfo, from server: ServerRecord,
               asRawDevice: Bool) async -> TargetRecord? {
        let record = Self.record(adopting: offered, from: server, asRawDevice: asRawDevice)
        do {
            // The id the daemon stored under, as `save` uses: a target saved
            // before keeps its id.
            let stored = try await DaemonConnection.saveTarget(record, fromServer: server.id)
            if !stored.autoAttach {
                autoAttacher.cancel(targetID: stored.id)
                clearAutoAttachFailure(for: stored.id)
            }
            try await readTargetList()
            await syncLoginItem(savedIsMarked: stored.autoAttach)
            return stored
        } catch {
            present(error, doing: String(localized: "Saving “\(record.displayName)”"))
            return nil
        }
    }

    /// The record `adopt` saves for a target its server offered, unsaved:
    /// also what the target editor starts from when Edit… is chosen on one.
    static func record(adopting offered: DiscoveredTargetInfo, from server: ServerRecord,
                       asRawDevice: Bool) -> TargetRecord {
        TargetRecord(
            id: UUID().uuidString,
            displayName: offered.targetIQN.split(separator: ":").last.map(String.init)
                ?? offered.targetIQN,
            host: server.host,
            port: server.port,
            targetIQN: offered.targetIQN,
            lun: server.isNVMe ? 1 : 0,
            chapUser: nil,
            networkInterface: server.networkInterface,
            interfaceFallback: server.networkInterface == nil ? nil : server.interfaceFallback,
            attachAsRawDevice: asRawDevice ? true : nil)
    }

    /// Attach on a target the server offers: saved with its defaults, then
    /// attached as a saved one is.
    func attachOffered(_ offered: DiscoveredTargetInfo, from server: ServerRecord,
                       asRawDevice: Bool) async {
        guard let stored = await adopt(offered, from: server, asRawDevice: asRawDevice),
              // A second click, adopting the same target, finds the first
              // one's attach under way, or done.
              !busy.contains(stored.id),
              !attachments.attachments.contains(where: { $0.targetID == stored.id })
        else { return }
        await attach(stored)
    }

    /// Why a stand-in server (`displayedServers`) can't be asked, edited or
    /// removed: for its detail pane, and for anything that tries.
    static var standInExplanation: String {
        String(localized: "The background service did not list this server when last asked, so it can't be asked what it offers, edited or removed until it does. Its saved targets are listed regardless.")
    }

    /// “A”, “B” and “C”, for a message naming targets.
    private static func quotedNames(_ targets: [TargetRecord]) -> String {
        ListFormatter.localizedString(byJoining: targets.map {
            String(localized: "“\($0.displayName)”")
        })
    }

    // MARK: - Targets

    /// `server`: save it as one its server offered, as `adopt` does: a record
    /// naming no CHAP user takes the server's, and the daemon copies the
    /// server's secret to it, so the secret never reaches the app. The
    /// target editor's Save for an offered target, and the detail pane's Use
    /// These Credentials.
    func save(_ target: TargetRecord, secret: String?, mutualSecret: String? = nil,
              fromServer server: ServerRecord? = nil) async {
        // The editor locks these fields while the target is in use; this is
        // the same rule for anything that gets past it (the target attached
        // while the sheet was open). A mounted volume is found by its address,
        // port, name and unit (`MountpointTag`), so changing one under it
        // loses track of the volume — and a later attach becomes a second
        // writer on the same disk.
        if let old = targets.first(where: { $0.id == target.id }),
           !old.sameUnitAndPortal(as: target) {
            await refreshSessions()
        }
        if let old = targets.first(where: { $0.id == target.id }),
           !old.sameUnitAndPortal(as: target),
           let row = rows.first(where: { $0.id == target.id }),
           row.attachment != nil || row.session != nil {
            lastError = PresentableError(
                title: String(localized: "“\(old.displayName)” is in use"),
                message: String(localized: "Its address, port, name or \(old.isNVMe ? String(localized: "namespace") : "LUN") can't change while it is attached: the app finds the mounted volume by them."),
                suggestion: String(localized: "Detach it, then edit it. Nothing was saved."))
            return
        }
        do {
            // Use the id the daemon stored under: re-adding an existing
            // target keeps the old record's id.
            let stored: TargetRecord
            if let server {
                stored = try await DaemonConnection.saveTarget(target, fromServer: server.id)
            } else {
                stored = try await DaemonConnection.saveTarget(target)
            }
            if !stored.autoAttach {
                autoAttacher.cancel(targetID: stored.id)
                clearAutoAttachFailure(for: stored.id)
            }
            // Secrets go in their own calls, never into targets.json; and
            // clearing a user name clears its secret, or re-adding the name
            // later silently resurrects a removed credential. The stored
            // record's user, not the one sent: saved from a server, a record
            // sent with none comes back with the server's, and the secret
            // the daemon copied with it must stay. Propagate delete refusals
            // rather than silently swallowing them.
            if let secret, !secret.isEmpty {
                try await DaemonConnection.setCHAPSecret(targetID: stored.id, secret: secret)
            } else if stored.chapUser == nil {
                try await DaemonConnection.deleteCHAPSecret(targetID: stored.id)
            }
            if let mutualSecret, !mutualSecret.isEmpty {
                try await DaemonConnection.setMutualCHAPSecret(targetID: stored.id,
                                                               secret: mutualSecret)
            } else if target.mutualChapUser == nil {
                try await DaemonConnection.deleteMutualCHAPSecret(targetID: stored.id)
            }
            try await readTargetList()
            await syncLoginItem(savedIsMarked: stored.autoAttach)
        } catch {
            // Refresh target list even on partial failure (e.g. saveTarget
            // succeeded before setCHAPSecret failed) so UI matches daemon state.
            if let refreshed = try? await DaemonConnection.listTargets() {
                targets = refreshed
                targetListReads += 1
            }
            present(error, doing: String(localized: "Saving “\(target.displayName)”"))
        }
    }

    /// Keeps the login item in step with the boxes, after the user's own save
    /// or delete and never otherwise. `LoginItemPolicy` has the rules.
    private func syncLoginItem(savedIsMarked: Bool?) async {
        let status = LoginItem.status
        let action = LoginItemPolicy.action(
            savedIsMarked: savedIsMarked,
            anyMarked: targets.contains(where: \.autoAttach),
            isRegistered: status == .enabled || status == .requiresApproval,
            isEnabled: status == .enabled,
            canRegisterFromHere: LoginItem.canRegisterFromHere)
        do {
            switch action {
            case .register: try LoginItem.register()
            case .unregister: try await LoginItem.unregister()
            case .blockedByLocation, .none: break
            }
        } catch {
            // Turned off in System Settings: the banner on Targets already
            // says so, and an alert on every save would only repeat it.
            if !(action == .register && status == .requiresApproval) {
                present(error, doing: String(localized: "Changing the login item"))
            }
        }
        loginItemStatus = LoginItem.status
    }

    /// The banner's "Turn On": the user asked, so this registers even though
    /// no save happened.
    func turnOnLoginItem() {
        do {
            try LoginItem.register()
        } catch {
            present(error, doing: String(localized: "Turning on the login item"))
        }
        loginItemStatus = LoginItem.status
    }

    func delete(_ target: TargetRecord) async {
        // Not mid-attach: the mount it is making would outlive its record, and
        // `reconcile` only looks for mounts of targets that still exist.
        guard !busy.contains(target.id) else { return }
        autoAttacher.cancel(targetID: target.id)
        clearAutoAttachFailure(for: target.id)
        // Detach first, or the mounted volume outlives anything that can
        // take it down — and stop if that fails: removing the record of a
        // volume still in use leaves it with nothing that can detach it.
        if let attachment = attachments.attachments.first(where: { $0.targetID == target.id }) {
            do {
                try await attachments.detach(tag: attachment.tag)
            } catch {
                present(error, doing: String(localized: "Removing “\(target.displayName)”"))
                return
            }
        }
        do {
            try await DaemonConnection.deleteTarget(id: target.id)
            try await readTargetList()
            await syncLoginItem(savedIsMarked: nil)
        } catch {
            present(error, doing: String(localized: "Removing “\(target.displayName)”"))
        }
    }

    /// Check, mount, and refresh sessions — what Attach does, without the
    /// alerts or the busy marker, so the login-time run can share it.
    func performAttach(_ target: TargetRecord) async throws -> Attachment {
        // Check reachability and credentials before mounting: the only
        // place a wrong secret or unreachable portal is reported as
        // itself — during the mount it surfaces as "mount: Unable to
        // invoke task".
        _ = try await DaemonConnection.testConnection(
            host: target.host, port: target.port, targetIQN: target.targetIQN,
            lun: target.lun)

        let attachment = try await attachments.attach(target)
        sessions = try await DaemonConnection.sessions()
        return attachment
    }

    func attach(_ target: TargetRecord) async {
        // The user has taken this target over; the login-time run lets go.
        autoAttacher.cancel(targetID: target.id)
        do {
            let attachment = try await withBusy(target.id) { try await performAttach(target) }
            clearAutoAttachFailure(for: target.id)

            // Attached with nothing mounted. Blank — how every brand-new LUN
            // looks — is a normal outcome, not a failure. Anything else may be
            // data macOS cannot mount (ext4, ZFS, a still-checking volume), so
            // it is never met with advice to erase.
            //
            // A locked encrypted volume gets nothing here. The attach has
            // already tried the password macOS saved for it; without one it
            // stays locked, quietly. The row says so, and Disk Utility's Mount
            // unlocks it and can save the password for next time.
            if attachment.mountedNothing, attachment.lockedVolumes.isEmpty,
               let device = attachment.device {
                let unit = target.isNVMe ? String(localized: "namespace") : "LUN"
                if attachment.isBlank == true {
                    lastError = PresentableError(
                        title: String(localized: "“\(target.displayName)” is connected but not formatted"),
                        message: String(localized: "The \(unit) is attached as \(device) and has no filesystem on it yet, which is normal for a new \(unit)."),
                        suggestion: String(localized: "Open Disk Utility, select it, and erase it as APFS or ExFAT. It will mount by itself afterwards."))
                } else {
                    lastError = PresentableError(
                        title: String(localized: "“\(target.displayName)” is connected, but nothing mounted"),
                        message: String(localized: "The \(unit) is attached as \(device), and it is not empty, but macOS did not mount a volume from it. It may use a filesystem macOS cannot read, be encrypted and locked, or still be checking."),
                        suggestion: String(localized: "Disk Utility shows what is on it. Do not erase it unless you mean to delete what it holds."))
                }
            }
        } catch {
            present(error, doing: String(localized: "Attaching “\(target.displayName)”"))
        }
    }

    func detach(_ target: TargetRecord, ejectingMounted: Bool = false) async {
        autoAttacher.cancel(targetID: target.id)
        clearAutoAttachFailure(for: target.id)
        busy.insert(target.id)
        defer { busy.remove(target.id) }
        guard let attachment = attachments.attachments.first(where: { $0.targetID == target.id })
        else { return }
        if !ejectingMounted, !attachment.volumePaths.isEmpty {
            pendingDetach = target
            return
        }
        await detach(attachment, named: target.displayName)
    }

    /// The daemon's sessions, read now. A detach's session outlives the
    /// unmount by a moment (it ends when RunningBoard ends the extension), so
    /// a list read right after one can still show it; the editor's lock reads
    /// afresh rather than trust that.
    func refreshSessions() async {
        if let current = try? await DaemonConnection.sessions() { sessions = current }
    }

    /// A mounted disk no target accounts for any more (`Attachment.isOrphan`):
    /// left by editing a target while it was attached, or removing it. Its
    /// Eject button is the consent; a disk in use is still asked about.
    func detachOrphan(_ orphan: Attachment) async {
        busy.insert(orphan.tag)
        defer { busy.remove(orphan.tag) }
        await detach(orphan, named: Self.orphanTitle(orphan))
    }

    /// Every attachment, rows and orphans: the menu bar's Detach All and the
    /// updater's "Detach and Install". Each eject was consented to by the
    /// click; a disk in use is asked about on its own.
    func detachAll() async {
        for row in rows where row.attachment != nil {
            await detach(row.target, ejectingMounted: true)
        }
        for orphan in orphans {
            await detachOrphan(orphan)
        }
    }

    /// Attachments with no record behind them, for their own group in Targets.
    var orphans: [Attachment] { attachments.attachments.filter(\.isOrphan) }

    /// What an orphan is, from its mount source: the volume's name if one is
    /// mounted, otherwise the target and unit it was attached as. Nonisolated:
    /// `Attachment.summary` titles orphans with it.
    nonisolated static func orphanTitle(_ orphan: Attachment) -> String {
        if let volume = orphan.volumePaths.first { return URL(fileURLWithPath: volume).lastPathComponent }
        guard let unit = orphan.mountSource.flatMap(AutoAttachRun.mountedUnit) else { return orphan.tag }
        return "\(unit.name) \(unit.isNVMe ? String(localized: "namespace") : "LUN") \(unit.unit)"
    }

    /// The detach itself, shared by targets and orphans.
    private func detach(_ attachment: Attachment, named name: String) async {
        do {
            // Unmounting is what closes the session: the extension logs out
            // in deactivateVolume; the app owns no session of its own.
            do {
                try await attachments.detach(tag: attachment.tag)
            } catch DetachError.inUse(let detail) {
                // Finder's rule: a plain eject first, and forcing only on a
                // second, explicit yes. Asked even when the click was already
                // consent to eject — that was not consent to take the volume
                // from an app that has files open on it.
                let volume = attachment.volumePaths.first
                    .map { URL(fileURLWithPath: $0).lastPathComponent } ?? name
                guard ForceEjectPrompt.confirm(
                    volume: volume, detail: detail,
                    rawDevice: attachment.isRawDevice ? attachment.rawDeviceNode : nil)
                else { return }
                try await attachments.detach(tag: attachment.tag, force: true)
            }
            sessions = try await DaemonConnection.sessions()
            // No installPendingUpdateIfReady() here: the sink in init() covers
            // this path and Finder ejects with one mechanism.
        } catch {
            present(error, doing: String(localized: "Detaching “\(name)”"))
        }
    }

    /// Mount on a volume: it alone, on a disk that stays attached either way.
    func mount(_ volume: VolumeInfo, ofTargetID id: String) async {
        guard let attachment = attachments.attachments.first(where: { $0.targetID == id })
        else { return }
        do {
            try await withBusy(id) { try await attachments.mount(volume, tag: attachment.tag) }
        } catch {
            present(error, doing: String(localized: "Mounting “\(volume.name)”"))
        }
    }

    /// Unmount on a volume: the disk and its session stay.
    func unmount(_ volume: VolumeInfo, ofTargetID id: String) async {
        guard let attachment = attachments.attachments.first(where: { $0.targetID == id })
        else { return }
        do {
            try await withBusy(id) { try await attachments.unmount(volume, tag: attachment.tag) }
        } catch {
            present(error, doing: String(localized: "Unmounting “\(volume.name)”"))
        }
    }

    /// Mount on a target: every volume of its disk that is not mounted, as
    /// Disk Utility's Mount does for a disk.
    func mountAll(ofTargetID id: String) async {
        await changeAll(ofTargetID: id, mounting: true)
    }

    /// Unmount on a target: every mounted volume of its disk, which stays
    /// attached.
    func unmountAll(ofTargetID id: String) async {
        await changeAll(ofTargetID: id, mounting: false)
    }

    /// `mountAll` and `unmountAll`. Each volume is tried, since one that
    /// refuses — locked, or in use — is no reason to leave the rest, and the
    /// first refusal is the one alert.
    private func changeAll(ofTargetID id: String, mounting: Bool) async {
        guard let attachment = attachments.attachments.first(where: { $0.targetID == id })
        else { return }
        var failure: (error: Error, volume: String)?
        await withBusy(id) {
            for volume in attachment.volumes where volume.isMounted != mounting {
                do {
                    if mounting {
                        try await attachments.mount(volume, tag: attachment.tag)
                    } else {
                        try await attachments.unmount(volume, tag: attachment.tag)
                    }
                } catch {
                    if failure == nil { failure = (error, volume.name) }
                }
            }
        }
        guard let failure else { return }
        present(failure.error, doing: mounting
                ? String(localized: "Mounting “\(failure.volume)”")
                : String(localized: "Unmounting “\(failure.volume)”"))
    }

    func reveal(_ row: Row) {
        guard let path = row.volumePath else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    /// Keeps the recovery suggestion the daemon attached. That text is the
    /// difference between "check the CHAP secret for this target" and a user
    /// staring at "the operation could not be completed".
    private func present(_ error: Error, doing what: String) {
        lastError = Self.presentable(error, title: what)
    }

    static func presentable(_ error: Error, title: String) -> PresentableError {
        let ns = error as NSError
        let details = LocalizedStorageError.details(ns)
        return PresentableError(
            title: title,
            message: details.message,
            suggestion: details.suggestion
                ?? (error as? LocalizedError)?.recoverySuggestion)
    }
}

/// An `Error` only so that `saveServer` can return one in a `Result`.
struct PresentableError: Identifiable, Error {
    let id = UUID()
    let title: String
    let message: String
    let suggestion: String?
}

extension TargetRecord {
    /// Whether `other` names the same portal and unit — every input to the
    /// mount point (`MountpointTag`), with the host spelled as typed.
    func sameUnitAndPortal(as other: TargetRecord) -> Bool {
        host == other.host && port == other.port
            && targetIQN == other.targetIQN && lun == other.lun
    }
}

/// The question Finder asks about a disk something is still using. A modal
/// alert rather than SwiftUI state, because the eject can start in the menu
/// bar with no window open to hold one.
@MainActor
enum ForceEjectPrompt {
    /// `rawDevice`: the node of a disk attached as a raw device, which has no
    /// volume for anyone to have files open on. What holds it open is a
    /// virtual machine or a tool using the whole disk, and forcing it away
    /// from a running guest is pulling the disk out of a running computer.
    static func confirm(volume: String, detail: String, rawDevice: String? = nil) -> Bool {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(volume)” is in use and was not ejected")
        if let rawDevice {
            alert.informativeText = String(localized: """
                A virtual machine or another app has \(rawDevice) open. Shut it \
                down first, then detach.

                Force Eject takes the disk away from it. A guest system loses \
                whatever it has not written yet, and its filesystem can be left \
                damaged.
                """)
        } else {
            alert.informativeText = String(localized: """
                \(detail)

                Force Eject takes the volume away from whatever is using it. \
                Anything those apps have not saved is lost, and a file being \
                written at that moment can be left incomplete.
                """)
        }
        alert.addButton(withTitle: String(localized: "Cancel"))
        let force = alert.addButton(withTitle: String(localized: "Force Eject"))
        force.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
