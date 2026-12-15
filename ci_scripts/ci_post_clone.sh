#!/bin/sh
# Xcode Cloud hook: regenerate TestKit.xcodeproj from project.yml so the
# committed project can never drift from the XcodeGen spec.
set -eu

cd "${CI_PRIMARY_REPOSITORY_PATH:-$(dirname "$0")/..}"

if ! command -v xcodegen >/dev/null 2>&1; then
  brew install xcodegen
fi

xcodegen generate

# Xcode Cloud disables automatic package resolution, so the lock file must exist.
test -f TestKit.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
