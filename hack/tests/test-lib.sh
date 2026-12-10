#!/usr/bin/env bash
# Tests for hack/lib.sh and hack/fetch-tools.sh with stub binaries: no cluster, colima or network is touched.
# Run: make test
# Each case runs in its own ( ) subshell on purpose, so STUB_LOG and TMP set there stay local to it.
# shellcheck disable=SC2030,SC2031
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HACK="$(dirname "$TEST_DIR")"
REPO="$(dirname "$HACK")"
WANT_IMAGE="kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed"
pass=0
fail=0

make_stubs() {
  local bin=$1/bin
  mkdir -p "$bin"
  for tool in kind kubectl helm colima cilium docker ssh curl git hdiutil mount; do
    cat > "$bin/$tool" <<'STUB'
#!/usr/bin/env bash
echo "$(basename "$0") $*" >> "$STUB_LOG"
if [ "$(basename "$0")" = kind ] && [ "${1:-}" = get ] && [ "${2:-}" = clusters ]; then
  # STUB_SLOW: write one name at a time, as kind does, so a reader that exits early leaves later writes to SIGPIPE.
  for c in ${STUB_CLUSTERS:-}; do echo "$c"; [ -z "${STUB_SLOW:-}" ] || sleep 0.2; done
fi
if [ "$(basename "$0")" = colima ] && [ "$*" = "ssh -- uname -r" ]; then echo "${STUB_KERNEL:-}"; fi
if [ "$(basename "$0")" = colima ] && [[ "$*" == *"/usr/lib/linux-tools/"*"/bpftool btf dump"* ]]; then
  echo "${STUB_BTF-struct sk_buff {};}"
fi
if [ "$(basename "$0")" = git ]; then
  case " $* " in
    *" clone "*) mkdir -p "${!#}/.git" ;;
    *" describe "*) [ -z "${STUB_TAG:-}" ] || echo "$STUB_TAG" ;;
    *" status "*) [ -z "${STUB_DIRTY:-}" ] || echo " M $STUB_DIRTY" ;;
  esac
fi
if [ "$(basename "$0")" = docker ] && [ "${1:-}" = logs ]; then
  printf '%s\n' "${STUB_PWRU_LOG-INFO Listening for events..}"
fi
if [ "$(basename "$0")" = mount ] && [ -n "${STUB_MOUNTED:-}" ]; then echo "/dev/disk9s1 on $STUB_MOUNTED (apfs)"; fi
if [ "$(basename "$0")" = curl ] && [ -n "${FX:-}" ]; then
  out=; url=
  while [ $# -gt 0 ]; do
    case $1 in -o) out=$2; shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac
  done
  cp "$FX/$(basename "$url")" "$out"
fi
exit 0
STUB
    chmod +x "$bin/$tool"
  done
}

# run_case NAME FUNCTION: FUNCTION runs in a subshell with lib.sh sourced, stubs first on PATH, CACHE_DIR in a
# temporary directory, and the same `set -euo pipefail` the chapter scripts use. The subshell must not sit in an
# `if` or on the left of `||`, where bash turns errexit off inside it; this script itself runs without -e, so `$?`
# is read on the next line.
run_case() {
  local name=$1 fn=$2 tmp rc
  tmp=$(mktemp -d)
  make_stubs "$tmp"
  (
    set -euo pipefail
    export STUB_LOG="$tmp/stub.log" TMP="$tmp" CACHE_DIR="$tmp/cache" STUB_BIN="$tmp/bin"
    : > "$STUB_LOG"
    # shellcheck source=../lib.sh
    source "$HACK/lib.sh"
    export PATH="$tmp/bin:$PATH"
    "$fn"
  )
  rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "ok   $name"; pass=$((pass + 1))
  else
    echo "FAIL $name"; fail=$((fail + 1))
  fi
  rm -rf "$tmp"
}

test_guard_refuses_other_clusters() {
  local err rc=0
  err=$(STUB_CLUSTERS="other-c1 cil-a" guard_vm 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [[ "$err" == *other-c1* ]] && [[ "$err" != *cil-a* ]]
}

test_guard_passes_with_only_cil() {
  STUB_CLUSTERS="cil-a" guard_vm
  grep -q '^colima ssh' "$STUB_LOG"
}

test_fwd_without_local_server_ok() {
  printf 'clusters:\n- cluster:\n    server: https://10.0.0.1:6443\n' > "$TMP/kc.yaml"
  fwd_api_ports "$TMP/kc.yaml"
}

test_up_existing_skips_create() {
  STUB_CLUSTERS="cil-a" cluster_up cil-a "$HACK/kind/cil-a.yaml" >/dev/null 2>&1 || return 1
  ! grep -q '^kind create' "$STUB_LOG"
}

test_up_new_uses_cache_kubeconfig() {
  STUB_CLUSTERS="" cluster_up cil-a "$HACK/kind/cil-a.yaml" >/dev/null 2>&1 || return 1
  local line
  line=$(grep '^kind create' "$STUB_LOG") || return 1
  [[ "$line" == *"--kubeconfig $TMP/cache/kubeconfig/cil-a.yaml"* ]] && [[ "$line" == *"--image $WANT_IMAGE"* ]]
}

test_cache_outside_repo_by_default() {
  local dir
  dir=$(env -u CACHE_DIR XDG_CACHE_HOME="$TMP/xdg" bash -c "source '$HACK/lib.sh'; echo \"\$KUBECONFIG_DIR\"")
  [ "$dir" = "$TMP/xdg/cilium-ebpf-study/kubeconfig" ]
}

test_down_absent_ok() {
  STUB_CLUSTERS="" cluster_down cil-a >/dev/null 2>&1 || return 1
  ! grep -q '^kind delete' "$STUB_LOG"
}

test_down_deletes_when_more_clusters_follow() {
  STUB_CLUSTERS="cil-a cil-b" STUB_SLOW=1 cluster_down cil-a >/dev/null 2>&1 || return 1
  grep -q '^kind delete cluster --name cil-a' "$STUB_LOG"
}

# fetch-tools.sh installs into TOOLS_BIN under the temporary CACHE_DIR and never touches the real cache.
test_fetch_installs_pinned_clis() {
  local fx="$TMP/fx" a
  mkdir -p "$fx/src"
  printf '#!/bin/sh\necho "hubble %s"\n' "$HUBBLE_VERSION" > "$fx/src/hubble"
  printf '#!/bin/sh\necho "cilium-cli: %s"\n' "${CILIUM_CLI_VERSION:-unset}" > "$fx/src/cilium"
  chmod +x "$fx/src/hubble" "$fx/src/cilium"
  printf '#!/bin/sh\necho "kind %s go1.26 darwin/arm64"\n' "$KIND_VERSION" > "$fx/kind-darwin-arm64"
  (cd "$fx" && shasum -a 256 kind-darwin-arm64 > kind-darwin-arm64.sha256sum)
  tar -czf "$fx/hubble-darwin-arm64.tar.gz" -C "$fx/src" hubble
  tar -czf "$fx/cilium-darwin-arm64.tar.gz" -C "$fx/src" cilium
  for a in hubble-darwin-arm64.tar.gz cilium-darwin-arm64.tar.gz; do
    (cd "$fx" && shasum -a 256 "$a" > "$a.sha256sum")
  done
  FX="$fx" bash "$HACK/fetch-tools.sh" >/dev/null 2>&1 || return 1
  [ -n "${CILIUM_CLI_VERSION:-}" ] || return 1
  "$TMP/cache/bin/kind" version | grep -q "kind $KIND_VERSION" || return 1
  "$TMP/cache/bin/hubble" version | grep -q "$HUBBLE_VERSION" || return 1
  "$TMP/cache/bin/cilium" version --client | grep -q "cilium-cli: $CILIUM_CLI_VERSION"
}

test_run_logged_writes_log() {
  run_logged "$TMP/ch" up echo hi >/dev/null 2>&1 || return 1
  grep -q '^hi$' "$TMP/ch/logs/up.log"
}

test_run_logged_masks_home() {
  run_logged "$TMP/ch" observe-h echo "kubeconfig $HOME/.cache/x.yaml" >/dev/null 2>&1 || return 1
  grep -qx 'kubeconfig $HOME/.cache/x.yaml' "$TMP/ch/logs/observe-h.log"
}

test_run_logged_masks_clock_hours() {
  run_logged "$TMP/ch" observe-x echo '2026/12/10 07:08:30 at 08:36:03, T16:20:23+09:00, mac 00:00:00:00:00:00 8e:b5:de:00:8e:82' \
    >/dev/null 2>&1 || return 1
  grep -qx '2026/12/10 hh:08:30 at hh:36:03, Thh:20:23+09:00, mac 00:00:00:00:00:00 8e:b5:de:00:8e:82' "$TMP/ch/logs/observe-x.log"
}

test_versions_only_in_versions_env() {
  ! grep -rnE '(1\.20\.2|v0\.20\.3|v1\.36\.4|v0\.33\.0|6\.8\.0-100|0\.20\.2-1ubuntu|v0\.22\.0)' "$REPO/hack" "$REPO/chapters" --include='*.sh' --include='*.yaml' \
    | grep -v '^.*tests/test-lib.sh' | grep -v 'Documentation/' | grep -v '^[^:]*:[0-9]*:#'
}

test_vm_tools_refuses_other_kernel() {
  local err rc=0
  err=$(STUB_KERNEL=6.8.0-151-generic bash "$HACK/vm-tools.sh" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [[ "$err" == *6.8.0-151-generic* ]] || return 1
  ! grep -q 'apt-get install' "$STUB_LOG"
}

test_vm_tools_pins_and_holds() {
  STUB_KERNEL="$VM_KERNEL" bash "$HACK/vm-tools.sh" >/dev/null 2>&1 || return 1
  grep -q "apt-get install .*linux-tools-$VM_KERNEL=$VM_LINUX_TOOLS_VERSION \
linux-tools-common=$VM_LINUX_TOOLS_VERSION bpftrace=$VM_BPFTRACE_VERSION iputils-ping=$VM_PING_VERSION" \
    "$STUB_LOG" || return 1
  grep -q "apt-mark hold linux-image-virtual linux-image-$VM_KERNEL" "$STUB_LOG" || return 1
  grep -q 'struct sk_buff' "$TMP/cache/vmlinux/$VM_KERNEL/vmlinux.h"
}

test_fetch_src_clones_pinned_tags() {
  bash "$HACK/fetch-src.sh" >/dev/null 2>&1 || return 1
  grep -q "hdiutil create .*-fs Case-sensitive APFS .* $TMP/cache/src.sparseimage" "$STUB_LOG" || return 1
  grep -q "hdiutil attach .*-mountpoint $TMP/cache/src $TMP/cache/src.sparseimage" "$STUB_LOG" || return 1
  grep -q -- "--depth 1 --single-branch --branch $KERNEL_SRC_TAG $KERNEL_SRC_URL $TMP/cache/src/linux" \
    "$STUB_LOG" || return 1
  grep -q -- "--branch v$CILIUM_VERSION $CILIUM_SRC_URL $TMP/cache/src/cilium" "$STUB_LOG"
}

test_fetch_src_skips_mounted_image() {
  STUB_MOUNTED="$TMP/cache/src" bash "$HACK/fetch-src.sh" >/dev/null 2>&1 || return 1
  ! grep -q '^hdiutil' "$STUB_LOG"
}

test_fetch_src_refuses_plain_src_dir() {
  mkdir -p "$TMP/cache/src/linux"
  local err rc=0
  err=$(bash "$HACK/fetch-src.sh" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [[ "$err" == *"not the case-sensitive image"* ]] || return 1
  ! grep -qE '^hdiutil| clone ' "$STUB_LOG"
}

test_fetch_src_keeps_clone_at_tag() {
  mkdir -p "$TMP/cache/src/linux/.git" "$TMP/cache/src/cilium/.git"
  # Both clones answer the same stub tag, so only the kernel one matches; cilium must be reported, not recloned.
  local out rc=0
  out=$(STUB_MOUNTED="$TMP/cache/src" STUB_TAG="$KERNEL_SRC_TAG" bash "$HACK/fetch-src.sh" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || return 1
  [[ "$out" == *"src/linux at $KERNEL_SRC_TAG"* ]] || return 1
  [[ "$out" == *"src/cilium is at '$KERNEL_SRC_TAG', not v$CILIUM_VERSION"* ]] || return 1
  ! grep -q ' clone ' "$STUB_LOG"
}

test_fetch_src_refuses_folded_checkout() {
  local err rc=0
  err=$(STUB_DIRTY=net/netfilter/xt_DSCP.c bash "$HACK/fetch-src.sh" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [[ "$err" == *"differs from $KERNEL_SRC_TAG"* ]] && [[ "$err" == *xt_DSCP.c* ]]
}

test_vm_tools_rejects_empty_vmlinux() {
  local rc=0
  STUB_KERNEL="$VM_KERNEL" STUB_BTF="" bash "$HACK/vm-tools.sh" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ] || return 1
  [ ! -e "$TMP/cache/vmlinux/$VM_KERNEL/vmlinux.h" ] && [ ! -e "$TMP/cache/vmlinux/$VM_KERNEL/vmlinux.h.tmp" ]
}

test_docker_env_skips_desktop_helper() {
  local out
  out=$(env -u DOCKER_CONFIG -u DOCKER_HOST CACHE_DIR="$TMP/c" bash -c \
    "source '$HACK/lib.sh'; echo \"\$DOCKER_HOST \$DOCKER_CONFIG\"; cat \"\$DOCKER_CONFIG/config.json\"")
  [[ "$out" == *"unix://$HOME/.colima/default/docker.sock $TMP/c/docker"* ]] && [[ "$out" == *"{}"* ]]
}

test_pwru_start_waits_and_runs_pinned_image() {
  pwru_start p1 'icmp' --filter-track-skb >/dev/null 2>&1 || return 1
  grep -q "^docker run -d --init --name p1 --privileged --pid host --network host .* $PWRU_IMAGE pwru --filter-track-skb icmp" \
    "$STUB_LOG"
}

test_pwru_start_gives_up() {
  # Two seconds of waiting are enough to see it fail; seq is shadowed so the loop ends early.
  printf '#!/bin/sh\necho 1; echo 2\n' > "$TMP/bin/seq"; chmod +x "$TMP/bin/seq"
  local rc=0
  STUB_PWRU_LOG="INFO Attaching" pwru_start p1 'icmp' >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
}

test_pwru_stop_strips_progress() {
  local out
  out=$(STUB_PWRU_LOG=$'1 / 9 [--] 11% 7 p/s\nSKB CPU FUNC\n0xff 1 ip_rcv' pwru_stop p1)
  [[ "$out" == *ip_rcv* ]] && [[ "$out" != *"p/s"* ]] && grep -q '^docker stop -t 300 p1' "$STUB_LOG"
}

test_guard_names_missing_tools() {
  rm "$TMP/bin/kind"
  local err rc=0
  err=$(PATH="$TMP/bin:/usr/bin:/bin" guard_vm 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [[ "$err" == *"not on PATH: kind"* ]]
}

test_pwru_stop_fails_on_panic() {
  local rc=0
  STUB_PWRU_LOG=$'0xff 1 ip_output\n\ngoroutine 1 [running]:\nmain.main()' pwru_stop p1 >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
}

# check_build_stubs GO_LINE CLANG_LINE TARGETS: write go and clang stubs that print these lines.
check_build_stubs() {
  printf '#!/bin/sh\necho "%s"\n' "$1" > "$TMP/bin/go"
  # shellcheck disable=SC2016 # $1 belongs to the generated stub, not to this function.
  printf '#!/bin/sh\ncase "$1" in --version) echo "%s" ;; -print-targets) printf "%%b\\n" "%s" ;; esac\n' \
    "$2" "$3" > "$TMP/bin/clang"
  chmod +x "$TMP/bin/go" "$TMP/bin/clang"
}

test_check_build_tools_ok() {
  check_build_stubs "go version go$GO_VERSION.4 darwin/arm64" "Homebrew clang version $CLANG_MAJOR.1.5" \
    '  Registered Targets:\n    bpf         - BPF (host endian)'
  CLANG="$TMP/bin/clang" bash "$HACK/check-build-tools.sh" >/dev/null 2>&1
}

test_check_build_tools_wrong_versions() {
  check_build_stubs "go version go1.99.0 darwin/arm64" "Homebrew clang version 99.0.0" \
    '    bpf         - BPF (host endian)'
  local err rc=0
  err=$(CLANG="$TMP/bin/clang" bash "$HACK/check-build-tools.sh" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [[ "$err" == *go1.99.0* ]] && [[ "$err" == *"have '99'"* ]]
}

test_check_build_tools_no_bpf_target() {
  check_build_stubs "go version go$GO_VERSION.4 darwin/arm64" "Homebrew clang version $CLANG_MAJOR.1.5" \
    '    aarch64     - AArch64 (little endian)'
  local err rc=0
  err=$(CLANG="$TMP/bin/clang" bash "$HACK/check-build-tools.sh" 2>&1 >/dev/null) || rc=$?
  [ "$rc" -eq 1 ] && [[ "$err" == *"no bpf target"* ]]
}

run_case guard_refuses_other_clusters test_guard_refuses_other_clusters
run_case guard_passes_with_only_cil test_guard_passes_with_only_cil
run_case guard_names_missing_tools test_guard_names_missing_tools
run_case fwd_without_local_server_ok test_fwd_without_local_server_ok
run_case up_existing_skips_create test_up_existing_skips_create
run_case up_new_uses_cache_kubeconfig test_up_new_uses_cache_kubeconfig
run_case cache_outside_repo_by_default test_cache_outside_repo_by_default
run_case down_absent_ok test_down_absent_ok
run_case run_logged_writes_log test_run_logged_writes_log
run_case run_logged_masks_clock_hours test_run_logged_masks_clock_hours
run_case run_logged_masks_home test_run_logged_masks_home
run_case down_deletes_when_more_clusters_follow test_down_deletes_when_more_clusters_follow
run_case fetch_installs_pinned_clis test_fetch_installs_pinned_clis
run_case vm_tools_refuses_other_kernel test_vm_tools_refuses_other_kernel
run_case vm_tools_pins_and_holds test_vm_tools_pins_and_holds
run_case vm_tools_rejects_empty_vmlinux test_vm_tools_rejects_empty_vmlinux
run_case fetch_src_clones_pinned_tags test_fetch_src_clones_pinned_tags
run_case fetch_src_skips_mounted_image test_fetch_src_skips_mounted_image
run_case fetch_src_refuses_plain_src_dir test_fetch_src_refuses_plain_src_dir
run_case fetch_src_keeps_clone_at_tag test_fetch_src_keeps_clone_at_tag
run_case fetch_src_refuses_folded_checkout test_fetch_src_refuses_folded_checkout
run_case check_build_tools_ok test_check_build_tools_ok
run_case check_build_tools_wrong_versions test_check_build_tools_wrong_versions
run_case check_build_tools_no_bpf_target test_check_build_tools_no_bpf_target
run_case docker_env_skips_desktop_helper test_docker_env_skips_desktop_helper
run_case pwru_start_waits_and_runs_pinned_image test_pwru_start_waits_and_runs_pinned_image
run_case pwru_start_gives_up test_pwru_start_gives_up
run_case pwru_stop_strips_progress test_pwru_stop_strips_progress
run_case pwru_stop_fails_on_panic test_pwru_stop_fails_on_panic
run_case versions_only_in_versions_env test_versions_only_in_versions_env

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
