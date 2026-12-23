#!/usr/bin/env bash
# Builds the sample app of SyncKitUI on a Mac, with XcodeGen (brew install xcodegen).
#
#   tools/sample.sh open                 opens it on the Mac, with two made-up devices
#   tools/sample.sh pictures <folder>    takes a picture of every screen on the Mac, an iPhone and an iPad
set -euo pipefail
cd "$(dirname "$0")/.."

(cd Sample && xcodegen generate --quiet)
data=.build/Sample

build() {
  xcodebuild build -quiet -project Sample/Sample.xcodeproj -scheme Sample -configuration Debug \
    -destination "$1" -derivedDataPath "$data" CODE_SIGNING_ALLOWED=NO
}

case "${1:-open}" in
open)
  build 'platform=macOS'
  open "$data/Build/Products/Debug/Sample.app"
  ;;
pictures)
  out=${2:?a folder for the pictures}
  mkdir -p "$out"
  pictures=$(sed -n '/^public enum SyncPicture/,/view(app/p' Sources/SyncKitUI/Screens/SyncPicture.swift |
    grep '^    case ' | sed 's/^    case //' | tr ',' '\n' | sed -E 's/^ *//; s/.*"(.*)"/\1/')

  build 'platform=macOS'
  swiftc -o "$data/window-picture" tools/window-picture.swift
  "$data/Build/Products/Debug/Sample.app/Contents/MacOS/Sample" -picture welcome -ApplePersistenceIgnoreState YES &
  app=$!
  sleep 15
  kill "$app"
  for name in $pictures; do
    "$data/Build/Products/Debug/Sample.app/Contents/MacOS/Sample" -picture "$name" -ApplePersistenceIgnoreState YES &
    app=$!
    sleep 2
    number=$("$data/window-picture" "$app") && screencapture -x -o -l "$number" "$out/mac-$name.png" || echo "No picture of $name on the Mac"
    kill "$app"
    wait "$app" 2>/dev/null || true
  done

  build 'generic/platform=iOS Simulator'
  runtime=$(xcrun simctl list runtimes -j | plutil -convert json -o - - | python3 -c 'import json,sys
print([r["identifier"] for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"] and "iOS" in r["identifier"]][-1])')
  for device in "iphone:iPhone 17 (" "ipad:iPad Pro 11-inch"; do
    type=$(xcrun simctl list devicetypes | grep -F "${device#*:}" | tail -1 | sed 's/.*(\(.*\))$/\1/')
    simulator=$(xcrun simctl create "SyncKit ${device%%:*}" "$type" "$runtime")
    xcrun simctl bootstatus "$simulator" -b >/dev/null
    xcrun simctl status_bar "$simulator" override --time 9:41 --batteryLevel 100 --batteryState charged
    xcrun simctl install "$simulator" "$data/Build/Products/Debug-iphonesimulator/Sample.app"
    # The first start takes longer than the others.
    xcrun simctl launch "$simulator" org.example.synckit.sample -picture welcome >/dev/null
    sleep 15
    for name in $pictures; do
      xcrun simctl launch --terminate-running-process "$simulator" org.example.synckit.sample -picture "$name" >/dev/null
      sleep 4
      xcrun simctl io "$simulator" screenshot "$out/${device%%:*}-$name.png" 2>/dev/null
    done
    xcrun simctl delete "$simulator"
  done
  ;;
*)
  sed -n '2,5p' "$0"
  exit 1
  ;;
esac
