#!/bin/bash
# Build MacRemote.app into build/.
#   ./build.sh            build only
#   ./build.sh --install  build, install to /Applications, and (re)launch it
set -euo pipefail
cd "$(dirname "$0")"

APP="build/MacRemote.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -o "$APP/Contents/MacOS/MacRemote" Sources/*.swift

cp Info.plist "$APP/Contents/Info.plist"
cp web/index.html "$APP/Contents/Resources/index.html"
cp Resources/AppIcon.icns Resources/TouchIcon.png "$APP/Contents/Resources/"

# Sign with an Apple Development identity if there is one, so macOS keeps the
# Accessibility / Screen Recording grants across rebuilds. Otherwise sign ad hoc
# (then you'll need to re-allow the permissions after each rebuild).
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development/ {print $2; exit}')}"
codesign --force --sign "${IDENTITY:--}" "$APP"
if [[ -n "$IDENTITY" ]]; then echo "Built $APP (signed with your Apple Development identity)"; else echo "Built $APP (ad-hoc signed)"; fi

if [[ "${1:-}" == "--install" ]]; then
  DEST="/Applications/MacRemote.app"
  osascript -e 'tell application id "local.macremote" to quit' >/dev/null 2>&1 || true
  sleep 1
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  # Older versions installed to ~/Applications; remove that copy so there's only one.
  if [[ -d "$HOME/Applications/MacRemote.app" ]]; then rm -rf "$HOME/Applications/MacRemote.app"; fi
  open "$DEST"
  echo "Installed to $DEST and launched. Look for the phone icon in the menu bar."
fi
