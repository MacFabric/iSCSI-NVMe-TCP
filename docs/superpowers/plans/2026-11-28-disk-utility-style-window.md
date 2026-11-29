# Disk Utility-style Main Window Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the four-screen main window with a Disk Utility-style window: a sidebar outline of servers, targets and volumes, a detail pane, and Attach / Mount / Unmount / Detach in the toolbar.

**Architecture:** The daemon gains a per-account server list (`servers.json`, new XPC calls, discovery secrets in their own keychain service), gated by a daemon capability. Everything the window decides — the sidebar tree, which toolbar actions apply, how `diskutil` output becomes volumes — is a pure function in `InitiatorShared`, tested by `swift test`. The app's SwiftUI views render those results and call the existing attach code, which learns per-volume mount and unmount.

**Tech Stack:** Swift 6, SwiftUI (`NavigationSplitView`, `List`, `.toolbar`, `Window`, `Settings`), NSXPC, Swift Testing, xcodegen 2.47.0.

**Spec:** `docs/superpowers/specs/2026-11-28-disk-utility-style-window-design.md`. Read it first; this plan does not repeat its reasons.

## Global Constraints

- `MountpointTag` derivation is not touched. `TargetRecord` gains no key.
- A new XPC method is never sent to a daemon that lacks it: every new client call checks `DaemonCapabilities.answersServers` first.
- The app never reads a secret back from the daemon.
- No timer and no on-foreground discovery. A server is asked on window open, first expand, Refresh, and after its settings are saved.
- Mount, unmount, attach and detach run in the app as the logged-in account, never in the daemon.
- `iSCSIKit`, `NVMeKit` and `FabricKit` are not changed. No FSKit types enter `iSCSIVolume`.
- Every user-visible string is `String(localized:)` and gets Spanish and Simplified Chinese entries in `apps/iSCSIApp/Localizable.xcstrings`.
- Tests run as `swift test --no-parallel`.
- `.pbxproj` is regenerated only as Task 12 describes, never hand-edited.
- Work happens on branch `feat/disk-utility-window`, created from `release/0.11.0`.
- Nothing is installed or registered on the development Mac. Running the app happens on the test VMs.
- The first build that ships these daemon calls is **60**. `CURRENT_PROJECT_VERSION` goes from 59 to 60 in Task 12.

## Review Focus

1. **A test build's version is `60.3`, not `60`.** `DaemonCapabilities` parses the build with `Int(_:)` today, which fails on `60.3` and would switch every server feature off on every VM build. The gate must read the leading integer. Pinned in Task 4.
2. **The same address typed two ways** (`NAS.local` and `nas.local`): a target must land under exactly one server and no second server may appear. Pinned in Tasks 1 and 2.
3. **A server offers a target the user already saved**, or lists it at a different address than the server's own: the target must show once, as the saved one. Pinned in Task 5.
4. **A server that does not answer**: its saved targets still show, and none is marked "no longer offered". Pinned in Task 5.
5. **A volume unmounted outside the app** (`diskutil unmount` in Terminal, or the app's own Unmount) must not detach the disk; a disk ejected in Finder must. Pinned in Task 6.

---

## File Structure

New, shared (`Sources/InitiatorShared/`):
- `ServerRecord.swift` — the server DTO and `ServerMembership`, the one rule for which server a target belongs to.
- `SidebarTree.swift` — `VolumeInfo`, `DiscoveryState`, `AttachmentSummary`, `SidebarID`, `SidebarTree.build`.
- `ToolbarActions.swift` — which of the four actions apply to a selection.
- `DiskVolumes.swift` — `diskutil` plists to `[VolumeInfo]`; `UnmountOutcome`.

New, daemon (`Sources/iSCSIDaemon/`):
- `ServerStore.swift` — `servers.json`, mirroring `TargetStore`.

New, app (`apps/iSCSIApp/Windows/`):
- `MainWindow.swift` (moved out of `iSCSIApp.swift`), `SidebarView.swift`, `MainToolbar.swift`, `ServerDetailView.swift`, `TargetDetailView.swift`, `VolumeDetailView.swift`, `ServerEditor.swift`, `TargetEditor.swift` (moved, unchanged, out of `TargetsView.swift`), `TrafficWindow.swift`.
- `apps/iSCSIApp/Settings/SetupSettingsView.swift`.

Deleted: `Windows/DiscoveryView.swift`, `Windows/SessionsView.swift`, `Windows/TargetsView.swift`, `Windows/SidebarRow.swift`.

---

### Task 1: ServerRecord and the membership rule

**Files:**
- Create: `Sources/InitiatorShared/ServerRecord.swift`
- Test: `Tests/InitiatorSharedTests/ServerMembershipTests.swift`

**Interfaces:**
- Produces:

```swift
public struct ServerRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var displayName: String?        // nil or empty: `title` is the host
    public var host: String
    public var port: UInt16
    public var isNVMe: Bool
    public var chapUser: String?           // discovery CHAP; always nil for NVMe
    public var networkInterface: String?
    public var interfaceFallback: Bool?
    public init(id: String, displayName: String? = nil, host: String, port: UInt16,
                isNVMe: Bool, chapUser: String? = nil,
                networkInterface: String? = nil, interfaceFallback: Bool? = nil)
    public var title: String
}

public enum ServerMembership {
    /// Same protocol, same port, host equal ignoring case.
    public static func owns(_ server: ServerRecord, _ target: TargetRecord) -> Bool
    public static func isSameServer(_ a: ServerRecord, _ b: ServerRecord) -> Bool
    /// One new server per distinct (protocol, host, port) among `targets`
    /// that no server in `existing` owns, in first-appearance order.
    /// `networkInterface`/`interfaceFallback` are copied only when every
    /// target of that server agrees. `chapUser` is always nil.
    public static func implied(by targets: [TargetRecord], existing: [ServerRecord],
                               makeID: () -> String) -> [ServerRecord]
}
```

- [ ] **Step 1: Write the failing tests** in `ServerMembershipTests.swift` (Swift Testing, `@testable import InitiatorShared`):

```swift
@Test func ownsIgnoresHostCase() {
    let server = ServerRecord(id: "s", host: "NAS.local", port: 3260, isNVMe: false)
    let target = TargetRecord(id: "t", displayName: "a", host: "nas.local",
                              targetIQN: "iqn.2026-08.me.herko:a")
    #expect(ServerMembership.owns(server, target))
}
@Test func ownsRequiresSameProtocolAndPort() {
    let iscsi = ServerRecord(id: "s", host: "nas.local", port: 3260, isNVMe: false)
    let nvme = TargetRecord(id: "t", displayName: "a", host: "nas.local", port: 3260,
                            targetIQN: "nqn.2026-08.me.herko:a", lun: 1)
    let otherPort = TargetRecord(id: "u", displayName: "b", host: "nas.local", port: 3261,
                                 targetIQN: "iqn.2026-08.me.herko:b")
    #expect(!ServerMembership.owns(iscsi, nvme))
    #expect(!ServerMembership.owns(iscsi, otherPort))
}
@Test func impliedMakesOneServerPerAddressAndProtocol() {
    // three targets: two at nas.local:3260 (one typed NAS.local), one nqn at 192.168.20.1:4420
    // expect 2 servers, in that order, isNVMe false then true, chapUser nil on both
}
@Test func impliedSkipsTargetsAnExistingServerOwns() { /* existing owns all -> [] */ }
@Test func impliedCopiesInterfaceOnlyWhenAllTargetsAgree() {
    // en18/en18 -> "en18"; en18/nil -> nil
}
@Test func impliedNeverCopiesChapUser() { /* targets have chapUser "x" -> server.chapUser == nil */ }
@Test func titleFallsBackToHost() {
    #expect(ServerRecord(id: "s", host: "nas.local", port: 3260, isNVMe: false).title == "nas.local")
    #expect(ServerRecord(id: "s", displayName: "", host: "nas.local", port: 3260, isNVMe: false).title == "nas.local")
    #expect(ServerRecord(id: "s", displayName: "Attic", host: "nas.local", port: 3260, isNVMe: false).title == "Attic")
}
@Test func decodesWithOnlyRequiredKeys() {
    // {"id":"s","host":"h","port":3260,"isNVMe":false} decodes
}
```

Write the three sketched tests out in full with the values their comments name.

- [ ] **Step 2: Run** `swift test --no-parallel --filter ServerMembershipTests` — expected: fails to compile, `ServerRecord` undefined.
- [ ] **Step 3: Implement** `ServerRecord.swift` to the interface above. Host comparison is `caseInsensitiveCompare(_:) == .orderedSame`, the comparison `TargetStore.isSameTarget` uses.
- [ ] **Step 4: Run** the same command — expected: all pass.
- [ ] **Step 5: Commit** — `git commit -m "ServerRecord, and the one rule for which server a target belongs to"`

---

### Task 2: ServerStore

**Files:**
- Create: `Sources/iSCSIDaemon/ServerStore.swift`
- Modify: `Sources/iSCSIDaemon/UserConfiguration.swift` (add `serversURL`; `otherAccountsWithTargets()` also counts an account whose `servers.json` is non-empty)
- Modify: `Sources/iSCSIDaemon/TargetStore.swift` (add `rewritePortal`, below)
- Test: `Tests/IntegrationTests/ServerStoreTests.swift`, additions to `TargetStoreTests.swift` and `UserConfigurationTests.swift`

**Interfaces:**
- Consumes: Task 1.
- Produces:

```swift
extension UserConfiguration { public var serversURL: URL }   // directory/servers.json

public actor ServerStore {
    public init(url: URL)
    public func all() -> [ServerRecord]
    /// Insert or update. When another stored server is the same server
    /// (`ServerMembership.isSameServer`), the existing id wins.
    @discardableResult public func save(_ record: ServerRecord) throws -> ServerRecord
    /// Adds a server for every target none owns. Writes only when it added one.
    @discardableResult public func ensureServers(for targets: [TargetRecord]) throws -> [ServerRecord]
    public func delete(expected: ServerRecord, beforeDelete: @Sendable () throws -> Void) throws
    public func removeConfiguration()          // drop the cache after the file is gone
}
public enum ServerRemovalError: Error { case changed }

extension TargetStore {
    /// Move every target `server` owns to a new host and port, in one write.
    /// Returns the records as stored.
    public func rewritePortal(of server: ServerRecord, toHost host: String,
                              port: UInt16) throws -> [TargetRecord]
}
```

`ServerStore` copies `TargetStore`'s file handling exactly: 0600 file in a 0700 directory, a corrupt file moved to `servers.json.corrupt` and an empty list returned, and the `FileStamp` cache check. Reuse `FileStamp` and `TargetStore`'s write helper where they are generic enough; otherwise duplicate, do not refactor `TargetStore`.

- [ ] **Step 1: Write the failing tests** (`@Suite("Server persistence")`, temp directory per test as `TargetStoreTests` does):
  - `permissionsAreRestrictive` — file mode `0o600`, directory `0o700`.
  - `saveKeepsExistingIDForSameServer` — save `id: "a", host: "nas.local"`, then `id: "b", host: "NAS.local"` same port and protocol; `all().count == 1`, `all()[0].id == "a"`.
  - `ensureServersAddsOnlyMissing` — one stored server owning target 1, target 2 elsewhere; result has 2 servers; calling again leaves the file's modification date unchanged.
  - `corruptFileIsQuarantined` — write `"{"` to the file; `all() == []` and `servers.json.corrupt` exists.
  - `deleteRefusesAChangedRecord` — `delete(expected:)` with a stale copy throws `ServerRemovalError.changed` and `beforeDelete` did not run.
  - In `TargetStoreTests`: `rewritePortalMovesOnlyThatServersTargets` — two targets at `a:3260`, one at `b:3260`; rewrite server `a` to `c:3261`; the two now have host `c`, port `3261`, unchanged ids; the third is untouched.
  - In `UserConfigurationTests`: an account with an empty `targets.json` and one server in `servers.json` counts in `otherAccountsWithTargets()`.
- [ ] **Step 2: Run** `swift test --no-parallel --filter "ServerStoreTests|TargetStoreTests|UserConfigurationTests"` — expected: compile failure.
- [ ] **Step 3: Implement** to the interface.
- [ ] **Step 4: Run** the same filter — expected: pass.
- [ ] **Step 5: Commit** — `git commit -m "ServerStore: servers.json per account, beside targets.json"`

---

### Task 3: Discovery secrets in the keychain

**Files:**
- Modify: `Sources/iSCSIDaemon/KeychainStore.swift` — **both** definitions of `KeychainStore` in that file (the real one and the stub near line 277)
- Test: `Tests/IntegrationTests/KeychainStoreTests.swift`

**Interfaces:**
- Produces:

```swift
extension KeychainStore {
    /// `service(for: owner) + ".discovery"` — a separate service, so no
    /// target id, whatever a client chose, can name a server's item.
    public static func serverService(for owner: uid_t) -> String
    public static func storeServerSecret(_ secret: String, for serverID: String, owner: uid_t) throws
    public static func serverSecret(for serverID: String, owner: uid_t) throws -> String?
    public static func deleteServerSecret(for serverID: String, owner: uid_t) throws
}
```

Label for the item: `"iSCSI discovery CHAP secret"`. Follow how `chapSecret(for:owner:kind:)` and `deleteCHAPSecret` treat "not found".

- [ ] **Step 1: Write the failing tests**, using the suite's existing in-memory backend:
  - `serverAndTargetSecretsWithTheSameIDAreSeparate` — store target secret `"t-secret"` for id `"x"` and server secret `"s-secret"` for id `"x"`; each reads back its own; deleting the server's leaves the target's.
  - `aTargetIDCannotReachAServerSecret` — store a server secret for `"x"`; `chapSecret(for:)` returns nil for ids `"x"`, `"discovery:x"`, `"server:x"` and for kind `.mutual`.
  - `deletingAMissingServerSecretDoesNotThrow`.
- [ ] **Step 2: Run** `swift test --no-parallel --filter KeychainStoreTests` — expected: compile failure.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** — expected: pass.
- [ ] **Step 5: Commit** — `git commit -m "Keychain: discovery secrets in a service of their own"`

---

### Task 4: XPC calls for servers, and the capability gate

**Files:**
- Modify: `Sources/InitiatorShared/XPCProtocol.swift`, `Sources/InitiatorShared/DaemonCapabilities.swift`
- Modify: `Sources/iSCSIDaemon/XPCService.swift`
- Test: `Tests/IntegrationTests/XPCServiceTests.swift`, `Tests/InitiatorSharedTests/DaemonCapabilitiesTests.swift`

**Interfaces:**
- Consumes: Tasks 1–3; `DaemonCore.withTargetRemoval(record:operation:)`, `DaemonCore.discover`, `DaemonCore.discoverSubsystems`.
- Produces, on `ISCSIDaemonProtocol`:

```swift
func listServers(reply: @escaping (Data?, Error?) -> Void)                    // [ServerRecord]
func saveServer(_ record: Data, reply: @escaping (Data?, Error?) -> Void)     // ServerRecord as stored
func deleteServerIfUnchanged(_ record: Data, reply: @escaping (Error?) -> Void)
func setServerCHAPSecret(serverID: String, secret: String, reply: @escaping (Error?) -> Void)
func deleteServerCHAPSecret(serverID: String, reply: @escaping (Error?) -> Void)
func hasServerCHAPSecret(serverID: String, reply: @escaping (Bool) -> Void)
func discoverServer(id: String, reply: @escaping (Data?, Error?) -> Void)     // [DiscoveredTargetInfo]
func saveTarget(_ record: Data, fromServer serverID: String,
                reply: @escaping (Data?, Error?) -> Void)                     // TargetRecord as stored
```

and

```swift
extension DaemonCapabilities {
    public static let serversSinceBuild = 60
    public static func answersServers(_ info: DaemonInfo?) -> Bool
    /// "60" -> 60, "60.3" -> 60, "dev"/"" -> nil
    static func leadingBuildNumber(_ build: String) -> Int?
}
```

Behaviour the signatures do not determine:
- `listServers` runs `ensureServers(for: targets.all())` and returns the result. That is the migration.
- The existing `saveTarget(_:reply:)` also runs `ensureServers` after saving.
- `saveServer`: when a stored server has this id and a different host or port, the daemon moves its targets with `TargetStore.rewritePortal` inside `core.withTargetRemoval` for each of them, so a logged-in target makes the whole save fail with `TargetRemovalError.inUse` and nothing is written. Hold all the removals before writing anything.
- `deleteServerIfUnchanged`: for every target the server owns, inside `withTargetRemoval`, delete its secrets then the record (the order `remove(_:)` already uses); then the server's secret; then the server. Any target in use fails the call before anything is deleted.
- `discoverServer`: load the server by id (unknown id is an error), resolve `chapUser` and `serverSecret`, validate with `CHAP.Credentials.validated`, and call `core.discover` or `core.discoverSubsystems` by `isNVMe`, with `InterfaceBinding.named(networkInterface, fallback: interfaceFallback ?? false)`.
- `saveTarget(_:fromServer:)`: the server must own the record, else an error. When the record's `chapUser` is nil and the server's is not, set it and copy the server's secret to the target's keychain item. A `chapUser` already on the record is left alone, and nothing is copied.
- `removeAllData` deletes every server secret before removing the directory, with the same "keep the file while any secret refuses" rule it has for targets, and calls `ServerStore.removeConfiguration()`.
- The service gets its `ServerStore` the way it gets its `TargetStore`, and reads it only after `adoption.adoptIfNeeded`.
- `answersServers` and the existing `answersLocalCache` both use `leadingBuildNumber`.

- [ ] **Step 1: Write the failing tests.**

`DaemonCapabilitiesTests`:
```swift
@Test func serversNeedBuild60() {
    #expect(!DaemonCapabilities.answersServers(nil))
    #expect(!DaemonCapabilities.answersServers(info(version: "0.11.0", build: "59")))
    #expect(!DaemonCapabilities.answersServers(info(version: "0.11.0", build: "59.10")))
    #expect(DaemonCapabilities.answersServers(info(version: "0.12.0", build: "60")))
    #expect(DaemonCapabilities.answersServers(info(version: "0.12.0", build: "60.3")))
    #expect(DaemonCapabilities.answersServers(info(version: "dev", build: "")))
}
@Test func localCacheAcceptsADottedBuild() {
    #expect(DaemonCapabilities.answersLocalCache(info(version: "0.11.0", build: "59.10")))
}
```
(`info(version:build:)` is the helper that file already has, or one like it.)

`XPCServiceTests`, in that file's existing style against the mock targets:
  - `listServersCreatesOneServerPerSavedAddress` — two saved targets at one portal; `listServers` returns one server that owns both; a second call returns the same id.
  - `savingATargetAtANewAddressCreatesItsServer`.
  - `discoverServerUsesTheStoredSecret` — a mock target that requires discovery CHAP; a server with `chapUser` and a stored secret; `discoverServer` lists the target. Without the secret it fails.
  - `discoverServerRejectsAnUnknownID`.
  - `saveTargetFromServerCopiesTheSecret` — after the call, `hasCHAPSecret(targetID:)` is true and the stored record's `chapUser` is the server's; logging in to the CHAP-protected mock target succeeds.
  - `saveTargetFromServerRefusesATargetTheServerDoesNotOwn`.
  - `movingAServerMovesItsTargets` — after `saveServer` with a new port, `listTargets` shows the new port on its targets and `listServers` shows one server.
  - `movingAServerIsRefusedWhileATargetIsLoggedIn` — log in to one of its targets, then `saveServer` with a new port fails, and `listTargets`/`listServers` are unchanged.
  - `deletingAServerDeletesItsTargetsAndSecrets` — targets gone, `hasCHAPSecret` false for each, `hasServerCHAPSecret` false.
  - `deletingAServerIsRefusedWhileATargetIsLoggedIn` — nothing deleted.
  - `removeAllDataRemovesServersAndTheirSecrets`.
- [ ] **Step 2: Run** `swift test --no-parallel --filter "XPCServiceTests|DaemonCapabilitiesTests"` — expected: compile failure.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the filter, then the whole suite `swift test --no-parallel` — expected: pass.
- [ ] **Step 5: Commit** — `git commit -m "Daemon: servers over XPC, behind a capability the app checks first"`

---

### Task 5: The sidebar tree and the toolbar's rules

**Files:**
- Create: `Sources/InitiatorShared/SidebarTree.swift`, `Sources/InitiatorShared/ToolbarActions.swift`
- Test: `Tests/InitiatorSharedTests/SidebarTreeTests.swift`, `Tests/InitiatorSharedTests/ToolbarActionsTests.swift`

**Interfaces:**
- Consumes: Task 1.
- Produces:

```swift
public struct VolumeInfo: Equatable, Sendable, Identifiable {
    public var id: String { device }
    public var device: String            // "disk8s1"
    public var name: String              // never empty; "Untitled" equivalent is the caller's
    public var mountPoint: String?       // nil: not mounted
    public var fileSystem: String?
    public var isLocked: Bool
    public var volumeUUID: String?
    public var sizeBytes: UInt64?
    public var isMounted: Bool { mountPoint != nil }
}

public enum DiscoveryState: Equatable, Sendable {
    case unknown, asking
    case offered([DiscoveredTargetInfo])
    case failed(message: String)
}

public struct AttachmentSummary: Equatable, Sendable {
    public var tag: String
    public var targetID: String          // empty: an orphan
    public var title: String             // used for orphans
    public var device: String?           // nil: not attached yet
    public var isRawDevice: Bool
    public var volumes: [VolumeInfo]
}

public enum SidebarID: Hashable, Sendable {
    case server(String)
    case target(String)                           // a saved record's id
    case offered(serverID: String, name: String)  // offered, not saved
    case volume(tag: String, device: String)
    case orphan(tag: String)
}

public struct SidebarTree: Equatable, Sendable {
    public enum Kind: Sendable { case iSCSI, nvme }
    public struct Section: Equatable, Sendable { public var kind: Kind; public var servers: [ServerNode] }
    public struct ServerNode: Equatable, Sendable, Identifiable {
        public var id: SidebarID; public var record: ServerRecord
        public var state: DiscoveryState; public var targets: [TargetNode]
    }
    public struct TargetNode: Equatable, Sendable, Identifiable {
        public var id: SidebarID
        public var title: String
        public var record: TargetRecord?           // nil: offered, not saved
        public var offered: DiscoveredTargetInfo?  // nil: saved, not in the answer
        public var attachment: AttachmentSummary?
        public var isAttached: Bool                // attachment?.device != nil
        public var isNoLongerOffered: Bool
        public var volumes: [VolumeInfo]           // empty unless attached and not raw
    }
    public var sections: [Section]                 // only kinds that have a server; iSCSI first
    public var orphans: [AttachmentSummary]

    public static func build(servers: [ServerRecord], targets: [TargetRecord],
                             discovery: [String: DiscoveryState],
                             attachments: [AttachmentSummary]) -> SidebarTree
    public func target(_ id: SidebarID) -> TargetNode?
    public func server(_ id: SidebarID) -> ServerNode?
    /// The target a volume row belongs to.
    public func owner(ofVolume id: SidebarID) -> TargetNode?
}

public struct ToolbarActions: Equatable, Sendable {
    public var attach = false, mount = false, unmount = false, detach = false
    public static func available(for selection: SidebarID?, in tree: SidebarTree,
                                 isReady: Bool, busyTargetIDs: Set<String>) -> ToolbarActions
}
```

Rules for `build`:
- Servers keep their stored order within a section. Under a server: saved targets first, in stored order, then offered-and-unsaved ones in the answer's order.
- An offered target is "saved" when any saved record under that server has its name (`targetIQN`), whatever addresses the answer lists for it. It then appears only as the saved row or rows.
- Two saved records with one name (two LUNs) are two rows; each title is the record's `displayName` followed by ` — LUN n` (` — NSID n` for NVMe) only when more than one record under that server shares the name.
- An unsaved row's title is the name after its last `:`, the whole name when it has none.
- `isNoLongerOffered` is true only when the state is `.offered` and the record's name is not in it.
- A saved target no server owns cannot occur (the daemon guarantees one); `build` drops it rather than crash.

Rules for `available`: the table in the spec's Toolbar section, exactly. Everything is false when `isReady` is false, or when the selection's target (or a volume's owner) is in `busyTargetIDs`. An `.offered` row enables only `attach`.

- [ ] **Step 1: Write the failing tests.** `SidebarTreeTests`:
  - `sectionsAppearOnlyWithServersAndISCSILeads`
  - `savedTargetsShowBeforeTheServerAnswers` — state `.unknown`; the saved target is there, `isNoLongerOffered == false`.
  - `aFailedAskMarksNothingAsGone` — state `.failed(message: "x")`; saved targets present, none `isNoLongerOffered`.
  - `anOfferedTargetAlreadySavedShowsOnce` — answer lists `iqn…:a` at `["10.0.0.9:3260"]`, record for `iqn…:a` saved with host `nas.local`; one row, `record != nil`, `offered != nil`.
  - `unsavedOfferedTargetsFollowSavedOnes` and their ids are `.offered(serverID:name:)`.
  - `aSavedTargetMissingFromTheAnswerIsMarked`.
  - `twoLUNsOfOneTargetAreTwoRowsWithTheLUNInTheTitle` — titles `"Photos — LUN 0"`, `"Photos — LUN 1"`.
  - `aSingleLUNTitleHasNoSuffix`.
  - `volumesAppearOnlyUnderAnAttachedNonRawTarget` — attached with two volumes: two; raw device: none; `device == nil`: none and `isAttached == false`.
  - `anAttachmentWithEveryVolumeUnmountedIsAttached`.
  - `orphansAreAttachmentsWithNoTargetID`.
  - `ownerOfVolumeFindsItsTarget`.

  `ToolbarActionsTests`: one test per row of the spec's table, plus `nothingAppliesWhileSetupIsNotReady`, `nothingAppliesToABusyTarget`, `noSelectionEnablesNothing`.
- [ ] **Step 2: Run** `swift test --no-parallel --filter "SidebarTreeTests|ToolbarActionsTests"` — expected: compile failure.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** — expected: pass.
- [ ] **Step 5: Commit** — `git commit -m "The sidebar tree and toolbar rules, as pure functions"`

---

### Task 6: Volumes of a disk, and what an unmount means

**Files:**
- Create: `Sources/InitiatorShared/DiskVolumes.swift`
- Create: `Tests/InitiatorSharedTests/Fixtures/diskutil/` (captured plists)
- Modify: `Package.swift` (the test target's `resources:` for that directory, if it has none)
- Test: `Tests/InitiatorSharedTests/DiskVolumesTests.swift`

**Interfaces:**
- Consumes: `VolumeInfo` (Task 5), `LockedAPFSVolumes` (existing).
- Produces:

```swift
public enum DiskVolumes {
    /// - `list`: output of `diskutil list -plist` (all disks).
    /// - `apfsList`: output of `diskutil apfs list -plist`.
    /// Volumes a person could mount, on `wholeDisk` ("disk8") or on the APFS
    /// container whose physical store is one of its partitions.
    public static func volumes(onDisk wholeDisk: String, list: Data, apfsList: Data) -> [VolumeInfo]
}

public enum UnmountOutcome: Equatable, Sendable {
    case ignore          // not ours, or a raw device's hand-mounted volume
    case refreshVolumes  // the disk is still attached
    case detachTheRest   // the disk is gone: take down what is underneath
    public static func after(isOurVolume: Bool, isRawDevice: Bool,
                             deviceStillAttached: Bool) -> UnmountOutcome
}
```

- [ ] **Step 1: Capture fixtures** on this Mac. A scratch disk image is not an install; delete it afterwards.

```sh
S="$SCRATCH"   # the session scratchpad directory
hdiutil create -size 300m -layout GPTSPUD -fs APFS -volname One "$S/multi.dmg"
DEV=$(hdiutil attach -nomount "$S/multi.dmg" | head -1 | awk '{print $1}')
# add a second APFS volume and an encrypted one to the container, then a FAT partition image likewise
diskutil list -plist > Tests/InitiatorSharedTests/Fixtures/diskutil/list-apfs-multi.plist
diskutil apfs list -plist > Tests/InitiatorSharedTests/Fixtures/diskutil/apfs-multi.plist
```

Capture four pairs: an APFS container with two volumes, one unmounted; the same with an encrypted volume locked; a GPT disk with one HFS+ or ExFAT partition; a blank disk. Trim each plist to the scratch disk's own entries (the fixture must not carry this Mac's internal disk layout or volume names), keeping every key those entries have. Record in a `README` beside them the commands used and the macOS version. **Read the real keys from these captures; do not rely on this plan for key names.**

- [ ] **Step 2: Write the failing tests:**
  - `apfsContainerListsItsUserVolumes` — both volumes, mounted one with its `mountPoint`, the other `nil`.
  - `aLockedVolumeIsListedAsLockedAndUnmounted`.
  - `partitionMapAndEFIAndContainerEntriesAreNotVolumes` — no `VolumeInfo` for the EFI partition, the `Apple_APFS` physical store, or the container itself.
  - `aPlainPartitionIsAVolume` — the ExFAT/HFS+ fixture: one volume with its file system.
  - `aBlankDiskHasNoVolumes`.
  - `anotherDisksVolumesAreNotListed` — asking for a disk identifier not in the fixture returns `[]`.
  - `aVolumeWithNoNameGetsItsDeviceAsName` — edit a fixture copy to drop the name; `name == device`.
  - `garbageInputReturnsNoVolumes` — `Data("x".utf8)` for both.
  - `UnmountOutcome`: `after(isOurVolume: false, …) == .ignore`; raw device `.ignore`; ours and device attached `.refreshVolumes`; ours and device gone `.detachTheRest`.
- [ ] **Step 3: Run** `swift test --no-parallel --filter DiskVolumesTests` — expected: compile failure.
- [ ] **Step 4: Implement.** APFS volumes whose roles mark them as system plumbing (Preboot, Recovery, VM, Update) are not listed.
- [ ] **Step 5: Run** — expected: pass. Detach and delete the scratch images.
- [ ] **Step 6: Commit** — `git commit -m "DiskVolumes: diskutil's answer as mountable volumes; UnmountOutcome"`

---

### Task 7: Per-volume mount and unmount in the app

**Files:**
- Modify: `apps/iSCSIApp/Client/AttachmentManager.swift`, `apps/iSCSIApp/Client/AppModel.swift`, `apps/iSCSIApp/Menu/MenuBarLabel.swift`, `apps/iSCSIApp/Menu/MenuBarContent.swift`

**Interfaces:**
- Consumes: Tasks 5 and 6.
- Produces:

```swift
// Attachment
var volumes: [VolumeInfo]                       // new, stored
var volumePaths: [String] { volumes.compactMap(\.mountPoint) }   // now derived
var isAttached: Bool { device != nil }          // replaces isFullyAttached
var mountedNothing: Bool { device != nil && !isRawDevice && volumePaths.isEmpty }
var summary: AttachmentSummary

// AttachmentManager
func mount(_ volume: VolumeInfo, tag: String) async throws
func unmount(_ volume: VolumeInfo, tag: String) async throws
enum VolumeError: LocalizedError { case inUse(String), locked(String), failed(String, detail: String) }

// AppModel
func mount(_ volume: VolumeInfo, ofTargetID id: String) async
func unmount(_ volume: VolumeInfo, ofTargetID id: String) async
func mountAll(ofTargetID id: String) async
func unmountAll(ofTargetID id: String) async
```

Decisions:
- `isFullyAttached` is removed, not kept as an alias. Its readers: `MenuBarLabel.swift:62` and `AppModel.Row.isAttached` become `isAttached`; `AppModel.swift:395` (the after-attach "nothing mounted" explanation) becomes `mountedNothing`; `AppModel.swift:422` (ask before detaching a mounted volume) keeps reading `volumePaths`.
- `volumes` is filled wherever `volumePaths` is assigned today (attach, `reconcile`), by running `diskutil list -plist` and `diskutil apfs list -plist` off the main actor through the file's existing `run` helper and `DiskVolumes.volumes(onDisk:list:apfsList:)`.
- `unmount` runs `/usr/sbin/diskutil unmount <device>`; `mount` runs `/usr/sbin/diskutil mount <device>`. Never `force`. A refusal because the volume is in use becomes `VolumeError.inUse(name)`.
- Mounting a locked volume goes through the same unlock the attach path uses (`unlockSavedVolumes`, `EncryptedVolumePassword`, and the password prompt attach shows), then mounts. After any mount, run the existing `disableAccessTimes(on:)` for the new mount point.
- `volumeDisappeared(at:)` and a new handler for `NSWorkspace.didMountNotification` both end in `UnmountOutcome.after(...)`: `.refreshVolumes` re-reads that attachment's volumes; `.detachTheRest` is today's body unchanged, forced-detach case included; `.ignore` returns. `deviceStillAttached` is `attachedDevice(forImage:)` for the attachment's image being non-nil.
- The app's own `unmount` must not race its own notification into a detach: the rule above already yields `.refreshVolumes`, so no suppression flag is needed. Do not add one.
- `AppModel.mount/unmount` wrap the calls in `withBusy(targetID)` and present errors through `present(_:doing:)`.

- [ ] **Step 1: Make the changes.** There are no app-target tests; the rules these depend on are pinned in Tasks 5 and 6.
- [ ] **Step 2: Verify it builds:** `cd apps && xcodebuild -project iSCSIInitiator.xcodeproj -scheme "iSCSI Initiator" -configuration Debug -derivedDataPath "$SCRATCH/dd" CODE_SIGNING_ALLOWED=NO build` — expected: `BUILD SUCCEEDED`. (New files are not in the project until Task 12; this task adds none.)
- [ ] **Step 3: Run** `swift test --no-parallel` — expected: pass.
- [ ] **Step 4: Commit** — `git commit -m "Mount and unmount per volume; a volume going away no longer detaches the disk"`

---

### Task 8: Servers in the app model

**Files:**
- Modify: `apps/iSCSIApp/Client/DaemonClient.swift`, `apps/iSCSIApp/Client/AppModel.swift`

**Interfaces:**
- Consumes: Tasks 1, 4, 5, 7.
- Produces:

```swift
// DaemonConnection — each throws DaemonConnection.needsNewerDaemon without
// sending anything when DaemonCapabilities.answersServers(info) is false
static func listServers() async throws -> [ServerRecord]
static func saveServer(_ record: ServerRecord) async throws -> ServerRecord
static func deleteServer(_ record: ServerRecord) async throws
static func setServerCHAPSecret(serverID: String, secret: String) async throws
static func deleteServerCHAPSecret(serverID: String) async throws
static func hasServerCHAPSecret(serverID: String) async throws -> Bool
static func discoverServer(id: String) async throws -> [DiscoveredTargetInfo]
static func saveTarget(_ record: TargetRecord, fromServer serverID: String) async throws -> TargetRecord

// AppModel
@Published private(set) var servers: [ServerRecord]
@Published private(set) var discovery: [String: DiscoveryState]
/// False against a daemon older than build 60: servers are grouped here,
/// read-only, and nothing is asked of them.
@Published private(set) var serversAreEditable: Bool
var tree: SidebarTree
func discover(_ serverID: String) async
func discoverAll() async                       // concurrently; one slow server delays no other
/// `secret`: nil leaves the stored one, "" deletes it.
func saveServer(_ server: ServerRecord, secret: String?) async -> ServerRecord?
func removeServer(_ server: ServerRecord) async
/// Saves an offered target under its server and returns the record.
func adopt(_ offered: DiscoveredTargetInfo, from server: ServerRecord,
           asRawDevice: Bool) async -> TargetRecord?
func attachOffered(_ offered: DiscoveredTargetInfo, from server: ServerRecord,
                   asRawDevice: Bool) async     // adopt, then attach
```

Decisions:
- The daemon's `DaemonInfo` is already fetched in `DaemonController` (`proxy.daemonInfo`, about line 343). Keep the last one where `DaemonConnection` can read it, and refresh it whenever setup re-checks, so an updated daemon is noticed without a relaunch.
- `readTargets` reads servers in the same pass. Old daemon: `servers = ServerMembership.implied(by: targets, existing: [], makeID:)` with ids derived from protocol, lowercased host and port (stable across refreshes, so selection and expansion survive), `serversAreEditable = false`, `discovery` empty.
- `adopt` builds the record `DiscoveryView.add` builds today — id a new UUID, display name the part after the last `:`, host and port the **server's**, LUN 0 or namespace 1, the server's interface and fallback, `attachAsRawDevice` — but leaves `chapUser` nil and calls `saveTarget(_:fromServer:)`, which sets it and copies the secret.
- `discover` sets `.asking`, then `.offered` or `.failed(message:)` using `LocalizedStorageError.details`, as `DiscoveryView.search` words failures today. A successful ask calls `LastPortal.remember`.
- `removeServer` refuses, with a presented error naming them, while any of its targets has an attachment; otherwise `deleteServer`, then a full refresh.
- `tree` is `SidebarTree.build(servers:targets:discovery:attachments: attachments.attachments.map(\.summary))`.

- [ ] **Step 1: Make the changes.**
- [ ] **Step 2: Verify it builds** with the Task 7 command — expected: `BUILD SUCCEEDED`.
- [ ] **Step 3: Commit** — `git commit -m "App model: servers, what they offer, and the tree the window draws"`

---

### Task 9: The window — sidebar, toolbar, detail panes

**Files:**
- Create: `apps/iSCSIApp/Windows/MainWindow.swift`, `SidebarView.swift`, `MainToolbar.swift`, `ServerDetailView.swift`, `TargetDetailView.swift`, `VolumeDetailView.swift`, `TargetEditor.swift`
- Modify: `apps/iSCSIApp/iSCSIApp.swift` (remove `MainWindow` and its `Section`; File-menu commands)
- Delete: `apps/iSCSIApp/Windows/TargetsView.swift`, `DiscoveryView.swift`, `SessionsView.swift`, `SidebarRow.swift`

**Interfaces:**
- Consumes: Tasks 5, 7, 8; `TargetEditor(model:target:nvme:)` as it is today.
- Produces:

```swift
struct MainWindow: View { init(model: AppModel) }
struct SidebarView: View { init(model: AppModel, selection: Binding<SidebarID?>, sheet: Binding<MainWindow.Sheet?>) }
struct MainToolbar: ToolbarContent { init(model: AppModel, selection: SidebarID?) }
extension MainWindow {
    enum Sheet: Identifiable {
        case addServer(nvme: Bool), editServer(ServerRecord)
        case addTarget, editTarget(TargetRecord)
        case adoptAndEdit(DiscoveredTargetInfo, ServerRecord)
    }
}
```

Decisions (everything visual beyond these is the builder's, within what Disk Utility does):
- `TargetEditor` moves to its own file byte-for-byte, plus one addition: an initializer taking a pre-filled unsaved record for `.adoptAndEdit`, whose Save goes through `model.adopt` semantics (`saveTarget(_:fromServer:)`) instead of `model.save`. Everything in `TargetsView.swift` the editor does not use is deleted with the file, **except** these, which move to the detail pane: `LoginItemBanner`, the removal confirmation and `removalMessage(for:)`, and `TargetRow.subtitle`'s wording (it becomes the target header's state line).
- Sidebar: `List(selection:)` with `.listStyle(.sidebar)`; a `Section` per `tree.sections` titled `iSCSI` / `NVMe/TCP`; a `DisclosureGroup` per server and per attached target with volumes. Expanded server ids persist in `@AppStorage("SidebarExpandedServers")`. Expanding a server whose state is `.unknown` calls `model.discover`. A final `Section` titled "Other Attached Disks" only when `tree.orphans` is not empty.
- Rows: server — `server.rack`; spinner for `.asking`; `exclamationmark.triangle.fill` with the message as `.help` for `.failed`. Target — `externaldrive`; `.foregroundStyle(.secondary)` unless `isAttached`; spinner when busy; warning mark for an auto-attach failure; a borderless `eject.fill` button while attached that calls `model.detach`. Volume — secondary unless mounted; `lock.fill` when locked.
- The + menu sits in the sidebar's bottom bar (`.safeAreaInset(edge: .bottom)`): Add iSCSI Server…, Add NVMe/TCP Server…, a divider, Add Target Manually…. The same three under File, the first with ⌘N. All three are disabled, with a `.help` saying the background service needs updating, when `!model.serversAreEditable` — except Add Target Manually…, which works against any daemon.
- Context menus exactly as the spec lists them.
- Toolbar: four `ToolbarItem`s with `Label`s — Attach, Mount, Unmount, Detach — enabled from `ToolbarActions.available(for:in:isReady:busyTargetIDs:)`, then a spacer and Traffic (wired in Task 11). Check each symbol name exists in the SF Symbols version of the macOS 26 SDK before using it; a missing one renders blank with no warning. Actions on a target selection call `attach`, `mountAll`, `unmountAll`, `detach`; on an `.offered` selection, `attachOffered`; on a volume, `mount`/`unmount`, and Detach acts on its owner.
- Detail pane by selection: server, target (saved or offered), volume, orphan, or a `ContentUnavailableView`. With no servers at all: `ContentUnavailableView` with an Add Server menu button.
- Target detail: header (icon, title, IQN/NQN monospaced and middle-truncated, state line, capacity box when a session reports `byteCount`); the grid the spec lists; warnings (auto-attach failure, blank, unreadable, locked, `LoginItemBanner`, "no longer offered by this server"); a collapsed `DisclosureGroup("Connection")` holding what `SessionDetail` in `SessionsView.swift` showed — move that view's body here before deleting the file; Edit… bottom-trailing. For a saved target whose `chapUser` differs from its server's non-nil `chapUser`: the "Use These Credentials" offer, which calls `saveTarget(_:fromServer:)` with the record's `chapUser` cleared.
- Server detail: title, `host:port`, protocol; the state in words (count offered, or the failure with a Retry button); the initiator name (iSCSI) or host NQN (NVMe) from `DaemonInfo` with Copy, as `TargetEditor`'s Access section shows them; Edit… and Remove Server….
- Volume detail: name, mount point, file system, device node, a used/free `ProgressView` bar with figures from `URLResourceValues` (`volumeTotalCapacity`, `volumeAvailableCapacityForImportantUsage`) when mounted, Reveal in Finder.
- While `!model.isReady` and not `isAwaitingFirstRead`: a banner across the top of the detail area, "Setup needs attention", with an Open Setup button (wired in Task 10; until then it calls `openSettings()`).
- While `model.isReady && !model.serversAreEditable`: the same banner place says the background service is from an older version, so servers cannot be added or asked what they offer, with the same Open Setup button.
- `MainWindow` keeps, unchanged from today's: `.task { await model.refresh() }` now followed by `await model.discoverAll()`; the `didBecomeActive` refresh (which does **not** discover); the `lastError` alert; the pending-detach confirmation that `TargetsView` hosted. The Refresh command (⌘R) calls `refresh()` then `discoverAll()`.
- `navigationSplitViewColumnWidth(min: 200, ideal: 260, max: 360)`; window minimum stays 760 × 480.

- [ ] **Step 1: Move `TargetEditor`** to its file and delete nothing else yet; build (the files are picked up because `apps/project.yml` lists the `iSCSIApp` directory — regenerate the project locally with `SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate` to build, but **do not commit the `.pbxproj`** until Task 12).
- [ ] **Step 2: Build the window** in the files above; delete the four old files.
- [ ] **Step 3: Verify it builds** with the Task 7 command — expected: `BUILD SUCCEEDED`, and `grep -rn "TargetsView\|DiscoveryView\|SessionsView\|SidebarRow" apps/iSCSIApp` prints nothing.
- [ ] **Step 4: Run** `swift test --no-parallel` — expected: pass (`DiscoveryOffer` and its tests stay; the detail pane's credentials offer may use it).
- [ ] **Step 5: Commit** — `git commit -m "Main window: servers, targets and volumes in a sidebar; actions in the toolbar"` (without `project.pbxproj`).

---

### Task 10: Server editor, Setup in Settings

**Files:**
- Create: `apps/iSCSIApp/Windows/ServerEditor.swift`, `apps/iSCSIApp/Settings/SetupSettingsView.swift`
- Modify: `apps/iSCSIApp/Settings/SettingsView.swift`, `apps/iSCSIApp/Client/AppModel.swift`, `apps/iSCSIApp/Menu/MenuBarLabel.swift`, `apps/iSCSIApp/Menu/MenuBarContent.swift`, `apps/iSCSIApp/Windows/MainWindow.swift`

**Interfaces:**
- Consumes: Tasks 8, 9.
- Produces:

```swift
struct ServerEditor: View { init(model: AppModel, server: ServerRecord?, nvme: Bool) }
enum SettingsTab: String { case general, setup; static let storageKey = "SettingsSelectedTab" }
// AppModel
@Published var wantsSetup = false     // MenuBarLabel opens Settings on the Setup tab and clears it
func showSetup()                      // sets the stored tab to .setup, then wantsSetup
```

Decisions:
- `ServerEditor` is a grouped `Form` sheet: Name (optional), Address, Port, `InterfacePicker`, and for iSCSI a CHAP user and a `SecureField` whose prompt is "Saved — type to replace" when `hasServerCHAPSecret`. A new server starts from `LastPortal.suggestedHost(nvme:)` and `LastPortal.port(nvme:)`. The address goes through `TargetPortal.host(typed:)` before saving.
- Add: save, then `discover`. If the ask fails, the sheet stays open showing the failure inline (orange, as `DiscoveryView` showed it), and the button becomes **Add Anyway**, which closes the sheet leaving the server saved; Cancel at that point removes the server just saved. If it succeeds the sheet closes and the server is expanded and selected.
- Edit: Address and Port are disabled, with a caption saying to detach its targets first, while any target of the server has an attachment. Save calls `saveServer`, then `discover`.
- Remove Server… (context menu and server detail): a confirmation dialog listing the saved targets by display name, "Remove Server and N Targets" as the destructive button; with no saved targets, "Remove Server".
- Settings gets a second tab, Setup (`checklist`), selected through `@AppStorage(SettingsTab.storageKey)`. `SetupSettingsView` is the body of today's `.setup` case in `MainWindow` moved whole: `SetupView`, the Remove iSCSI/NVMe/TCP Initiator… button with its `UninstallView` sheet and the quit-after-trash handling, and the Diagnostics disclosure. The tab scrolls; the Settings frame grows to fit it (the General tab keeps its fixed size).
- `MenuBarLabel` observes `wantsSetup` beside `wantsMainWindow` and calls `openSettings()` after `DockIcon.prepareForWindow()`.
- Setup opens by itself from exactly one place: where `MenuBarLabel` opens the main window. After `openWindow(id: "main")`, once the first setup check has reported (`!setup.reports.isEmpty && !setup.isWorking`) and `!model.isReady`, call `model.showSetup()`. If the check has not reported yet, wait for it once. This covers first run, a broken setup at an ordinary launch, and a login launch that ended by opening the window; a silent login launch opens nothing.
- The banner's Open Setup button and the menu bar drop-down's "Setup is not finished" line call `model.showSetup()`.

- [ ] **Step 1: Make the changes.**
- [ ] **Step 2: Verify it builds** — expected: `BUILD SUCCEEDED`.
- [ ] **Step 3: Commit** — `git commit -m "Server editor; Setup becomes a Settings pane that opens when it is needed"`

---

### Task 11: Traffic window

**Files:**
- Create: `apps/iSCSIApp/Windows/TrafficWindow.swift`
- Modify: `apps/iSCSIApp/iSCSIApp.swift`, `apps/iSCSIApp/Windows/MainToolbar.swift`, `apps/iSCSIApp/Menu/MenuBarContent.swift`, `apps/iSCSIApp/Settings/SettingsView.swift`, `apps/iSCSIApp/Settings/DockIcon.swift` (only if Step 2 shows it is needed)

**Interfaces:**
- Consumes: `TrafficPanel` (existing, in `TrafficChart.swift`), `model.traffic`.
- Produces: a scene `Window(String(localized: "Traffic"), id: "traffic")`.

Decisions:
- The scene: `.windowLevel(.floating)`, `.defaultLaunchBehavior(.suppressed)`, `.restorationBehavior(.disabled)`, `.windowResizability(.contentSize)`, default size about 420 × 260. Its content is `TrafficPanel` as the Sessions screen hosted it; when the Settings switch is off it shows a line saying so with a button that opens Settings.
- Opened from the toolbar's Traffic item (`chart.xyaxis.line`), a Window-menu command "Traffic" (⌘⇧T), and a line in the menu bar drop-down. Each calls `DockIcon.prepareForWindow()` first, as the main window's openers do.
- Settings wording: the Traffic chart switch's description drops "at the bottom of the Sessions screen" for "in the Traffic window"; the section title "Sessions" becomes "Traffic".

- [ ] **Step 1: Make the changes.**
- [ ] **Step 2: Read `DockIcon.swift`'s window tracking** and confirm a `Window` scene's `NSWindow` at floating level is counted by its "is any window open" test (it keys on `canBecomeMain` and miniaturization). If a floating window is excluded, include it, and say so in the commit message.
- [ ] **Step 3: Verify it builds** — expected: `BUILD SUCCEEDED`.
- [ ] **Step 4: Commit** — `git commit -m "Traffic chart in a floating window of its own"`

---

### Task 12: Strings, version, project file, docs

**Files:**
- Modify: `apps/iSCSIApp/Localizable.xcstrings`, `apps/project.yml`, `apps/iSCSIInitiator.xcodeproj/project.pbxproj`, `CLAUDE.md`, `README.md`, `docs/test-playbook.md`, `docs/open-questions.md`

- [ ] **Step 1: Strings.** Build once so Xcode extracts new keys, then give every new key an `es` and a `zh-Hans` value and remove keys whose only use was a deleted view. Check: `python3 -I - apps/iSCSIApp/Localizable.xcstrings` with a short script that prints every key lacking `es` or `zh-Hans` — expected: none.
- [ ] **Step 2: Version.** In `apps/project.yml`: `CURRENT_PROJECT_VERSION: "60"`. Leave `MARKETING_VERSION` alone; the release decides it.
- [ ] **Step 3: Regenerate the project** as `CLAUDE.md` requires: in a throwaway local clone named `iSCSI-NVMe-TCP`, with xcodegen 2.47.0 (`scripts/install-build-tools.sh`), `cd apps && SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate`; copy the `.pbxproj` back. `git diff --stat` on it should show only added and removed file references and the build number.
- [ ] **Step 4: Docs.**
  - `CLAUDE.md`: in Architecture, a bullet for servers (per account, in the daemon; identity is protocol, host, port; every saved target has one; discovery secrets in their own keychain service; `DaemonCapabilities.serversSinceBuild`), and the attach bullets updated for "attached means the device exists" and per-volume mount.
  - `README.md`: the description of the window, and a note that the screenshots in `docs/screenshots/` predate it until retaken on the VM.
  - `docs/test-playbook.md`: a new numbered section with the eight VM checks in the spec's Testing section, each with its expected result, all marked not yet run.
  - `docs/open-questions.md`: one item — what Finder's eject does to one volume of a several-volume disk — to be closed by the playbook run.
- [ ] **Step 5: Verify.** `swift test --no-parallel` — expected: pass. The Task 7 `xcodebuild` command — expected: `BUILD SUCCEEDED`. `for f in $(git ls-files '*.plist'); do plutil -lint "$f"; done` — expected: every line `OK`.
- [ ] **Step 6: Commit** — `git commit -m "Strings, build 60, regenerated project, docs for the new window"`

---

### Task 13: On the VMs

Needs the `iSCSINotary` profile and the two VMs (`docs/vm-setup.md`); see the project memory for reaching them over SSH and installing a test build.

- [ ] **Step 1:** `scripts/test-build.sh 60.1` — expected: a notarized app.
- [ ] **Step 2:** On the SIP-on VM, with 0.10.0 or a 59.x build installed and at least one saved target: check nothing is attached, install the build, and run the new playbook section in order. The first two checks (update keeps targets and creates servers; new app against the old daemon before Setup updates it) can only be run once per VM snapshot, so run them first.
- [ ] **Step 3:** Record each result in `docs/test-playbook.md`, with the build number and macOS version, as the existing entries do. Close or update the `docs/open-questions.md` item with what Finder's eject did.
- [ ] **Step 4:** Capture the window with `screencapture -l` on UTM's window from the host, and replace `docs/screenshots/attach.jpg` and `setup.jpg`.
- [ ] **Step 5: Commit** — `git commit -m "Test playbook: results for the new window on build 60.1"`
