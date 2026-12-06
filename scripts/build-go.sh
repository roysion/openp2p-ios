#!/usr/bin/env bash
# Build the Go core into an iOS xcframework with gomobile.
#
# Requirements (macOS only — a Linux/Windows host cannot produce iOS binaries):
#   * Xcode 15+ with command line tools selected
#   * Go 1.20.x  (the openp2p core pins quic-go v0.34 and Go 1.20 semantics)
#   * gomobile + gobind matching Go 1.20
#
# Usage:  scripts/build-go.sh [debug|release]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$ROOT/ios/Frameworks"
MODE="${1:-release}"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "error: iOS frameworks can only be built on macOS (found $(uname -s))" >&2
  echo "       run this script on a Mac or let .github/workflows/ios.yml do it." >&2
  exit 1
fi

command -v go >/dev/null || { echo "error: go not found in PATH" >&2; exit 1; }
command -v xcodebuild >/dev/null || { echo "error: Xcode command line tools not found" >&2; exit 1; }

GO_VERSION="$(go env GOVERSION)"
if [[ "$GO_VERSION" != *"1.20"* ]]; then
  echo "warning: openp2p core targets Go 1.20, found $GO_VERSION"
  echo "         quic-go v0.34 is known-good on 1.20 only; continue at your own risk."
fi

GOBIND_PIN="7c4916698cc93475ebfea76748ee0faba2deb2a5"

export PATH="$PATH:$(go env GOPATH)/bin"
if ! command -v gomobile >/dev/null; then
  echo "installing gomobile (pinned to the Go 1.20 compatible commit)..."
  go install "golang.org/x/mobile/cmd/gomobile@${GOBIND_PIN}"
fi
if ! command -v gobind >/dev/null; then
  echo "installing gobind (pinned)..."
  go install "golang.org/x/mobile/cmd/gobind@${GOBIND_PIN}"
fi

# Deliberately NO `gomobile init`: it runs `go install gobind@latest`, and the
# current latest requires Go 1.26 while the openp2p core pins Go 1.20.
# `gomobile bind` only needs gobind on PATH, which the lines above guarantee.
echo "gomobile: $(command -v gomobile)"
echo "gobind:   $(command -v gobind)"

mkdir -p "$OUT_DIR"

cd "$ROOT/gosrc"

# Sanity: the iOS build must be pure Go (network extension has no cgo SDK).
echo "==> verifying ios build tags"
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go build ./...

if [[ "$MODE" == "debug" ]]; then
  echo "==> gomobile bind (debug)"
  gomobile bind -target=ios -o "$OUT_DIR/OpenP2PGo.xcframework" ./iosapi
else
  echo "==> gomobile bind (release)"
  gomobile bind -target=ios -ldflags="-s -w" -o "$OUT_DIR/OpenP2PGo.xcframework" ./iosapi
fi

echo
echo "built $OUT_DIR/OpenP2PGo.xcframework"
ls -la "$OUT_DIR/OpenP2PGo.xcframework"
echo
echo "Generated selectors:"
hdr=$(find "$OUT_DIR/OpenP2PGo.xcframework" -name '*.objc.h' -path '*ios-arm64/*' | head -n1)
if [ -n "$hdr" ]; then
  grep -E '^FOUNDATION_EXPORT|^[-+] \(' "$hdr" || true
else
  echo "  (no header found under the ios-arm64 slice)"
fi
