#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$PROJECT_DIR"

# Optional local overrides (gitignored): SIGN_ID, BUNDLE_ID, CLI_LINK, INSTALL_PATH
if [[ -f "$PROJECT_DIR/.env.local" ]]; then
    # shellcheck disable=SC1091
    source "$PROJECT_DIR/.env.local"
fi

DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/AgentPermHost.app"
INSTALL_PATH="${INSTALL_PATH:-/Applications/AgentPermHost.app}"
CLI_LINK="${CLI_LINK:-$HOME/.local/bin/agent-host}"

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

echo "==> 1. Building Release binaries..."
swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

echo "==> 2. Generating AppIcon.icns..."
mkdir -p "$DIST_DIR" "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
swift "$PROJECT_DIR/scripts/generate_icon.swift" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

echo "==> 3. Assembling AgentPermHost.app bundle..."
cp "$BIN_DIR/AgentPermHost" "$APP_BUNDLE/Contents/MacOS/AgentPermHost"
cp "$BIN_DIR/agent-host" "$APP_BUNDLE/Contents/MacOS/agent-host"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -n "${BUNDLE_ID:-}" ]]; then
    plutil -replace CFBundleIdentifier -string "$BUNDLE_ID" "$APP_BUNDLE/Contents/Info.plist"
    echo "    Applied custom CFBundleIdentifier: $BUNDLE_ID"
fi
chmod 755 "$APP_BUNDLE/Contents/MacOS/AgentPermHost" "$APP_BUNDLE/Contents/MacOS/agent-host"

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

echo "==> 4. Signing bundle (identity: $SIGN_ID)..."
if [[ "$SIGN_ID" == "-" ]]; then
    echo "    Note: Using ad-hoc signing. TCC permissions will reset on rebuild; set SIGN_ID in .env.local for a stable certificate."
fi
sign_with_fallback "$APP_BUNDLE/Contents/MacOS/agent-host"
sign_with_fallback "$APP_BUNDLE" --entitlements "$PROJECT_DIR/Resources/AgentPermHost.entitlements"

echo "==> 5. Verifying staged bundle signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
codesign --display --verbose=2 -r - "$APP_BUNDLE" 2>&1

echo "==> 6. Installing to $INSTALL_PATH..."
pkill -x AgentPermHost 2>/dev/null || true
sleep 0.5
rm -rf "$INSTALL_PATH"
ditto "$APP_BUNDLE" "$INSTALL_PATH"

mkdir -p "$(dirname "$CLI_LINK")"
ln -sf "$INSTALL_PATH/Contents/MacOS/agent-host" "$CLI_LINK"

echo "==> 7. Verifying installed bundle signature..."
codesign --verify --deep --strict --verbose=2 "$INSTALL_PATH"

echo "==> 8. Launching $INSTALL_PATH..."
open -a "$INSTALL_PATH"
sleep 1.2

echo "==> Done!"
echo "    App: $INSTALL_PATH"
echo "    CLI: $CLI_LINK"
