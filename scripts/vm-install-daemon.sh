#!/bin/bash
# vm-install-daemon.sh — build iscsid and install it as a LaunchDaemon on the VM.
# Run from the repo root on the host.
#
#   scripts/vm-install-daemon.sh [vm-host]
#
# The daemon vends its XPC service with NSXPCListener(machServiceName:), which
# requires launchd to own the Mach service name — running the binary from a
# shell leaves the listener with nothing to attach to, and every client gets
# "Couldn't communicate with a helper application".
set -euo pipefail

# The rsync below mirrors the current directory with --delete, so run from
# anywhere else and it replaces the VM's tree with that directory.
cd "$(dirname "$0")/.."

VM=${1:-herko@192.168.0.34}
PASS=${ISCSI_VM_PASS:-}
if [ -z "$PASS" ]; then
    if [ -t 0 ]; then
        read -r -s -p "VM sudo password for $VM: " PASS
        echo >&2
    else
        echo "ISCSI_VM_PASS is not set and stdin is not a TTY" >&2
        exit 1
    fi
fi
LABEL=me.herko.iSCSIInitiator.daemon

echo "== sync source"
rsync -a --delete \
    --exclude .build --exclude .git --exclude apps/build --exclude .swiftpm \
    --exclude .secret --exclude .mutual-secret --exclude '*.secret' \
    --exclude '*.p8' --exclude '*.p12' --exclude '*.pfx' --exclude '*.pem' --exclude '*.key' \
    --exclude sparkle_ed_key --exclude '.env' --exclude '.env.*' \
    --exclude .claude --exclude .crush \
    ./ "$VM":iSCSI/

echo "== build iscsid (debug)"
# Debug on purpose, not laziness. ClientAuthorization applies a Developer ID
# code-signing requirement to every XPC connection, and the clients on this VM
# are exactly what that rejects: an Apple-Development-signed appex and an ad-hoc
# iscsictl. A release daemon here would refuse every connection and look like a
# broken XPC service. The DEBUG bypass exists for this script; keep using it.
# If perf work ever needs a release daemon on the VM, that is the day the
# clients there get Developer ID signatures too.
ssh -o BatchMode=yes "$VM" "cd ~/iSCSI && swift build -c debug --product iscsid 2>&1 | tail -2"

run_remote_sudo() {
    local script="$1"
    # Deliver the sudo password on stdin (first line only) rather than
    # interpolating it into the remote command line or process argv.
    printf '%s\n' "$PASS" | ssh -o BatchMode=yes "$VM" "sudo -S -p '' sh -c $(printf '%q' "$script")"
}

echo "== install binary + plist"
# The shipping plist (apps/iSCSIApp/LaunchDaemons/) uses BundleProgram, which is
# resolved relative to the app bundle and is therefore meaningless for a loose
# binary in /usr/local/libexec. Rather than check in a second plist — the exact
# thing that let the two previous copies drift apart — synthesize the dev one
# here from the same label. It is the only difference between the two, and it is
# visible in six lines instead of buried in a parallel file.
run_remote_sudo "
  set -eu
  mkdir -p /usr/local/libexec
  install -m 755 \"\$HOME/iSCSI/.build/debug/iscsid\" /usr/local/libexec/iscsid
  cat > \"/Library/LaunchDaemons/$LABEL.plist\" <<'PLIST'
<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>Program</key><string>/usr/local/libexec/iscsid</string>
  <key>MachServices</key><dict><key>$LABEL</key><true/></dict>
  <key>ProcessType</key><string>Adaptive</string>
  <key>Umask</key><integer>63</integer>
</dict></plist>
PLIST
  chmod 644 \"/Library/LaunchDaemons/$LABEL.plist\"
  chown root:wheel \"/Library/LaunchDaemons/$LABEL.plist\"
"

echo "== (re)load the service"
# bootout first so a rebuild actually replaces the running daemon; ignore the
# error when it was not loaded.
run_remote_sudo "
  set -eu
  launchctl bootout system/$LABEL 2>/dev/null || true
  launchctl bootstrap system \"/Library/LaunchDaemons/$LABEL.plist\"
  sleep 1
  launchctl print system/$LABEL | head -12
"

echo "== done"
echo "   iscsid now logs through os.Logger, not /var/log/iscsid.err. On the VM:"
echo "     log show --predicate 'subsystem == \"me.herko.iSCSIInitiator\"' --last 10m"
echo "     log stream --predicate 'subsystem == \"me.herko.iSCSIInitiator\"'"
