#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
export CGO_ENABLED=1 GOOS=darwin GOARCH=arm64
export MACOSX_DEPLOYMENT_TARGET=26.0
export CGO_CFLAGS="-O2 -g -mmacosx-version-min=26.0"
export CGO_CXXFLAGS="$CGO_CFLAGS" CGO_LDFLAGS="$CGO_CFLAGS"
export GOPATH="$PWD/.cache/go" GOMODCACHE="$PWD/.cache/go-mod" GOCACHE="$PWD/.cache/go-build"
export CLANG_MODULE_CACHE_PATH="$PWD/.cache/clang"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
out="$PWD/.build"
mkdir -p "$out"
cd Gateway
# Retain the exit-node DNS service. The endpoint adapter separately denies
# access to sing-box's own Taildrop inbox, independent of Tailscale's tag.
tags=with_gvisor,with_quic,with_utls,with_wireguard,with_tailscale,ts_omit_taildrop,ts_omit_logtail,ts_omit_portmapper,ts_omit_ssh,ts_omit_debug,ts_omit_drive,ts_omit_relayserver,ts_omit_webclient,with_naive_outbound
case "$1" in
    # Several cgo packages each request libbsm, libobjc and libresolv. The
    # result is correct; Apple's linker only warns about the repeats.
    service) go build -ldflags "-X github.com/sagernet/sing-box/constant.Version=1.14.10 -extldflags=-Wl,-no_warn_duplicate_libraries" -p 5 -mod=readonly -trimpath -tags "$tags" -o "$out/homoproxyd" ./cmd/homoproxyd ;;
    test) go test -p 5 -mod=readonly -tags "$tags" -count=1 -timeout=120s ./... ;;
    race) python3 -IB ../Scripts/test-race.py -p 5 -tags "$tags" -count=1 -timeout=180s ./... ;;
    contract) go test -p 5 -mod=readonly -tags "$tags" -run '^TestSwiftControlContract$' -count=1 ./internal/wire ;;
    vet) go vet -p 5 -mod=readonly -tags "$tags" ./... ;;
    *) exit 2 ;;
esac
