#!/usr/bin/env bash
# Install bpftool (linux-tools), bpftrace and ping pinned in versions.env into the colima VM, hold the kernel package so an
# apt upgrade cannot boot a newer kernel, and write vmlinux.h for chapter 02 under CACHE_DIR. Refuses when the VM runs
# a kernel other than VM_KERNEL, since the tools and the kernel source tree would then not match it.
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# Ubuntu keeps bpftool per kernel under /usr/lib/linux-tools; call that copy, not whatever is on PATH.
BPFTOOL="/usr/lib/linux-tools/$VM_KERNEL/bpftool"

running=$(vm uname -r)
if [ "$running" != "$VM_KERNEL" ]; then
  echo "VM runs kernel $running; versions.env pins $VM_KERNEL" >&2
  exit 1
fi

vm sudo apt-get update -qq
vm sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
  "linux-tools-$VM_KERNEL=$VM_LINUX_TOOLS_VERSION" "linux-tools-common=$VM_LINUX_TOOLS_VERSION" \
  "bpftrace=$VM_BPFTRACE_VERSION" "iputils-ping=$VM_PING_VERSION"
vm sudo apt-mark hold linux-image-virtual "linux-image-$VM_KERNEL"

vmlinux_dir="$CACHE_DIR/vmlinux/$VM_KERNEL"
mkdir -p "$vmlinux_dir"
tmp="$vmlinux_dir/vmlinux.h.tmp"
trap 'rm -f "$tmp"' EXIT
vm "$BPFTOOL" btf dump file /sys/kernel/btf/vmlinux format c > "$tmp"
if ! grep -q 'struct sk_buff {' "$tmp"; then
  echo "bpftool wrote no usable vmlinux.h" >&2
  exit 1
fi
mv "$tmp" "$vmlinux_dir/vmlinux.h"
echo "vmlinux.h: $vmlinux_dir/vmlinux.h"

vm uname -r
vm "$BPFTOOL" version
vm bpftrace --version
