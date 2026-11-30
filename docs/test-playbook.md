# Test playbook

Four layers, from pure logic up to a mounted disk under fault injection.

**Since 2026-11-15 the protocol engines are packages of their own**:
[FabricKit](https://github.com/MacFabric/FabricKit),
[iSCSIKit](https://github.com/MacFabric/iSCSIKit) and
[NVMeKit](https://github.com/MacFabric/NVMeKit). Layers 1 and 2 for the
engines, and the fuzz harnesses, run there; the test names below are theirs.
This repository's `swift test` runs `InitiatorSharedTests`, `iscsictlTests`
and the daemon, volume and XPC suites in `IntegrationTests`.

## Layer 1 — unit (`iSCSIKitTests` and `NVMeKitTests`, runs anywhere)

- PDU golden byte vectors + encode/decode round-trips for every PDU type.
- Framing: byte-at-a-time feed, multi-PDU chunks, digest round-trips, header
  and data digest **corruption detection**, oversized-segment rejection, AHS
  passthrough, padding.
- CRC32C against RFC 7143 test vectors.
- Negotiation matrix: ImmediateData×InitialR2T (all four), MRDSL asymmetry,
  burst-length boundaries (incl. FirstBurst>MaxBurst rejection), digest
  selection, ERL negotiate-down, absent-key defaults, Reject/NotUnderstood.
- CHAP forward + mutual, hex/base64/decimal codecs, vectors vs Python hashlib.
- Login state machine: None + CHAP happy paths, redirect, reject status,
  StatSN regression, C-bit continuation both directions, TSIH rules.
- Serial (RFC 1982) arithmetic incl. wraparound.

Run, in iSCSIKit: `swift test --filter iSCSIKitTests`

## Layer 2 — protocol integration vs scriptable MockTarget (43 tests)

The `MockTarget` speaks real iSCSI over `MemoryPipe` (in-memory) or a real TCP
socket (`MockTargetServer`), with 20+ switchable faults.

- **Happy paths**: login/inquiry/logout, read/write round-trips, large writes
  exercising immediate+unsolicited+R2T bursts, solicited-only path, digests on,
  READ CAPACITY, SYNCHRONIZE CACHE, NOP ping + target-initiated ping echo,
  CHAP + mutual CHAP, discovery (incl. C-bit continuation), concurrent tasks.
- **Hostile scripts**: login reject/redirect/wrong-target; StatSN jump and
  duplicate; Data/Header digest corruption (caught → connection dies, *never*
  returns corrupt bytes) with a control test showing why digests matter;
  unexpected R2T on read; oversized Data-In; Reject-per-task; CHECK CONDITION
  with sense; command stall + auto-abort on cancel; LUN RESET; write stall
  after R2T; frozen command window; mid-read drop; abrupt drop fails all
  in-flight ops (no hangs).
- **Session recovery (ERL0)**: recover after target drop, data survives target
  reboot, recovery exhaustion surfaces, keepalive detects a dead-but-connected
  peer, logout stops recovery, CHAP re-runs on recovery, bounded retry.

  No longer MockTarget-only: on 2026-08-17 a real connection to the NAS dropped
  mid-soak (`POSIXErrorCode 60`) and recovery reconnected in ~12 s over two
  attempts, unprompted. It also exposed that the extension's fixed 30 s call
  timeout was unaware of recovery and gave up 330 ms before it succeeded, failing
  the caller's I/O for a session that was about to be fine — item 8a in
  `docs/open-questions.md`, where the 100 s timeout that replaced it is
  described.
- **Real TCP loopback**: login/write/flush/read/verify with CRC32C over an
  actual socket; discovery; session recovery — validates `NetworkTransport`.

Run: `swift test --filter IntegrationTests`

## Layer 3 — end-to-end on real hardware (needs a NAS; Phase 4+)

- `iscsictl iscsi discover <nas>` then `iscsictl iscsi verify <nas> --target <iqn> --write`
  against a **scratch LUN** for an on-the-wire login + read/write/verify.
- Capture with Wireshark's iSCSI dissector; assert clean dissection and that
  APFS barriers become SYNCHRONIZE CACHE / FUA on the wire.
- `fio --verify=crc32c` across block sizes and queue depths once a block device
  is mounted (Backend A / B).
- Fault injection with `dnctl`/`pfctl` on port 3260 (latency, loss, black-hole
  then heal) under sustained load — see `scripts/fault-inject.sh` (Phase 7).
- Crash consistency: cut transport mid-write, reconnect, `diskutil
  verifyVolume` / `fsck_apfs -n`.

## Layer 4 — soak / performance (Phase 7)

Multi-hour `fio` soak with periodic fault injection; track daemon RSS (leaks),
dext health, latency percentiles; lifecycle churn (login/logout, dext
activate/teardown cycles).

Two scripts carry this today, and they answer different questions:

- `scripts/readahead-soak.py <lun0.img> --seconds N --block-kib {256,1024}` —
  every read verified against a per-(block, generation) pattern, with writes and
  seeks interleaved so invalidation and coherence are under test rather than
  assumed. Destructive: it writes at 12–14 GiB of the LUN, so point it at a
  scratch target. `--block-kib 1024` is the only way to exercise multi-command
  splitting against hardware that completes out of order.
- A pure sequential read pass (read-only, `F_NOCACHE`) — the soak is ~21% writes
  and ~17% seeks, which pins the readahead depth controller near its floor, so
  it can never exercise deep speculation. Only an unbroken stream drives the cap
  to its ceiling.

**Read the extension's counters, not just the script's output.** `cap=` and
`settled=Nused/Mwasted` in the CLOSE summary are what make the depth controller
observable; a soak that never moves `cap` is not testing it. Query with
`/usr/bin/log show --predicate 'subsystem == "me.herko.iSCSIInitiator.fsext"'
--info --debug` — spelled absolutely, because a `log` shell function shadows it
and returns nothing at all.

**One run per setting measures the array, not the setting.** Throughput on this
target moved 2.4x day over day and 48% within a morning at fixed settings.
Interleave (A/B/A/B in one session) before believing any MB/s comparison.

## The same again, over NVMe/TCP (2026-09-01)

Layer 1 has `NVMeKitTests`: framing (data at PDO, digests, PLEN bound), every
PDU round trip with golden bytes, SQE/SGL/CQE layouts, every command builder,
Identify Controller/Namespace geometry rules, the active namespace list and
the discovery log page, and the host identity derivation.

Layer 2 mirrors the iSCSI suites one for one against `MockNVMeSubsystem`
over `MemoryPipe` (`NVMeHarness.swift`; a fresh pipe per connection, because
a controller is two of them): `NVMeHappyPathTests`, `NVMeCrashConsistency-
Tests` (all five arms), `NVMeRecoveryTests` (I/O-queue drop, admin-queue
drop, target reboot, exhaustion, a mute peer caught by Keep Alive, logout),
`NVMeWriteConcurrencyTests`, `NVMeHostileTests` (PFV/CPDA refusal, TermReq,
unknown CID, C2HData and R2T overruns, digest-caught corruption and its
negative control), `NVMeLoopbackTCPTests` over a real socket, and
`NVMeDaemonTests` for the daemon serving both protocols from one registry
and the XPC surface over an NVMe record.

Layer 3: `swift run iscsictl nvme discover <nas>` then `nvme verify
--subsystem <nqn> --nsid 1 [--write]` — read-only without `--write`. The
simulator is `iscsi-target-sim --nvme`; the control socket and `crash` are
shared, so the FUA proof is the same command as for iSCSI. The whole app
path without the GUI is `scripts/vm-nvme-verify.sh` on the SIP-off VM: the
NAS namespace through `mount -F`/`hdiutil`/APFS, then both crash arms
against the simulator (first run 2026-09-01, all as expected).

The six-hour soak of the same path is `scripts/vm-nvme-soak.sh`; the first
run is written up in `docs/soak-nvme-2026-09-01.md` (23 cycles, 3.5 M
verified reads, 0 errors, 0 connection losses, memory flat).

One deploy gotcha it depends on: replacing the app bundle in place (rsync
over `/Applications/iSCSI Initiator.app`) keeps the `pluginkit` row, but
`mount -F` then fails with "Unable to invoke task" and fskitd logs "No
extension with fsShortName found" — the row still names the old appex's
UUID. `pluginkit -a <appex>`, `pluginkit -e use -i me.herko.iSCSIInitiator.fsext`,
then `sudo killall fskitd` brings it back without a reboot.

## Interface pinning (0.7.0)

On the dev host, which has `en0` (Wi-Fi) and `en17` (wired) on 192.168.0/24,
`en18` on the NAS's 192.168.20/24 with no default route, and Tailscale (`utun4`)
also claiming 192.168.0/24. All read-only.

    swift run iscsictl iscsi discover 192.168.20.1 --interface en18     # connected via en18, targets listed
    swift run iscsictl iscsi discover 192.168.20.1.nip.io --interface en18   # a hostname: resolved unbound, then pinned
    swift run iscsictl iscsi discover 192.168.0.1 --port 80 --interface en18   # fails at once: en18 has no route
    swift run iscsictl iscsi discover 192.168.0.1 --port 80 --interface en17   # connected via en17, then a protocol error
    swift run iscsictl iscsi discover 192.168.0.1 --port 80 --interface en0    # connected via en0, then a protocol error

The hostname line matters: `en18` has no DNS resolver, and a bound connection
resolves names through the bound interface alone, so this failed with "no
route" until names were resolved before binding. The last two talk to the
router's web port on purpose: what matters is the
`connected via` line, which shows two interfaces on one subnet chosen apart —
and Tailscale's route to the same subnet ignored. The protocol error after it
is the router not speaking iSCSI.

## Local disk cache (0.7.0)

On the SIP-off VM, with the RC installed from its notarized DMG. Set a scratch
target's Local cache to 4 GB, attach it, and confirm the extension logged its
size:

    /usr/bin/log show --last 5m --info --debug \
      --predicate 'subsystem == "me.herko.iSCSIInitiator.fsext"' | grep "local cache"

Then run the readahead soak over a region larger than the 32 MiB memory tier —
destructive, scratch LUN only:

    scripts/readahead-soak.py /Volumes/<scratch>/lun0.img --seconds 600

Zero mismatches is the bar. Detach, and read `disk=`, `diskSaved=`, `spilled=`
and `diskCorrupt=` from the unmount summary line; `diskCorrupt` must be 0.
Run `df -h /` before the soak, at its end, and after the detach: the space the
cache took must be back after the detach.

## Attach at login (2026-10-22)

Run on the SIP-on VM with the notarized RC installed in place. The only scratch
target is name-testing. Mark it "Attach at login", plus a target that cannot be
reached: a bogus portal, or a `pfctl` block on the NAS address. Every step
logs to one place:

    /usr/bin/log show --last 10m --predicate 'subsystem == "me.herko.iSCSIInitiator.app" AND category == "autoattach"'

Test login launches with a real GUI Log Out. `shutdown -r` relaunches through
a stale "Reopen windows" list: the app comes back "launched by hand", opens
its window, and attaches nothing. A boot with auto-login is a real login
launch.

| Check | Expected | 2026-10-22 |
|---|---|---|
| Log in with both targets reachable | "launched as a login item", attached, no window | name-testing 9–23 s after launch |
| Log in with one target unreachable | retried every 15 s; at 5 min the window opens, an orange warning on that row only | "The target did not answer in time." |
| Unblock the NAS mid-run | attaches within one interval, no window | 3 s after unblocking |
| Manual launch, Dock click, menu bar item hidden | "launched by hand", window, nothing attached; Dock click reopens it | pass |
| Menu bar item hidden, a run that ends with a failure | the window opens at 5 min, "asking for the main window by URL" then "main window shown by URL" | pass with the URL fallback; before it, no window until a Dock click |
| Attempts that make no XPC call (an "in use" target) | 15 s apart, start to start | 15.3–18.6 s with the activity assertion; App Nap stretched them to 70–100 s before it |
| Window open, Log Out with "Reopen windows" checked | one launch, a login launch, no window | pass |
| Uncheck the last marked target | gone from Open at Login | pass |
| Remove the item with − in System Settings | `.notRegistered`: "not set to open at login … Turn On", no alert | pass; there is no toggle, so the "turned off" banner is not reached |
| Account B logs in while account A has the target mounted | "In use by another session on this Mac" every attempt; at 5 min B's window shows it | pass (window via Dock click; see the hidden-item row) |
| Account A ejects during B's run | B attaches when B's session is back on screen, no window | pass: attached on switching back, 0 not attached |

After any login, check that FSKit did not refuse the resource
(`docs/open-questions.md` item 13):

    /usr/bin/log show --last 1h --predicate 'process == "fskitd" AND (eventMessage CONTAINS "previous task is running" OR eventMessage CONTAINS "resource state is")'

An account that has been switched away from makes no progress. Its app does
nothing while its session is off screen, though RunningBoard declines to
suspend it. B's run picks up when B's session returns: it attaches at once if
A has ejected by then. If B is away past the 5 min mark, the deadline and the
overdue attempt both fire on return.

For two accounts, finish the second account's Setup **before** attaching
anything in the first. Its FSKit enablement restarts fskitd, which disconnects
every account's volumes (`docs/open-questions.md` item 14).

## Per-account configuration (2026-11-04)

`UserConfigurationTests` covers isolation, adoption and removal, with the
account passed in. These need a real Mac, because only a real connection has
a real uid, and macOS 26 has to be checked separately from 27 (the extension's
uid decides whether any login works). Use the SIP-on VM, with a second account.

1. **Upgrade.** Install over a build with saved targets, one using CHAP. Open
   the app in the first account: the list is intact, and attach works without
   re-entering the secret. As root, `targets.json` is gone from the daemon's
   directory and `users/<uid>/targets.json` exists, 0600 in a 0700 directory.
2. **Extension uid.** With a volume attached, `ps -o uid=,comm= -p <pid>` on
   the extension shows the account, not root or a service uid.
3. **Isolation.** Detach first: on 26.x a second account's Setup is refused
   while anything is mounted through FSKit (`docs/open-questions.md` item 14).
   Open the app in the second account: the list is empty, and `mount -F` of the
   first account's target is refused with "No saved target".
4. **Same target twice.** Add the same target in the second account with the
   first still attached: attach is refused as in use elsewhere, not double-mounted.
5. **Uninstall.** From the second account, the step reports that another
   account's saved targets were kept, and the first account's file is untouched.

First run 2026-11-04, build 53.1 on 26.7.2, accounts `herko` and `third`: all
five passed, with the old state seeded by hand. Then a real upgrade: the
published 0.9.0 wrote the CHAP secret, and 53.1 installed over it adopted both
targets and logged in to a simulator that accepts only that secret, with the
extension at uid 501. The item's access list names a code requirement for
`iscsid`, not one binary, which is why a newer daemon can read it. The bundle
was replaced by hand, so a Sparkle update is not yet run, and neither is 53.1
on 27.

## The iscsictl link (2026-11-04)

`CommandLineLinkTests` covers what setup may touch. The password prompt and the
optional step need a real Mac. Use the SIP-on VM, which has no `/usr/local/bin`
until something makes one.

1. **Optional.** With no link, Setup reads "Ready", the sidebar has no "!", the
   menu bar icon has no warning, and attach works. The row has a plain Add Link
   button and a grey icon.
2. **Cancel.** Add Link, then Cancel in the password dialog. Nothing changes and
   no error appears.
3. **Add.** Add Link and enter the password. The row turns green.
   `/usr/local/bin` exists, 755 and `root:wheel`, and a new Terminal finds
   `iscsictl`, in every account.
4. **Someone else's.** Replace it with a link to anything else: the row says it
   is left alone and offers nothing, and uninstall leaves it there.
5. **Uninstall, cancelled.** With this app's link, Remove Everything asks for a
   password. Cancel: that step fails, says how to remove the link by hand, and
   the rest of the removal finishes.
6. **Uninstall.** Enter the password instead: the link goes, and `/usr/local/bin`
   stays, since nothing records who made it.

First run 2026-11-04, 26.7.2. With no link, Setup read Ready with no "!", Cancel
changed nothing, and the dialog reads well under its "osascript" heading. Add
on 53.3 made `/usr/local/bin` 755 `root:wheel`, and `third` ran a real `nvme
discover` through the link. A process started through it satisfies the daemon's
code requirement, because the kernel identifies it by its real path in the
bundle. The link outlived 53.4 replacing the bundle, by hand, so a Sparkle
update is not yet run.

Steps 5 and 6 passed on 53.4. After the cancelled run the link stayed, and the
targets, keychain items, service, extension and caches were gone. With the app
in the Trash the link dangled, and it worked again, untouched, once 53.4 was
reinstalled at the same path. Step 4 is not yet run.

## `nvme add`, `attach` and `detach` (2026-11-05)

These need a notarized build, because the daemon checks the signature, and they
mount things, so they run on the VMs and never on the development host. Start
`iscsi-target-sim --nvme --capacity-mib 256 --port 14420 --control-port 14421`
there, and run `iscsictl` as the logged-in account.

1. **Add.** A new target says "Target added". Adding it again says "Target
   already saved" with its id, and `--name` then warns on stderr.
2. **Attach.** A fresh attach and a repeat print the same bare `/dev/diskN` on
   stdout. The backing mount goes to stderr.
3. **Busy disk.** With something holding the disk open, detach exits 1 at once
   and all three layers stay.
4. **Stalled detach.** `printf 'fault stallcommands on\n' | nc -w 1 127.0.0.1
   14421`, then detach. It exits 0 at about a minute, with no mount, disk or
   directory left. `clear` ends the stall.
5. **Stalled attach.** Stall first, then attach. It exits 1 at about 16 s and
   leaves nothing behind.
6. **Leftovers.** An empty directory at the mount path is reused. A non-empty one
   is refused.
7. **Same namespace, another way.** With it attached, attaching by another
   address is refused, and so is attaching from another account. That account's
   detach says it is not attached and touches nothing.
8. **Wedged extension.** `kill -STOP` the extension, then detach. It exits 1 at
   about 47 s with the disk gone and the mount up. `kill -CONT`, and detach again
   cleans up.

All eight passed on 53.8 on 26.7.2 and 27.2, except that 27 has no second account
for step 7. Step 4 ran four times on each: 60.4 to 61.7 s, every one exit 0. In
step 8, if the disk has already gone when detach starts, detach blocks in the
kernel until the thaw instead (seen on 53.5 and 53.7), which the bounded child
process timeout cannot help with. Simulator only, not yet a NAS.

## Settings window (0.11.0, 2026-11-23)

On VM 26 (26.7.3). Settings… is in the app menu (⌘,) and in the menu bar's
drop-down, which is the way in once the Dock icon is off. What the eye has to
judge is marked so; the rest was read with `lsappinfo`, `defaults` and the
`me.herko.iSCSIInitiator.docktile` log.

| Check | Expected | Result |
|---|---|---|
| Launch with `ShowsDockIcon` false, then unset | `ApplicationType` UIElement, then Foreground | pass, 59.1 |
| Show in Dock off and on, Settings open; Settings… from the menu bar with the icon off | icon goes and comes back, the window stays in front | pass by eye (the user), 59.1 |
| The Dock's plug-in host restarted with `FlatDockIcon` unset, then false | "drew the flat tile", then "drew the standard tile" | pass, 59.2 |
| `DockTileStyleChanged` posted with `flat` false, then true | the loaded plug-in redraws each time, without a reload | pass, 59.2 |
| Edge-to-edge off and on, app running and with the tile kept in the Dock after quitting | the squircled icon, then the flat one, in both cases; the plug-in logs each flip from Settings | pass by eye (the user), 59.2 |

**59.5 failed with Show in Dock off**, by eye (the user): a launch by hand
showed the icon through launch and then dropped it, and with the window in
front the menu bar was still the previous app's. The first was the missing
LSUIElement. The second is what `.accessory` means: no menu bar, ever. Since
59.6, Info.plist has LSUIElement, and off means the icon and the menus only
while a window is open, which turning the switch off in Settings now shows
only when Settings closes. The second row above no longer describes it. Watch
`/usr/bin/log stream --info --debug --predicate 'subsystem ==
"me.herko.iSCSIInitiator.app" AND category == "dock"'`.

| Check (59.6) | Expected | Result |
|---|---|---|
| Show in Dock on (or unset), launch by hand | the icon a moment after launch, never before; the app's menus with the window in front | icon pass, 59.8 (`open` over SSH: UIElement at 0.04 s, Foreground at 0.16 s); the window not in front, see below |
| Show in Dock off, launch by hand | no icon during launch; the icon and the app's menus arrive with the window | icon pass, 59.8 (UIElement until `a window is opening`, Foreground 0.04 s later); the window not in front, from the Dock tile (the user) or over SSH, see below |
| Show in Dock off, login launch | no icon and no window | pass, 59.9, 11-28: no icon, no window, the menu bar item there and working (the user); the log says `launched as a login item` and no policy change, and `lsappinfo` says UIElement |
| Show in Dock off, the menu bar item's drop-down opened, nothing else | no icon | pass by eye (the user), 59.8; but Escape did not close it, see below |
| Show in Dock off: close the window; open Settings from the drop-down; close it; open the window from the drop-down | the icon and menus go with the last window and come back with the next, the menu bar the app's each time (59.6 and 59.7 logged `menu bar claimed` or `still not ours` here; since 59.8 there is no such line) | pass by eye (the user), 59.8, and the `dock` log agrees |
| Show in Dock off, window open: minimize it, then ⌘H | the icon stays both times, and brings the window back | ⌘H pass, minimize **fail** (the user), 59.8: see below |
| Show in Dock switched off in Settings, then Settings closed | the icon stays while Settings is open, and goes with it | pass by eye (the user), 59.8 |

On 59.6 the menu bar item's drop-down stayed open on top of Settings after
Settings… was clicked in it (the user's screenshot): SwiftUI closes a
`.window`-style `MenuBarExtra` only on a click elsewhere, Escape or the app
losing focus, and has no call to close it. Since 59.7 the items that go
elsewhere close it by clicking the item's button; the `menubar` log category
says so at debug level, and logs an error if it found no button.

| Check (59.7) | Expected | Result |
|---|---|---|
| In the drop-down: the window item, Settings…, Check for Updates…, Show, the setup banner | the drop-down closes and the item's destination comes up; the menu bar item is no longer highlighted, and one click opens it again | pass by eye (the user), 59.7; but see below |
| In the drop-down: Attach, Eject, Detach All | the drop-down stays open, with the row's progress in it | pass by eye (the user), 59.8 |

On 59.7, with Show in Dock off, the `dock` log said `menu bar still not ours
after reactivating` every time a window opened from the drop-down. A screenshot
at 16:32 showed it was wrong: the app's own menus were in the menu bar and the
app was in front (`lsappinfo front`). But Settings had come up without the
focus (grey traffic lights, dimmed title; the user saw it lose focus). The
check, `menuBarOwningApplication`, misreported each time, so the workaround
behind it ran each time: deactivate, reactivate, then bring back the key or
main window. That took the focus from Settings and, with no such window at
that moment, never gave it back. 59.8 drops the check and the workaround, and
makes the app `.regular` before it opens a window and activates for it.

| Check (59.8) | Expected | Result |
|---|---|---|
| Show in Dock off: Settings… and the window item from the drop-down, then a launch by hand | the window comes up with the focus (coloured traffic lights), the app's menus and the Dock icon with it | pass by eye (the user), 59.8 |

The 59.6 table, run on 59.8 with Show in Dock off, failed in three places:

- **A launch left the window behind.** That happened from the Dock tile (the
  user), and from `open` over SSH with the icon on or off. The window came up
  without the focus, under Finder's menus. Calculator, launched by the same
  `open`, came to the front with its own menus. LaunchServices brings an app
  to the front at launch only if it starts as an ordinary app, and since
  LSUIElement this one starts as a UIElement. The app's own `activate()`
  waits for the front app to yield, and nothing had. Sparkle's relaunch
  after an update would have done the same. Since 59.9 a launch or a reopen
  insists (`activate(ignoringOtherApps:)`). The window that an attach-at-login
  run opens after failures still asks politely.
- **Minimizing lost the window.** The `dock` log said `accessory ... window
  open no` at the moment of minimizing: the occlusion change comes while the
  window is neither visible nor yet `isMiniaturized`. The window then had no
  Dock to go to and vanished, and the Dock tile did not bring it back. Only the
  drop-down's window item did. Since 59.9 a window counts from
  willMiniaturize on, and a minimized one no longer has to pass
  `canBecomeMain`. A debug line on didMiniaturize records what that test
  says.
- **Escape did nothing** with the drop-down open, the icon off and no
  window, when Finder stayed the front app throughout. It did nothing either
  with the icon on and the main window in front. 59.9 closes the drop-down on
  any Escape that reaches the app, and logs at debug level, on each
  opening, whether the drop-down was key.

| Check (59.9) | Expected | Result |
|---|---|---|
| Show in Dock off, then on: launch from the Dock tile, and with `open -a` over SSH | the window in front with the focus and the app's menus | pass, 59.9: by eye (the user) from the Dock tile, and over SSH by screenshot and `lsappinfo front`, on and off. The menus failed once with the icon off, on 11-27, and worked on 11-28: see below |
| Show in Dock off, window open: minimize it, then click the Dock tile | the icon stays, the window goes into the Dock and comes back; `minimized:` in the `dock` log | pass by eye (the user), 59.9; the log said `minimized: AppKitWindow, isMiniaturized yes, canBecomeMain no` |
| Show in Dock off, the app running with no window: click the kept Dock tile | the window comes up with the focus; `reopen, visible windows: no` in the `autoattach` log | pass by eye (the user), 59.9, with that line logged |
| The drop-down open: Escape, with no window open and with the window in front | it closes both times (`closed by Escape`); the `opened:` line says whether it was key | pass by eye (the user), 59.9, 11-28: `opened: key yes, app active yes` both times, then `closed by Escape: gone`. With no window, clicking the item makes the app active. On 11-27 the drop-down did not open at all (below) |

One process on 59.9 went wrong: the one the user launched from the Dock tile
with Show in Dock off on 2026-11-27.

- **The app's menus were in the menu bar, but clicking them did nothing.**
  ⌘, still opened Settings.
- **The drop-down did not appear.** By then the window was closed and the
  app was `.accessory` again. CGWindowList on the VM placed the drop-down's
  window (layer 101, 300 × 214) at x 1097, y −979. That is exactly one
  screen height (1011) above where it belongs, y 32. Control Center hosted
  the item itself where it should be, at x 1370, y 0. No `opened:` line was
  logged, since the window was never on screen.

WindowServer logged that launch the same way as the one with the icon on a
minute earlier. Each began with one refused request to come to the front,
while no window was open ("activation count being 0" off, "presents 0
windows" on). Then, under 0.2 s later, the app came to the front and
WindowServer logged "acquiring menu bar" for its window. So whatever
differed was inside the app.

On 11-28 the same build did not repeat it. A launch from the tile with the
icon on, then one with it off, both had working menus. Both drop-downs
opened in place, at x 1100, y 32. In the broken process, switching to
Finder and back changed nothing, while `menuBarOwningApplication` (probed
over SSH, `NSWorkspace`) named the app as the menu bar's owner. That check
cannot see this fault. This was also the check whose readings misled 59.7.

What sets the broken session apart is the display. Every process launched on
the VM in that session logged SkyLight's `display 0 had unexpectedly empty
bounds`, with a "mitigation", including 59.8's, System Settings and Safari.
That process then logged `Invalid display 0x00000000` about every 17 ms
while it drew. No process launched on 11-28 logged either. The VM's log has
the same message in bursts on 11-21, 22, 23 and 25. A screen whose height
read as zero when something was cached would put a conversion between
coordinate systems off by exactly one screen height. But the 59.8 process
from that session opened its drop-down fine, so the display state may not
be the whole cause. The forced activation that 59.9 added, which comes in
the same turn as the change from UIElement to `.regular` with the icon off,
may be the other half. Unresolved. Since 59.10 the `menubar` log has an error,
`drop-down placed off every screen`, giving the window's frame, the
screens' frames and the status item window's frame. If it comes back, look
for that line and for the SkyLight message at the process's launch.

| Check (59.10) | Expected | Result |
|---|---|---|
| The drop-down, with the window open and with none | it opens in place; no `placed off every screen` error in the `menubar` log | pass, 59.10, 11-28: under the item both times (the user), at x 1100, y 32 in CGWindowList, with `opened:` logged each time and no error |

An install does not reload the tile plug-in: the Dock's plug-in host
(`com.apple.dock.external.extra.arm64`) keeps the old bundle's code mapped
until it restarts, at the next login or after a crash. That host ignores
SIGTERM. `kill -KILL` brings a new one up within a second with the installed
plug-in, and the Dock itself keeps running. The plug-in loads at all only while
its background item (type "dock tile" in `sfltool dumpbtm`) is allowed: in
System Settings that is its own **Dock Tile** switch, under Login Items &
Extensions, in the app's Extensions next to FSKit Modules, so turning it off
leaves the daemon alone. On 26.x the FSKit Modules switch beside it shows off
even with the module enabled; that is the stuck switch in
`docs/backend-a-fskit-notes.md`, not a fault.

## Sessions traffic chart (0.11.0, 2026-11-23)

On VM 26 (26.7.3), with `iscsi-target-sim --nvme` running on the VM itself as
`encrypted-test`, so nothing went to the NAS. The counting is covered by
`TrafficCounterTests` (both send forms, receive, a failed send, path reporting
kept, a daemon login and I/O) and the rate and gap rules by
`TrafficHistoryTests`; what is left here is the app.

| Check | Expected | Result |
|---|---|---|
| Sessions open, `encrypted-test` attached, a file copied to the volume | the chart moves in both directions; the side panel's totals and rates follow | works, as the user reported it, 59.3 |
| The panel's totals against `nettop -P -L 1 -p iscsid` | the two agree, give or take the bytes in flight between samples | pass, 59.8: with the traffic stopped, 630.3 MB and 378.7 MB in and out against 625.2 MB and 377.5 MB; after the run below, 11.31 GB and 6.63 GB against 11,305,364,904 and 6,630,694,796 bytes, the same growth on both sides. The first gap is probably the closed connections of three earlier attaches, which the daemon's totals include and `nettop`'s process row seems not to |
| The chart moving, then in turn: another pane, the window minimized, ⌘H, the window covered by another, on another Space, closed | `chart off screen, sampling only` each time, and `chart on screen, drawing` on coming back, with the minutes in between drawn at once | pass, 59.8: the user, and an off and on pair in the log for each, with Show in Dock on. Restoring from the Dock animated oddly; one extra pair 1.2 s long came just after it |
| A window covering only part of the Sessions window | no `off screen` line: the chart keeps moving | pass, 59.8 |

The log lines are the app's, at debug level:
`/usr/bin/log stream --info --debug --predicate 'subsystem == "me.herko.iSCSIInitiator.app" AND category == "traffic"'`.
Sampling goes on while the chart is off screen, so coming back shows the
whole span and not a blank one.

The traffic for the 59.8 run came from `perl` on the VM: 146 passes of a
32 MiB write (`F_NOCACHE`, then `F_FULLFSYNC`) to the attached volume, an
uncached read back, and a delete. That is 4.9 GB each way, and it moved
6.25 GB out and 10.68 GB in: reads fetched more than twice what was asked
for. Not looked into; the chunk cache's read-around is the first suspect.

## The Disk Utility-style window (build 60, 2026-11-28)

Build 60 replaced the four screens (Targets, Discover, Sessions, Setup) with
one window in Disk Utility's manner: servers, targets and volumes in a
sidebar outline, the selection's detail beside it, and Attach, Mount, Unmount
and Detach in the toolbar. Servers are new and kept by the daemon, Setup is a
tab in Settings, and the traffic chart has a floating window. A volume going
away no longer detaches its disk by itself (CLAUDE.md, "Attached means the
device exists").

`swift test` covers the rules as pure functions: `SidebarTreeTests`,
`ToolbarActionsTests`, `DiskVolumesTests` (diskutil's listings, `hdiutil`'s
answer, what an unmount leads to), `ServerMembershipTests`,
`SetupAutoOpenTests` and `ServerFormTests`, and the daemon's side in
`ServerStoreTests`, `KeychainStoreTests` and `XPCServiceTests`. What follows
is the app around them. **Most of it has not been run**: the first VM run
is below, and a check says so where that run reached it.

**First run: SIP-on VM, macOS 26.7.3, 2026-11-29, test builds 60.1 to 60.8.**
Over build 59.10 with four saved NVMe/TCP targets at three addresses (two on
the NAS, two on `iscsi-target-sim`) and nothing attached. Clicking was by
hand; the files and logs were read over SSH. What it found, each fixed in a
later build of the same run and confirmed there:

- A target saved as a raw device, with its volume then mounted in Disk
  Utility, read "Raw device, nothing mounted" above its mount point (60.1).
  It now reads "Raw device, mounted outside this app" (60.2).
- Mount was dim on a target that was not attached. It now attaches, which
  mounts (60.2; check 4a).
- **Detach stayed enabled after a detach, and Attach dim, for seconds**,
  until something else redrew the toolbar (60.2): the buttons took their
  state from the toolbar's body, and AppKit kept what the items were built
  with. Each button now observes the model (60.4, confirmed).
- The Traffic window was a fixed 420 × 260 around a narrow chart. It resizes
  and the chart fills it (60.4, confirmed).
- The toolbar was reshaped to Disk Utility's: items at the trailing edge,
  titles under glyphs, one button for Mount and Unmount, no Traffic button
  (60.5 to 60.8, confirmed in 60.8). The items reached the trailing edge
  only once the window's title was back; a flexible spacer did not move
  them.

Not exercised in that run: iSCSI, CHAP, Finder's eject, a wedged target, the
server editor, Remove Server, offered rows, Spanish and Chinese, macOS 27.

**Second run: macOS 27.2.1 VM, 2026-11-29, test build 60.9.** What it found:

- A target with its volume mounted showed attached with nothing mounted.
  `diskutil list -plist` exits 0 listing no disks at all about one run in
  300, when it runs before storagekitd has handed it the disks, and the app
  took that for a disk with no volumes. A listing without the disk is now
  no answer, as an unreadable one was (`DiskVolumes.volumes`): the app
  lists what `hdiutil` reports mounted, and after a Mount or Unmount reads
  again and otherwise keeps the list it had (60.12). Too rare to confirm by
  hand; `DiskVolumesTests` holds the captured listing.
- In Spanish the sidebar's button went into the toolbar's » with the
  sidebar at its minimum width (check 33).

The update, the old daemon and the first run go on the SIP-on VM; the rest
can go on either, against a scratch target, with `iscsi-target-sim` on the
VM for anything that stalls or forces. Watch:

    /usr/bin/log stream --info --debug --predicate 'subsystem BEGINSWITH "me.herko.iSCSIInitiator"'

The app's mount, unmount, eject and detach lines are category `attach`.

**Updating, and the daemon**

1. **Update over saved targets.** With 0.11.0 (build 59) installed, nothing
   attached, and saved: an iSCSI target with CHAP, an NVMe/TCP namespace, two
   targets at one address and one at another. Install build 60 over it,
   Reinstall the background service when Setup asks, open the window.
   *Expected:* every target is there, under one server per protocol and
   address, each server named by its address; `users/<uid>/servers.json`
   beside `targets.json`, 0600; each target attaches without its secret
   typed again, at the mount point it had (`mount | grep
   me.herko.iSCSIInitiator`); nothing under Other Attached Disks; no
   older-service banner, not even for a moment at launch. A server whose
   device wants discovery credentials has the warning mark until they are
   entered in Edit Server, and its targets attach regardless. Once more from
   0.10.x. *Run in part, 60.1 over 59.10, macOS 26.7.3, 2026-11-29: four
   NVMe/TCP targets became three servers (192.168.20.1:4420 with two
   targets, 127.0.0.1:4420, 127.0.0.1:4421), `servers.json` beside
   `targets.json`, and both NAS targets attached. Not checked: iSCSI, CHAP,
   the mount points against the ones before, the file's mode, the banner at
   launch, 0.10.x.*
2. **The new app against the old daemon.** As 1, but look before Reinstall.
   *Expected:* Setup opens by itself, its background-service step asking for
   a reinstall; the window says "Setup needs attention" (the older-service
   banner needs setup ready, so it does not show here). The version mismatch
   leaves setup not ready, and the app reads no targets until it is, so the
   window shows **no servers**, and Add Server is disabled; a disk still
   attached from before the install, if any, is under Other Attached Disks
   and stays attached. (Servers grouped here, read-only, are a safety net
   for a daemon that passes setup without the server calls, and are not what
   this shows.) No server XPC method is sent: the daemon's log shows no
   dropped connection and no session logged out. After Reinstall, without a
   relaunch, the servers appear with every saved target under them and
   nothing lost, and are editable; the first listing writes `servers.json`.
   *Run in part, 60.1 against the 59.10 daemon, macOS 26.7.3, 2026-11-29:
   Setup opened by itself on its tab, over the main window, with "the
   background service is version 0.11.0 (59.10) but this app is 0.11.0
   (60.1); it needs reinstalling" and a Reinstall button; no `servers.json`
   was written, the daemon's log showed no server call and its pid did not
   change. After Reinstall the servers were there. Not checked: the banner's
   wording, Add Server disabled, a disk attached from before.*
3. **What `hdiutil` says with nothing attached.** With no disk image attached
   at all: `hdiutil info -plist | plutil -p -`. *Expected:* a dictionary;
   record whether it has an empty `images` array or no `images` key. The app
   reads both as "not attached" and only an unreadable answer as no answer
   (`UnmountOutcome.imageListed`), so neither breaks anything; this settles
   which one the code meets. *Not yet run.*

**Mount and unmount**

4. **Unmount, then Mount.** Attach a one-volume target, Unmount it from the
   toolbar, wait 10 s, Mount it. *Expected:* after Unmount the volume row is
   gray, the target stays in normal type with its ⏏, and the disk and session
   stay (`diskutil list`, the Connection group) well past 3 s, with no "was
   gone by the look" line; the menu bar's icon and drop-down still show it
   attached; the update guard still counts it (step 4 of the update-postpone
   rule below, with every volume unmounted). After Mount the row is normal
   and the log says `remounted … with noatime`. *Not yet run.*

4a. **Mount on a target that is not attached** (added after the first VM
   run, 2026-11-29). Select a saved target with no disk. *Expected:* Attach
   and Mount are both enabled, and Mount attaches it and mounts its volumes
   exactly as Attach does. A target saved as a raw device offers Attach
   alone, and so does an offered (gray, unsaved) row. With setup not ready,
   neither is enabled. A raw target whose volume was mounted in Disk Utility
   reads "Raw device, mounted outside this app" above its mount point.
   *Run in part, 60.2 to 60.8, macOS 26.7.3, 2026-11-29: Mount attached and
   mounted a saved target, and a target saved as a raw device offered Attach
   alone. Since 60.7 Mount and Unmount are one toolbar button, Unmount while
   anything of the selection is mounted. Not checked: an offered row, setup
   not ready, the new raw wording on screen.*
5. **Mount and Unmount on a target.** Attach a target with two volumes (two
   in one APFS container, or two partitions). Select the target. *Expected:*
   Unmount unmounts both and Mount mounts both; with one unmounted, both are
   enabled. A busy volume does not stop the other, and its alert is the one
   shown. *Not yet run.*
6. **A volume in use.** `cd` into the volume in Terminal, then Unmount.
   *Expected:* "Unmounting “X”": "“X” is in use, so it was not unmounted.",
   with the advice to quit the apps using it; the volume stays mounted. An
   alert saying "macOS reported a problem with “X”: …" instead means
   `diskutil`'s refusal has neither "dissent" nor "busy" in it, the English
   words the app looks for: record its text. *Not yet run.*
7. **A locked volume.** Add an encrypted APFS volume to a scratch disk in
   Disk Utility. (a) With its password saved in the keychain: unmount, then
   Mount. (b) With none saved: Mount. (c) Unlocked and mounted: Unmount.
   *Expected:* (a) the keychain's one-time prompt, then unlocked and mounted;
   (b) "“X” is encrypted and locked, and no password saved on this Mac
   unlocks it.", with the Disk Utility advice, and nothing mounted; (c) the
   row is locked again, since APFS relocks on unmount. The sidebar's lock and
   the detail's "Encrypted and locked" follow each time. *Not yet run.*
8. **Volumes mounted from outside.** Unmount a volume in the app and mount
   it with `diskutil mount`; then erase a blank attached LUN in Disk Utility.
   *Expected:* the first row turns normal by itself; the erased LUN's new
   volume appears at the next refresh (⌘R, or coming to the front), not
   before. Then erase an attached LUN whose volume is mounted, once with
   `diskutil eraseDisk` and once in Disk Utility: the erase finishes and the
   disk stays attached (`docs/open-questions.md` item 22). *Not yet run.*
9. **The DiskImages2 engine.** On VM 27, with `defaults write
   me.herko.iSCSIInitiator ImageAttachEngine diskimages2`: checks 4 to 7 and
   10 again. *Expected:* the same results. *Not yet run.*

**Finder's eject**

10. **A one-volume disk.** Eject its volume in Finder, five times over.
    *Expected:* each time the FSKit mount and the daemon session go and the
    target turns gray. The `attach` log says which path ran: no second-look
    line (gone at the first ask) or "was gone by the look 1.0 seconds" or
    "3.0 seconds … ejected after all". Record which. *Not yet run.*
11. **One volume of several.** On check 5's disk, eject one volume in
    Finder; if Finder asks whether to eject that one or all of them, try
    each. *Expected:* if the disk stays, only that row turns gray and the
    disk and session stay; if Finder ejected the disk, everything goes as in
    10. Either is right; record which Finder does, to close
    `docs/open-questions.md` item 22a. *Not yet run.*
12. **A raw device.** Attach an offered target with Attach as a Raw Device.
    *Expected:* no volume rows under it and only Detach offered; the detail
    shows `/dev/diskN` and `/dev/rdiskN`. Mount one of its volumes by hand,
    then unmount or eject it in Finder: the disk and the FSKit mount stay,
    and nothing is logged. *Not yet run.*
13. **An eject with nothing to notice.** Attach a one-volume target, Unmount
    its volume in the app, then eject the disk in Disk Utility; again, with
    `hdiutil detach /dev/diskN` in Terminal. *Expected:* no unmount is
    noticed, so nothing changes while the app stays in the back; at its next
    return to the front the FSKit mount and the daemon session go (`mount |
    grep me.herko.iSCSIInitiator`, the daemon's log) and the target turns
    gray, the `attach` log saying "… is gone with no unmount noticed: taking
    down the rest". *Not yet run.*
14. **A Finder eject that outlasts the looks.** Attach a one-volume target
    from `iscsi-target-sim` on the VM, `printf 'fault stallcommands on\n' |
    nc -w 1 127.0.0.1 <control port>`, eject the volume in Finder, and
    `clear` the fault 5 s later, so that the image detach lands more than
    3 s after the unmount. *Expected:* as 13 — at the next return to the
    front the FSKit mount and the session go, with the same log line. A "was
    gone by the look" line instead means the notification itself waited out
    the stall, and the check needs a longer one: record which. *Not yet
    run.*

**Detach**

15. **Detach soon after an Unmount.** Unmount a volume and press Detach
    within 3 s. *Expected:* one teardown in the log, and no "after a Finder
    eject" detach after it. *Not yet run.*
16. **A refused Detach during the second look.** Unmount one volume of a
    several-volume disk; within 3 s, with Terminal `cd`'d into another of its
    volumes, press Detach, go on past the eject question and answer Cancel to
    Force Eject. *Expected:* nothing is forced — no "forcing the layers
    beneath it" and no "was gone by the look … ejected after all" — and the
    target stays listed with what is still up. A forced detach here is either
    a look the Detach failed to cancel or `docs/open-questions.md` item 18a.
    *Not yet run.*
17. **A wedged target.** Attach a target from `iscsi-target-sim` on the VM,
    then `printf 'fault stallcommands on\n' | nc -w 1 127.0.0.1 <control
    port>`. Time `diskutil list -plist >/dev/null`, then Detach. *Expected:*
    `diskutil list` answers (if it blocks, the volume list lags and the
    window does not); Detach asks before ejecting the mounted volume, since a
    listing that cannot be read must not look like nothing mounted, then ends
    at Force Eject or "Detaching did not finish", as `docs/open-questions.md`
    item 18 describes. Cancel leaves the row with what is up; `clear`, then
    Detach again, cleans up. *Not yet run.*
18. **A failed probe never detaches.** Not easily induced, so watch for it:
    whenever the log says "hdiutil info gave no answer" or "diskutil could
    not be read", the disk and session must still be up and the volume list
    must not have emptied. *Not yet run.*
19. **Readiness gates Attach alone.** Attach a target, then make setup not
    ready without touching it: a copy of the app bundle in another folder,
    which the other-copies step flags. *Expected:* the window's Setup banner;
    Attach disabled on an unattached and on an offered target, and absent
    from their context menus; Unmount, Mount and Detach still work on the
    attached one, from the toolbar, the context menu and the sidebar's ⏏,
    which always agree. Delete the copy and Clean up afterwards. *Not yet
    run.*

**Servers**

20. **Add a server.** + → Add iSCSI Server…, at an unreachable address.
    *Expected:* the sheet stays, with the failure inline in orange and Add
    Anyway; Cancel, during the ask and after it, removes the server; Add
    Anyway keeps it, with a warning mark whose tooltip is the reason. Closing
    the window while the sheet is asking leaves it saved. At a reachable
    address the sheet closes and the server is expanded and selected, with
    its targets under it. The same from File → Add iSCSI Server… (⌘N) and
    from the empty window's Add Server; the File items are disabled with the
    window closed or a sheet open. Add Target Manually… opens the target
    editor, and Edit… on a saved target opens it filled in. Last, + → Add
    NVMe/TCP Server… at an address that does not answer and, while the sheet
    shows the failure, save a target at that address from Terminal
    (`iscsictl nvme add <address> --port 4420 --subsystem
    nqn.2026-08.me.herko.sim:disk0 --nsid 1`), then press Cancel: the target
    is not deleted, and the server stays with the target under it. *Not yet
    run.*
21. **Edit a server.** Edit Server with one of its targets attached.
    *Expected:* Address and Port disabled, with "Detach its targets to change
    the address or port." With nothing attached, give it another name for
    the same NAS: its targets move with it (host and port in `targets.json`)
    and attach, at new mount points. Give it another saved server's address:
    "“X” is already saved at this address.", and nothing is written. After a
    Save the server is asked again. *Not yet run.*
22. **Remove a server.** Remove Server… with 0, 1 and 3 saved targets, and
    with one attached. *Expected:* the confirmation names the targets, its
    button reading "Remove Server", "Remove Server and Its Target" and
    "Remove Server and 3 Targets"; afterwards the targets are gone from
    `targets.json`, and their secrets and the server's from the System
    keychain (services `me.herko.iSCSIInitiator.chap.<uid>` and
    `me.herko.iSCSIInitiator.chap.<uid>.discovery`). With one attached,
    Remove Server… is disabled with its reason. *Not yet run.*
23. **An offered target.** Select a target the server offers and nothing has
    saved. *Expected:* the detail says it is not saved here. Attach saves it
    with the server's network and sign-in and attaches it, and the selection
    moves to the saved row. Edit… opens the editor with the server's
    address, the IQN, LUN 0 (NSID 1 for NVMe) and the server's interface,
    the protocol shown and not offered, and keeps its fields while the window
    redraws behind it (an attach elsewhere finishing, a Finder eject). Saved
    with no CHAP user typed it takes the server's, and the next attach
    authenticates; saved after its address was changed to another host, it
    is a plain target. *Not yet run.*
24. **Use These Credentials.** A target saved with another CHAP user than
    its server's. *Expected:* the detail names both users; Use These
    Credentials… asks first, naming the user and saying the saved secret is
    not kept; Cancel changes nothing and the target still attaches with its
    own; Replace saves it with the server's, and it attaches. *Not yet run.*
25. **When servers are asked.** Watch the daemon's log. *Expected:* opening
    the window asks every server once; coming to the front asks none;
    expanding a server never asked asks it, with a spinner, then its targets;
    ⌘R and a server's Refresh ask again, keeping the offered rows, the
    selection and any "no longer lists" mark until the answer lands; two
    Refreshes in quick succession end on the later answer. *Not yet run.*
26. **A failed server list.** On the SIP-off VM, make `listServers` fail
    against a current daemon. One way, untried: `sudo chflags uchg` on
    `servers.json`, then Add Target Manually… at an address no server has,
    so the listing has a server to write and cannot. *Expected:* an alert
    "Reading your servers"; no older-service banner; the servers listed
    before stay; Add Server stays enabled. The new target is listed, under a
    server named by its address whose detail says the background service
    did not list it, with Refresh, Edit and Remove Server unavailable on it;
    attach it, and its Detach is there too. `sudo chflags nouchg`, then ⌘R:
    the daemon's server takes its place, the target selected stays
    selected. *Not yet run.*

**The window**

27. **Selection.** Click a server, a target with volumes, one without, a
    volume and an orphan. *Expected:* each is selected and shows its detail
    (a target with volumes is a disclosure row, the likeliest to fail); arrow
    keys move the selection; Detach with a volume selected leaves its target
    selected; removing the selected target clears the selection. *Not yet
    run.*
28. **Disclosure.** *Expected:* with nothing stored yet every server is
    expanded; a collapsed server stays collapsed after a relaunch; a target
    just attached shows its volumes. *Not yet run.*
29. **Rows.** *Expected:* unattached targets and unmounted volumes gray, and
    normal once attached or mounted, with VoiceOver reading "attached" or
    "not attached", "mounted" or "not mounted"; a spinner while busy; the
    warning mark with its tooltip for an auto-attach failure and for a server
    that could not be asked; the lock on a locked volume; ⏏ on an attached, a
    half-attached (an FSKit mount with no device) and an orphan row. *Not yet
    run.*
30. **Context menus.** *Expected:* server: Refresh, Edit Server…, Remove
    Server…; saved target: the actions that apply, Reveal in Finder only with
    something mounted, Edit…, Remove… (disabled while busy); offered target:
    Attach, Attach as a Raw Device, Edit…; volume: Mount or Unmount, Reveal
    in Finder; orphan: Detach. *Not yet run.*
31. **Confirmations.** *Expected:* Remove… in its mounted wording when
    attached; the eject question from the toolbar's Detach and from the
    sidebar's ⏏ while a volume is mounted; Force Eject when one is in use.
    *Not yet run.*
32. **Detail panes.** *Expected:* server: what it offers, or why it could not
    be asked with Retry, and this Mac's IQN or host NQN with Copy; target:
    the state line in each state, the capacity box, the grid, each warning,
    and the Connection group collapsed, with "recovered N×" on its label;
    volume: the used and free bar and figures, for APFS and for ExFAT (whose
    format still shows, and whose Free is not zero on a volume with room),
    and no size while unmounted; orphan: its facts and
    Detach. *Not yet run.*
33. **Layout.** The window at its 760 × 480 minimum in English, Spanish and
    Chinese, and the sidebar at 200, 260 and 360 pt. *Expected:* the
    window's title, then Attach, Mount (or Unmount) and Detach at the
    trailing edge, each title under its glyph; the app's own Hide Sidebar
    above the sidebar ("Ocultar", "隐藏边栏"), and while the sidebar is
    hidden a single Show Sidebar ("Mostrar", "显示边栏") at the leading edge;
    none of them in an overflow »; the banner under the toolbar; the bottom
    button bars never over content. Hide the sidebar with its button, with
    View > Hide Sidebar (⌃⌘S) and by dragging the divider shut: each way
    Show Sidebar is at the leading edge, not in », and the View menu's item
    reads Show Sidebar. *Run in part, 60.9 to 60.13, macOS 27.2.1,
    2026-11-30: in 60.9 the system's sidebar button, "Ocultar barra lateral"
    in Spanish, went into » with the sidebar at 200 pt. 60.10 put the app's
    own in its place, and a second Show Sidebar in » while the sidebar was
    hidden. In 60.11 at 200 pt, "Ocultar" and "隐藏边栏" fit, hiding left one
    "Mostrar" at the leading edge and no », and it brought the sidebar back.
    60.13 added the View menu's item: in English and Spanish it hid the
    sidebar and the toolbar followed with one Show Sidebar ("Mostrar"); the
    button's hide turned the item into Show Sidebar, and either one brought
    the sidebar back. The menu acts on the split view, not the app's state,
    so the toolbar following it is the nearest check yet that a divider
    dragged shut would show the button too. Not checked: the window at its
    minimum, 260 and 360 pt, dragging the divider shut, VoiceOver reading
    the toggle's whole phrase, the banner, the bottom bars.*

**Setup in Settings**

34. **First run.** On the SIP-on VM with nothing installed before, launch
    the app by hand. *Expected:* the window, then, once the first check has
    finished and not before, Settings on its Setup tab, once, in front of the
    window and with the focus; "Setup needs attention" in the window after
    that check, not during it. *Not yet run.*
35. **Every way the window opens.** With setup not ready: a Dock reopen with
    no window; the drop-down's "iSCSI/NVMe/TCP Initiator…" with the window
    closed; an attach-at-login run that ends with failures, with the menu bar
    item shown and hidden. *Expected:* Setup opens with the window once each
    time, and in the login case neither takes the focus from the app in
    front; with the window open, the drop-down's item opens nothing new.
    Close Setup, switch apps and come back: it does not reopen. Close the
    window and open it again: it does. With setup ready, a silent login
    launch opens nothing. *Not yet run.*
36. **The Setup tab.** *Expected:* the banner's Open Setup moves a Settings
    window open on General to Setup; the drop-down's "Finish setting up",
    with no window and the Dock icon off, brings up the icon and Settings on
    Setup; Settings resizes between General (480 wide) and Setup (580 ×
    600), and Setup scrolls with Diagnostics open; after an auto-open, ⌘,
    opens on Setup, the tab last shown (record whether that reads as wrong).
    Settings coming up behind the window points at its opening from
    `onAppear`. *Not yet run.*
37. **Uninstall from Settings.** Remove iSCSI/NVMe/TCP Initiator… on the
    Setup tab, through to Move App to Trash. *Expected:* the sheet on the
    Settings window closes and the app quits; `servers.json` and the
    discovery secrets go with everything else of this account's. *Not yet
    run.*

**The traffic window**

38. **Opening it.** From Window → Traffic (⌘⇧T) and the
    drop-down. *Expected:* a small window floating above other apps',
    without taking the keyboard from the app in front; not opened at launch
    and not restored after a relaunch. With the chart off in Settings it says
    so, and Open Settings… opens General. It resizes, and the chart fills
    it. *Run in part, 60.4, macOS 26.7.3, 2026-11-29: the window resizes and
    the chart scales with it. The rest not checked.*
39. **With the Dock icon off.** Show in Dock off, the main window closed,
    Traffic from the drop-down. *Expected:* the Dock icon comes with the
    traffic window alone and goes when it closes (`dock` log); the chart
    samples only while the window is visible (`traffic` log: off screen when
    covered, minimized or closed). *Not yet run.*

## Fuzzing

Now in each engine's repository: iSCSIKit's `scripts/fuzz.sh` builds
`iscsi-pdu-fuzz`, NVMeKit's builds `nvme-pdu-fuzz`. Until the split one
harness covered both, as described here.

`scripts/fuzz.sh [seconds]` builds `pdu-fuzz` with AddressSanitizer and runs a
deterministic structure-aware mutation engine over the PDU decoder, login
parser, and text codec. Any crash reproduces from `pdu-fuzz derive <seed>
<iteration>`. Millions of inputs clean to date.

## Fuzzing campaigns (2026-08-13)

`scripts/fuzz-campaign.sh N seconds first-seed` runs N independent seeds under
AddressSanitizer. Independent seeds rather than one long run so that any
failure reproduces exactly via `pdu-fuzz derive <seed> <iteration>`.

| campaign | seeds | coverage | result |
|---|---|---|---|
| 1 | 1–100, 20 s each | PDU deframing (digest on/off), `AnyPDU` decode→encode, `TextParameters` | **0 failures** in 2007 s |
| 2 | 101–200, 20 s each | the above **plus** `ModeSense.writeCacheEnabled` and `SenseData` | **0 failures** in 2007 s |

The second campaign exists because the first built its binary before the new
target-facing parsers were added to the fuzz body — so campaign 1 never
executed them. Worth remembering: `fuzz-campaign.sh` builds once at the start,
so a fuzz target added mid-run is not covered by that run.

**No bugs were found by fuzzing.** The bounds hardening in `ModeSense` came
from reading the code, not from the fuzzer: a block-descriptor length past the
end of the buffer, and a zero-length mode page that would never advance the
cursor. Both are now rejected, and both are unit-tested.

This matters when judging what the clean result is worth. The engine is a
deterministic mutator with no coverage feedback, so a clean run means "no crash
on these inputs", not "no reachable crash". The parsers that matter most are
also covered by targeted unit tests over malformed input, which is the stronger
guarantee of the two.

Why parsing bugs here are crashes rather than wrong answers: `Data`'s accessors
in `Support/Endian.swift` are slice-tolerant but **not** bounds-checked —
`self[startIndex + offset]` traps. Any target-controlled parsing must prove its
offsets in bounds before reading.

## The update-postpone rule (manual, and awkward on purpose)

Replacing the bundle while a LUN is attached pulls the FSKit extension out from
under a live filesystem. `UpdateController` refuses to let that happen, and
`SPUInstallerDriver.installWithToolAndRelaunch:` calls the postpone hook before
it opens a connection to the installer — so returning `true` there stops the
installation, not merely the relaunch. That is the property under test.

The awkward part: **the postpone logic that runs is the one in the installed
version, not the one in the update.** A fix to this path can never be exercised
by shipping it; it takes the release *after*. So test it against a local feed.

1. Install the build under test on the acceptance VM, notarized as always.
2. Serve a doctored feed **on the VM itself, over loopback**. The app's
   Info.plist declares no App Transport Security exceptions, so plaintext HTTP
   to another machine on the LAN is refused inside the app with a network error
   that says nothing about ATS. `localhost` is exempt from that; a second Mac is
   not.

   Reuse a real, already-signed DMG — the enclosure has to survive signature
   checking, and the version comparison is read from the feed, so an existing
   DMG advertised under a higher build number gets Sparkle all the way to
   "Install and Relaunch":

   ```sh
   # on the VM, after scp'ing the DMG and appcast.xml over
   mkdir -p ~/feed && cp iSCSI-Initiator-0.3.2.dmg appcast.xml ~/feed/
   # edit ~/feed/appcast.xml: bump sparkle:version well past the installed
   # build, point the enclosure url at
   # http://localhost:8000/iSCSI-Initiator-0.3.2.dmg,
   # leave length and edSignature exactly as they are
   (cd ~/feed && python3 -m http.server 8000)
   ```

3. Redirect the feed without rebuilding — Sparkle reads this key from user
   defaults ahead of the Info.plist:

   ```sh
   defaults write me.herko.iSCSIInitiator SUFeedURL "http://localhost:8000/appcast.xml"
   ```

   Confirm it took effect before concluding anything: Sparkle 2 deprecated
   app-set feed URLs and has tightened where a feed may come from more than
   once, and this has not been checked against 2.9.5. If Check for Updates goes
   to GitHub anyway, edit `SUFeedURL` in `apps/iSCSIApp/Info.plist` and cut a
   throwaway build instead — slower, but it cannot be ignored.

4. Attach a LUN. Then Check for Updates → Install and Relaunch.

   Expected: an alert naming the attached volume, saying the update will install
   and relaunch once it is detached, offering **Detach and Install** and
   **Later**. Nothing is installed; the app does not quit.

5. Click Later, then eject the volume **in Finder** rather than using Detach.
   The update must install and the app relaunch anyway. This is the path that
   does not go through `AppModel.detach`, and it stayed broken for a while
   because the only release hook lived there.

6. `defaults delete me.herko.iSCSIInitiator SUFeedURL` when finished, or the VM
   keeps checking a web server that no longer exists.
