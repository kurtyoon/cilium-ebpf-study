#!/usr/bin/env bash
# Shallow clones of the sources the chapters read, under CACHE_DIR/src: the Ubuntu kernel at KERNEL_SRC_TAG and
# Cilium at v$CILIUM_VERSION. A clone already at its tag is left alone; one at another tag is reported, not removed.
# The kernel tree has files that differ only in case (net/netfilter/xt_DSCP.c and xt_dscp.c), which macOS's
# case-insensitive APFS folds into one, so CACHE_DIR/src is a case-sensitive sparse image mounted there.
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

SRC_DIR="$CACHE_DIR/src"
SRC_IMAGE="$CACHE_DIR/src.sparseimage"

mount_src() {
  if mount | grep -F " on $SRC_DIR (" >/dev/null; then
    return 0
  fi
  if [ -d "$SRC_DIR" ] && [ -n "$(ls -A "$SRC_DIR")" ]; then
    echo "$SRC_DIR has files but is not the case-sensitive image; move it away and run again" >&2
    return 1
  fi
  if [ ! -f "$SRC_IMAGE" ]; then
    hdiutil create -quiet -size 10g -type SPARSE -fs "Case-sensitive APFS" -volname cilium-ebpf-src "$SRC_IMAGE"
  fi
  mkdir -p "$SRC_DIR"
  hdiutil attach -quiet -nobrowse -mountpoint "$SRC_DIR" "$SRC_IMAGE"
  echo "$SRC_IMAGE mounted on $SRC_DIR"
}

# clone DIR URL TAG
clone() {
  local dir=$1 url=$2 tag=$3 have
  if [ -d "$dir/.git" ]; then
    have=$(git -C "$dir" describe --tags --exact-match 2>/dev/null || true)
    if [ "$have" != "$tag" ]; then
      echo "$dir is at '${have:-no tag}', not $tag; remove it and run again" >&2
      return 1
    fi
  else
    git -c advice.detachedHead=false clone --depth 1 --single-branch --branch "$tag" "$url" "$dir"
  fi
  # A file that differs from the tag means the checkout lost a file, as a case-insensitive filesystem does.
  if [ -n "$(git -C "$dir" status --porcelain)" ]; then
    echo "$dir differs from $tag:" >&2
    git -C "$dir" status --short >&2
    return 1
  fi
  echo "$dir at $tag"
}

mount_src
clone "$SRC_DIR/linux" "$KERNEL_SRC_URL" "$KERNEL_SRC_TAG"
clone "$SRC_DIR/cilium" "$CILIUM_SRC_URL" "v$CILIUM_VERSION"
