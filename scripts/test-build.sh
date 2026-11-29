#!/bin/bash
# Build a notarized test build of a commit on this Mac, with no GitHub round trip.
#
#   scripts/test-build.sh <build-number> [<commit>] [--skip-notarize]
#
#   scripts/test-build.sh 59.1                 HEAD, as build 59.1
#   scripts/test-build.sh 59.2 feat/settings   another commit
#
# The output is build/test-builds/iSCSI-Initiator-<version>-<build>.zip: the
# app, notarized and stapled, for a test VM. It is the release pipeline itself,
# `scripts/release.sh --app-only`, which stops before the DMG. Only committed
# work is built: uncommitted changes in this checkout are not in it.
#
# The build number must be the commit's CURRENT_PROJECT_VERSION plus a point
# number (59.1, 59.2, ... on a commit at 59). A test build numbered like a
# release can pass for that release, on a VM and to Sparkle alike. Sparkle
# compares the whole string, so 59.1 sits above 59 and below the release after.
#
# What this does around release.sh, and why:
#
#   * It builds in a private clone, at a fixed path under ~/Library/Caches, so
#     Xcode's DerivedData and package caches carry over between runs. The clone
#     is named iSCSI-NVMe-TCP because xcodegen names the package reference after
#     the checkout directory (CLAUDE.md). There, the build number is set, the
#     project regenerated with the pinned xcodegen, and the result committed.
#     That commit never leaves the clone, which cannot push.
#
#   * It runs release.sh in a sandbox that denies LaunchServices registration.
#     `xcodebuild archive` registers what it builds (measured on a dummy app,
#     2026-11-23), and on a Mac running an installed copy that registration is
#     a second claimant to the FSKit module: `mount -F` stops resolving the
#     name, and on 26.x and 27.2 a new registration of the module can drop its
#     FSKit enabled entry. The sandbox stops it at the source: xcodebuild still
#     runs the step, which registers nothing and says nothing.
#
#   * Afterwards it lists every registered copy of the app and its module, and
#     unregisters any that live in the clone or in DerivedData.
#
# Notary credentials are release.sh's: the `iSCSINotary` keychain profile, or
# ASC_KEY_PATH, ASC_KEY_ID and ASC_ISSUER_ID in the environment.
#
# --skip-notarize builds an -UNNOTARIZED zip for testing this script. Never
# install that anywhere; release.sh says why.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
CACHE="${TEST_BUILD_CACHE:-$HOME/Library/Caches/iSCSI-NVMe-TCP-test-builds}"
CLONE="$CACHE/iSCSI-NVMe-TCP"
OUT="$REPO/build/test-builds"
LSREG="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
INSTALLED="/Applications/iSCSI Initiator.app"

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { printf '\033[31mFATAL: %s\033[0m\n' "$*" >&2; exit 1; }

BUILD="" REF="" RELEASE_ARGS=(--app-only)
for arg in "$@"; do
    case "$arg" in
        --skip-notarize) RELEASE_ARGS+=(--skip-notarize) ;;
        -*) die "unknown option: $arg" ;;
        *)
            if [ -z "$BUILD" ]; then BUILD=$arg
            elif [ -z "$REF" ]; then REF=$arg
            else die "too many arguments"; fi
            ;;
    esac
done
[ -n "$BUILD" ] || die "usage: scripts/test-build.sh <build-number> [<commit>] [--skip-notarize]"
REF=${REF:-HEAD}

# ------------------------------------------------------------------ what to build
SHA=$(git -C "$REPO" rev-parse --verify --quiet "$REF^{commit}") \
    || die "not a commit: $REF"
SHORT=$(git -C "$REPO" rev-parse --short "$SHA")
yml_value() { git -C "$REPO" show "$SHA:apps/project.yml" \
    | awk -v k="$1:" '$1 == k {gsub(/"/, "", $2); print $2; exit}'; }
BASE=$(yml_value CURRENT_PROJECT_VERSION)
VERSION=$(yml_value MARKETING_VERSION)
[ -n "$BASE" ] && [ -n "$VERSION" ] || die "could not read the version from $SHORT:apps/project.yml"

[[ "$BUILD" =~ ^([0-9]+)\.[1-9][0-9]*$ ]] && [ "${BASH_REMATCH[1]}" = "$BASE" ] || die \
"a test build of $SHORT is numbered $BASE.<n>, not $BUILD. That commit is build
$BASE; a test build numbered like a release can pass for that release."

case " ${RELEASE_ARGS[*]} " in
    *" --skip-notarize "*) ZIP_NAME="iSCSI-Initiator-$VERSION-$BUILD-UNNOTARIZED.zip" ;;
    *)                     ZIP_NAME="iSCSI-Initiator-$VERSION-$BUILD.zip" ;;
esac
[ ! -e "$OUT/$ZIP_NAME" ] || die "$OUT/$ZIP_NAME already exists. One build number
names one build: use the next one, or delete that file if it was never installed."

if [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ] && [ "$REF" = HEAD ]; then
    printf '\033[33m  warning: uncommitted changes in %s are not in this build\033[0m\n' "$REPO"
fi
echo "  commit                 $SHORT $(git -C "$REPO" log -1 --format=%s "$SHA")"
echo "  version                $VERSION ($BUILD)"

# ------------------------------------------------------------------ the clone
say "preparing the build clone"
if [ ! -d "$CLONE/.git" ]; then
    mkdir -p "$CACHE"
    git clone -q --no-checkout "$REPO" "$CLONE"
    # Nothing made here is ever pushed: the commit below exists to keep
    # release.sh's drift gate meaningful, not to be shared.
    git -C "$CLONE" remote set-url --push origin "no-push: test-build clone"
fi
git -C "$CLONE" fetch -q --no-tags "$REPO" \
    "+refs/heads/*:refs/remotes/src/*" "+HEAD:refs/remotes/src/HEAD"
git -C "$CLONE" cat-file -e "$SHA^{commit}" 2>/dev/null \
    || die "$SHORT is not on a branch of $REPO, so the clone cannot fetch it"
git -C "$CLONE" -c advice.detachedHead=false checkout -q --force --detach "$SHA"
git -C "$CLONE" clean -q -fdx -e /build/

grep -q -- '--app-only' "$CLONE/scripts/release.sh" \
    || die "$SHORT predates release.sh --app-only, which this script runs"

XG_VERSION=$(awk -F= '/^XCODEGEN_VERSION=/ {print $2; exit}' "$CLONE/scripts/install-build-tools.sh")
# `|| true`: on the first run the directory does not exist, find fails, and
# under pipefail that would end the script here without a word.
XG=$(find "$CACHE/tools/xcodegen-$XG_VERSION" -type f -name xcodegen -perm -100 2>/dev/null | head -1 || true)
if [ -z "$XG" ]; then
    "$CLONE/scripts/install-build-tools.sh" "$CACHE/tools" xcodegen >/dev/null
    XG=$(find "$CACHE/tools/xcodegen-$XG_VERSION" -type f -name xcodegen -perm -100 | head -1)
fi
[ -x "$XG" ] || die "could not install xcodegen $XG_VERSION"
echo "  xcodegen               $XG_VERSION"

# The build number, in project.yml and the regenerated project. Every line the
# regeneration changes must be a CURRENT_PROJECT_VERSION: anything else means
# the commit's project had drifted from its project.yml, and the build would
# not be the commit.
sed -i '' -E "s/^(    CURRENT_PROJECT_VERSION: )\"$BASE\"\$/\1\"$BUILD\"/" "$CLONE/apps/project.yml"
[ "$(git -C "$CLONE" diff --numstat -- apps/project.yml | awk '{print $1 $2}')" = 11 ] \
    || die "could not set CURRENT_PROJECT_VERSION in apps/project.yml"
( cd "$CLONE/apps" && SWIFT_DETERMINISTIC_HASHING=1 "$XG" generate --quiet )
PBX=apps/iSCSIInitiator.xcodeproj/project.pbxproj
stray=$(git -C "$CLONE" diff -U0 -- "$PBX" | grep -E '^[-+][^-+]' \
        | grep -v 'CURRENT_PROJECT_VERSION = ' || true)
[ -z "$stray" ] || die "regenerating $SHORT's project changed more than the build number:
$stray
Its .pbxproj has drifted from apps/project.yml; CI would fail it too."
git -C "$CLONE" -c user.name="test-build" -c user.email="test-build@localhost" \
    commit -q -am "Test build $BUILD of $SHORT"

# ------------------------------------------------------------------ build
SANDBOX="$CACHE/no-launchservices.sb"
cat >"$SANDBOX" <<'EOF'
(version 1)
(allow default)
(deny mach-lookup (global-name "com.apple.lsd.modifydb"))
EOF

say "release.sh ${RELEASE_ARGS[*]}, with LaunchServices registration denied"
rm -f "$CLONE/build/$ZIP_NAME"
# RELEASE_SH_IN_SANDBOX: macOS will not nest sandboxes, so release.sh turns off
# Xcode's own around package manifests (it says why).
( cd "$CLONE" && PATH="$(dirname "$XG"):$PATH" RELEASE_SH_IN_SANDBOX=1 \
    sandbox-exec -f "$SANDBOX" scripts/release.sh "${RELEASE_ARGS[@]}" )
[ -f "$CLONE/build/$ZIP_NAME" ] || die "release.sh finished without $CLONE/build/$ZIP_NAME"
mkdir -p "$OUT"
cp "$CLONE/build/$ZIP_NAME" "$OUT/$ZIP_NAME"

# ------------------------------------------------------------------ the sweep
say "registered copies of the app"
records=$("$LSREG" -dump 2>/dev/null | python3 -c '
import re, sys
for r in sys.stdin.read().split("\n" + "-" * 80 + "\n"):
    ident = re.search(r"^identifier:\s+(\S+)", r, re.M)
    path = re.search(r"^path:\s+(.*?)(?: \(0x[0-9a-f]+\))?$", r, re.M)
    if ident and path and ident.group(1) in ("me.herko.iSCSIInitiator", "me.herko.iSCSIInitiator.fsext"):
        print(path.group(1))
' | sort -u)
while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "$path" in
        "$INSTALLED"|"$INSTALLED"/*) echo "  installed  $path" ;;
        "$CACHE"/*|*/DerivedData/*)
            "$LSREG" -u "$path" >/dev/null 2>&1 || true
            echo "  removed    $path" ;;
        *) echo "  other      $path" ;;
    esac
done <<<"$records"
pluginkit -m -A -D -v -i me.herko.iSCSIInitiator.fsext 2>/dev/null | sed 's/^/  pluginkit  /'

say "done"
echo "  $OUT/$ZIP_NAME"
