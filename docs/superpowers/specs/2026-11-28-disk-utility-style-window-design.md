# Disk Utility-style main window — design

Draft for approval, 2026-11-28. Lines marked **(call)** were filled in by the
author of this document, not decided by the user, and are the first things to
check.

## Intent

The current window works but does not feel like a Mac app: a sidebar of four
screens (Targets, Discover, Sessions, Setup), each a form or a list. The user
wants the app to follow system conventions, and has chosen Disk Utility as the
model: storage in a sidebar outline, details on the right, actions in the
toolbar.

## Goals

- One main window: an outline of servers, targets and volumes on the left,
  details of the selection on the right, Attach / Mount / Unmount / Detach in
  the toolbar.
- A saved **server** that lists what it offers, replacing the Discover screen.
- Mount and Unmount per volume, separate from Attach and Detach.
- Setup moves to a Settings pane and opens by itself when it needs attention.
- The traffic chart moves to a floating window.
- The menu bar icon and its drop-down stay.
- Nobody re-adds anything after updating: existing targets, secrets and mounts
  carry over.

## Non-goals

- `iscsictl` commands for servers. The daemon side makes them possible later.
- Disk Utility's own functions (erase, partition, first aid).
- Any change to the attach engines, the FSKit extension, or the data path.
- Persisting discovery results, or discovering on a timer.
- Mutual CHAP, which stays switched off.

## Anti-goals

- A change to how `MountpointTag` is derived, or a new non-optional key in
  `targets.json`.
- The app reading a secret back from the daemon.
- A new XPC method asked of a daemon that does not have it (see Constraints).
- Network traffic nobody asked for: discovery when the app merely comes to the
  front, or on a timer.

## Constraints found in the code

- **New XPC methods must be capability-gated.** Asking a daemon a method its
  interface lacks drops the connection and logs out every session
  (`DaemonCapabilities.swift`). After an update the app is new and the daemon
  is old until Setup reinstalls it.
- **Clients choose ids.** Keychain items are keyed by a client-supplied id per
  account, so a server's secret must live in a namespace a target id cannot
  reach, and the reverse.
- **Login resolves credentials from the saved record**, never from the caller
  (`TargetStore.record(host:port:targetIQN:lun:)`). A target must be saved
  before it can be attached.
- **Any volume going away detaches the whole attachment today**
  (`AttachmentManager.volumeDisappeared`), and "attached" currently means a
  device plus at least one mounted volume (`Attachment.isFullyAttached`). Both
  are incompatible with an unmounted volume on an attached disk.
- **The attach path runs in the app as the logged-in account.** Mount and
  unmount of volumes do too.
- New strings go in `Localizable.xcstrings` with Spanish and Simplified
  Chinese. New files under `apps/` mean a regenerated `.pbxproj`, under the
  rules in `CLAUDE.md` (pinned xcodegen, deterministic hashing, checkout named
  `iSCSI-NVMe-TCP`).
- The Dock icon can be set to show only while a window is open (`DockIcon`).
  The Settings window and the new traffic window count as windows for that.

## Approaches

Where servers are stored was the one real choice.

1. **In the daemon, beside the targets — chosen by the user.** A per-account
   `servers.json`, new XPC calls, the discovery secret in the System keychain
   under the same per-account rules as target secrets. Costs daemon and XPC
   work and a capability gate. Keeps one place and one rule for configuration
   and secrets, and leaves the CLI able to use servers later.
2. **In the app only.** Preferences plus the login keychain. Less work, but
   two keychains under two rules, invisible to the CLI, and against the
   project rule that the daemon holds per-account configuration.
3. **No stored servers; group saved targets by address.** Ruled out: a server
   with nothing saved under it, and its discovery credentials, would have
   nowhere to live.

The window itself is SwiftUI, as the rest of the app is: `NavigationSplitView`,
a sidebar `List` with disclosure rows, and `.toolbar`. **(call)** An AppKit
`NSOutlineView` was not considered necessary.

## Design

### The window

```
┌───────────────────────┬──────────────────────────────────────────────┐
│ iSCSI                 │ ◧   Attach  Mount  Unmount  Detach   Traffic │
│ ⌄ nas.local           ├──────────────────────────────────────────────┤
│   ⌄ Photos archive  ⏏ │  ▣  Photos archive                 [ 2 TB ]  │
│       Photos          │     iqn.2005-10.org.freenas.ctl:photos       │
│       Scratch  (gray) │     Attached · disk7                         │
│     vm-scratch (gray) │ ───────────────────────────────────────────  │
│ › backup.lan        ⚠ │  Address:  nas.local:3260    LUN:        0   │
│ NVMe/TCP              │  Network:  en18              Writes:   FUA   │
│ ⌄ 192.168.20.1        │  At login: Yes               Cache:    Off   │
│     disk0             │  Sign-in:  CHAP (backup)                     │
│ [+ ▾]                 │                                    [Edit…]   │
└───────────────────────┴──────────────────────────────────────────────┘
```

### Sidebar

Three levels: server → target → volume.

- **Headings** `iSCSI` and `NVMe/TCP`. **(call)** A heading shows only when it
  has a server. With no servers at all the detail area shows an empty state
  with an Add Server button.
- **Server row**: name (the display name, else the address). A spinner while
  it is being asked; a warning mark when the last ask failed, with the reason
  as its tooltip and in the detail pane.
- **Target row**: gray when not attached, normal type when attached (user's
  rule). A spinner while an operation is in flight, a warning mark for an
  auto-attach failure, and an eject button on the trailing edge while
  attached, as in Disk Utility. The title is the saved name, else the part of
  the IQN or NQN after the last colon.
  - **(call)** One row per saved record, so a target saved with two LUNs shows
    twice, each with its LUN in the title. A target that is offered but not
    saved shows once.
  - **(call)** A saved target the server no longer offers still shows; its
    detail pane says so. Only when the server answered — a server that could
    not be reached proves nothing.
- **Volume row**: under an attached target, one row per mountable volume on
  its disk, gray when unmounted, with a lock mark when locked. A raw-device
  target has no volume rows.
- **Other Attached Disks**: **(call)** a third heading, shown only while the
  app has mounts no saved target accounts for (today's orphans). Detach is the
  only action.
- **+ menu** at the foot of the sidebar: Add iSCSI Server…, Add NVMe/TCP
  Server…, **(call)** Add Target Manually… (for a target a server does not
  list; today's manual add). The same three in the File menu.
- **Context menus**: server — Refresh, Edit Server…, Remove Server…; target —
  the toolbar actions, Attach as a Raw Device (unsaved targets), Reveal in
  Finder, Edit…, Remove…; volume — Mount / Unmount, Reveal in Finder.
- **(call)** Which servers are expanded is remembered across launches.

### When a server is asked what it offers

**(call)** When the main window opens, when a server with no answer yet is
expanded, on Refresh (⌘R, and the server's context menu), and after its
settings are saved. Never on a timer, and not when the app merely comes to
the front. Answers are kept in memory only. Saved targets show at once, before
and regardless of the answer.

### Adding and editing a server

A sheet: Name (optional), Address, Port, network interface, and for iSCSI the
optional discovery CHAP user and secret — the fields of today's Discover
screen, with its remembered last portal. **(call)** Add asks the server first;
if that fails the error shows inline with the fields still there, and an Add
Anyway button saves it regardless.

**(call)** Editing a server's address or port moves its saved targets with it:
the daemon rewrites their host and port in the same turn, so they stay under
it. That changes those targets' mount points (the tag hashes the portal, and
its derivation is untouched), so the daemon refuses the change while it holds
a session to any of them, and the sheet shows the two fields disabled, with
the reason, while any is attached. This is the case of a NAS that changed
address, which today means editing every target.

Remove Server (decided by the user) removes its saved targets and their secrets with it,
after a confirmation that names them, and is refused while any of them is
attached. A server whose targets stayed behind would simply reappear, since
every saved target belongs to a server (below).

### Detail pane

- **Server**: name, address and port, protocol, how many targets it offers or
  why it could not be asked (with Retry), this Mac's initiator name or host
  NQN with a Copy button, and Edit….
- **Target**: a header in Disk Utility's manner — icon, name, IQN or NQN, a
  state line, and the capacity in a box at the right when known. Below it a
  grid: address, LUN or namespace ID, device node (`/dev/diskN`; for a raw
  device also `/dev/rdiskN`), network interface, write safety, local cache,
  attach at login, sign-in. While attached, **(call)** the connection facts
  the Sessions screen showed (negotiated parameters, write cache, recoveries,
  interface in use) in a collapsed "Connection" group. The warnings today's
  target row carries (auto-attach failure, blank disk, unreadable disk, locked
  volumes, the login-item banner) show here. **Edit…** opens the existing
  target editor as a sheet, unchanged in what it edits.
  - An unsaved target shows what the server reported. Attach saves it with
    defaults and attaches it; Edit… opens the editor pre-filled, and saving
    there is what saves it. Either way it inherits the server's interface
    choice and discovery credentials, as Add on the Discover screen does
    today.
  - **(call)** The "saved with other credentials than the server's — Use These
    Credentials" offer from the Discover screen moves here.
- **Volume**: name, mount point, file system, a used/free bar and figures when
  mounted, device node, and Reveal in Finder.
- **Nothing selected**: a placeholder.

### Toolbar

Attach, Mount, Unmount, Detach, labelled. Each is enabled only when it
applies to the selection, and all are disabled while setup is not ready.

| Selection | Attach | Mount | Unmount | Detach |
|---|---|---|---|---|
| Server | – | – | – | – |
| Target, not attached | ✓ | – | – | – |
| Target, attached | – | if any volume is unmounted: all | if any is mounted: all | ✓ |
| Target, attached raw | – | – | – | ✓ |
| Volume, unmounted | – | ✓ | – | ✓ (its target) |
| Volume, mounted | – | – | ✓ | ✓ (its target) |
| Other attached disk | – | – | – | ✓ |

**(call)** Mount and Unmount on a target act on all its volumes, as they do on
a disk in Disk Utility. **(call)** A Traffic button at the trailing end opens
the traffic window; also in the Window menu and the menu bar drop-down.

### Attach, mount, unmount, detach

- **Attach** is what it is today: log in, create the disk, mount its volumes
  (or none, for a raw device). **(call)** Every attach mounts everything;
  which volumes were unmounted last time is not remembered.
- **Unmount** runs `diskutil unmount` on the volume, as the logged-in account.
  The disk and the session stay. A volume in use is refused and the app says
  so; **(call)** no forced unmount is offered.
- **Mount** runs `diskutil mount`. A locked APFS volume asks for its password
  through the existing unlock path (`EncryptedVolumePassword`,
  `LockedAPFSVolumes`), and mounted volumes get the existing `noatime`
  remount.
- **Detach** is what it is today, including the question before detaching
  while a volume is mounted and the separate question before forcing.
- **"Attached" becomes "the device exists."** An attachment whose volumes are
  all unmounted is still attached: for the sidebar, for auto-attach (which
  must not retry it), for the update guard, and for the menu bar icon and
  drop-down. Every reader of `Attachment.isFullyAttached` is in scope. The
  app already finds its attachments after a relaunch by the FSKit mount, not
  by the volumes, so an all-unmounted disk is found again.
- **A volume going away no longer detaches by itself.** On an unmount
  notification the app looks at whether the disk is still attached. If the
  disk is gone — which is what ejecting in Finder does to a disk image — it
  takes down the layers underneath, exactly as today, forced-detach case
  included. If the disk is still there, only the volume list changes.
  **To verify on the VM:** what Finder's eject does to one volume of a disk
  that has several. The rule above gives a sensible result either way.
- **Volumes are listed** from `diskutil` for the attachment's device,
  following an APFS container to its synthesized disk, and showing only
  mountable volumes, never containers or partition-map entries. Refreshed on
  the workspace's mount and unmount notifications and on every refresh.

### Servers in the daemon

- **`ServerRecord`** (in `InitiatorShared`, crossing XPC as a `Codable` DTO
  like `TargetRecord`): id, optional display name, host, port, protocol,
  optional discovery CHAP user, optional interface and fallback. The protocol
  is stored here — a server with no targets has no name prefix to read it
  from — and `TargetRecord` gains no key.
- **`servers.json`** per account beside `targets.json`, with the same
  permissions, corrupt-file quarantine and stale-cache protection as
  `TargetStore`.
- **A server's identity is (protocol, host compared without case, port).** A
  target belongs to the server with its host and port and its protocol;
  nothing is stored on the target to say so. **(call)** One function in
  `InitiatorShared` decides whether a target belongs to a server, with the
  same host comparison `TargetStore.isSameTarget` uses, and both the daemon
  and the app's old-daemon grouping call it. Listing servers may write the
  file.
- **Every saved target has a server.** The daemon creates the missing one when
  it lists servers and when a target is saved to an address no server has.
  That is the whole migration: the first list after updating writes one
  server per distinct address among the existing targets.
  **(call)** A server made this way gets the address as its name, its targets'
  interface choice when they all agree, and **no discovery credentials** —
  target secrets are not copied to it. If the device needs credentials to
  list its targets, the row shows the warning until they are entered in Edit
  Server; the saved targets show and attach regardless.
- **New XPC calls**: list, save and delete servers; set, delete and test for
  a server's discovery secret; discover by server id, where the daemon
  resolves address, interface and credentials from the stored record; and
  save a target from a server, where the daemon copies the server's discovery
  secret to the new target so the app never holds it. Deleting a server
  deletes its targets and all the secrets in one turn, and is refused while
  the daemon holds a session to any of them.
- **Secrets** for servers sit in the same per-account keychain service as
  target secrets, under an account name a target id cannot produce and that
  cannot produce a target's.
- **Remove all data** and the other-accounts check cover `servers.json` and
  server secrets.
- **Capability gate**: one new constant in `DaemonCapabilities` for the build
  that first answers these calls. Against an older daemon the app
  **(call)** groups saved targets into servers itself, read-only: attach,
  mount, unmount, detach and target editing work through the calls that
  daemon has; adding and editing servers and listing offered targets are
  unavailable, and the window says the background service needs updating,
  with a button to Setup. *As built:* this read-only mode is a safety net,
  normally unreachable — against a build-59 daemon the version mismatch
  leaves Setup's background-service step unsatisfied and the app reads no
  targets while setup is not ready, so the window shows no servers (attached
  disks under Other Attached Disks) with the Setup banner, and Setup opens,
  until the service is updated.

### Setup in Settings

- A **Setup** tab in Settings holding today's Setup screen whole: the steps,
  Diagnostics, and Remove iSCSI/NVMe/TCP Initiator… (its sheet on the
  Settings window).
- **It opens by itself** — Settings, on that tab — whenever the main window
  is shown and setup is not ready, which covers first run. **(call)** A login
  launch that attaches everything stays silent as today; if that launch ends
  by opening the main window with warnings and setup is the reason, Setup
  opens with it.
- While setup is not ready the main window shows a banner saying so with an
  Open Setup button, in place of today's "!" in the sidebar. The menu bar
  drop-down's "Setup is not finished" leads to the same tab.

### Traffic window

A small floating window holding the existing chart, opened from the toolbar,
the Window menu and the menu bar drop-down. Not restored at launch. The
existing Settings switch and interval keep working; their wording loses "at
the bottom of the Sessions screen".

### What goes away

`DiscoveryView`, `SessionsView`, the list half of `TargetsView` (the target
editor stays), the four-section sidebar, and the landing-section logic. The
Refresh command stays.

## Testing

- Daemon: `ServerStore`, the every-target-has-a-server rule, cascade delete
  and its refusal, the secret namespace, discover-by-id, remove-all-data —
  in the existing integration suites' style, against the mock targets.
- Shared, as pure functions in `InitiatorShared` so `swift test` reaches them
  (the way `DiscoveryOffer` is): building the sidebar tree from servers,
  targets, discovery answers, attachments and volumes; which toolbar actions
  apply to a selection; parsing `diskutil` output into volumes; the
  capability gate.
- On the VMs, new `docs/test-playbook.md` entries: updating over 0.10/0.11
  with saved targets (nothing lost, servers appear); new app against the old
  daemon; unmount then mount; Finder eject of a one-volume and a
  several-volume disk; a locked volume; a raw device; Setup opening on first
  run on the SIP-on VM; the traffic window with the Dock icon off.

## Left to the builder

- Symbols, spacing, exact wording, and the look of the detail grid, within
  what Disk Utility does.
- Names and signatures of the new types and XPC methods; how the keychain
  namespace is spelled.
- How the pure tree and action functions are shaped, and file layout.
- Whether volumes are listed with `diskutil list -plist` and `info -plist`
  or with DiskArbitration.
- The order of work. A natural one: daemon servers; shared tree and volume
  parsing; the window; mount and unmount with the eject change; Settings and
  the traffic window; removal of the old screens, strings, docs.
- Updating `README`, `CLAUDE.md` and the screenshots in `docs/`.
