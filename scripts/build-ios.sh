#!/usr/bin/env bash
# Generate the Xcode project, build the app + tunnel extension, and package an
# unsigned .ipa for local (re)signing.
#
# Requirements: macOS, Xcode 15+, Go 1.20.x, xcodegen (brew install xcodegen).
# Run scripts/build-go.sh first (or let this script do it).
#
# Usage:
#   scripts/build-ios.sh                 # release, unsigned, device build
#   scripts/build-ios.sh simulator       # build for the simulator (no signing)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:-device}"
BUNDLE_DIR="$ROOT/build"
FRAMEWORK="$ROOT/ios/Frameworks/OpenP2PGo.xcframework"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: iOS builds require macOS." >&2
  exit 1
fi

if [[ ! -d "$FRAMEWORK" ]]; then
  echo "==> framework missing, building Go core first"
  "$ROOT/scripts/build-go.sh" release
fi

command -v xcodegen >/dev/null || { echo "error: install xcodegen: brew install xcodegen" >&2; exit 1; }

echo "==> xcodegen"
cd "$ROOT/ios"
xcodegen generate --spec project.yml

mkdir -p "$BUNDLE_DIR"

if [[ "$TARGET" == "simulator" ]]; then
  echo "==> xcodebuild (simulator)"
  xcodebuild \
    -project OpenP2P.xcodeproj \
    -scheme OpenP2P \
    -configuration Debug \
    -sdk iphonesimulator \
    -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$BUNDLE_DIR/DerivedData" \
    CODE_SIGNING_ALLOWED=NO \
    build
  echo "simulator app: $BUNDLE_DIR/DerivedData/Build/Products/Debug-iphonesimulator/OpenP2P.app"
  exit 0
fi

echo "==> xcodebuild (device, unsigned)"
xcodebuild \
  -project OpenP2P.xcodeproj \
  -scheme OpenP2P \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$BUNDLE_DIR/DerivedData" \
  -archivePath "$BUNDLE_DIR/OpenP2P.xcarchive" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  archive

APP="$BUNDLE_DIR/OpenP2P.xcarchive/Products/Applications/OpenP2P.app"
if [[ ! -d "$APP" ]]; then
  # Xcode sometimes keeps unsigned archives under Applications/
  APP="$(find "$BUNDLE_DIR/OpenP2P.xcarchive" -name 'OpenP2P.app' -maxdepth 4 | head -n1)"
fi
[[ -d "$APP" ]] || { echo "error: OpenP2P.app not found in archive" >&2; exit 1; }

echo "==> packaging unsigned ipa"
rm -rf "$BUNDLE_DIR/Payload" "$BUNDLE_DIR/OpenP2P-unsigned.ipa"
mkdir -p "$BUNDLE_DIR/Payload"
cp -R "$APP" "$BUNDLE_DIR/Payload/"
cd "$BUNDLE_DIR"
zip -qry OpenP2P-unsigned.ipa Payload
rm -rf Payload

echo
echo "packaged: $BUNDLE_DIR/OpenP2P-unsigned.ipa"
echo "note: this ipa is unsigned. Install it with a signing tool (AltStore,"
echo "      Sideloadly, Apple Configurator) using an Apple Developer team that"
echo "      has the Network Extension entitlement."
