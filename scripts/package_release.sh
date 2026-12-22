#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

# Optional local overrides (gitignored):
#   SIGN_ID, BUNDLE_ID, NOTARY_PROFILE, NOTARY_KEY, NOTARY_KEY_ID, NOTARY_ISSUER, NOTARY_ISSUER_FILE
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

NOTARY_ENABLED=0
NOTARY_ARGS=()
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
    NOTARY_ENABLED=1
    echo "==> Notarization enabled via keychain profile: $NOTARY_PROFILE"
elif [[ -n "${NOTARY_KEY:-}" && -n "${NOTARY_KEY_ID:-}" ]]; then
    ISSUER_VAL="${NOTARY_ISSUER:-}"
    if [[ -z "$ISSUER_VAL" && -n "${NOTARY_ISSUER_FILE:-}" && -f "$NOTARY_ISSUER_FILE" ]]; then
        ISSUER_VAL="$(tr -d '\r\n' < "$NOTARY_ISSUER_FILE")"
    fi
    if [[ -n "$ISSUER_VAL" ]]; then
        NOTARY_ARGS=(--key "$NOTARY_KEY" --key-id "$NOTARY_KEY_ID" --issuer "$ISSUER_VAL")
        NOTARY_ENABLED=1
        echo "==> Notarization enabled via App Store Connect API key."
    else
        echo "Warning: NOTARY_KEY and NOTARY_KEY_ID set without NOTARY_ISSUER / NOTARY_ISSUER_FILE; skipping notarization." >&2
    fi
else
    echo "==> Notarization credentials not set; packaging signed (non-notarized) archives."
fi

if [[ "$NOTARY_ENABLED" == "1" && "$SIGN_ID" == "-" ]]; then
    echo "Error: Apple notarization requires a Developer ID Application signing identity, not ad-hoc (-)." >&2
    exit 1
fi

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

notarize_and_staple() {
    local app_bundle="$1"
    local stage_dir="$2"
    local label="$3"
    local submit_zip="$stage_dir/notary-submit.zip"

    echo "    [$label] Submitting to Apple Notary Service..."
    ditto -c -k --sequesterRsrc --keepParent "$app_bundle" "$submit_zip"

    local submit_json
    submit_json="$(xcrun notarytool submit "$submit_zip" "${NOTARY_ARGS[@]}" --wait --output-format json)"
    rm -f "$submit_zip"

    local status
    local sub_id
    status="$(printf '%s' "$submit_json" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("status", ""))')"
    sub_id="$(printf '%s' "$submit_json" | python3 -c 'import sys, json; print(json.load(sys.stdin).get("id", ""))')"
    echo "    [$label] Notary status: $status (id: $sub_id)"

    if [[ "$status" != "Accepted" ]]; then
        echo "    [$label] Notarization failed! Fetching notary log..." >&2
        if [[ -n "$sub_id" ]]; then
            xcrun notarytool log "$sub_id" "${NOTARY_ARGS[@]}" >&2 || true
        fi
        exit 1
    fi

    echo "    [$label] Stapling ticket to AgentPermHost.app..."
    xcrun stapler staple "$app_bundle"
    xcrun stapler validate "$app_bundle"
    spctl --assess --type execute --verbose=4 "$app_bundle" 2>&1
}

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

    if [[ "$NOTARY_ENABLED" == "1" ]]; then
        notarize_and_staple "$app_bundle" "$stage_dir" "$label"
    fi

    ditto -c -k --sequesterRsrc --keepParent "$app_bundle" "$archive_path"

    local tmp_verify
    tmp_verify="$(mktemp -d)"
    ditto -x -k "$archive_path" "$tmp_verify"
    codesign --verify --deep --strict --verbose=2 "$tmp_verify/AgentPermHost.app"
    if [[ "$NOTARY_ENABLED" == "1" ]]; then
        xcrun stapler validate "$tmp_verify/AgentPermHost.app"
        spctl --assess --type execute --verbose=4 "$tmp_verify/AgentPermHost.app" 2>&1
    fi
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
