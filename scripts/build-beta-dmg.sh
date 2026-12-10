#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
identity="$(
  /usr/bin/ruby scripts/select-signing-identity.rb "Developer ID Application: ryuya watanabe (FZ35ZF3CZV)"
)"
bash scripts/build-collector.sh
Build/Collector/mochilog-collector --help > Build/collector-smoke.txt
xcodegen generate --spec project.yml
app="Build/DerivedData/Build/Products/Release/MochiLog Mac.app"
# A previously notarized app cannot be modified in place on macOS. Keep it in
# the staging directory until the new build has completed.
if [[ -d "$app" ]]; then
  mkdir -p Build/Stage
  mv "$app" "Build/Stage/previous-$(date +%s).app"
fi
xcodebuild -project MochiLogMac.xcodeproj -scheme MochiLogMac \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath Build/DerivedData \
  -clonedSourcePackagesDirPath Build/SourcePackages \
  CODE_SIGNING_ALLOWED=NO -jobs "${MOCHILOG_COMPILER_JOBS:-1}" build

mkdir -p "$app/Contents/Resources/Collector" Build/Stage
rm -rf "$app/Contents/Resources/Collector"
ditto Build/Collector "$app/Contents/Resources/Collector"
cp LICENSE "$app/Contents/Resources/LICENSE-MochiLog.txt"
cp Resources/RuntimeLicenses/Python-3.13-LICENSE.txt \
  "$app/Contents/Resources/LICENSE-Python-Runtime.txt"

# 事前収集済みの CollectorLicenses があれば再利用し、なければ従来どおり NuitkaVenv から生成する
if [[ -f Build/CollectorLicenses/LICENSE-pymobiledevice3.txt \
   && -f Build/CollectorLicenses/LICENSE-Python-Dependencies.txt \
   && -d Build/CollectorLicenses/PythonLicenses ]]; then
  cp Build/CollectorLicenses/LICENSE-pymobiledevice3.txt \
    "$app/Contents/Resources/LICENSE-pymobiledevice3.txt"
  cp Build/CollectorLicenses/LICENSE-Python-Dependencies.txt \
    "$app/Contents/Resources/LICENSE-Python-Dependencies.txt"
  rm -rf "$app/Contents/Resources/PythonLicenses"
  ditto Build/CollectorLicenses/PythonLicenses "$app/Contents/Resources/PythonLicenses"
else
  license_file="$(find Build/NuitkaVenv/lib -path '*/pymobiledevice3-*.dist-info/licenses/LICENSE' -type f -print -quit)"
  test -n "$license_file"
  cp "$license_file" "$app/Contents/Resources/LICENSE-pymobiledevice3.txt"
  Build/NuitkaVenv/bin/python scripts/bundle-python-licenses.py \
    "$app/Contents/Resources/LICENSE-Python-Dependencies.txt"
fi

sparkle_license=""
for candidate in \
  Build/SourcePackages/artifacts/sparkle/Sparkle/LICENSE \
  Build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/LICENSE; do
  if [[ -f "$candidate" ]]; then
    sparkle_license="$candidate"
    break
  fi
done
test -n "$sparkle_license"
cp "$sparkle_license" "$app/Contents/Resources/LICENSE-Sparkle.txt"
cp THIRD_PARTY.md "$app/Contents/Resources/THIRD_PARTY.md"

# sign-collector.py / test-compiled-collector.py は標準ライブラリのみ使用するため、venv 不在でも実行可能
helper_python="${MOCHILOG_PYTHON_BIN:-python3}"
if [[ -x Build/NuitkaVenv/bin/python ]]; then
  helper_python="Build/NuitkaVenv/bin/python"
fi

"$helper_python" scripts/sign-collector.py "$app/Contents/Resources/Collector" \
  --identity "$identity" --entitlements MacCompanion.entitlements
codesign --force --deep --options runtime --timestamp --sign "$identity" \
  --entitlements MacCompanion.entitlements "$app"
codesign --verify --deep --strict --verbose=2 "$app"
# Verify the completed hardened helper, not just its unsigned build.
"$helper_python" scripts/test-compiled-collector.py \
  "$app/Contents/Resources/Collector/mochilog-collector"

bash scripts/repack-dmg.sh
shasum -a 256 Build/MochiLog-Mac.dmg
