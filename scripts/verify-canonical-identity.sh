#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
bundle="${1:?Usage: verify-canonical-identity.sh path/to/tinyBrain.app}"
info="$bundle/Contents/Info.plist"

fail() { printf 'canonical identity: %s\n' "$1" >&2; exit 1; }
read_plist() { /usr/libexec/PlistBuddy -c "Print $1" "$info" 2>/dev/null; }

[ -d "$bundle" ] && [ ! -L "$bundle" ] || fail "bundle missing or symlinked"
[ -f "$info" ] || fail "Info.plist missing"
[ "$(read_plist CFBundleIdentifier)" = "com.local.tinybrain" ] || fail "wrong bundle ID"
[ "$(read_plist CFBundleName)" = "tinyBrain" ] || fail "wrong bundle name"
[ "$(read_plist CFBundleDisplayName)" = "tinyBrain" ] || fail "wrong display name"

source_version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$repo_root/Resources/Info.plist")"
[ "$(read_plist CFBundleShortVersionString)" = "$source_version" ] || fail "wrong visible version"
build_number="$(read_plist CFBundleVersion)"
[[ "$build_number" =~ ^[1-9][0-9]*$ ]] || fail "build number must be a positive integer"
[ "$(read_plist TinyBrainSourceCommit)" = "$(git -C "$repo_root" rev-parse HEAD)" ] || fail "source commit mismatch"
if read_plist LSEnvironment:TINYBRAIN_DATA_DIR >/dev/null; then
    fail "installed app must use the canonical Application Support data root"
fi

codesign --verify --deep --strict "$bundle" >/dev/null 2>&1 || fail "invalid signature"
team="$(codesign -d --verbose=4 "$bundle" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[[ "${TINYBRAIN_TEAM_ID:-}" =~ ^[A-Z0-9]{10}$ ]] || fail "set TINYBRAIN_TEAM_ID to the expected signing team"
[ "$team" = "$TINYBRAIN_TEAM_ID" ] || fail "wrong signing team or ad-hoc signature"
printf 'canonical identity: tinyBrain %s (%s), team %s, source %s\n' \
    "$source_version" "$build_number" "$team" "$(read_plist TinyBrainSourceCommit)"
