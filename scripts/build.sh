#!/usr/bin/env bash
# Builds build/OpenSpeak.app. Usage: scripts/build.sh [--install] [--run]
#   --install  copy to ~/Applications (stable path, so permissions stick)
#   --run      launch the app afterwards (installed copy if --install)
set -euo pipefail
cd "$(dirname "$0")/.."

INSTALL=0; RUN=0
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --run) RUN=1 ;;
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

TARGET="$APP"
if [[ $INSTALL == 1 ]]; then
  pkill -x OpenSpeak 2>/dev/null && sleep 0.5 || true
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/OpenSpeak.app"
  cp -R "$APP" "$HOME/Applications/"
  TARGET="$HOME/Applications/OpenSpeak.app"
  echo "Installed $TARGET"
fi

if [[ $RUN == 1 ]]; then
  pkill -x OpenSpeak 2>/dev/null && sleep 0.5 || true
  open "$TARGET"
fi
