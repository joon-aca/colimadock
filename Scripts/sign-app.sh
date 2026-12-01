#!/bin/bash
# Signs ColimaDock.app with the Developer ID identity and hardened runtime, then verifies it.
#   Scripts/sign-app.sh            (used by make install and Scripts/release.sh)
#   Scripts/sign-app.sh --check    only confirm a usable identity, before a long build
#   SIGN_IDENTITY="Developer ID Application: ..." picks one when the keychain holds several.
set -euo pipefail

APP_BUNDLE="ColimaDock.app"

fail() { echo "✘ $*" >&2; exit 1; }

IDENTITIES=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p')
if [ -n "${SIGN_IDENTITY:-}" ]; then
    echo "$IDENTITIES" | grep -qxF "$SIGN_IDENTITY" || fail "SIGN_IDENTITY '$SIGN_IDENTITY' is not a valid identity in the keychain"
else
    [ -n "$IDENTITIES" ] || fail "no 'Developer ID Application' identity in the keychain"
    [ "$(echo "$IDENTITIES" | wc -l | tr -d ' ')" = "1" ] || fail "several Developer ID identities; pick one with SIGN_IDENTITY=..."
    SIGN_IDENTITY="$IDENTITIES"
fi
echo "Signing as: $SIGN_IDENTITY"
[ "${1:-}" = "--check" ] && exit 0

[ -d "$APP_BUNDLE" ] || fail "$APP_BUNDLE not found; build it first"

codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --strict --verbose=2 "$APP_BUNDLE"
codesign -dvv "$APP_BUNDLE" 2>&1 | grep -E "^(Identifier|Authority|TeamIdentifier|Runtime Version|CodeDirectory)"
