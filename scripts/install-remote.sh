#!/bin/bash
# One-line install of the latest prebuilt OpenSpeak (no Xcode needed):
#   curl -fsSL https://raw.githubusercontent.com/efsmert/openspeak/master/scripts/install-remote.sh | bash
set -euo pipefail

if [[ "$(sw_vers -productVersion | cut -d. -f1)" -lt 26 ]]; then
  echo "OpenSpeak needs macOS 26 or newer." >&2
  exit 1
fi

URL="https://github.com/efsmert/openspeak/releases/latest/download/OpenSpeak.zip"
LABEL=com.samiareski.openspeak
APPS="$HOME/Applications"
APP="$APPS/OpenSpeak.app"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading OpenSpeak..."
curl -fsSL "$URL" -o "$TMP/OpenSpeak.zip"
ditto -x -k "$TMP/OpenSpeak.zip" "$TMP"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
pkill -x OpenSpeak 2>/dev/null || true
mkdir -p "$APPS" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
rm -rf "$APP"
ditto "$TMP/OpenSpeak.app" "$APP"
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key><array><string>$APP/Contents/MacOS/OpenSpeak</string></array>
	<key>AssociatedBundleIdentifiers</key><string>$LABEL</string>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
	<key>ThrottleInterval</key><integer>5</integer>
	<key>ProcessType</key><string>Interactive</string>
	<key>LimitLoadToSessionType</key><string>Aqua</string>
	<key>StandardOutPath</key><string>$HOME/Library/Logs/OpenSpeak.log</string>
	<key>StandardErrorPath</key><string>$HOME/Library/Logs/OpenSpeak.log</string>
</dict>
</plist>
EOF
launchctl bootstrap "$DOMAIN" "$AGENT"

# Claude replies need the Claude Code CLI (the desktop app doesn't include it).
if ! command -v claude >/dev/null 2>&1 && [[ ! -x "$HOME/.local/bin/claude" ]]; then
  echo "Installing Claude Code (needed for Claude replies)..."
  curl -fsSL https://claude.ai/install.sh | bash || echo "Claude Code install failed; dictation still works."
fi

echo
echo "OpenSpeak is installed and running (it starts at login)."
if [[ -x "$HOME/.local/bin/claude" ]] || command -v claude >/dev/null 2>&1; then
  echo "For Claude replies, log in to Claude Code once: run  ~/.local/bin/claude  (or claude) and follow the login."
fi
echo "Allow the Microphone, Speech Recognition, Accessibility and Input Monitoring prompts."
echo "Then hold fn and talk. Tip: System Settings > Keyboard > \"Press 🌐 key to\" > Do Nothing."
