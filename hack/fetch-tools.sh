#!/usr/bin/env bash
# Put the kind, hubble and cilium CLIs pinned in versions.env into TOOLS_BIN, checksum verified. lib.sh puts TOOLS_BIN
# first on PATH, so the chapter scripts use these copies. A CLI already there at the pinned version is left alone.
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# fetch NAME VERSION RELEASE_URL ASSET VERSION_ARGS...: install NAME from the darwin-arm64 release asset.
fetch() {
  local name=$1 version=$2 base=$3 asset=$4 tmp
  shift 4
  if [ -x "$TOOLS_BIN/$name" ] && "$TOOLS_BIN/$name" "$@" 2>/dev/null | grep -- "$version" >/dev/null; then
    echo "$name $version already in $TOOLS_BIN"
    return 0
  fi
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/$asset" "$base/$asset"
  curl -fsSL -o "$tmp/$asset.sha256sum" "$base/$asset.sha256sum"
  (cd "$tmp" && shasum -a 256 -c "$asset.sha256sum")
  tar -xzf "$tmp/$asset" -C "$tmp" "$name"
  install -m 0755 "$tmp/$name" "$TOOLS_BIN/$name"
  rm -rf "$tmp"
  "$TOOLS_BIN/$name" "$@"
}

# fetch_bin NAME VERSION RELEASE_URL ASSET VERSION_ARGS...: install NAME from a bare darwin-arm64 binary asset.
fetch_bin() {
  local name=$1 version=$2 base=$3 asset=$4 tmp
  shift 4
  if [ -x "$TOOLS_BIN/$name" ] && "$TOOLS_BIN/$name" "$@" 2>/dev/null | grep -- "$version" >/dev/null; then
    echo "$name $version already in $TOOLS_BIN"
    return 0
  fi
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/$asset" "$base/$asset"
  curl -fsSL -o "$tmp/$asset.sha256sum" "$base/$asset.sha256sum"
  (cd "$tmp" && shasum -a 256 -c "$asset.sha256sum")
  install -m 0755 "$tmp/$asset" "$TOOLS_BIN/$name"
  rm -rf "$tmp"
  "$TOOLS_BIN/$name" "$@"
}

fetch_bin kind "$KIND_VERSION" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION" \
  kind-darwin-arm64 version
fetch hubble "$HUBBLE_VERSION" "https://github.com/cilium/hubble/releases/download/$HUBBLE_VERSION" \
  hubble-darwin-arm64.tar.gz version
fetch cilium "$CILIUM_CLI_VERSION" "https://github.com/cilium/cilium-cli/releases/download/$CILIUM_CLI_VERSION" \
  cilium-darwin-arm64.tar.gz version --client
