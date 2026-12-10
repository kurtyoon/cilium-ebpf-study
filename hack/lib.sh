#!/usr/bin/env bash
# Shared functions for the chapter scripts (chapters/NN-<slug>/run.sh). Source this file.
HACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$HACK_DIR")"
# shellcheck source=../versions.env
source "$REPO_DIR/versions.env"
# Downloaded CLIs and kubeconfigs stay outside the repository.
CACHE_DIR="${CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/cilium-ebpf-study}"
TOOLS_BIN="$CACHE_DIR/bin"
KUBECONFIG_DIR="$CACHE_DIR/kubeconfig"
export HACK_DIR REPO_DIR CACHE_DIR TOOLS_BIN KUBECONFIG_DIR CILIUM_VERSION HUBBLE_VERSION CILIUM_CLI_VERSION KIND_VERSION \
  PWRU_IMAGE KIND_NODE_IMAGE NETSHOOT_IMAGE AGNHOST_IMAGE
# STUB_BIN (tests only) stays ahead of everything, also in scripts that source this file again.
export PATH="${STUB_BIN:+$STUB_BIN:}$TOOLS_BIN:$HOME/.local/bin:/opt/homebrew/bin:$PATH"
mkdir -p "$TOOLS_BIN" "$KUBECONFIG_DIR"

# Docker CLI for this study: colima's socket and a config without credential helpers. ~/.docker/config.json names
# Docker Desktop's credsStore, whose helper is not installed, so every pull through it fails.
export DOCKER_HOST="${DOCKER_HOST:-unix://$HOME/.colima/default/docker.sock}"
export DOCKER_CONFIG="${DOCKER_CONFIG:-$CACHE_DIR/docker}"
mkdir -p "$DOCKER_CONFIG"
[ -f "$DOCKER_CONFIG/config.json" ] || echo '{}' > "$DOCKER_CONFIG/config.json"

kubeconfig_of() { echo "$KUBECONFIG_DIR/$1.yaml"; }

# grep reads every name: with -q it would exit at the first match, and kind would die of SIGPIPE on the next
# name, which pipefail turns into "not found".
cluster_exists() { kind get clusters 2>/dev/null | grep -x "$1" >/dev/null; }

# require TOOL...: fail with the names of the tools not on PATH. kind and the cilium and hubble CLIs come from
# hack/fetch-tools.sh (make env); kubectl, helm, colima and docker from Homebrew.
require() {
  local t missing=()
  for t in "$@"; do command -v "$t" >/dev/null || missing+=("$t"); done
  [ ${#missing[@]} -eq 0 ] && return 0
  echo "not on PATH: ${missing[*]} (run make env for kind, cilium, hubble)" >&2
  return 1
}

# The colima VM (4 CPU, 8 GiB) holds one set of kind clusters at a time: refuse to start while kind clusters
# not named cil-* exist. Then raise the inotify limits that several kind nodes need (ip-masq-agent's watcher
# fails at the default of 128 instances).
guard_vm() {
  local other
  require kind kubectl helm colima docker || return 1
  other=$(kind get clusters 2>/dev/null | { grep -v '^cil-' || true; } | tr '\n' ' ')
  if [ -n "$other" ]; then
    echo "other kind cluster(s) on this VM: ${other% }. Bring them down first." >&2
    return 1
  fi
  colima ssh -- sudo sysctl -w fs.inotify.max_user_instances=2048 fs.inotify.max_user_watches=1048576 >/dev/null
}

# Forward the kind API ports named in a kubeconfig through colima's ssh mux; ports that already answer are skipped
# (the lima hostagent can stop forwarding newly created ports).
fwd_api_ports() {
  local kc=$1 sock="$HOME/.colima/_lima/colima/ssh.sock" p
  { [ -S "$sock" ] && [ -f "$kc" ]; } || return 0
  { grep -oE 'server: https://127\.0\.0\.1:[0-9]+' "$kc" || true; } | cut -d: -f4 | while read -r p; do
    curl -sk -m 2 -o /dev/null "https://127.0.0.1:$p/version" && continue
    ssh -o ControlPath="$sock" -O forward -L "$p:127.0.0.1:$p" colima 2>/dev/null || echo "forward of $p failed"
  done
  return 0
}

# cluster_up NAME KIND_CONFIG: create the cluster unless it exists, with its kubeconfig under KUBECONFIG_DIR.
cluster_up() {
  local name=$1 cfg=$2 kc _
  kc=$(kubeconfig_of "$name")
  if cluster_exists "$name"; then
    echo "cluster $name exists; skipping create"
    [ -f "$kc" ] || kind export kubeconfig --name "$name" --kubeconfig "$kc"
  else
    kind create cluster --name "$name" --config "$cfg" --image "$KIND_NODE_IMAGE" --kubeconfig "$kc"
  fi
  fwd_api_ports "$kc"
  for _ in $(seq 1 30); do
    kubectl --kubeconfig "$kc" version --request-timeout=2s >/dev/null 2>&1 && return 0
    sleep 2
  done
  echo "API server of $name not reachable from macOS; check colima port forwarding" >&2
  return 1
}

# cilium_install NAME [EXTRA_VALUES_FILE...]: install or upgrade Cilium with cilium-values.yaml plus the given files.
cilium_install() {
  local name=$1 kc f
  shift
  local extra=()
  kc=$(kubeconfig_of "$name")
  for f in "$@"; do extra+=(-f "$f"); done
  helm repo list 2>/dev/null | grep -q '^cilium[[:space:]]' || helm repo add cilium https://helm.cilium.io
  helm repo update cilium >/dev/null
  helm --kubeconfig "$kc" upgrade --install cilium cilium/cilium --version "$CILIUM_VERSION" \
    -n kube-system -f "$HACK_DIR/cilium-values.yaml" ${extra[@]+"${extra[@]}"}
  KUBECONFIG="$kc" cilium status --wait --wait-duration 5m
}

# cluster_down NAME: delete the cluster if it exists and remove its kubeconfig.
cluster_down() {
  local name=$1
  if ! cluster_exists "$name"; then
    echo "cluster $name not found"
    return 0
  fi
  kind delete cluster --name "$name" --kubeconfig "$(kubeconfig_of "$name")"
  rm -f "$(kubeconfig_of "$name")"
}

# mask_clock: replace the hour of every HH:MM:SS clock time with hh, keeping minutes and seconds so intervals
# stay readable. Colon-separated hex runs such as MAC addresses are left alone.
mask_clock() {
  perl -pe 'BEGIN { $| = 1 } s/(?<![0-9A-Fa-f:])(?:[01][0-9]|2[0-3]):([0-5][0-9]):([0-5][0-9])(?![0-9:])/hh:$1:$2/g'
}

# mask_home: write the home directory as $HOME so logs carry no local user name.
mask_home() {
  HOME_DIR=$HOME perl -pe 'BEGIN { $| = 1; $h = quotemeta($ENV{HOME_DIR}) } s/$h/\$HOME/g'
}

# run_logged CHAPTER_DIR STEP CMD...: run CMD and copy its output, clock hours and the home directory masked, to CHAPTER_DIR/logs/STEP.log.
# A rerun replaces the file; earlier runs stay in git history.
run_logged() {
  local dir=$1 step=$2 log
  shift 2
  mkdir -p "$dir/logs"
  log="$dir/logs/$step.log"
  echo "log: $log"
  "$@" 2>&1 | mask_clock | mask_home | tee "$log"
  return "${PIPESTATUS[0]}"
}

# agent_id NODE: container id of the cilium-agent on a kind node.
agent_id() { docker exec "$1" crictl ps -q --name cilium-agent | head -1; }

# vm CMD...: run CMD in the colima VM. colima ssh joins the arguments into one remote shell command.
vm() { colima ssh -- "$@"; }

# pwru_start NAME FILTER [PWRU_ARGS...]: trace the VM kernel with pwru in container NAME (host pid and network
# namespaces) and return once it listens. Attaching about 1,700 kprobes takes 10 to 30 s. --output-caller is left
# out: on this arm64 kernel the caller of a kprobe is the kprobe trampoline, and pwru v1.0.12 panics resolving it.
pwru_start() {
  local name=$1 filter=$2 _
  shift 2
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --init --name "$name" --privileged --pid host --network host \
    -v /sys/kernel/debug:/sys/kernel/debug "$PWRU_IMAGE" pwru "$@" "$filter" >/dev/null
  for _ in $(seq 1 120); do
    docker logs "$name" 2>&1 | grep 'Listening for events' >/dev/null && return 0
    sleep 1
  done
  echo "pwru in $name did not start listening" >&2
  docker logs "$name" >&2 2>&1 || true
  return 1
}

# pwru_cleanup NAME...: stop the pwru containers still present, letting each detach its kprobes (for an EXIT trap).
pwru_cleanup() {
  local name
  for name in "$@"; do
    docker inspect "$name" >/dev/null 2>&1 || continue
    echo "stopping leftover $name (detaching kprobes takes about a minute)" >&2
    docker stop -t 300 "$name" >/dev/null || true
    docker rm -f "$name" >/dev/null 2>&1 || true
  done
}

# pwru_stop NAME: stop pwru, print its trace without the progress bars, and remove the container. Detaching the
# kprobes runs at about 20 per second, so the stop timeout is long.
pwru_stop() {
  local name=$1
  local out
  docker stop -t 300 "$name" >/dev/null
  out=$(docker logs "$name" 2>&1 | tr '\r' '\n' | { grep -v ' p/s' || true; })
  docker rm "$name" >/dev/null
  printf '%s\n' "$out"
  if [[ "$out" == *"goroutine "*" [running]"* ]]; then
    echo "pwru in $name panicked; its trace is incomplete" >&2
    return 1
  fi
}
