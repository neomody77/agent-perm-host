#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

# Optional local overrides (gitignored): SIGN_ID, BUNDLE_ID
if [[ -f "$PROJECT_DIR/.env.local" ]]; then
    # shellcheck disable=SC1091
    source "$PROJECT_DIR/.env.local"
fi

PLIST_VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$PROJECT_DIR/Resources/Info.plist")"
VERSION="${1:-$PLIST_VERSION}"
RELEASE_DIR="$PROJECT_DIR/dist/release"

detect_sign_id() {
    local ids
    ids="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    local match
    match="$(echo "$ids" | awk '/"Developer ID Application:/ { print $2; exit }')"
    if [[ -n "$match" ]]; then
        echo "$match"
        return
    fi
    match="$(echo "$ids" | awk '/"Apple Development:/ { print $2; exit }')"
    if [[ -n "$match" ]]; then
        echo "$match"
        return
    fi
    echo "-"
}

SIGN_ID="${SIGN_ID:-$(detect_sign_id)}"

echo "==> 1. Building Universal Release binaries (arm64 + x86_64)..."
swift build -c release --arch arm64 --arch x86_64
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
lipo -info "$BIN_DIR/AgentPermHost" "$BIN_DIR/agent-host"

echo "==> 2. Preparing release directory and generating AppIcon.icns..."
rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"
ICON_PATH="$RELEASE_DIR/AppIcon.icns"
swift "$PROJECT_DIR/scripts/generate_icon.swift" "$ICON_PATH"

sign_with_fallback() {
    local target="$1"
    shift
    if [[ "$SIGN_ID" == "-" ]]; then
        codesign --force --sign - "$@" "$target"
        echo "Signed (ad-hoc): $target"
    elif codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$@" "$target" 2>/dev/null; then
        echo "Signed (timestamped): $target"
    else
        echo "Timestamp server unavailable; signing without timestamp: $target"
        codesign --force --options runtime --timestamp=none --sign "$SIGN_ID" "$@" "$target"
    fi
}

ARCHIVES=()

package_variant() {
    local label="$1"
    local stage_dir="$RELEASE_DIR/stage-$label"
    local app_bundle="$stage_dir/AgentPermHost.app"
    local archive_name="AgentPermHost-v${VERSION}-macos-${label}.zip"
    local archive_path="$RELEASE_DIR/$archive_name"

    echo ""
    echo "==> Packaging variant: $label ($archive_name)"
    rm -rf "$stage_dir"
    mkdir -p "$app_bundle/Contents/MacOS" "$app_bundle/Contents/Resources"

    if [[ "$label" == "universal" ]]; then
        cp "$BIN_DIR/AgentPermHost" "$app_bundle/Contents/MacOS/AgentPermHost"
        cp "$BIN_DIR/agent-host" "$app_bundle/Contents/MacOS/agent-host"
    else
        lipo -thin "$label" "$BIN_DIR/AgentPermHost" -output "$app_bundle/Contents/MacOS/AgentPermHost"
        lipo -thin "$label" "$BIN_DIR/agent-host" -output "$app_bundle/Contents/MacOS/agent-host"
    fi

    cp "$ICON_PATH" "$app_bundle/Contents/Resources/AppIcon.icns"
    cp "$PROJECT_DIR/Resources/Info.plist" "$app_bundle/Contents/Info.plist"
    if [[ -n "${BUNDLE_ID:-}" ]]; then
        plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$app_bundle/Contents/Info.plist"
        echo "    Applied custom CFBundleIdentifier: $BUNDLE_ID"
    fi
    chmod 755 "$app_bundle/Contents/MacOS/AgentPermHost" "$app_bundle/Contents/MacOS/agent-host"

    sign_with_fallback "$app_bundle/Contents/MacOS/agent-host"
    sign_with_fallback "$app_bundle" --entitlements "$PROJECT_DIR/Resources/AgentPermHost.entitlements"

    codesign --verify --deep --strict --verbose=2 "$app_bundle"
    codesign --display --verbose=2 -r - "$app_bundle" 2>&1

    ditto -c -k --sequesterRsrc --keepParent "$app_bundle" "$archive_path"

    local tmp_verify
    tmp_verify="$(mktemp -d)"
    ditto -x -k "$archive_path" "$tmp_verify"
    codesign --verify --deep --strict --verbose=2 "$tmp_verify/AgentPermHost.app"
    lipo -info "$tmp_verify/AgentPermHost.app/Contents/MacOS/AgentPermHost" "$tmp_verify/AgentPermHost.app/Contents/MacOS/agent-host"
    rm -rf "$tmp_verify" "$stage_dir"

    ARCHIVES+=("$archive_name")
}

package_variant "arm64"
package_variant "x86_64"
package_variant "universal"

rm -f "$ICON_PATH"

echo ""
echo "==> 3. Generating SHA256SUMS.txt..."
(cd "$RELEASE_DIR" && shasum -a 256 "${ARCHIVES[@]}" > SHA256SUMS.txt)
cat "$RELEASE_DIR/SHA256SUMS.txt"

echo "==> Release artifacts ready:"
ls -lh "$RELEASE_DIR"
