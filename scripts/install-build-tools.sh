#!/bin/bash
#
# install-build-tools.sh — xcodegen and create-dmg at pinned versions, each
# verified before anything runs it. CI and release both install through here.
#
#   scripts/install-build-tools.sh <dir> [xcodegen] [create-dmg]
#
# With no tool names, installs both. Each tool's directory is appended to
# $GITHUB_PATH when that is set (so later workflow steps find it) and printed.
#
# Why not `brew install`: the release job runs these with the signing
# certificates, the notary key and the Sparkle private key on the machine, and
# a Homebrew formula is whatever the tap says today. And xcodegen's output is
# what CI's drift check compares the committed .pbxproj against, so a new
# xcodegen arriving unannounced could fail every build over a project nobody
# touched. To move a pin: change the version and its hash or commit here, and
# regenerate the project with that xcodegen in the same change.

set -euo pipefail

XCODEGEN_VERSION=2.47.0
# GitHub's own sha256 digest for the release asset `xcodegen.zip`.
XCODEGEN_SHA256=6ef12a3ef5327c2c713397f46d9160550f8b1cdc5c925cd884d65c77c9f696cd
CREATE_DMG_TAG=v1.3.0
# The commit the tag names; a tag can be moved, a commit hash cannot.
CREATE_DMG_COMMIT=a2b71d0fda6d0df2a86dc7f67082d4d73e84c59f

dest=${1:?usage: install-build-tools.sh <dir> [xcodegen] [create-dmg]}
shift
tools=("$@")
[ ${#tools[@]} -gt 0 ] || tools=(xcodegen create-dmg)
mkdir -p "$dest"

publish() {
    [ -n "${GITHUB_PATH:-}" ] && echo "$1" >> "$GITHUB_PATH"
    echo "$1"
}

for tool in "${tools[@]}"; do
    case "$tool" in
    xcodegen)
        zip="$dest/xcodegen-$XCODEGEN_VERSION.zip"
        curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 -o "$zip" \
            "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip"
        echo "$XCODEGEN_SHA256  $zip" | shasum -a 256 -c - >/dev/null \
            || { rm -f "$zip"; echo "xcodegen $XCODEGEN_VERSION does not match its pinned hash" >&2; exit 1; }
        rm -rf "$dest/xcodegen-$XCODEGEN_VERSION"
        unzip -q "$zip" -d "$dest/xcodegen-$XCODEGEN_VERSION"
        # Run from where it unpacked: xcodegen finds its setting presets
        # relative to its own binary.
        bin=$(find "$dest/xcodegen-$XCODEGEN_VERSION" -type f -name xcodegen -perm -100 | head -1)
        [ -n "$bin" ] || { echo "no xcodegen binary in the $XCODEGEN_VERSION release" >&2; exit 1; }
        publish "$(dirname "$bin")"
        ;;
    create-dmg)
        dir="$dest/create-dmg"
        rm -rf "$dir"
        mkdir -p "$dir"
        git -C "$dir" init -q
        git -C "$dir" fetch -q --depth 1 https://github.com/create-dmg/create-dmg "$CREATE_DMG_COMMIT" \
            || { rm -rf "$dir"; echo "failed to fetch create-dmg $CREATE_DMG_COMMIT" >&2; exit 1; }
        got=$(git -C "$dir" rev-parse FETCH_HEAD)
        if [ "$got" != "$CREATE_DMG_COMMIT" ]; then
            rm -rf "$dir"
            echo "create-dmg $CREATE_DMG_TAG is $got, pinned $CREATE_DMG_COMMIT" >&2
            exit 1
        fi
        git -C "$dir" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD \
            || { rm -rf "$dir"; exit 1; }
        # The script finds its support/ directory beside itself.
        publish "$dir"
        ;;
    *)
        echo "unknown tool: $tool" >&2
        exit 2
        ;;
    esac
done
