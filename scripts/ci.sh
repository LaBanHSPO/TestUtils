#!/usr/bin/env bash
# Build + test entry point for TestKit. Exit code 0 means green.
set -euo pipefail

cd "$(dirname "$0")/.."

echo "==> xcodegen generate"
xcodegen generate

echo "==> build TestKit for device (CODE_SIGNING_ALLOWED=NO)"
xcodebuild -project TestKit.xcodeproj -scheme TestKit \
  -destination 'generic/platform=iOS' \
  -derivedDataPath .build/DerivedData \
  CODE_SIGNING_ALLOWED=NO build

echo "==> localization completeness (en + vi on every key)"
scripts/check-localizations.sh

echo "==> localization coverage (every key used in code exists)"
python3 scripts/check-localization-coverage.py

echo "==> tests (iOS Simulator)"
SIM_UDID="${TESTKIT_SIM_UDID:-$(scripts/first-iphone-simulator.sh)}"
echo "    simulator: ${SIM_UDID}"
xcodebuild -project TestKit.xcodeproj -scheme TestKitTests \
  -destination "id=${SIM_UDID}" \
  -derivedDataPath .build/DerivedData \
  test

echo "==> CI green"
