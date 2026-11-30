# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A user-space iSCSI and NVMe/TCP initiator for macOS 26/27 on Apple Silicon.
macOS ships no initiator and the old open-source option is a dead kext, so the
iSCSI/TCP and NVMe/TCP protocol engines live in a Swift daemon and something
else turns the LUN (or namespace) into a block device. Two things follow from that split and explain most of the code:

- **DriverKit extensions cannot open sockets** (no BSD sockets, no
  Network.framework, any DriverKit SDK through 25.x). That is why there is a
  daemon at all.
- **The shipping block-device backend is FSKit + `hdiutil`**, not the driver.
  DiskImages2 is an opt-in alternative on macOS 27.

## Commands

### Swift package — protocol core, daemon, CLIs

```sh
swift test --no-parallel                  # what CI runs
```

**CI runs `--no-parallel` deliberately.** Several tests bound real durations —
`withDeadline` asserts a 100 ms deadline has fired 2 s later, the flush-policy
tests wait on a periodic timer. Saturating a 3-core runner does not make a
timeout wrong, it makes every continuation late, and those tests failed
deterministically in CI while passing locally every time. A parallel local run
is the lenient one; if a timing test is marginal, check it serially.

Coverage, and the two shields.io badge documents the README points at:

```sh
swift test --no-parallel --enable-code-coverage 2>&1 | tee /tmp/test.log
scripts/coverage-badges.sh /tmp/test.log /tmp/badges
```

CI force-pushes that output onto the orphan `badges` branch on main pushes
only. There is no third-party coverage service and no secret to keep alive.

### The app, the FSKit extension, the dext

```sh
cd apps && xcodegen generate && open iSCSIInitiator.xcodeproj
```

`apps/project.yml` is the source of truth; `iSCSIInitiator.xcodeproj/project.pbxproj`
is **generated and committed**, and CI regenerates it and fails on any diff. So
after touching `project.yml`, run `SWIFT_DETERMINISTIC_HASHING=1 xcodegen generate`
and commit the result. That check is the highest-value one in the repo: a
hand-patched `.pbxproj` once produced an app with no filesystem extension, from
a build that looked clean. The env var matters: without it, xcodegen orders
same-named build phases (two "Embed Dependencies" copy-files phases, one per
embed destination) by Swift's per-process-randomized `Dictionary` iteration,
so an unmodified `project.yml` can regenerate into a spuriously different
`.pbxproj` — and CI, which does set the env var, uses it as its baseline.
CI also pins xcodegen itself (2.47.0, in `scripts/install-build-tools.sh`,
which the release job uses for `create-dmg` too); regenerate with that
version, because a different xcodegen can rewrite the file just as well.

**Regenerate from a checkout directory named `iSCSI-NVMe-TCP`.** xcodegen
names the local package's `..` reference after the checkout's basename, and
CI's checkout is named after the repository, so a clone under any other name
(`iSCSI`, as clones made before the rename are) regenerates with a three-line
rename that CI flags as drift. Since the rename the committed project follows
the repository's name; before it, CI's checkout was `iSCSI`, and the first
dry run after the rename failed on exactly this. A symlink does not help;
xcodegen resolves it. When the clone has another name, regenerate in a
throwaway local clone named `iSCSI-NVMe-TCP` and copy the `.pbxproj` back —
the diff should then be exactly the lines you meant to change.

Two schemes. **iSCSI Initiator** is what ships (app + FSKit extension +
`iscsid` and `iscsictl` inside the bundle). **iSCSIDext-dev** builds the parked DriverKit
extension alone, for a SIP-off machine.

The app builds against the macOS 27 SDK with a macOS 26.0 deployment target,
so it still installs on 26. Anything newer than 26 must be availability-gated,
which the compiler enforces against this SDK. CI (`ci.yml`, `release.yml`)
runs on GitHub's `xcode-27` image with `DEVELOPER_DIR` pinned to Xcode 27.2,
and `scripts/release.sh` refuses any other SDK version. `FSKitSettingsLink`
still reaches `FSClient.openFileSystemExtensionsSettings()` by selector, which
dates from the 26-SDK build and is no longer required. Nothing in CI runs on
macOS 26, so 26 behaviour is checked on the 26.x test VM.

### Exercising the protocol without a NAS

```sh
swift run iscsi-target-sim --port 3260 --capacity-mib 1024 &
swift run iscsictl iscsi discover 127.0.0.1
swift run iscsictl iscsi verify 127.0.0.1 --target iqn.2026-08.me.herko.sim:lun0 --write  # DESTRUCTIVE
printf 'crash\n' | nc 127.0.0.1 3262      # target power loss with a dirty cache

# An EqualLogic-style group address: 3270 redirects every login to 3271.
swift run iscsi-target-sim --port 3271 --control-port 0 &
swift run iscsi-target-sim --port 3270 --control-port 0 --redirect-to 127.0.0.1:3271,1 &
swift run iscsictl iscsi verify 127.0.0.1 --port 3270 --target iqn.2026-08.me.herko.sim:lun0 --debug

swift run iscsi-target-sim --nvme --capacity-mib 1024 &        # NVMe/TCP on 4420
swift run iscsictl nvme discover 127.0.0.1
swift run iscsictl nvme verify 127.0.0.1 --subsystem nqn.2026-08.me.herko.sim:disk0 --write  # DESTRUCTIVE
```

Against the NAS (TrueNAS 27, `nvmet` on 4420), `iscsictl nvme
discover 192.168.20.1` is read-only; `verify --write` is not. The host NQN
both commands print is what goes in the subsystem's allowed-hosts list.

### The protocol packages

The engines are MacFabric packages of their own, each with its unit tests,
its integration suite against its own mock target, its ASan fuzz harness
(`scripts/fuzz.sh`) and its own CI:

- **FabricKit** — what both engines share: `ConnectionTransport`,
  `NetworkTransport` with interface pinning, `MemoryPipe`, CRC32C,
  `withDeadline`, the big-endian `Data` helpers, `BlockDeviceBackend`,
  `SessionPolicy`/`SessionError`/`SessionEvent`. Its `FabricTestSupport`
  product holds the mock targets' RAM disk, TCP listener and fault switches,
  plus `testPolicy()`, `eventually` and `ConnectGate`.
- **iSCSIKit** and **NVMeKit**, each re-exporting FabricKit (so `import
  iSCSIKit` still brings `SessionPolicy` and friends), with `iSCSIMockTarget`
  and `NVMeMockTarget` products that this repo's daemon tests and
  `iscsi-target-sim` use.

Versions are pinned twice, and both must move together. `Package.swift` takes
an up-to-next-minor range and `Package.resolved` pins it for `swift test`;
`apps/project.yml` names all three with `exactVersion`, because the app has no
committed `Package.resolved` and Xcode would otherwise build whatever is
newest. To ship a kit change: tag the kit (FabricKit first when it changed;
iSCSIKit and NVMeKit name the FabricKit range they need), then here
`swift package update`, the three `exactVersion` lines, and a regenerated
`.pbxproj`.

To change a kit and the app together, check the kit out beside this one and
`swift package edit iSCSIKit --path ../iSCSIKit` (in Xcode, drag the folder
into the project, which overrides the remote package). `swift package unedit`
before committing; a `.package(path:)` must never be committed here. Tests in
this repo still `@testable import` the kits, which works because SwiftPM builds
dependencies with testing enabled in debug — but anything internal they reach
is not API, and a kit release may move it.

### Releasing

Bump **both** `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in
`apps/project.yml`, then tag:

```sh
git tag v0.4.1 && git push origin v0.4.1
```

That is the whole release. `.github/workflows/release.yml` holds no build logic
— it runs `scripts/release.sh`, which archives, exports a Developer ID build,
notarizes and staples app and DMG, signs for Sparkle, creates the GitHub
release, and **only then** commits the appcast entry. Never commit a locally
generated `appcast.xml`: a feed that names a file before the file exists is a
failed download for everyone who checks in between. `docs/releasing.md` covers
the eight repository secrets.

For a test VM, `scripts/test-build.sh <N.k> [<commit>]` builds and notarizes
on this Mac: `release.sh --app-only` in a private clone, in a sandbox that keeps
the build from registering a second copy of the FSKit module here. It needs the
`iSCSINotary` notary profile; `docs/releasing.md` has the rest.

`scripts/release.sh --skip-notarize` exists for iterating on that script and
nothing else. Its output must never be installed anywhere — macOS behaves
differently around notarization, so an unnotarized build does not predict the
shipping one.

## Architecture

```
iscsictl / app / FSKit extension ──XPC──► iscsid (LaunchDaemon)
                                            │ iSCSIKit: PDU codec, negotiation,
                                            │ CHAP, CRC32C, session engine
                                            │ NVMeKit: NVMe/TCP PDUs, capsules,
                                            │ controller + queue actors
                                            └─ Network.framework ──TCP──► target
LUN ──► FSKit file ──hdiutil (DiskImages2 opt-in on 27)──► /dev/diskN   (Backend A, ships)
LUN ──► shared-memory ring ──► iSCSIDext virtual SCSI HBA       (Backend B, parked)
```

- **iSCSIKit is transport-free and side-effect-free on purpose.** No
  sockets of its own, no filesystem, no policy — that is what makes every path
  unit-testable and fuzzable, and what lets `MemoryPipe` stand in for TCP in
  tests. Keep new I/O out of it, and keep this app out of it too: an XPC
  model, a bundle identifier or a sentence for the user belongs in
  `InitiatorShared`, which is where 27 such files went when the engines moved
  out (2026-11-15).
- **NVMeKit is the NVMe/TCP twin of iSCSIKit** under the same rules. Both
  depend on FabricKit for the transport, CRC32C, `withDeadline`, the session
  policy and `BlockDeviceBackend`, and neither knows the other exists. An NVMe
  queue reports its close reasons as `NVMeConnectionError`, which
  `ISCSIError` words exactly as it does iSCSI's `ConnectionError`. The daemon tells the protocols
  apart by the target name's prefix — `nqn.` is NVMe — in `DaemonCore.login`
  and nowhere else; `TargetRecord.targetIQN` carries the NQN and `lun` the
  namespace ID, with **no stored discriminator** (a new non-optional key
  would make every existing `targets.json` undecodable). The host NQN is
  derived from the platform UUID in `HostIdentity` (here) through
  `NVMeHostIdentity` (NVMeKit); **never change that derivation**, on either
  side — TrueNAS allowed-hosts lists key on it, exactly the way the
  initiator-name change once broke the iSCSI ACLs.
- **`InitiatorShared` is what the app, the daemon, the extension and
  `iscsictl` share that is not protocol**: the XPC protocol and models,
  `ISCSIError`, `MountpointTag`, the mount and attach helpers, auto-attach,
  login-item policy, setup audit and the read cache. Also the main window's
  decisions as pure functions — `SidebarTree`, `ToolbarActions`,
  `DiskVolumes`, `UnmountOutcome`, `SetupAutoOpen` — because the app target
  has no tests and `swift test` reaches only the package.
- **`iSCSIDaemon` is the daemon core as a library**; `iscsid` is a thin
  XPC/launchd launcher on top, so the interesting logic is testable.
- **`iSCSIVolume` is the FSKit extension's data path without the FSKit** —
  `LUNStore`, `BackingStore`, `DaemonStore`, and with them read-modify-write,
  the chunk cache and the `ioLock` that pins cache-patch order to device order.
  It lives in the package rather than the Xcode target so `swift test` can
  reach it; what stays in the extension is what conforms to FSKit. Keep new
  FSKit types out of this target — that separation is what makes it testable.
- **`XPCModels` cross as `Codable` DTOs encoded to `Data`**, not
  NSSecureCoding. `ISCSIError` is one error domain, and sense bytes plus
  recovery text survive the XPC boundary intact.
- **`MountpointTag` is `sha256(portal|target|lun)` and is a compatibility
  contract** — changing how it is derived orphans every existing mount.
- **The bundle is `iSCSI Initiator.app`; people see `iSCSI/NVMe/TCP Initiator`.**
  A file name cannot hold a slash, so the name people see is `CFBundleName`
  (menu bar) and a localized `CFBundleDisplayName` in
  `en.lproj/InfoPlist.strings` (Dock, Finder), which macOS honours only while
  the plain value in `Info.plist` matches the file name. `SUBundleName` must
  stay free of slashes: Sparkle names its download directory after it, so one
  slash fails every update download and that build cannot update itself out of
  the fault. `release.sh` asserts it. A Dock tile saved before the rename keeps
  the old label, even across a Dock restart, because the Dock stores it in
  `com.apple.dock` and does not look again. That is not a build fault: removing
  the tile and adding it back shows the new name.
- **Targets and CHAP secrets are per account, and the daemon holds them.**
  `iscsid` picks `users/<uid>/targets.json` and a keychain service per uid from
  the XPC connection (`UserConfiguration`), so `KeychainStore` calls take a
  required `owner:`. Secrets need that as much as the list does: clients choose
  target ids. Do not move the list to `~/Library`; root must not use a path its
  caller controls. A machine-wide `targets.json` from an earlier release goes to
  the first ordinary account to use the daemon. That runs per message, never in
  `shouldAcceptNewConnection`: the code-signing requirement is enforced per
  message, so an accepted peer is not yet a verified one.
- **Servers are per account and in the daemon too.** `servers.json` sits
  beside `targets.json` and is kept the same way (`ServerStore`). A server's
  identity is (protocol, host compared without case, port), and
  `ServerMembership` is the one rule for which server a target belongs to;
  nothing on `TargetRecord` says so, which is why it gained no key. Every
  saved target has a server: the daemon makes the missing ones when it lists
  servers and when a target is saved at a new address, and that is the whole
  migration from 0.11. The protocol is stored on the server, since one with no
  targets has no name prefix to read it from. Discovery CHAP secrets are in a
  keychain service of their own, `service(for:)` plus `.discovery`: target ids
  are free text, so a prefix on the account name would leave a server's item
  nameable by a target id. The app never holds one: `discoverServer(id:)`
  resolves address, interface and secret in the daemon, and
  `saveTarget(_:fromServer:)` copies the server's secret to the new target
  there. `saveServer` refuses an edit onto another saved server's address
  instead of merging them, which would leave one discovery secret under an id
  nothing names, and any change of a saved server's protocol, which would
  leave its targets owned by nothing. An edit that moves a server rewrites
  its targets' host and port in the same turn, which changes their mount
  points, so it is refused while any of them is logged in; removing a server
  removes its targets and every secret, refused the same way, and refused
  as changed when the server was edited while it waited for them. The app
  sends no server call before `DaemonCapabilities.answersServers` holds
  (`serversSinceBuild`, 60): asking a daemon a method it lacks drops the
  connection and logs out every session. Against an older daemon it groups
  the saved targets into servers itself, read-only
  (`ServerMembership.standIns`, which also draws any target a failed server
  list misses, so none is hidden). That read-only mode is a safety net and
  normally unreachable: an older daemon is a version mismatch, which leaves
  Setup's background-service step unsatisfied, and the app reads no targets
  while setup is not ready, so the window shows no servers until Setup
  updates the service. A server is asked what it offers when the
  window opens, when one never asked is expanded, on Refresh and after its
  settings are saved — never on a timer or on coming to the front, and the
  answers stay in memory.
- **CHAP secrets live in the System keychain, and must.** The data-protection
  keychain (`kSecUseDataProtectionKeychain`) is served by `secd`, a per-user
  agent; `iscsid` is a system-domain LaunchDaemon with no such service in its
  bootstrap namespace, so every call returns `-25291` and no secret was ever
  stored. Naming a file keychain costs one deprecation warning on
  `SecKeychainOpen`, which is deliberate — see `KeychainStore.swift`.
- **`iscsictl` ships in the bundle, without what writes to a target directly.**
  `wipe`, both `write-bench`s and `--write` on both `verify`s connect straight
  from the CLI, so the daemon's one-writer check never sees them. They compile
  only under `ISCSICTL_DESTRUCTIVE`, which `Package.swift` defines and the Xcode
  target does not, so `swift run` keeps them and the safe build is the default.
  `release.sh` asserts that, and the signing identifier the daemon's allowlist
  matches on: a tool gets one from an Info.plist embedded in the binary, and
  `PRODUCT_BUNDLE_IDENTIFIER` alone does nothing. `nvme add`, `remove`, `attach` and
  `detach` do ship: they go through the daemon and `mount -F`, as the logged-in
  account and never root (`docs/iscsictl-nvme.md`). Setup offers a link at
  `/usr/local/bin/iscsictl` (`CommandLineTool`), its one optional step:
  `isOptional` keeps it out of `isReady` and `needsAttention`, so out of the
  window's Setup banner, the menu bar icon's warning and Setup opening by
  itself. It goes through an
  administrator prompt and not the daemon, which would let any account change a
  system directory through root.
- **Mutual CHAP is implemented but switched off** at `CHAP.mutualIsOffered`.
  The blocker is target-side; `docs/open-questions.md` item 3a has the evidence.
- **The attach path is unprivileged and lives in the app, not the daemon.**
  `mount -F` resolves the FSKit module through the user's `fskit_agent`; a root
  daemon's lookup goes to `fskitd`, which holds no third-party modules. Mount
  and Unmount of one volume live there too, as the logged-in account:
  `diskutil mount` (unlocking a locked APFS volume first with its saved
  password, then the `noatime` remount) and `diskutil unmount`, never forced.
- **Attached means the device exists** (`Attachment.isAttached`, a device
  and nothing more). A disk with every volume unmounted is still attached, for
  the sidebar, auto-attach, the update guard and the menu bar alike. Volumes
  are read from `diskutil list -plist` and `apfs list -plist` (`DiskVolumes`),
  following an APFS container to its synthesized disk. A listing that cannot
  be read, or has no answer for the disk, is no answer: `diskutil list`
  now and then exits 0 listing no disks at all. The app then keeps the last
  list or lists what `hdiutil` reports mounted, since an empty one would say
  nothing is mounted. **A volume going away detaches nothing by itself**: on an unmount
  notification the app asks `hdiutil info -plist` whether the image is still
  listed. Gone — a Finder eject of a disk image — takes the layers beneath it
  down as before, forced case included; still there changes only the volume
  list. Only a parsed answer that omits the image means gone: a probe that
  failed, exited non-zero or printed nothing readable counts as still
  attached, because a session kept by mistake is one Detach away and a disk
  detached by mistake is not. Finder can unmount before `hdiutil` lets go, so
  after an unmount that left the image listed the app looks again 1 s and
  3 s after the notification — two probes, not a timer — and any Detach the
  user starts cancels that look, so a refused Detach ends at the Force Eject
  question, not at the look's automatic force (one narrower path to a force
  remains: `docs/open-questions.md` item 18a). A disk that goes with no
  notification to start that (every volume unmounted, then an eject in Disk
  Utility or `hdiutil detach`), or after the last look, is caught by the
  next `reconcile`, on return to the front (`UnnoticedEject`): only for an
  attachment the list had a device for, when `hdiutil` answered without the
  image and the device node is gone, never for a raw device or with an
  attach, detach or other operation under way on it.
- **The main window is Disk Utility's shape** (since build 60): servers,
  targets and volumes in a sidebar outline, the selection's detail beside it,
  Attach, Mount, Unmount and Detach in the toolbar. The views draw
  `SidebarTree` and ask `ToolbarActions`, and every entry point — toolbar,
  context menu, the sidebar's ⏏, the orphan pane — goes through that one
  rule. **Setup readiness gates Attach alone**: Detach, Unmount and Mount stay
  available while setup is not ready, because they are local and they are the
  way out when setup is broken (the design said otherwise; `ToolbarActions`
  records why it changed). **Mount on a saved target with no disk attaches
  it**, since attaching mounts its volumes: one button does both, so it is
  offered wherever Attach would mount something (not for a target saved as a
  raw device, not for an offered row) and there it does wait on setup. Setup is a tab in Settings, and it opens by itself
  when the main window appears with setup not ready. `MainWindow` decides
  that, once per appearance (`SetupAutoOpen.Tracker`), because every way of
  showing the window passes through it appearing — a launch, a Dock reopen,
  the drop-down's item, the login run's URL — and a check that finishes after
  the user closed Setup must not reopen it. The traffic chart is a floating
  window of its own.
- **A target can be attached as a raw device** (`TargetRecord.attachAsRawDevice`,
  optional like every key added since 0.3.9): `hdiutil attach -nomount`
  whatever the disk holds, always `hdiutil` and never DiskImages2, no unlock
  and no `noatime` remount. It is for virtual machines, which open
  `/dev/rdiskN` as the attaching account without root. The eject handler
  ignores it, since nothing it mounted can be ejected, and `hdiutil detach`
  refuses while a guest holds the device open.
- **Writes default to Force Unit Access.** FSKit delivers no barrier signal, and
  an acknowledged write in a volatile target cache is a lie APFS acts on. Per
  target this can be relaxed to a 1–60 s timer or never; the interval bounds how
  stale the disk can be after a target power cut, not whether it survives intact.
- **The attach engine and the extension's I/O mode go together** (issue #4,
  `docs/open-questions.md` items 16-17). `hdiutil` is the default. With
  `defaults write me.herko.iSCSIInitiator ImageAttachEngine diskimages2`, on
  macOS 27 only, the app attaches with DiskImages2 instead: `diskutil image
  attach`, or `DiskImages2Attach` when a 4Kn LUN needs a 4096-byte block
  size. DiskImages2 reads `lun0.img` concurrently. The app then adds
  `engine=diskimages2` to the mount URL, and the extension answers reads
  asynchronously and grants the kernel write-through caching for `lun0.img`
  (`VolumeIOOptions`). Without that grant, DiskImages2's page cache holds
  acknowledged writes. It was the 27 default until a FreeBSD guest booting
  from a DiskImages2 volume panicked on a 10 s disk timeout; until that is
  explained it stays opt-in. Under that VM's load, and under heavy mixed
  load, it holds single requests for seconds before they reach the
  extension, so it is not for VM disks. Answering writes asynchronously
  made that stall happen in every mixed run, so concurrent writes were
  tried and not adopted.
- **Slow I/O is logged where it happens.** A write or flush in the extension
  that takes at least a second is logged with its time waiting for `ioLock`
  and in the daemon, and the summary line carries `slowWrites=` and
  `longestWrite=`. A slow read is logged at three points: in the store, with
  its time in daemon round trips; per daemon round trip; and at the FSKit
  handler, from handover to reply. The summary carries `slowReads=`,
  `longestRead=` and `longestFetch=`. In the daemon, any read, write or flush
  that takes at least a second is logged with how many others were in flight
  on its session, and logout logs each session's slow count, longest
  operation and peak in flight. When the app waits seconds and none of these
  fire, the time was spent above the extension.
- **Backend B is behind `ISCSI_BACKEND_B` and ships in nothing.**
  `swift build -Xswiftc -DISCSI_BACKEND_B` turns it back on. It is parked on two
  Apple-side blockers: an APFS wedge that reproduces with iSCSI removed
  entirely, and approval-gated DriverKit family entitlements that make every
  Developer ID export fail. It is kept because the reconnaissance is expensive
  and correct — treat everything in `docs/architecture.md` about it as findings,
  not as current behaviour.

## Invariants CI enforces, and why

Beyond the xcodegen drift check, `.github/workflows/ci.yml` asserts things that
are silent at build time and expensive at runtime:

- **Exactly one `me.herko.iSCSIInitiator.daemon.plist` in the tree.**
  SMAppService resolves a daemon by plist *filename*, so a second copy is not
  redundancy — it is an ambiguity that surfaces as "approved but nothing happens".
- **The plist's `Label` equals its filename minus `.plist`, and it uses
  `BundleProgram`.** A mismatched Label registers a service that can never be
  looked up again, including by `unregister()`, leaving the user a root daemon
  they cannot remove.
- **Every `.plist` in the repo parses.**

## Testing on real machines

Two VMs, and which one answers a question matters (`docs/vm-setup.md`):

- **SIP on, no Xcode, no Apple ID** — the end-user acceptance rig. The only
  place that can answer anything about consent, entitlements or Gatekeeper.
  Keep it clean.
- **SIP off** — the fast loop for the daemon, XPC and the setup machine's own
  logic. It cannot answer consent questions (self-asserted entitlements pass
  there) and its FSKit view is not trustworthy.

Nothing gets installed or registered on the development host itself.

Logs, by subsystem — `me.herko.iSCSIInitiator` (daemon),
`me.herko.iSCSIInitiator.app`, `me.herko.iSCSIInitiator.fsext`:

```sh
/usr/bin/log stream --info --debug --predicate 'subsystem BEGINSWITH "me.herko.iSCSIInitiator"'
```

Use `/usr/bin/log` explicitly; `log` is often a shell function in this
environment. `--info --debug` is what surfaces these, not `--level`.

## Where the knowledge lives

The docs are the memory of what was tried and what it cost; several record
retracted conclusions on purpose. Read before planning:

- `docs/open-questions.md` — the live list of what is untested, unexplained, or
  deferred, ordered by what a failure would cost. Start here.
- `docs/architecture.md` — the two backends, the storage-stack contract lessons,
  the flush gap, the APFS wedge investigation.
- `docs/backend-a-fskit-notes.md` — how the shipping backend behaves on both OS
  versions, including the macOS 26.x FSKit enablement-switch bug and the
  consented workaround.
- `docs/security-review-2026-11.md` — an external review's findings: what was
  fixed, what is still open, and two recommendations that were wrong (S-06,
  S-15) and must not be applied.
- `docs/daemon-registration.md`, `docs/resilience.md`, `docs/performance.md`,
  `docs/test-playbook.md`, `docs/releasing.md`.
