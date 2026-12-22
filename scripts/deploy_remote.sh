#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Optional local overrides (gitignored): REMOTE_TARGET, SSH_CMD
if [[ -f "$PROJECT_DIR/.env.local" ]]; then
    # shellcheck disable=SC1091
    source "$PROJECT_DIR/.env.local"
fi

TARGET="${1:-${REMOTE_TARGET:-}}"
if [[ -z "$TARGET" ]]; then
    echo "Usage: ./scripts/deploy_remote.sh <host> (or set REMOTE_TARGET / SSH_CMD in env or .env.local)" >&2
    exit 1
fi

SSH_CMD="${SSH_CMD:-ssh}"
read -r -a SSH_ARGS <<< "$SSH_CMD"

APP_BUNDLE="$PROJECT_DIR/dist/AgentPermHost.app"
if [[ ! -d "$APP_BUNDLE" ]]; then
    echo "Error: $APP_BUNDLE not found. Run ./scripts/build_and_install.sh first." >&2
    exit 1
fi

echo "==> Verifying local signed bundle before transfer..."
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Transferring and installing AgentPermHost.app to $TARGET (via $SSH_CMD)..."
COPYFILE_DISABLE=1 tar -C "$PROJECT_DIR/dist" -czf - AgentPermHost.app | "${SSH_ARGS[@]}" "$TARGET" 'set -euo pipefail
TMPDIR_REMOTE="$(mktemp -d)"
trap "rm -rf \"$TMPDIR_REMOTE\"" EXIT
tar -xzf - -C "$TMPDIR_REMOTE"
pkill -x AgentPermHost 2>/dev/null || true
sleep 0.4
rm -rf /Applications/AgentPermHost.app
ditto "$TMPDIR_REMOTE/AgentPermHost.app" /Applications/AgentPermHost.app
xattr -dr com.apple.quarantine /Applications/AgentPermHost.app 2>/dev/null || true
echo "==> Verifying signature on remote..."
codesign --verify --deep --strict --verbose=2 /Applications/AgentPermHost.app
mkdir -p "$HOME/.local/bin"
ln -sf /Applications/AgentPermHost.app/Contents/MacOS/agent-host "$HOME/.local/bin/agent-host"
echo "==> Launching /Applications/AgentPermHost.app..."
if ! open -a /Applications/AgentPermHost.app 2>/dev/null; then
    launchctl asuser "$(id -u)" open -a /Applications/AgentPermHost.app
fi
sleep 1.5
echo "==> Remote install complete."'
