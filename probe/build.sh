#!/bin/bash
# Builds BEProbe.ipa (ad-hoc signed). Runs on macOS with Xcode installed,
# e.g. a GitHub-hosted macos runner or the Hackintosh.
# Sideloaders (SideStore, AltStore, Sideloadly, xcross) re-sign it with your
# Apple ID, which is what we want: real entitlement checks.
set -euo pipefail

cd "$(dirname "$0")"
OUT="${1:-build}"
APP="$OUT/Payload/BEProbe.app"

rm -rf "$OUT"
mkdir -p "$APP"

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "Using SDK: $SDK"

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -isysroot "$SDK" \
  -miphoneos-version-min=17.0 \
  -fobjc-arc \
  -O1 -g0 \
  -Wall -Wno-protocol -Wno-objc-protocol-property-synthesis \
  -framework UIKit \
  -framework Foundation \
  -framework CoreGraphics \
  -framework QuartzCore \
  -framework IOSurface \
  -framework Metal \
  -weak_framework BrowserEngineKit \
  main.m \
  -o "$APP/BEProbe"

cp Info.plist "$APP/Info.plist"
plutil -convert binary1 "$APP/Info.plist"

# Ad-hoc signature carrying the entitlements we want. Sideloaders re-sign;
# most keep requested entitlements that the provisioning profile allows.
codesign --force --sign - --timestamp=none \
  --entitlements Probe.entitlements "$APP"

(cd "$OUT" && zip -qry BEProbe.ipa Payload)
echo "Built $OUT/BEProbe.ipa"
