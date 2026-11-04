#!/usr/bin/env bash
# Builds build/OpenSpeak.app. Usage: scripts/build.sh [--install | --run | --uninstall]
#   --install    copy to ~/Applications and load a LaunchAgent that starts it
#                at login and keeps it running
#   --run        launch the dev copy from ./build (pauses the LaunchAgent)
#   --uninstall  unload the LaunchAgent and remove the installed app
set -euo pipefail
cd "$(dirname "$0")/.."

INSTALL=0; RUN=0; UNINSTALL=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
    --uninstall) UNINSTALL=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

# SpeechAnalyzer needs the macOS 26+ SDK, which ships with Xcode (not the
# older Command Line Tools). Use Xcode / Xcode-beta without touching xcode-select.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  for x in /Applications/Xcode.app /Applications/Xcode-beta.app; do
    if [[ -d "$x" ]]; then export DEVELOPER_DIR="$x/Contents/Developer"; break; fi
  done
fi
if [[ $UNINSTALL == 1 ]]; then
  launchctl bootout "gui/$(id -u)/com.samiareski.openspeak" 2>/dev/null || true
  pkill -x OpenSpeak 2>/dev/null || true
  rm -f "$HOME/Library/LaunchAgents/com.samiareski.openspeak.plist"
  rm -rf "$HOME/Applications/OpenSpeak.app"
  echo "Uninstalled OpenSpeak and its LaunchAgent."
  exit 0
fi

echo "Toolchain: ${DEVELOPER_DIR:-$(xcode-select -p)} (SDK $(xcrun --show-sdk-version))"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/OpenSpeak"

APP=build/OpenSpeak.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/OpenSpeak"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# A stable signing identity keeps macOS permission grants across rebuilds.
# Override with SIGN_IDENTITY="..." ; falls back to ad-hoc signing.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}"
codesign --force --sign "${IDENTITY:--}" --identifier com.samiareski.openspeak "$APP"
echo "Built $APP (signed with: ${IDENTITY:-ad-hoc})"

LABEL=com.samiareski.openspeak
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
INSTALLED_APP="$HOME/Applications/OpenSpeak.app"

stop_agent() { launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true; }

if [[ $INSTALL == 1 ]]; then
  # Stop the agent first so launchd doesn't relaunch the old copy mid-swap.
  stop_agent
  pkill -x OpenSpeak 2>/dev/null && sleep 0.5 || true
  mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
  rm -rf "$INSTALLED_APP"
  cp -R "$APP" "$HOME/Applications/"
  echo "Installed $INSTALLED_APP"

  # LaunchAgent: start at login, relaunch if it crashes or is killed.
  # Choosing Quit from the menu exits cleanly and stays quit until next login.
  cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$INSTALLED_APP/Contents/MacOS/OpenSpeak</string>
	</array>
	<key>AssociatedBundleIdentifiers</key>
	<string>$LABEL</string>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>ThrottleInterval</key>
	<integer>5</integer>
	<key>ProcessType</key>
	<string>Interactive</string>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>StandardOutPath</key>
	<string>$HOME/Library/Logs/OpenSpeak.log</string>
	<key>StandardErrorPath</key>
	<string>$HOME/Library/Logs/OpenSpeak.log</string>
</dict>
</plist>
PLIST
  launchctl bootstrap "$DOMAIN" "$AGENT"
  echo "LaunchAgent loaded: $AGENT (starts at login, restarts on crash)"
elif [[ $RUN == 1 ]]; then
  # Running the dev copy: pause the installed agent so they don't fight.
  if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
    stop_agent
    echo "Paused the installed LaunchAgent; run 'make install' to restore it."
  fi
  pkill -x OpenSpeak 2>/dev/null && sleep 0.5 || true
  open "$APP"
fi
