#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
app='Build/DerivedData/Build/Products/Release/MochiLog Mac.app'
key="${MOCHILOG_SPARKLE_KEY_PATH:?Set the private signing key path outside the repository}"
test -f "$key"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
notes="docs/RELEASE_NOTES_$version.md"
test -f "$notes"
# Xcode ビルド時の -clonedSourcePackagesDirPath (Build/SourcePackages) を優先し、
# 旧 DerivedData 配下へフォールバックする
if [[ -x 'Build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast' ]]; then
  bin='Build/SourcePackages/artifacts/sparkle/Sparkle/bin'
else
  bin='Build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin'
fi
test -x "$bin/generate_appcast"
test -x "$bin/sign_update"
mkdir -p Build/UpdateFeed
cp Build/MochiLog-Mac.dmg Build/UpdateFeed/
cp "$notes" Build/UpdateFeed/MochiLog-Mac.md
"$bin/generate_appcast" --maximum-deltas 0 --embed-release-notes --ed-key-file "$key" \
  --download-url-prefix "https://github.com/MochiLog/MochiLog-Mac/releases/download/v$version/" \
  -o Build/UpdateFeed/appcast.xml Build/UpdateFeed
"$bin/sign_update" --ed-key-file "$key" Build/UpdateFeed/appcast.xml
"$bin/sign_update" --verify --ed-key-file "$key" Build/UpdateFeed/appcast.xml
grep -q 'sparkle:edSignature=' Build/UpdateFeed/appcast.xml
grep -q "<sparkle:version>$build</sparkle:version>" Build/UpdateFeed/appcast.xml
