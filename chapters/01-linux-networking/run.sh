#!/usr/bin/env bash
# Chapter 01: Linux kernel networking. Run through make: make <up|apply|observe|down> CHAPTER=01.
#   up       kind cluster cil-a (kindnet, kube-proxy iptables) and two network namespaces in the VM joined by veth
#   apply    echo Deployment (2 replicas), ClusterIP Service echo, client Pod, Pod pair (web and side containers)
#   observe  Q=pod: Pod pair's eth0 and veth peer, routes, namespaces and cgroups per container, localhost reach
#            Q=ping: pwru trace of one ping between two Pods on the same node, with ARP, and the route lookups
#            Q=arp: a burst of pings to an address that never resolves, with pwru drop reasons
#            Q=routes: Pod CIDRs, node routes and who added them (kindnetd, ptp CNI plugin, host-local IPAM)
#            Q=svc: one request to the echo ClusterIP traced both ways, the nat rules in the Pod and on the node
#            Q=prob: endpoint probabilities for 3 endpoints, the split of 300 connections, 100 endpoints and kube-proxy sync
#            Q=ct: one long-lived connection to the ClusterIP across added and deleted endpoints, with conntrack and counters
#            Q=hooks: AppArmor in the VM kernel, nf_tables ruleset and every registered netfilter hook in Pod A, on the node and in cil01-a
#            Q=trace: netns state, pwru trace of one ping between the namespaces, kube-proxy rules and a pwru
#            trace of one request to the ClusterIP, conntrack entries
#            no Q: both
#   down     delete the cluster and the namespaces
set -euo pipefail
CH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../hack/lib.sh
source "$CH_DIR/../../hack/lib.sh"

CLUSTER=cil-a
KC=$(kubeconfig_of "$CLUSTER")
NS_A=cil01-a
NS_B=cil01-b
VETH_A=cil01-va
VETH_B=cil01-vb
IP_A=10.201.0.1
IP_B=10.201.0.2

k() { kubectl --kubeconfig "$KC" "$@"; }
section() { printf '\n===== %s =====\n' "$*"; }

netns_up() {
  if vm ip netns list | grep -w "$NS_A" >/dev/null; then
    echo "netns $NS_A exists; skipping"
    return 0
  fi
  vm sudo ip netns add "$NS_A"
  vm sudo ip netns add "$NS_B"
  vm sudo ip link add "$VETH_A" netns "$NS_A" type veth peer name "$VETH_B" netns "$NS_B"
  vm sudo ip -n "$NS_A" addr add "$IP_A/24" dev "$VETH_A"
  vm sudo ip -n "$NS_B" addr add "$IP_B/24" dev "$VETH_B"
  vm sudo ip -n "$NS_A" link set lo up
  vm sudo ip -n "$NS_B" link set lo up
  vm sudo ip -n "$NS_A" link set "$VETH_A" up
  vm sudo ip -n "$NS_B" link set "$VETH_B" up
}

# Deleting a namespace deletes the veth end inside it, and with it the peer.
netns_down() {
  local ns
  for ns in "$NS_A" "$NS_B"; do
    if vm ip netns list | grep -w "$ns" >/dev/null; then
      vm sudo ip netns del "$ns"
    fi
  done
}

netns_state() {
  local ns
  for ns in "$NS_A" "$NS_B"; do
    section "netns $ns: link, addr, route, neigh"
    vm sudo ip -n "$ns" -d link show
    vm sudo ip -n "$ns" addr show
    vm sudo ip -n "$ns" route show
    vm sudo ip -n "$ns" neigh show
  done
}

up() {
  guard_vm
  cluster_up "$CLUSTER" "$CH_DIR/kind.yaml"
  netns_up
  docker pull -q "$PWRU_IMAGE"
}

apply() {
  k apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata:
  name: echo
  namespace: default
spec:
  replicas: 2
  selector:
    matchLabels: {app: echo}
  template:
    metadata:
      labels: {app: echo}
    spec:
      containers:
      - name: echo
        image: $AGNHOST_IMAGE
        args: [netexec, --http-port=8080]
        ports:
        - containerPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: echo
  namespace: default
spec:
  selector: {app: echo}
  ports:
  - port: 80
    targetPort: 8080
---
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: default
spec:
  containers:
  - name: client
    image: $NETSHOOT_IMAGE
    command: [sleep, infinity]
---
apiVersion: v1
kind: Pod
metadata:
  name: pair
  namespace: default
spec:
  containers:
  - name: web
    image: $AGNHOST_IMAGE
    args: [netexec, --http-port=8080]
  - name: side
    image: $NETSHOOT_IMAGE
    command: [sleep, infinity]
YAML
  k rollout status deploy/echo --timeout=180s
  k wait --for=condition=Ready pod/client pod/pair --timeout=180s
}

# Pod pair: where eth0 and its veth peer live, the routes on both sides, and which namespaces and
# cgroups the pause, web and side processes share.
observe_pod() {
  local node podid netns peer pid name cid
  node=$(k get pod pair -o jsonpath='{.spec.nodeName}')
  section "Pods"
  k get pods -o wide

  podid=$(docker exec "$node" crictl pods -q --name pair --namespace default)
  netns=$(docker exec "$node" crictl inspectp "$podid" | grep -m1 -oE '/var/run/netns/[^"]+')
  netns=${netns##*/}
  section "pair: network namespace $netns on $node, as seen from the node"
  docker exec "$node" ip -n "$netns" -d link show
  docker exec "$node" ip -n "$netns" addr show
  docker exec "$node" ip -n "$netns" route show
  docker exec "$node" ip -n "$netns" neigh show

  peer=$(docker exec "$node" ip -n "$netns" -o link show eth0 | grep -oE 'eth0@if[0-9]+' | grep -oE '[0-9]+$')
  section "$node: the veth with ifindex $peer (eth0's peer), its address, and the node routes"
  docker exec "$node" ip -o link show | awk -F': ' -v i="$peer" '$1 == i'
  docker exec "$node" ip -d addr show | awk -v i="$peer" '$1 == i":" {p = 1; print; next} /^[0-9]+:/ {p = 0} p'
  docker exec "$node" ip route show
  docker exec "$node" sysctl net.ipv4.ip_forward
  section "$node: bridges (none expected with kindnet) and the address of every device"
  docker exec "$node" ip -br link show type bridge
  docker exec "$node" ip -br addr show

  section "pair: namespaces and cgroup of the sandbox (pause) and each container"
  pid=$(docker exec "$node" crictl inspectp -o go-template --template '{{.info.pid}}' "$podid")
  for name in pause web side; do
    if [ "$name" != pause ]; then
      cid=$(docker exec "$node" crictl ps -q --pod "$podid" --name "$name")
      pid=$(docker exec "$node" crictl inspect -o go-template --template '{{.info.pid}}' "$cid")
    fi
    echo "--- $name (pid $pid)"
    docker exec "$node" readlink "/proc/$pid/ns/net" "/proc/$pid/ns/uts" "/proc/$pid/ns/ipc" \
      "/proc/$pid/ns/pid" "/proc/$pid/ns/mnt" "/proc/$pid/ns/cgroup"
    docker exec "$node" cat "/proc/$pid/cgroup"
  done

  section "localhost:8080 from side (same Pod as web) and from client (another Pod)"
  k exec pair -c side -- curl -s -m 5 -w ' (http %{http_code})\n' http://localhost:8080/hostname || true
  k exec client -- curl -s -m 5 -w ' (http %{http_code})\n' http://localhost:8080/hostname || echo "curl exit $?"
}

# pod_netns NODE POD: name of the Pod's network namespace under /var/run/netns on NODE.
pod_netns() {
  local podid ns
  podid=$(docker exec "$1" crictl pods -q --name "$2" --namespace default)
  ns=$(docker exec "$1" crictl inspectp "$podid" | grep -m1 -oE '/var/run/netns/[^"]+')
  echo "${ns##*/}"
}

# peer_veth NODE NETNS: name of the node-side veth paired with eth0 in NETNS.
peer_veth() {
  local idx
  idx=$(docker exec "$1" ip -n "$2" -o link show eth0 | grep -oE 'eth0@if[0-9]+' | grep -oE '[0-9]+$')
  docker exec "$1" ip -o link show | awk -F': ' -v i="$idx" '$1 == i {sub(/@.*/, "", $2); print $2}'
}

# One ping between two Pods on the same node: side in pair (Pod A) to the echo Pod on that node (Pod B), with
# every neighbor table on the way emptied first so the trace includes ARP.
observe_ping() {
  trap 'pwru_cleanup cil01-pwru-pod-ping' EXIT
  local node pod_b ip_a ip_b ns_a ns_b veth_a veth_b gw
  node=$(k get pod pair -o jsonpath='{.spec.nodeName}')
  pod_b=$(k get pods -l app=echo --field-selector "spec.nodeName=$node" -o jsonpath='{.items[0].metadata.name}')
  ip_a=$(k get pod pair -o jsonpath='{.status.podIP}')
  ip_b=$(k get pod "$pod_b" -o jsonpath='{.status.podIP}')
  ns_a=$(pod_netns "$node" pair)
  ns_b=$(pod_netns "$node" "$pod_b")
  veth_a=$(peer_veth "$node" "$ns_a")
  veth_b=$(peer_veth "$node" "$ns_b")
  gw=$(docker exec "$node" ip -n "$ns_a" route show default | awk '{print $3}')

  section "Pod A pair/side $ip_a (netns $ns_a, node veth $veth_a) to Pod B $pod_b $ip_b (netns $ns_b, node veth $veth_b) on $node"
  echo "--- route lookup in Pod A for $ip_b"
  docker exec "$node" ip -n "$ns_a" route get "$ip_b"
  echo "--- route lookup on the node for a packet from $ip_a arriving on $veth_a"
  docker exec "$node" ip route get "$ip_b" from "$ip_a" iif "$veth_a"

  docker exec "$node" ip -n "$ns_a" neigh flush all
  docker exec "$node" ip -n "$ns_b" neigh flush all
  docker exec "$node" ip neigh flush dev "$veth_a"
  docker exec "$node" ip neigh flush dev "$veth_b"
  section "neighbor tables before the ping (Pod A, Pod B, node $veth_a, node $veth_b)"
  docker exec "$node" ip -n "$ns_a" neigh show
  docker exec "$node" ip -n "$ns_b" neigh show
  docker exec "$node" ip neigh show dev "$veth_a"
  docker exec "$node" ip neigh show dev "$veth_b"

  section "pwru: one ping from Pod A to Pod B, with its ARP"
  pwru_start cil01-pwru-pod-ping "(icmp or arp) and (host $ip_b or host $gw)" --all-kmods
  k exec pair -c side -- ping -c 1 -W 2 "$ip_b"
  sleep 2
  pwru_stop cil01-pwru-pod-ping

  section "neighbor tables after the ping (Pod A, Pod B, node $veth_a, node $veth_b)"
  docker exec "$node" ip -n "$ns_a" neigh show
  docker exec "$node" ip -n "$ns_b" neigh show
  docker exec "$node" ip neigh show dev "$veth_a"
  docker exec "$node" ip neigh show dev "$veth_b"
}

# Packets to an address whose MAC never resolves: a burst from cil01-a to an unused address on its subnet, with
# pwru recording every dropped skb and its drop reason.
observe_arp() {
  trap 'pwru_cleanup cil01-pwru-arp' EXIT
  local dst=10.201.0.99
  section "neighbor settings of $VETH_A in $NS_A"
  vm sudo ip netns exec "$NS_A" sysctl "net.ipv4.neigh.$VETH_A.unres_qlen_bytes" "net.ipv4.neigh.$VETH_A.unres_qlen" \
    "net.ipv4.neigh.$VETH_A.mcast_solicit" "net.ipv4.neigh.$VETH_A.retrans_time_ms"
  vm sudo ip -n "$NS_A" neigh flush all
  section "arp_cache statistics before (unresolved_discards is the 12th column)"
  vm cat /proc/net/stat/arp_cache

  # 20261210-162017-observe-arp.log sent the burst with ping, which stopped after 4 packets ("pipe 4"). Each UDP
  # datagram below comes from its own socket, so no single socket's send buffer limits how many wait for ARP.
  section "pwru: 150 UDP datagrams of 1400 bytes, each from a new socket, from $NS_A to $dst:9 (no such host)"
  pwru_start cil01-pwru-arp "host $dst" --all-kmods --filter-func '^kfree_skb_reason$'
  vm sudo ip netns exec "$NS_A" bash -s <<'SH'
start=$EPOCHREALTIME
for i in $(seq 150); do head -c 1400 /dev/zero > /dev/udp/10.201.0.99/9; done
awk -v a="$start" -v b="$EPOCHREALTIME" 'BEGIN { printf "sent 150 datagrams in %.3f s\n", b - a }'
SH
  vm sudo ip -n "$NS_A" neigh show
  sleep 5
  local out
  out=$(pwru_stop cil01-pwru-arp)
  printf '%s\n' "$out"
  section "dropped skbs by reason"
  printf '%s\n' "$out" | grep -oE 'SKB_DROP_REASON_[A-Z_]+' | sort | uniq -c || true

  section "neighbor entry and arp_cache statistics after"
  vm sudo ip -n "$NS_A" neigh show
  vm cat /proc/net/stat/arp_cache
}

# Who put each route on the node: Pod CIDRs from kube-controller-manager, per-node routes from kindnetd, per-Pod
# routes and addresses from the ptp CNI plugin with host-local IPAM.
observe_routes() {
  local node kpod cp
  node=$(k get pod pair -o jsonpath='{.spec.nodeName}')
  cp=$(k get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].metadata.name}')
  section "Pod CIDR of each node and the controller-manager flags that allocate them ($cp)"
  k get nodes -o 'custom-columns=NAME:.metadata.name,IP:.status.addresses[0].address,PODCIDR:.spec.podCIDR'
  docker exec "$cp" grep -E 'allocate-node-cidrs|cluster-cidr' /etc/kubernetes/manifests/kube-controller-manager.yaml

  section "$node: routes with their protocol"
  docker exec "$node" ip -d route show

  kpod=$(k -n kube-system get pods -l app=kindnet --field-selector "spec.nodeName=$node" -o jsonpath='{.items[0].metadata.name}')
  section "kindnetd on $node ($kpod): hostNetwork, and the routes it added"
  k -n kube-system get pod "$kpod" -o jsonpath='{.spec.hostNetwork}{"\n"}'
  k -n kube-system logs "$kpod" | awk '/has CIDR|Adding route|handling current node/ && n < 8 { print; n++ }'

  section "$node: CNI configuration written by kindnetd, and the plugins it calls"
  docker exec "$node" cat /etc/cni/net.d/10-kindnet.conflist
  docker exec "$node" ls /opt/cni/bin

  section "$node: host-local IPAM state (one file per allocated address)"
  docker exec "$node" ls /run/cni-ipam-state/kindnet
  local f
  for f in $(docker exec "$node" ls /run/cni-ipam-state/kindnet | grep -E '^[0-9.]+$'); do
    printf '%s: ' "$f"
    docker exec "$node" cat "/run/cni-ipam-state/kindnet/$f"
    echo
  done
  docker exec "$node" crictl pods --namespace default
}

# One HTTP request from client to the echo ClusterIP, both directions: where the address changes (Pod namespace or
# node), which rules do it, and how the reply gets its source back.
observe_svc() {
  trap 'pwru_cleanup cil01-pwru-svc2' EXIT
  local node cip ns
  node=$(k get pod client -o jsonpath='{.spec.nodeName}')
  cip=$(k get svc echo -o jsonpath='{.spec.clusterIP}')
  ns=$(pod_netns "$node" client)
  section "Service echo ($cip), endpoints, Pods; client is on $node (netns $ns)"
  k get svc echo -o wide
  k get endpointslices -l kubernetes.io/service-name=echo -o wide
  k get pods -o wide

  section "inside the client Pod: route to $cip and the nat rules of its namespace"
  docker exec "$node" ip -n "$ns" route get "$cip"
  echo "--- iptables-save -t nat in netns $ns"
  docker exec "$node" ip netns exec "$ns" iptables-save -t nat
  echo "--- nft list ruleset in netns $ns"
  docker exec "$node" ip netns exec "$ns" nft list ruleset

  section "$node: nat rules for Service echo (KUBE-SERVICES, KUBE-SVC, KUBE-SEP, masquerade)"
  docker exec "$node" iptables-save -t nat | grep -E 'default/echo|KUBE-POSTROUTING|KUBE-MARK-MASQ|^:KUBE-(SERVICES|POSTROUTING|MARK-MASQ)'

  docker exec "$node" conntrack -D -d "$cip" >/dev/null 2>&1 || true
  section "pwru: one HTTP request from client to $cip:80, request and reply"
  pwru_start cil01-pwru-svc2 "tcp and (host $cip or port 8080)" --filter-track-skb --all-kmods \
    --filter-func '^(ip_rcv|ip_forward|ip_output|ip_local_deliver|veth_xmit|__netif_rx|tcp_v4_rcv|nf_conntrack_in|nf_nat_inet_fn|nf_nat_packet|nf_nat_manip_pkt|nf_nat_ipv4_manip_pkt|xt_dnat_target_v2|masquerade_tg)$'
  k exec client -- curl -s -m 5 -o /dev/null -w 'http %{http_code} from %{remote_ip}:%{remote_port}\n' "http://$cip/hostname"
  sleep 2
  pwru_stop cil01-pwru-svc2

  section "$node: conntrack entry for $cip (original and reply tuples)"
  docker exec "$node" conntrack -L -d "$cip" 2>&1 || true
  section "$node: Service chain counters"
  local svc_chain
  svc_chain=$(docker exec "$node" iptables-save -t nat | grep -oE -- '-A KUBE-SERVICES .*default/echo.* -j (KUBE-SVC-[A-Z0-9]+)' \
    | grep -oE 'KUBE-SVC-[A-Z0-9]+' | awk 'NR == 1')
  docker exec "$node" iptables -t nat -L "$svc_chain" -n -v -x
}

# kube-proxy metrics on NODE: nat rule count and rule sync count and time.
proxy_metrics() {
  docker exec "$1" curl -s http://127.0.0.1:10249/metrics |
    grep -E '^kubeproxy_sync_proxy_rules_(iptables_total\{table="nat"\}|duration_seconds_(sum|count)) ' ||
    echo "kube-proxy metrics not readable on $1"
}

# svc_chain_rules NODE: the KUBE-SVC chain of Service echo as written by kube-proxy.
svc_chain_rules() {
  docker exec "$1" iptables-save -t nat | grep -E '^-A KUBE-SVC-HV6DMF63W6MGLRDE '
}

# How the endpoint is picked: the probabilities written for 3 endpoints, the split of 300 new connections, and what
# 100 endpoints do to the rule set and to kube-proxy's sync. Scales echo back to 2 at the end.
observe_prob() {
  local node cip chain
  node=$(k get pod client -o jsonpath='{.spec.nodeName}')
  cip=$(k get svc echo -o jsonpath='{.spec.clusterIP}')
  chain=KUBE-SVC-HV6DMF63W6MGLRDE

  section "kube-proxy on $node before scaling (2 endpoints)"
  proxy_metrics "$node"

  k scale deploy/echo --replicas=3
  k rollout status deploy/echo --timeout=180s
  sleep 3
  section "$chain with 3 endpoints"
  svc_chain_rules "$node"

  docker exec "$node" iptables -t nat -Z "$chain"
  k exec client -- sh -c "for i in \$(seq 300); do curl -s -m 2 -o /dev/null http://$cip/; done"
  section "$chain counters after 300 new connections"
  docker exec "$node" iptables -t nat -L "$chain" -n -v -x

  local start
  start=$(date +%s)
  k scale deploy/echo --replicas=100
  k rollout status deploy/echo --timeout=600s
  echo "100 replicas ready after $(($(date +%s) - start)) s"
  sleep 5
  section "$chain with 100 endpoints: rule count, first 3 and last 3 rules"
  svc_chain_rules "$node" | wc -l
  svc_chain_rules "$node" | awk 'NR <= 3'
  svc_chain_rules "$node" | awk '{ l[NR] = $0 } END { for (i = NR - 2; i <= NR; i++) print l[i] }'
  section "nat table size on $node and kube-proxy metrics after scaling"
  docker exec "$node" iptables-save -t nat | wc -l
  proxy_metrics "$node"

  k scale deploy/echo --replicas=2
  k rollout status deploy/echo --timeout=300s
}

# ct_state NODE CIP: the conntrack entries to CIP and the KUBE-SVC counters of Service echo.
ct_state() {
  docker exec "$1" conntrack -L -d "$2" -p tcp 2>/dev/null || true
  docker exec "$1" iptables -t nat -L KUBE-SVC-HV6DMF63W6MGLRDE -n -v -x | awk 'NR > 2 { print $1, $3, $NF }'
}

# One long-lived TCP connection from client to the echo ClusterIP, with four HTTP requests on it: before anything
# changes, again, after endpoints are added, and after its own endpoint Pod is deleted. Then a new connection.
observe_ct() {
  local node cip t0 ep pod
  node=$(k get pod client -o jsonpath='{.spec.nodeName}')
  cip=$(k get svc echo -o jsonpath='{.spec.clusterIP}')
  at() { sleep $((t0 + $1 - $(date +%s))) 2>/dev/null || true; }

  docker exec "$node" conntrack -D -d "$cip" >/dev/null 2>&1 || true
  docker exec "$node" iptables -t nat -Z KUBE-SVC-HV6DMF63W6MGLRDE
  section "conntrack timeout for established TCP on $node, and who set it"
  docker exec "$node" sysctl net.netfilter.nf_conntrack_tcp_timeout_established
  k -n kube-system logs ds/kube-proxy 2>/dev/null | awk '/Set sysctl/ && /tcp_timeout/'

  section "one connection from client to $cip:80, requests at 0, 15, 30 and 50 s after it opens"
  t0=$(date +%s)
  # Requests go out at fixed offsets from the connection start; a response is read for at most 1 s. SIGPIPE is
  # ignored so a write to a closed connection reports an error instead of ending the shell.
  k exec client -- bash -c "
trap '' PIPE
exec 3<>/dev/tcp/$cip/80
s=\$(date +%s)
req() {
  while [ \$(date +%s) -lt \$((s + \$2)) ]; do sleep 0.2; done
  echo \"--- request \$1 at \$(date +%T)\"
  printf 'GET /hostname HTTP/1.1\r\nHost: echo\r\n\r\n' >&3 || { echo \"request \$1: write failed\"; return; }
  timeout 1 cat <&3; echo \" (read exit \$?)\"
}
req 1 0; req 2 15; req 3 30; req 4 50" &
  local job=$!

  at 6
  section "after request 1: conntrack entry and KUBE-SVC counters (packets, target, comment)"
  ct_state "$node" "$cip"
  ep=$(docker exec "$node" conntrack -L -d "$cip" -p tcp 2>/dev/null | awk '/ESTABLISHED/ { split($9, a, "="); print a[2]; exit }')
  pod=$(k get pods -o wide | awk -v ip="$ep" '$6 == ip { print $1 }')
  echo "endpoint of this connection: $ep ($pod)"

  at 20
  section "after request 2 on the same connection"
  ct_state "$node" "$cip"

  k scale deploy/echo --replicas=4
  k rollout status deploy/echo --timeout=120s
  at 34
  section "after request 3, with 4 endpoints"
  ct_state "$node" "$cip"

  section "delete $pod ($ep), the endpoint of this connection"
  k delete pod "$pod" --grace-period=1 --wait=true
  k get endpointslices -l kubernetes.io/service-name=echo -o wide
  at 55
  section "after request 4"
  ct_state "$node" "$cip"
  wait "$job" || true

  section "a new connection"
  k exec client -- curl -s -m 5 -w ' (http %{http_code})\n' "http://$cip/hostname" || true
  ct_state "$node" "$cip"

  k scale deploy/echo --replicas=2
  k rollout status deploy/echo --timeout=120s
}

# Which netfilter hooks each network namespace holds, and who registered them: the nf_tables ruleset and
# `nft list hooks` (every hook on the netns, nf_tables or not, with its function name) in Pod A (pair), in the
# node's own namespace, and in cil01-a, a namespace with no rules made by `up` outside Kubernetes.
observe_hooks() {
  local node ns_a
  node=$(k get pod pair -o jsonpath='{.spec.nodeName}')
  ns_a=$(pod_netns "$node" pair)

  local kr
  kr=$(vm uname -r)
  section "VM kernel $kr: AppArmor build option, enabled flag and active LSMs"
  vm grep -E '^CONFIG_SECURITY_APPARMOR=' "/boot/config-$kr"
  vm cat /sys/module/apparmor/parameters/enabled
  vm cat /sys/kernel/security/lsm
  echo

  section "Pod A pair (netns $ns_a on $node): nf_tables ruleset"
  docker exec "$node" ip netns exec "$ns_a" nft list ruleset
  section "Pod A pair (netns $ns_a on $node): iptables-legacy rules"
  docker exec "$node" ip netns exec "$ns_a" iptables-legacy-save 2>&1 || true
  section "Pod A pair (netns $ns_a on $node): registered IPv4 netfilter hooks"
  docker exec "$node" ip netns exec "$ns_a" nft list hooks ip 2>&1 || true

  section "$node (node namespace): nf_tables tables and base chains"
  docker exec "$node" nft list tables
  docker exec "$node" nft list ruleset | grep -E '^table|type .* hook' || true
  section "$node (node namespace): registered IPv4 netfilter hooks"
  docker exec "$node" nft list hooks ip 2>&1 || true

  section "VM namespace $NS_A (no Kubernetes): nf_tables ruleset and registered IPv4 netfilter hooks"
  vm sudo ip netns exec "$NS_A" nft list ruleset
  vm sudo ip netns exec "$NS_A" nft list hooks ip 2>&1 || true
}

observe() {
  case "${Q:-all}" in
    svc) observe_svc ;;
    prob) observe_prob ;;
    ct) observe_ct ;;
    pod) observe_pod ;;
    ping) observe_ping ;;
    arp) observe_arp ;;
    routes) observe_routes ;;
    hooks) observe_hooks ;;
    trace) observe_trace ;;
    all) observe_pod && observe_ping && observe_arp && observe_routes && observe_svc && observe_prob && observe_ct && observe_hooks && observe_trace ;;
    *)
      echo "unknown Q=$Q (pod, ping, arp, routes, svc, prob, ct, hooks, trace, all)" >&2
      return 2
      ;;
  esac
}

observe_trace() {
  trap 'pwru_cleanup cil01-pwru-ping cil01-pwru-svc' EXIT
  section "VM OS, kernel, forwarding, network modules"
  vm grep PRETTY_NAME /etc/os-release
  vm uname -r
  vm sysctl net.ipv4.ip_forward
  vm lsmod | grep -E '^(veth|nf_conntrack|nf_nat|nf_tables|nft_chain_nat|xt_nat|xt_statistic) ' || true

  netns_state
  section "qdisc and tc filters on the veth ends"
  local ns dev
  for ns in "$NS_A:$VETH_A" "$NS_B:$VETH_B"; do
    dev=${ns#*:}
    ns=${ns%%:*}
    echo "--- $ns $dev"
    vm sudo ip netns exec "$ns" tc qdisc show dev "$dev"
    vm sudo ip netns exec "$ns" tc filter show dev "$dev" ingress
    vm sudo ip netns exec "$ns" tc filter show dev "$dev" egress
  done

  # Empty neighbor tables, so the traced ping starts with ARP resolution even when observe runs again.
  vm sudo ip -n "$NS_A" neigh flush all
  vm sudo ip -n "$NS_B" neigh flush all
  section "neigh before the ping"
  vm sudo ip -n "$NS_A" neigh show
  vm sudo ip -n "$NS_B" neigh show

  section "pwru: one ping from $NS_A ($IP_A) to $NS_B ($IP_B), with its ARP"
  # --all-kmods: veth, nf_conntrack, nf_nat and the iptables matches are modules on the Ubuntu kernel.
  pwru_start cil01-pwru-ping "(icmp or arp) and host $IP_B" --all-kmods
  vm sudo ip netns exec "$NS_A" ping -c 1 -W 2 "$IP_B"
  sleep 2
  pwru_stop cil01-pwru-ping
  section "neigh after the ping"
  vm sudo ip -n "$NS_A" neigh show
  vm sudo ip -n "$NS_B" neigh show

  local node cip
  node=$(k get pod client -o jsonpath='{.spec.nodeName}')
  cip=$(k get svc echo -o jsonpath='{.spec.clusterIP}')
  section "kube-proxy mode, Service echo ($cip), endpoints, Pods"
  k -n kube-system get configmap kube-proxy -o jsonpath='{.data.config\.conf}' | grep -E '^mode:'
  k get svc echo -o wide
  k get endpointslices -l kubernetes.io/service-name=echo -o wide
  k get pods -o wide

  section "nf_tables tables on $node"
  docker exec "$node" nft list tables
  section "iptables nat table on $node (client's node)"
  docker exec "$node" iptables-save -t nat
  section "nat counters before the request"
  docker exec "$node" iptables -t nat -L KUBE-SERVICES -n -v -x
  section "conntrack before the request"
  docker exec "$node" conntrack -L -d "$cip" 2>&1 || true

  section "pwru: one HTTP request from client to $cip:80"
  pwru_start cil01-pwru-svc "tcp and dst host $cip and dst port 80" --filter-track-skb --all-kmods
  k exec client -- curl -s -m 5 -o /dev/null -w 'http %{http_code} from %{remote_ip}\n' "http://$cip/hostname"
  sleep 2
  pwru_stop cil01-pwru-svc

  section "nat counters after the request"
  docker exec "$node" iptables -t nat -L KUBE-SERVICES -n -v -x
  local svc_chain
  svc_chain=$(docker exec "$node" iptables-save -t nat | grep -oE -- '-A KUBE-SERVICES .*default/echo.* -j (KUBE-SVC-[A-Z0-9]+)' \
    | grep -oE 'KUBE-SVC-[A-Z0-9]+' | awk 'NR == 1')
  docker exec "$node" iptables -t nat -L "$svc_chain" -n -v -x
  section "conntrack after the request"
  docker exec "$node" conntrack -L -d "$cip" 2>&1 || true
}

down() {
  pwru_cleanup cil01-pwru-ping cil01-pwru-svc
  netns_down
  cluster_down "$CLUSTER"
}

case "${1:-}" in
  observe) run_logged "$CH_DIR" "observe${Q:+-$Q}" observe ;;
  up | apply | down) run_logged "$CH_DIR" "$1" "$1" ;;
  *)
    echo "usage: $0 <up|apply|observe|down>" >&2
    exit 2
    ;;
esac
