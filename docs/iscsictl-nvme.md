# NVMe namespace commands

The CLI can save a namespace target, expose it as a disk, detach it, and remove its saved configuration.
The iSCSI Initiator app, enabled FSKit extension, and daemon must be installed.

## Usage

The tool is installed at
`/Applications/iSCSI Initiator.app/Contents/MacOS/iscsictl`.
Setup can add a link in `/usr/local/bin` so it can be invoked as `iscsictl`.

Run `iscsictl nvme show-hostnqn` to print this Mac's default host NQN on one
line. Use this value in the NAS allowed-hosts list. The command reads the
platform UUID locally and works without a running daemon or a target connection.
For a test connection, `discover`, `verify`, and the bench commands can present
a different identity using `--host-nqn` or `NVME_HOST_NQN`. The command-line
option takes precedence. `show-hostnqn` always prints the platform-derived value.

Run these commands as the logged-in user. Replace the placeholder values first:

```bash
iscsictl nvme add '<target-host>' --port '<target-port>' --subsystem '<subsystem-nqn>' --nsid '<namespace-id>'
iscsictl nvme list
iscsictl nvme attach '<target-host>' --port '<target-port>' --subsystem '<subsystem-nqn>' --nsid '<namespace-id>'
iscsictl nvme detach '<target-host>' --port '<target-port>' --subsystem '<subsystem-nqn>' --nsid '<namespace-id>'
iscsictl nvme remove '<target-host>' --port '<target-port>' --subsystem '<subsystem-nqn>' --nsid '<namespace-id>'
```

Add uses the daemon's XPC interface and preserves an existing matching record.
An existing target reports its saved ID. The --name option applies to new targets.
Configuration belongs to the logged-in account. Run without sudo.
The next FSKit login reads the saved configuration without a daemon restart.

`iscsictl nvme list` prints one aligned row per saved NVMe namespace, including
detached namespaces. The columns are host, port, subsystem NQN, NSID, and
device. An empty list prints only the header. For each row, list waits for
any active CLI or app attach or detach on that namespace and holds a shared lock
while reading its disk and backing mount. Different rows can reflect
different points in time. An attach or detach waits for readers to finish.
The CLI commands `attach`, `detach`, and `remove` and the app’s attach and
detach operations share the namespace writer lock. `add` saves configuration
through the daemon independently of this lock. When a namespace lock is busy,
the CLI prints a waiting message to stderr and retries for up to 30 seconds
before reporting a timeout. For `list`, the limit applies to each namespace.

| DEVICE | Meaning |
| --- | --- |
| `/dev/disk18` | DiskImages lists this whole disk and the namespace has its expected backing mount for the current account. |
| `/dev/disk18 (stale)` | DiskImages still lists the whole disk, but the expected backing mount is missing. |
| `-` | DiskImages lists no whole disk for this account's namespace image. |

A release `iscsid` requires the project's Developer ID signed `iscsictl`.
For a SwiftPM development build, use a debug daemon in the development VM.

Remove uses the same host, port, subsystem NQN, and namespace ID to find and
delete the saved target through the daemon's XPC interface. It prints the removed
ID; an absent target is a successful no-op. Like add, it belongs to the logged-in
account and must run without sudo. Remove refuses with a device-in-use error
and preserves the configuration if the namespace is still mounted or its disk
is still attached. Run `nvme detach` successfully before removing it. A busy
disk that cannot be detached cannot be removed either.
The daemon waits up to its unit-claim timeout (10 seconds by default) for a
login, session, or logout to finish before refusing deletion. This lets a remove
immediately after detach wait for the daemon's final flush and logout. New
logins are blocked while deletion itself is running. The busy check is
daemon-wide and keyed by target name and unit: a session belonging to another
account or using another portal can also block removal. That session must close
before retrying; the current user may not be able to detach it.

The CLI and daemon must both be updated: remove uses a checked deletion
interface and never falls back to unchecked deletion. The exact saved record is
checked again before deletion; concurrent configuration changes cause an error.
Duplicate namespace records with distinct IDs can be removed one at a time.
Duplicate IDs are refused before credentials or records are deleted because they
may identify another namespace too; remove that target in the app to repair them.
Only this namespace's own backing image is checked, so an unrelated stale image
does not prevent removal.

If XPC disconnects or times out, the command reports that the result could not be
confirmed; deletion may already have completed. Refresh the saved target list or
retry `nvme remove` (an absent target remains a successful no-op).

Attach uses FSKit and hdiutil with -nomount. Both a new attachment and an
existing attachment print only the whole-disk path to stdout. The backing
mount directory is reported on stderr. Detach finds the whole disk by its image path, detaches
it, unmounts the backing FSKit volume, and removes the mount directory.
A busy disk causes detach to fail while preserving the backing mount.

If the target has stopped answering, detach takes about a minute. The disk goes
first, then the backing volume refuses to unmount for some seconds, so detach
keeps trying for 30 seconds. If it still fails, run it again once the target is
back: nothing is lost.

A stalled target is bounded by the daemon's timeouts. A wedged FSKit extension
is not: these commands can block in the kernel until the extension is released
or killed, like anything else that touches the volume.

## Tracing

`discover`, `verify` and the benches take `--log-level`, which writes timestamped
lines to stderr. Level 1 summarizes connection setup and each command with its
outcome. Level 2 adds the fields of every PDU. `add`, `remove`, `attach` and `detach` have
no trace, because the daemon does that work.
