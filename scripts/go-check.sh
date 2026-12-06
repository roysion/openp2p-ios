#!/usr/bin/env bash
# Cross-platform sanity check for the Go core and its iOS patches.
# Runs on any host; verifies the patched tree still builds for every target
# that matters and that the new files are gofmt-clean.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/gosrc"

export GOFLAGS="${GOFLAGS:-}"
: "${GOPROXY:=https://proxy.golang.org,direct}"

check() {
  local goos="$1" goarch="$2" cgo="$3" label="$4"
  echo "==> $label ($goos/$goarch, cgo=$cgo)"
  GOOS="$goos" GOARCH="$goarch" CGO_ENABLED="$cgo" go build ./...
}

check "$(go env GOOS)" "$(go env GOARCH)" 0 "host"
check windows amd64 0 "windows"
check darwin arm64 0 "macos"
check ios arm64 0 "ios"

echo "==> vet (ios tags)"
GOOS=ios GOARCH=arm64 CGO_ENABLED=0 go vet ./core ./iosapi

echo "==> gofmt"
unformatted=$(gofmt -l core/ios_support.go core/optun_ios.go iosapi)
if [[ -n "$unformatted" ]]; then
  echo "unformatted files:" >&2
  echo "$unformatted" >&2
  exit 1
fi

echo
echo "all Go checks passed"
