#!/usr/bin/env bash
# CI で生成・公証された Mac DMG と Sparkle appcast を検証し、GitHub Release 公開・appcast 更新・
# 公開後再検証（および任意でローカル /Applications 更新）まで一括実行するスクリプト
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ $# -lt 1 ]]; then
  echo "Usage: bash scripts/publish-release.sh <run-id> [--install-local]" >&2
  exit 1
fi

RUN_ID="$1"
INSTALL_LOCAL="0"
if [[ "${2:-}" == "--install-local" ]]; then
  INSTALL_LOCAL="1"
fi

REPO="MochiLog/MochiLog-Mac"
VERSION="$(awk -F': ' '/MARKETING_VERSION:/{gsub(/"/,"",$2); print $2; exit}' project.yml)"
BUILD="$(awk -F': ' '/CURRENT_PROJECT_VERSION:/{gsub(/"/,"",$2); print $2; exit}' project.yml)"
TAG="v${VERSION}"
NOTES_FILE="docs/RELEASE_NOTES_${VERSION}.md"
test -f "$NOTES_FILE"

TARGET_SHA="$(gh run view "$RUN_ID" -R "$REPO" --json headSha,conclusion --jq 'select(.conclusion=="success") | .headSha')"
if [[ -z "$TARGET_SHA" ]]; then
  echo "ERROR: Run $RUN_ID has not completed with success." >&2
  exit 1
fi

# GitHub Release 作成前に main ブランチ・作業ツリー・origin/main 同期状態を検証する
CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [[ "$CURRENT_BRANCH" != "main" ]]; then
  echo "ERROR: publish-release.sh must be run on branch 'main' (current: $CURRENT_BRANCH)." >&2
  exit 1
fi
if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "ERROR: Working tree or index has uncommitted changes. Commit or stash before publishing." >&2
  exit 1
fi
git fetch origin main --quiet
LOCAL_HEAD="$(git rev-parse HEAD)"
REMOTE_HEAD="$(git rev-parse origin/main)"
if [[ "$LOCAL_HEAD" != "$REMOTE_HEAD" ]]; then
  echo "ERROR: Local HEAD ($LOCAL_HEAD) is not synchronized with origin/main ($REMOTE_HEAD)." >&2
  exit 1
fi
if [[ "$LOCAL_HEAD" != "$TARGET_SHA" ]]; then
  echo "ERROR: Local HEAD ($LOCAL_HEAD) does not match CI run headSha ($TARGET_SHA)." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mochilog-mac-release.XXXXXX")"
MNT=""
cleanup() {
  if [[ -n "$MNT" ]]; then
    hdiutil detach "$MNT" -quiet 2>/dev/null || true
    rmdir "$MNT" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

echo "=== 1. Download CI artifacts from run $RUN_ID ==="
gh run download "$RUN_ID" -R "$REPO" -D "$WORK_DIR/artifacts"
DMG="$(find "$WORK_DIR/artifacts" -name 'MochiLog-Mac.dmg' | head -n 1)"
SHA_FILE="$(find "$WORK_DIR/artifacts" -name 'MochiLog-Mac.sha256' | head -n 1)"
APPCAST="$(find "$WORK_DIR/artifacts" -name 'appcast.xml' | head -n 1)"
test -f "$DMG" && test -f "$SHA_FILE" && test -f "$APPCAST"

echo "=== 2. Verify SHA-256, codesign, notarization, and Sparkle feed ==="
EXPECTED_SHA="$(awk '{print $1}' "$SHA_FILE")"
ACTUAL_SHA="$(shasum -a 256 "$DMG" | awk '{print $1}')"
test "$EXPECTED_SHA" = "$ACTUAL_SHA"
xcrun stapler validate "$DMG"
MNT="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" >/dev/null
codesign --verify --deep --strict "$MNT/MochiLog Mac.app"
xcrun stapler validate "$MNT/MochiLog Mac.app"
APP_VER="$(defaults read "$MNT/MochiLog Mac.app/Contents/Info.plist" CFBundleShortVersionString)"
APP_BLD="$(defaults read "$MNT/MochiLog Mac.app/Contents/Info.plist" CFBundleVersion)"
test "$APP_VER" = "$VERSION"
test "$APP_BLD" = "$BUILD"
hdiutil detach "$MNT" -quiet
rmdir "$MNT"
MNT=""
swift scripts/verify-sparkle-release.swift "$APPCAST" "$DMG" "$VERSION" "$BUILD"

echo "=== 3. Publish GitHub Release $TAG ==="
gh release create "$TAG" \
  -R "$REPO" \
  --target "$TARGET_SHA" \
  --title "MochiLog Mac ${VERSION}" \
  --notes-file "$NOTES_FILE" \
  "$DMG" "$SHA_FILE"

echo "=== 4. Update appcast.xml byte-for-byte & push [skip ci] ==="
cp "$APPCAST" appcast.xml
cmp -s "$APPCAST" appcast.xml
git add appcast.xml
git commit -m "Publish Sparkle appcast for MochiLog Mac ${VERSION} [skip ci]"
git push origin main

echo "=== 5. Post-publish verification ==="
mkdir -p "$WORK_DIR/verify"
gh release download "$TAG" -R "$REPO" -D "$WORK_DIR/verify"
cmp -s "$DMG" "$WORK_DIR/verify/MochiLog-Mac.dmg"
curl -fsSL "https://raw.githubusercontent.com/${REPO}/main/appcast.xml" -o "$WORK_DIR/verify/appcast.xml"
cmp -s "$APPCAST" "$WORK_DIR/verify/appcast.xml"
swift scripts/verify-sparkle-release.swift "$WORK_DIR/verify/appcast.xml" "$WORK_DIR/verify/MochiLog-Mac.dmg" "$VERSION" "$BUILD"

if [[ "$INSTALL_LOCAL" == "1" ]]; then
  echo "=== 6. Update local /Applications/MochiLog Mac.app ==="
  APP_PATH="/Applications/MochiLog Mac.app"
  PAIRED="$HOME/Library/Application Support/MochiLog Mac/paired-devices.json"
  BEFORE_SHA="$(test -f "$PAIRED" && shasum -a 256 "$PAIRED" | awk '{print $1}' || echo none)"
  MNT="$(mktemp -d)"
  hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$WORK_DIR/verify/MochiLog-Mac.dmg" >/dev/null
  osascript -e 'tell application "MochiLog Mac" to quit' || true
  for _ in $(seq 1 10); do
    pgrep -x "MochiLog Mac" >/dev/null || break
    sleep 0.5
  done
  STAGE_APP="/Applications/.MochiLog Mac.app.staging.$$"
  BACKUP_APP="/Applications/.MochiLog Mac.app.backup.$$"
  rm -rf "$STAGE_APP" "$BACKUP_APP"
  ditto "$MNT/MochiLog Mac.app" "$STAGE_APP"
  codesign --verify --deep --strict "$STAGE_APP"
  if [[ -d "$APP_PATH" ]]; then
    mv "$APP_PATH" "$BACKUP_APP"
  fi
  mv "$STAGE_APP" "$APP_PATH"
  rm -rf "$BACKUP_APP"
  hdiutil detach "$MNT" -quiet
  rmdir "$MNT"
  MNT=""
  open -a "$APP_PATH"
  AFTER_SHA="$(test -f "$PAIRED" && shasum -a 256 "$PAIRED" | awk '{print $1}' || echo none)"
  test "$BEFORE_SHA" = "$AFTER_SHA"
  echo "Local app updated to ${VERSION} (${BUILD}) with paired-devices.json preserved."
fi

echo "=== DONE: MochiLog Mac ${VERSION} (${BUILD}) published and verified ==="
