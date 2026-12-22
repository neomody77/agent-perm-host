# AgentPermHost

A minimal macOS permission host app (SwiftUI window + menu bar + CLI + MCP bridge) that lets SSH/CLI-first AI coding agents (**Antigravity, Claude Code, Codex, OpenCode, pi-agent**, etc.) inherit macOS TCC permissions granted once to a stable, signed GUI host app.

## Why AgentPermHost?

- **Solve the UI-only authorization wall once**: macOS blocks synthetic clicks on system TCC consent dialogs and binds permissions to a process's Responsible Process identity and code signature. Running daily workflows directly over SSH frequently hits `Operation not permitted` or breaks whenever CLI binaries update.
- **Stable host, SSH/CLI-first workflow**: Grant permissions once to `/Applications/AgentPermHost.app` (signed with a stable Developer ID / Apple Development certificate). Daily commands run normally over SSH; only commands that need TCC inheritance (`Full Disk Access`, `App Management`, `Developer Tools`, `Local Network`, etc.) or occasional UI fallback (`screenshot`, `ui-tree`, `dismiss-dialog`) are routed through `agent-host`.
- **Cross-version macOS compatibility (macOS 14 – 27+)**:
  - 4-tier detection fallback chain: `public_api` → dynamic `tcc_preflight` (`TCCAccessPreflight`) → non-destructive probes (`file_probe` / `lan_probe` / read-only `tcc_db`) → `manual_check` (never fakes green).
  - Official `@available(macOS 15.4, *) NSPasteboard.general.accessBehavior` support.
  - Version-adaptive Settings labels (`Accessibility` on macOS 14–26, `Device Control and Data Access` on macOS 27.0+, `System & App Protection Override` placeholder for 27.3+).
  - Multi-level `x-apple.systempreferences:` fallback URLs so quick-open buttons survive anchor renames.
  - See [docs/MACOS_COMPATIBILITY.md](docs/MACOS_COMPATIBILITY.md) for the compatibility matrix and references.

## Security Model

- Communicates strictly over a local Unix domain socket at `~/Library/Application Support/AgentPermHost/host.sock` (directory `0700`, socket `0600`).
- Verifies peer UID via `getpeereid` on every connection (only the current macOS user can connect).
- Does **not** disable SIP or write to `TCC.db`.

## Download (Prebuilt Release)

Download the latest signed macOS archive from **[GitHub Releases](https://github.com/neomody77/agent-perm-host/releases/latest)**:

1. Download the package matching your Mac — **`.dmg`** (recommended for desktop: open and drag `AgentPermHost.app` into `Applications`) or **`.zip`** (for CLI / SSH / scripted installs):
   - `AgentPermHost-vX.Y.Z-macos-arm64.{dmg,zip}` — Apple Silicon (M1–M5+)
   - `AgentPermHost-vX.Y.Z-macos-x86_64.{dmg,zip}` — Intel Mac
   - `AgentPermHost-vX.Y.Z-macos-universal.{dmg,zip}` — Universal (`arm64` + `x86_64`)
2. Release archives are **Developer ID-signed, Apple-notarized, and stapled** — no `xattr` workaround is needed.
3. Link the CLI into your `PATH`:
   ```bash
   mkdir -p ~/.local/bin
   ln -sf /Applications/AgentPermHost.app/Contents/MacOS/agent-host ~/.local/bin/agent-host
   ```
4. Launch `/Applications/AgentPermHost.app` and enable the permissions you need.

## Build & Install

```bash
chmod +x scripts/build_and_install.sh scripts/deploy_remote.sh
./scripts/build_and_install.sh
```

The build script compiles in Release mode, generates `AppIcon.icns`, assembles `dist/AgentPermHost.app`, signs it, installs it to `/Applications/AgentPermHost.app`, and symlinks `~/.local/bin/agent-host`.

### Custom Signing / Bundle ID / Remote Deploy (`.env.local`)

By default, `scripts/build_and_install.sh` auto-detects the first `Developer ID Application:` (or `Apple Development:`) identity in your keychain, falling back to ad-hoc (`-`, permissions reset on rebuild).

To pin your own certificate, bundle identifier, or remote SSH target without committing personal data, create a gitignored `.env.local`:

```bash
# .env.local (ignored by git)
SIGN_ID="Developer ID Application: Your Name (TEAMID)"
BUNDLE_ID="com.example.agent-perm-host"
REMOTE_TARGET="your-mac.example.com"
SSH_CMD="ssh"

# Optional Apple notarization for scripts/package_release.sh (pick one mode):
# NOTARY_PROFILE="your-keychain-profile"
# NOTARY_KEY="/path/to/AuthKey_XXXXXXXXXX.p8"
# NOTARY_KEY_ID="XXXXXXXXXX"
# NOTARY_ISSUER="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
# NOTARY_ISSUER_FILE="/path/to/issuer_id"
```

Deploy an already-signed `dist/AgentPermHost.app` to another Apple Silicon Mac:

```bash
./scripts/deploy_remote.sh your-mac.example.com
```

## CLI Usage

```bash
agent-host status
agent-host status --json
agent-host shell "ls -la ~/Library/Safari"
agent-host run -- /usr/bin/python3 script.py
agent-host screenshot --out /tmp/screen.png --max-width 1440
agent-host windows
agent-host apps
agent-host ui-tree --app "Google Chrome" --depth 5
agent-host ui-click --app "Finder" --title "OK"
agent-host click 500 320
agent-host type "hello"
agent-host key "cmd+shift+p"
agent-host dismiss-dialog
agent-host open-settings allfiles
```

Supported `open-settings` aliases: `allfiles`, `accessibility`, `screen`, `input`, `automation`, `files`, `devtools`, `appmanagement`, `localnetwork`, `pasteboard`, `camera`, `mic`, `privacy`, `loginitems`, `sharing`.

### Recommended Agent Instruction (CLI-first)

Add this brief rule to `AGENTS.md` / `CLAUDE.md` when you want minimal prompt overhead:

> Run normal CLI commands directly. Only when a command hits macOS TCC restrictions (`Operation not permitted`, modifying `/Applications/*.app`, protected folders, local network denial, or needing a screenshot / non-TCC app dialog dismissal), run it via `~/.local/bin/agent-host shell "<cmd>"` or `agent-host run -- <exe> <args...>`.

### Optional MCP Integration

```json
{
  "mcpServers": {
    "macos-agent-host": {
      "command": "/path/to/.local/bin/agent-host",
      "args": ["mcp"]
    }
  }
}
```

Replace `/path/to/.local/bin/agent-host` with your actual home directory path (e.g., the value shown in the app's **Agent 接入** tab).

## License

[MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)
