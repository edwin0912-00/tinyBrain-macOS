#!/bin/bash
set -euo pipefail

# Usage:
#   ./scripts/verify-tinybrain-payload.sh [path/to/tinyBrain.app]
#   ./scripts/verify-tinybrain-payload.sh --self-test-negative
#
# If no argument is provided, defaults to dist/tinyBrain.app

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Subroutine: run suite of negative fixture tests
run_self_test_negative() {
    echo "=== Running negative verifier fixture suite for tinyBrain payload ==="
    local tmpdir
    tmpdir="$(mktemp -d /tmp/tinybrain_payload_test.XXXXXX)"
    trap 'rm -rf "$tmpdir"' EXIT

    local failed_count=0

    # Negative Case 1: Non-existent bundle
    if "$0" "$tmpdir/NonExistent.app" >/dev/null 2>&1; then
        echo "FAIL: Non-existent bundle unexpectedly passed!" >&2
        failed_count=$((failed_count + 1))
    else
        echo "PASS: Non-existent bundle rejected properly."
    fi

    # Negative Case 2: Corrupted bundle missing Contents/MacOS
    mkdir -p "$tmpdir/BadStructure.app/Contents"
    if "$0" "$tmpdir/BadStructure.app" >/dev/null 2>&1; then
        echo "FAIL: Bad structure bundle unexpectedly passed!" >&2
        failed_count=$((failed_count + 1))
    else
        echo "PASS: Bad structure rejected properly."
    fi

    # Negative Case 3: Missing or invalid Mach-O binary
    mkdir -p "$tmpdir/BadBinary.app/Contents/MacOS" "$tmpdir/BadBinary.app/Contents/Resources"
    touch "$tmpdir/BadBinary.app/Contents/MacOS/tinyBrain"
    chmod +x "$tmpdir/BadBinary.app/Contents/MacOS/tinyBrain"
    if "$0" "$tmpdir/BadBinary.app" >/dev/null 2>&1; then
        echo "FAIL: Non-Mach-O binary unexpectedly passed!" >&2
        failed_count=$((failed_count + 1))
    else
        echo "PASS: Non-Mach-O binary rejected properly."
    fi

    # Negative Case 4: Info.plist missing required AppleEvents rationale
    mkdir -p "$tmpdir/MissingRationale.app/Contents/MacOS" "$tmpdir/MissingRationale.app/Contents/Resources"
    # Copy a real Mach-O binary from /bin/echo to satisfy file check
    cp /bin/echo "$tmpdir/MissingRationale.app/Contents/MacOS/tinyBrain"
    cat <<'PLIST' > "$tmpdir/MissingRationale.app/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.local.tinybrain</string>
<key>CFBundleName</key><string>tinyBrain</string>
<key>CFBundleExecutable</key><string>tinyBrain</string>
<key>CFBundleShortVersionString</key><string>0.4.0</string>
<key>CFBundleVersion</key><string>5</string>
<key>NSScreenCaptureUsageDescription</key><string>Screen capture rationale</string>
<key>NSHumanReadableCopyright</key><string>Copyright info</string>
</dict></plist>
PLIST
    touch "$tmpdir/MissingRationale.app/Contents/Resources/AppIcon.icns"
    mkdir -p "$tmpdir/MissingRationale.app/Contents/Resources/Licenses"
    touch "$tmpdir/MissingRationale.app/Contents/Resources/Licenses/Cotabby-AGPL-3.0.txt"
    touch "$tmpdir/MissingRationale.app/Contents/Resources/COMPONENTS.md"
    codesign --force --sign - "$tmpdir/MissingRationale.app" >/dev/null 2>&1 || true

    if "$0" "$tmpdir/MissingRationale.app" >/dev/null 2>&1; then
        echo "FAIL: Bundle missing NSAppleEventsUsageDescription unexpectedly passed!" >&2
        failed_count=$((failed_count + 1))
    else
        echo "PASS: Bundle missing NSAppleEventsUsageDescription rejected properly."
    fi

    # Negative Case 5: Leaked source files into payload
    mkdir -p "$tmpdir/LeakedSource.app/Contents/MacOS" "$tmpdir/LeakedSource.app/Contents/Resources"
    cp /bin/echo "$tmpdir/LeakedSource.app/Contents/MacOS/tinyBrain"
    cat <<'PLIST' > "$tmpdir/LeakedSource.app/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.local.tinybrain</string>
<key>CFBundleName</key><string>tinyBrain</string>
<key>CFBundleExecutable</key><string>tinyBrain</string>
<key>CFBundleShortVersionString</key><string>0.4.0</string>
<key>CFBundleVersion</key><string>5</string>
<key>NSScreenCaptureUsageDescription</key><string>Screen capture rationale</string>
<key>NSAppleEventsUsageDescription</key><string>AppleEvents rationale</string>
<key>NSHumanReadableCopyright</key><string>Copyright info</string>
</dict></plist>
PLIST
    touch "$tmpdir/LeakedSource.app/Contents/Resources/AppIcon.icns"
    mkdir -p "$tmpdir/LeakedSource.app/Contents/Resources/Licenses"
    touch "$tmpdir/LeakedSource.app/Contents/Resources/Licenses/Cotabby-AGPL-3.0.txt"
    touch "$tmpdir/LeakedSource.app/Contents/Resources/COMPONENTS.md"
    touch "$tmpdir/LeakedSource.app/Contents/Resources/LeakedFile.swift"
    codesign --force --sign - "$tmpdir/LeakedSource.app" >/dev/null 2>&1 || true

    if "$0" "$tmpdir/LeakedSource.app" >/dev/null 2>&1; then
        echo "FAIL: Bundle with leaked .swift source files unexpectedly passed!" >&2
        failed_count=$((failed_count + 1))
    else
        echo "PASS: Bundle with leaked .swift source files rejected properly."
    fi

    # Negative Case 6: Missing mandatory Cotabby AGPL license in bundled Resources
    mkdir -p "$tmpdir/MissingLicense.app/Contents/MacOS" "$tmpdir/MissingLicense.app/Contents/Resources"
    cp /bin/echo "$tmpdir/MissingLicense.app/Contents/MacOS/tinyBrain"
    cat <<'PLIST' > "$tmpdir/MissingLicense.app/Contents/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.local.tinybrain</string>
<key>CFBundleName</key><string>tinyBrain</string>
<key>CFBundleExecutable</key><string>tinyBrain</string>
<key>CFBundleShortVersionString</key><string>0.4.0</string>
<key>CFBundleVersion</key><string>5</string>
<key>NSScreenCaptureUsageDescription</key><string>Screen capture rationale</string>
<key>NSAppleEventsUsageDescription</key><string>AppleEvents rationale</string>
<key>NSHumanReadableCopyright</key><string>Copyright info</string>
</dict></plist>
PLIST
    touch "$tmpdir/MissingLicense.app/Contents/Resources/AppIcon.icns"
    mkdir -p "$tmpdir/MissingLicense.app/Contents/Resources/Licenses"
    touch "$tmpdir/MissingLicense.app/Contents/Resources/COMPONENTS.md"
    codesign --force --sign - "$tmpdir/MissingLicense.app" >/dev/null 2>&1 || true

    if "$0" "$tmpdir/MissingLicense.app" >/dev/null 2>&1; then
        echo "FAIL: Bundle missing Cotabby AGPL license unexpectedly passed!" >&2
        failed_count=$((failed_count + 1))
    else
        echo "PASS: Bundle missing Cotabby AGPL license rejected properly."
    fi

    if [ "$failed_count" -gt 0 ]; then
        echo "ERROR: $failed_count negative tests failed." >&2
        exit 1
    fi

    echo "SUCCESS: All 6 negative fixture checks passed (all invalid bundles rejected)."
    exit 0
}

if [ "${1:-}" = "--self-test-negative" ]; then
    run_self_test_negative
fi

TARGET_BUNDLE="${1:-"$REPO_ROOT/dist/tinyBrain.app"}"

echo "=== Verifying tinyBrain payload: $TARGET_BUNDLE ==="

if [ ! -d "$TARGET_BUNDLE" ]; then
    echo "ERROR: Target bundle does not exist at: $TARGET_BUNDLE" >&2
    exit 1
fi

CONTENTS_DIR="$TARGET_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INFO_PLIST="$CONTENTS_DIR/Info.plist"
BINARY="$MACOS_DIR/tinyBrain"

# 1. Structural Checks
if [ ! -d "$CONTENTS_DIR" ]; then
    echo "ERROR: Contents/ directory missing." >&2
    exit 1
fi

if [ ! -d "$MACOS_DIR" ]; then
    echo "ERROR: Contents/MacOS/ directory missing." >&2
    exit 1
fi

if [ ! -d "$RESOURCES_DIR" ]; then
    echo "ERROR: Contents/Resources/ directory missing." >&2
    exit 1
fi

# 2. Executable Verification
if [ ! -f "$BINARY" ]; then
    echo "ERROR: Main executable missing at: $BINARY" >&2
    exit 1
fi

if [ ! -x "$BINARY" ]; then
    echo "ERROR: Main binary is not executable: $BINARY" >&2
    exit 1
fi

# Check Mach-O binary type
if ! file "$BINARY" | grep -q "Mach-O"; then
    echo "ERROR: File is not a valid Mach-O binary: $BINARY" >&2
    exit 1
fi

# 3. Info.plist Verification
if [ ! -f "$INFO_PLIST" ]; then
    echo "ERROR: Info.plist missing at: $INFO_PLIST" >&2
    exit 1
fi

# Check XML format / Plist validity
if ! plutil -lint "$INFO_PLIST" >/dev/null 2>&1; then
    echo "ERROR: Info.plist failed plutil lint validation." >&2
    exit 1
fi

# Extract and assert mandatory keys and metadata
bundle_id=$(/usr/libexec/PlistBuddy -c "Print CFBundleIdentifier" "$INFO_PLIST" 2>/dev/null || true)
if [ "$bundle_id" != "com.local.tinybrain" ]; then
    echo "ERROR: Unexpected CFBundleIdentifier: '$bundle_id' (expected 'com.local.tinybrain')" >&2
    exit 1
fi

bundle_name=$(/usr/libexec/PlistBuddy -c "Print CFBundleName" "$INFO_PLIST" 2>/dev/null || true)
if [ "$bundle_name" != "tinyBrain" ]; then
    echo "ERROR: Unexpected CFBundleName: '$bundle_name'" >&2
    exit 1
fi

bundle_exec=$(/usr/libexec/PlistBuddy -c "Print CFBundleExecutable" "$INFO_PLIST" 2>/dev/null || true)
if [ "$bundle_exec" != "tinyBrain" ]; then
    echo "ERROR: Unexpected CFBundleExecutable: '$bundle_exec'" >&2
    exit 1
fi

version_str=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$INFO_PLIST" 2>/dev/null || true)
if [ -z "$version_str" ]; then
    echo "ERROR: CFBundleShortVersionString is missing or empty." >&2
    exit 1
fi

bundle_ver=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$INFO_PLIST" 2>/dev/null || true)
if [ -z "$bundle_ver" ]; then
    echo "ERROR: CFBundleVersion is missing or empty." >&2
    exit 1
fi

# Privacy permission strings & rationales
screen_desc=$(/usr/libexec/PlistBuddy -c "Print NSScreenCaptureUsageDescription" "$INFO_PLIST" 2>/dev/null || true)
if [ -z "$screen_desc" ]; then
    echo "ERROR: NSScreenCaptureUsageDescription is missing in Info.plist." >&2
    exit 1
fi

appleevents_desc=$(/usr/libexec/PlistBuddy -c "Print NSAppleEventsUsageDescription" "$INFO_PLIST" 2>/dev/null || true)
if [ -z "$appleevents_desc" ]; then
    echo "ERROR: NSAppleEventsUsageDescription rationale is missing in Info.plist." >&2
    exit 1
fi

copyright_desc=$(/usr/libexec/PlistBuddy -c "Print NSHumanReadableCopyright" "$INFO_PLIST" 2>/dev/null || true)
if [ -z "$copyright_desc" ]; then
    echo "ERROR: NSHumanReadableCopyright is missing in Info.plist." >&2
    exit 1
fi

# 4. Resources Verification
if [ ! -f "$RESOURCES_DIR/AppIcon.icns" ]; then
    echo "ERROR: AppIcon.icns is missing in Resources." >&2
    exit 1
fi

if [ ! -d "$RESOURCES_DIR/Licenses" ]; then
    echo "ERROR: Licenses directory missing from Resources." >&2
    exit 1
fi

if [ ! -f "$RESOURCES_DIR/COMPONENTS.md" ]; then
    echo "ERROR: COMPONENTS.md missing from Resources." >&2
    exit 1
fi

# Check Cotabby AGPL-3.0 and MIT license files present in bundled Licenses
if [ ! -f "$RESOURCES_DIR/Licenses/Cotabby-AGPL-3.0.txt" ]; then
    echo "ERROR: Cotabby-AGPL-3.0.txt missing from bundled Licenses." >&2
    exit 1
fi

# 5. Code Signature Verification
if ! codesign --verify --deep --strict "$TARGET_BUNDLE" 2>/dev/null; then
    echo "ERROR: codesign verification failed on $TARGET_BUNDLE" >&2
    exit 1
fi

# 6. Leak & Negative Payload Inspection
# Ensure no source files (.swift), test files, or developer caches (.git, .build, .DS_Store) leaked into bundle
leaked_files=$(find "$TARGET_BUNDLE" \( -name "*.swift" -o -name "*.o" -o -name "*.d" -o -name ".DS_Store" -o -name ".git*" \) 2>/dev/null || true)
if [ -n "$leaked_files" ]; then
    echo "ERROR: Forbidden source/build artifacts leaked into app bundle:" >&2
    echo "$leaked_files" >&2
    exit 1
fi

echo "SUCCESS: $TARGET_BUNDLE payload passed all verifications."
exit 0
