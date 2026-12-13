#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "Commit tracked source changes before building an installable tinyBrain." >&2
    exit 1
fi

sign_identity="${TINYBRAIN_SIGN_IDENTITY:-}"
if [ -z "$sign_identity" ]; then
    sign_identity="$(security find-identity -v -p codesigning | awk '/Apple Development:/ { print $2; exit }')"
fi
[ -n "$sign_identity" ] || { echo "Apple Development signing identity not found." >&2; exit 1; }

swift build -c release -Xswiftc -warnings-as-errors
stage_root="$(mktemp -d "${TMPDIR:-/tmp}/tinybrain-package.XXXXXX")"
trap 'if [ -d "$stage_root" ]; then rm -r -- "$stage_root"; fi' EXIT
bundle="$stage_root/tinyBrain.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
swift Resources/MakeIcon.swift .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o "$bundle/Contents/Resources/AppIcon.icns"
cp .build/release/tinyBrain "$bundle/Contents/MacOS/tinyBrain"
cp Resources/Info.plist "$bundle/Contents/Info.plist"
if [ -d Licenses ]; then cp -R Licenses "$bundle/Contents/Resources/"; fi
if [ -f COMPONENTS.md ]; then cp COMPONENTS.md "$bundle/Contents/Resources/"; fi
/usr/libexec/PlistBuddy -c "Set CFBundleVersion $(git rev-list --count HEAD)" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add TinyBrainSourceCommit string $(git rev-parse HEAD)" "$bundle/Contents/Info.plist"
codesign --force --sign "$sign_identity" "$bundle"
./scripts/verify-tinybrain-payload.sh "$bundle"
bash ./scripts/verify-canonical-identity.sh "$bundle"

mkdir -p dist
touch dist/.metadata_never_index
if [ -L dist/tinyBrain.app ]; then
    echo "Refusing to replace a symlinked build product." >&2
    exit 1
fi
if [ -e dist/tinyBrain.app ]; then rm -r -- dist/tinyBrain.app; fi
mv "$bundle" dist/tinyBrain.app
du -sh dist/tinyBrain.app
