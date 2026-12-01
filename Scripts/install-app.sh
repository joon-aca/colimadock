#!/bin/bash
# Replaces /Applications/ColimaDock.app with the freshly signed build and relaunches it.
#   Scripts/install-app.sh         (normally via: make install)
# Installing to /Applications matters: Open at Login registers the app where it lives.
set -euo pipefail

APP_NAME="ColimaDock"
APP_BUNDLE="$APP_NAME.app"
INSTALL_PATH="/Applications/$APP_BUNDLE"

fail() { echo "✘ $*" >&2; exit 1; }

codesign --verify --strict "$APP_BUNDLE" || fail "$APP_BUNDLE is not validly signed; run make install"

# SIGTERM quits normally, stopping its SSH tunnels; wait so the old copy is gone before replacing it.
pkill -x "$APP_NAME" || true
while pgrep -x "$APP_NAME" >/dev/null; do sleep 0.2; done

rm -rf "$INSTALL_PATH"
ditto "$APP_BUNDLE" "$INSTALL_PATH"
codesign --verify --strict --verbose=2 "$INSTALL_PATH"
spctl --assess --type execute --verbose=2 "$INSTALL_PATH" || echo "note: Gatekeeper rejects un-notarized builds when downloaded; a local build runs fine"

echo "Installed $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSTALL_PATH/Contents/Info.plist") $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSTALL_PATH/Contents/Info.plist") to $INSTALL_PATH"
open "$INSTALL_PATH"
