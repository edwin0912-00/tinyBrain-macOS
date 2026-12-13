#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
source_bundle="$repo_root/dist/tinyBrain.app"
applications="$HOME/Applications"
installed="$applications/tinyBrain.app"
pending="$applications/.tinyBrain-installing.app"
previous="$applications/.tinyBrain-previous.app"
backup_root="$HOME/Library/Application Support/tinyBrain Install Backups"

fail() { printf 'tinyBrain install: %s\n' "$1" >&2; exit 1; }
cleanup_pending() {
    if [ -d "$pending" ] && [ ! -L "$pending" ]; then rm -r -- "$pending"; fi
}
trap cleanup_pending EXIT

bash "$repo_root/scripts/verify-tinybrain-payload.sh" "$source_bundle"
bash "$repo_root/scripts/verify-canonical-identity.sh" "$source_bundle"
if pgrep -x tinyBrain >/dev/null; then
    fail "tinyBrain is running. Save your work and quit it before installing."
fi
[ ! -e "$pending" ] && [ ! -L "$pending" ] || fail "a previous installation is still pending"
[ ! -e "$previous" ] && [ ! -L "$previous" ] || fail "a previous installation needs recovery"
[ ! -L "$installed" ] || fail "canonical destination is a symlink"

if [ -e "$installed" ]; then
    old_id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$installed/Contents/Info.plist" 2>/dev/null || true)"
    [ "$old_id" = "com.local.tinybrain" ] || fail "refusing to replace a different app"
    mkdir -p "$backup_root"
    old_build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$installed/Contents/Info.plist" 2>/dev/null || true)"
    archive="$backup_root/tinyBrain-before-${old_build:-unknown}-$(date -u +%Y%m%dT%H%M%SZ).zip"
    [ ! -e "$archive" ] || fail "backup archive already exists"
    ditto -c -k --keepParent "$installed" "$archive"
    unzip -tqq "$archive" >/dev/null || fail "old app backup did not verify"
    printf 'tinyBrain install: previous app archived at %s\n' "$archive"
fi

mkdir -p "$applications"
ditto "$source_bundle" "$pending"
bash "$repo_root/scripts/verify-canonical-identity.sh" "$pending"

if [ -e "$installed" ]; then mv "$installed" "$previous"; fi
if ! mv "$pending" "$installed"; then
    if [ -e "$previous" ]; then mv "$previous" "$installed"; fi
    fail "could not place the new app"
fi
if ! bash "$repo_root/scripts/verify-canonical-identity.sh" "$installed"; then
    rm -r -- "$installed"
    if [ -e "$previous" ]; then mv "$previous" "$installed"; fi
    fail "new app failed verification; old app restored"
fi

if [ -e "$previous" ]; then rm -r -- "$previous"; fi
if [ -d "$source_bundle" ] && [ ! -L "$source_bundle" ]; then
    rm -r -- "$source_bundle"
fi
printf 'tinyBrain install: updated %s; user data was not moved\n' "$installed"
