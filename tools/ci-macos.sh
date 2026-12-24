#!/usr/bin/env bash
# Tests the package on the Mac, then builds it for the iOS Simulator.
set -euo pipefail
cd "$(dirname "$0")/.."

swift test
xcodebuild build -quiet -scheme SyncKit-Package -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO
