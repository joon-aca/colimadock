#!/bin/bash
# Copies a released ColimaDock version from joon-aca/colimadock to beerbellypig/colimadock:
# the notarized zip, its checksum and release notes become a beerbellypig release, and the
# user guide and license at that tag become the repository's README.md and LICENSE, with
# beerbellypig software as the license's copyright holder.
#   Scripts/bless.sh 1.0.0         (normally via: make bless VERSION=1.0.0)
#
# Run it after make release has published the version on joon-aca. Safe to re-run: an
# existing beerbellypig release gets its assets and notes replaced, and the README and
# LICENSE are only committed when they changed. Creates the beerbellypig repo if missing.
set -euo pipefail

APP_NAME="ColimaDock"
SOURCE_REPO="joon-aca/colimadock"
DIST_ACCOUNT="beerbellypig"
DIST_REPO="$DIST_ACCOUNT/colimadock"
DIST_HOMEPAGE="https://beerbellypig.com/colimadock"

fail() { echo "✘ $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "usage: make bless VERSION=x.y.z (got '${VERSION}')"
TAG="v$VERSION"
ZIP_NAME="$APP_NAME-$VERSION.zip"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

step "Checking $TAG on $SOURCE_REPO"
gh auth status >/dev/null 2>&1 || fail "gh is not logged in; run: gh auth login"
# $DIST_REPO belongs to the $DIST_ACCOUNT account, which gh holds next to joon-aca. Its token
# is used only for the beerbellypig steps below, so the active gh account never changes.
DIST_TOKEN="$(gh auth token --user "$DIST_ACCOUNT" 2>/dev/null)" \
    || fail "gh has no login for $DIST_ACCOUNT; run: gh auth login (as $DIST_ACCOUNT), then gh auth switch --user joon-aca"
git fetch --quiet origin --tags
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || fail "no tag $TAG; run make release VERSION=$VERSION first"
gh release view "$TAG" -R "$SOURCE_REPO" >/dev/null 2>&1 \
    || fail "$TAG has no release on $SOURCE_REPO; run make release VERSION=$VERSION first"
NOTES="$(gh release view "$TAG" -R "$SOURCE_REPO" --json body -q .body)"

gh release download "$TAG" -R "$SOURCE_REPO" -D "$WORK/assets" -p "$ZIP_NAME" -p "$ZIP_NAME.sha256"
(cd "$WORK/assets" && shasum -a 256 -c "$ZIP_NAME.sha256")

step "Checking the download is the notarized $VERSION app"
ditto -x -k "$WORK/assets/$ZIP_NAME" "$WORK/app"
APP="$WORK/app/$APP_NAME.app"
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
[ "$BUILT_VERSION" = "$VERSION" ] || fail "$ZIP_NAME contains version $BUILT_VERSION, not $VERSION"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

step "Updating the guide and license on $DIST_REPO"
# gh is git's credential helper for github.com, so this covers the clone and push too.
export GH_TOKEN="$DIST_TOKEN"
if ! gh repo view "$DIST_REPO" >/dev/null 2>&1; then
    echo "$DIST_REPO does not exist yet; creating it (public)"
    gh repo create "$DIST_REPO" --public --disable-wiki \
        --description "ColimaDock for macOS — downloads, user guide, and issue tracking" \
        --homepage "$DIST_HOMEPAGE"
fi
gh repo clone "$DIST_REPO" "$WORK/dist" -- --quiet
BRANCH="$(gh repo view "$DIST_REPO" --json defaultBranchRef -q '.defaultBranchRef.name // empty')"
BRANCH="${BRANCH:-master}"
git -C "$WORK/dist" checkout --quiet -B "$BRANCH"

git show "$TAG:docs/guide.md" > "$WORK/dist/README.md"
# Users get ColimaDock from beerbellypig software; the source repo's license names its author.
git show "$TAG:LICENSE" \
    | sed -E 's/^Copyright \(c\) ([0-9]{4}(-[0-9]{4})?) .*/Copyright (c) \1 beerbellypig software/' > "$WORK/dist/LICENSE"
grep -qE '^Copyright \(c\) [0-9-]+ beerbellypig software$' "$WORK/dist/LICENSE" \
    || fail "LICENSE at $TAG has no 'Copyright (c) <year> ...' line to credit beerbellypig software"
git -C "$WORK/dist" add README.md LICENSE
if git -C "$WORK/dist" diff --cached --quiet; then
    echo "README.md and LICENSE already match $TAG"
else
    git -C "$WORK/dist" commit --quiet -m "$APP_NAME $VERSION guide and license"
    git -C "$WORK/dist" push --quiet origin "$BRANCH"
    echo "Pushed the $TAG guide and license to $DIST_REPO $BRANCH"
fi

step "Publishing $TAG on $DIST_REPO"
ASSETS=("$WORK/assets/$ZIP_NAME" "$WORK/assets/$ZIP_NAME.sha256")
if gh release view "$TAG" -R "$DIST_REPO" >/dev/null 2>&1; then
    gh release upload "$TAG" "${ASSETS[@]}" -R "$DIST_REPO" --clobber
    echo "$NOTES" | gh release edit "$TAG" -R "$DIST_REPO" --title "$APP_NAME $VERSION" --notes-file - --latest
else
    echo "$NOTES" | gh release create "$TAG" "${ASSETS[@]}" -R "$DIST_REPO" --target "$BRANCH" \
        --title "$APP_NAME $VERSION" --notes-file - --latest
fi

echo
echo "✔ Blessed $TAG: $(gh release view "$TAG" -R "$DIST_REPO" --json url -q .url)"
