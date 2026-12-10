# 로드맵

Cilium v1.20.2를 기준으로, 커널 네트워킹과 eBPF 기초에서 시작해 공식 문서 목차 순서로 진행한다.

깊이 목표는 모든 장에서 커널 수준이다. 기능을 문서로 설명하는 데서 멈추지 않고, Cilium의 BPF 코드와 agent 코드를 읽고, 패킷이 커널 안에서 지나는 함수와 hook까지 따라간다. eBPF 프로그램은 02장에서 직접 짜 본다.

| 번호 | 장 |
|---|---|
| 01 | Linux 커널 네트워킹 |
| 02 | eBPF |
| 03 | 구성 요소와 용어 |
| 04 | 설치와 설정 |
| 05 | Pod 하나가 네트워크를 얻는 과정 |
| 06 | IPAM |
| 07 | 라우팅 |
| 08 | Masquerade와 단편화 |
| 09 | kube-proxy replacement |
| 10 | BGP와 외부 광고 |
| 11 | Egress Gateway |
| 12 | ClusterMesh |
| 13 | Service Mesh와 Gateway API |
| 14 | 그 밖의 네트워킹 기능 |
| 15 | Network policy 기본 |
| 16 | L7 policy와 DNS |
| 17 | 암호화 |
| 18 | Hubble과 metrics |
| 19 | 트러블슈팅 |
| 20 | 성능 |
| 21 | agent 내부 정리 |
| 22 | BPF datapath 정리 |
| 23 | Tetragon (선택) |

## 한 장의 구성

각 장은 짧은 개요와 질문들로 구성한다. 질문은 「왜 이렇게 구현했는가」와 「어떻게 적용하는가」의 두 종류이며, 얕은 것에서 깊은 것 순서로 둔다. 질문마다 다음 세 부분을 기록한다.

- **처음 생각**: 확인하기 전의 생각과 예상.
- **확인 과정**: 장의 `run.sh`로 kind 클러스터에서 재현한 결과와 그 출력(`logs/`), 문서, 코드, 커널 소스. 확인 중에 생긴 추가 질문도 여기에 기록한다.
- **정리**: 처음 생각에서 유지된 것과 바뀐 것, 그리고 적용할 때 볼 것.

확인 과정에서 근거를 찾는 깊이는 다음 네 층이며, 모든 장에서 커널 층까지 내려간다.

- **동작**: v1.20.2 문서가 설명하는 기능과 설정.
- **재현**: kind 클러스터에서의 출력. `cilium-dbg`, `bpftool`, Hubble로 map 항목과 프로그램을 읽는다.
- **Cilium 코드**: 그 기능의 `bpf/*.c`, `bpf/lib/*.h` 함수 흐름과 agent Go 패키지. 설정 값이 BPF 코드의 상수나 map 항목이 되기까지의 경로.
- **커널**: 패킷이 지나는 커널 함수 순서(pwru, bpftrace), BPF 프로그램이 붙는 hook이 커널 소스의 어디서 호출되는지, 쓰는 helper가 커널에서 하는 일, 사용하는 sk_buff 필드. 커널 소스는 colima VM의 커널 버전에 맞춘다.

코드 읽기는 장마다 그 질문에 필요한 범위만큼 한다. 21장과 22장은 앞 장들에서 읽은 코드를 묶어 전체 구조로 정리하는 장이다.

## 장별 범위

01장은 진행 중인 질문 목록이다. 02장부터는 다룰 대상이며, 질문은 장을 시작할 때 이 범위에서 정한다. 코드 위치는 v1.20.2 clone의 경로다. 커널 함수는 읽을 대상이고, 실제 호출 순서는 각 장의 로그로 확인한다.

### 기초

- **01 Linux 커널 네트워킹**: Cilium 없이 kindnet과 kube-proxy iptables 모드의 경로를 확인한다.
  1. Pod의 `eth0`과 노드의 veth는 어떤 관계이고, Pod마다 network namespace를 할당하는 이유는 무엇인가.
  2. 동일한 노드의 Pod A가 Pod B로 ping을 전송하면, 패킷은 어떤 장치를 차례로 지나는가.
  3. 처음 전송하는 패킷은 상대 MAC 주소를 모르는데, 커널은 그동안 이 패킷을 어떻게 처리하는가.
  4. 노드는 Pod 주소로 가는 경로를 어떻게 알고 있고, 그 경로는 누가 추가하는가.
  5. ClusterIP는 어느 장치에도 없는 주소인데, 요청이 어떻게 Pod에 도착하는가.
  6. kube-proxy는 왜 endpoint를 확률 규칙으로 고르고, endpoint가 수백 개가 되면 무엇이 문제가 되는가.
  7. NAT 규칙은 왜 연결의 첫 패킷에서만 평가되고, 그 사이 endpoint가 변경되면 기존 연결은 어떻게 되는가.
  8. iptables 규칙이 없는 namespace에서도 netfilter 함수가 실행되는 이유는 무엇인가.
  9. 다른 namespace로 전달된 패킷이 수신 처리를 다시 거치는 비용은 어디서 생기고, Cilium은 이를 어떻게 줄이는가.
  10. tc와 XDP가 netfilter보다 앞에 있는 위치는 Cilium에게 왜 중요한가.
- **02 eBPF**
  - 동작: 프로그램 타입과 attach 지점(tc와 tcx, XDP, cgroup sock_addr), map 종류(hash, LRU, array, per-CPU, LPM trie, prog array, ring buffer), tail call, bpffs pinning, BTF와 CO-RE, JIT.
  - 커널: verifier가 검사하는 것(포인터 타입, 범위, 루프), helper의 구현(`bpf_redirect`, `bpf_redirect_peer`, `bpf_redirect_neigh`, `bpf_fib_lookup`), tcx link와 기존 tc filter의 차이.
  - 실습: cilium/ebpf로 프로그램을 직접 짠다. veth에 붙여 패킷을 세는 tc 프로그램, Go에서 map 읽기, veth 사이 redirect, verifier가 거부하는 코드, `bpftool prog dump xlated`와 `jited` 비교.

### 개요와 설치

- **03 구성 요소와 용어**
  - 동작: agent, operator, CNI plugin, Envoy, Hubble, clustermesh-apiserver. CRD 목록. endpoint, identity, label. CRD 모드와 kvstore 모드.
  - 코드: `pkg/hive`로 agent가 구성 요소를 조립하는 방식의 개요.
  - 커널: 노드 하나에 올라와 있는 BPF 프로그램과 map 목록(`bpftool prog`, `bpftool map`, `bpftool net`), bpffs에 pin된 항목.
- **04 설치와 설정**
  - 동작: Helm values가 `cilium-config` ConfigMap을 거쳐 agent flag가 되는 경로, CiliumNodeConfig, taint로 Pod 생성 순서를 맞추는 방법, `cilium status` 읽기, 업그레이드 개요.
  - 코드: agent 설정이 BPF 오브젝트의 상수가 되는 경로(`pkg/datapath/loader`, `bpf/lib/static_data.h`), BPF 오브젝트 컴파일과 load.
  - 커널: `bpf()` 시스템 호출로 프로그램과 map이 load되고 pin되는 과정.
- **05 Pod 하나가 네트워크를 얻는 과정**
  - 동작: CNI ADD, endpoint 생성, veth와 netkit, regeneration, `cilium_host`와 `cilium_net`. 공식 문서는 이 내용을 네트워킹 절의 eBPF 하위 문서에 두지만, 이후 챕터가 모두 endpoint와 BPF 프로그램 load를 전제로 하므로 네트워킹 첫 챕터로 당겼다.
  - 코드: `plugins/cilium-cni`, `pkg/endpoint`, `pkg/datapath/loader`, `bpf/bpf_lxc.c`의 진입 함수.
  - 커널: veth와 netkit 장치 생성, tcx attach, netkit의 primary와 peer에서 프로그램이 도는 위치.

### 네트워킹

- **06 IPAM**
  - 동작: cluster-pool, kubernetes host-scope, multi-pool, 클라우드 IPAM 개념, CiliumNode의 IPAM 필드.
  - 코드: `pkg/ipam`, operator의 IPAM 할당.
  - 커널: Pod 주소를 위해 노드에 생기는 경로와 `cilium_host` 주소.
- **07 라우팅**
  - 동작: VXLAN과 Geneve 터널, native routing, autoDirectNodeRoutes, BPF host routing과 legacy host routing.
  - 코드: `bpf/bpf_overlay.c`, `bpf/lib/encap.h`, `bpf/lib/eps.h`(ipcache 조회), `bpf/lib/fib.h`, `pkg/ipcache`.
  - 커널: 터널 키 설정과 vxlan 장치의 송신, `bpf_redirect_neigh`와 `bpf_redirect_peer`가 커널 스택의 어느 단계를 건너뛰는지.
  - 실습: 다른 노드 Pod로 가는 패킷을 터널 모드와 native routing, host routing 모드별로 pwru 추적해 비교한다. 같은 노드 Pod 사이의 ping을 legacy host routing과 BPF host routing에서 pwru로 추적하여, 노드 namespace의 수신 처리와 backlog 큐가 생략되는지 확인한다.
- **08 Masquerade와 단편화**
  - 동작: iptables masquerade, BPF masquerade, ip-masq-agent, SNAT map, 단편화된 패킷 처리.
  - 코드: `bpf/lib/nat.h`, `bpf/lib/ipfrag.h`, `pkg/ipmasq`.
  - 커널: netfilter NAT와 BPF NAT의 위치 차이, 커널 conntrack과 Cilium conntrack이 함께 있을 때의 관계.
- **09 kube-proxy replacement**
  - 동작: socket LB, tc 단계 LB, NodePort, externalTrafficPolicy, Maglev, DSR, XDP 가속, session affinity.
  - 코드: `bpf/bpf_sock.c`, `bpf/lib/lb.h`, `bpf/lib/nodeport.h`, `bpf/bpf_xdp.c`, `pkg/loadbalancer`, `pkg/maglev`, `pkg/socketlb`.
  - 커널: `connect()`에서 cgroup sock_addr 프로그램이 호출되는 위치, XDP에서 처리될 때 skb가 만들어지지 않는다는 것의 의미.
- **10 BGP와 외부 광고**
  - 동작: BGP control plane, LB IPAM, L2 announcements, node IPAM.
  - 코드: `pkg/bgp`, `pkg/l2announcer`, `bpf/lib/l2_responder.h`.
  - 커널: BPF가 ARP 요청에 직접 응답하는 경로.
- **11 Egress Gateway**
  - 동작: egress gateway policy, gateway 노드 선택.
  - 코드: `pkg/egressgateway`, `bpf/lib/egress_gateway.h`.
  - 커널: gateway 노드에서 SNAT과 송신 장치가 정해지는 과정.
- **12 ClusterMesh**
  - 동작: clustermesh-apiserver, KVStoreMesh, global service, identity 공유, 클러스터 간 policy.
  - 코드: `pkg/clustermesh`, `bpf/lib/clustermesh.h`(identity에 cluster ID를 담는 방식).
  - 커널: 클러스터 사이 패킷의 터널과 라우팅.
- **13 Service Mesh와 Gateway API**
  - 동작: node별 Envoy, Ingress, Gateway API, L7 traffic management, mutual authentication의 v1.20 상태.
  - 코드: `pkg/envoy`, `pkg/proxy`, `bpf/lib/proxy.h`.
  - 커널: 패킷을 Envoy socket으로 넘기는 TPROXY와 socket assign 경로.
- **14 그 밖의 네트워킹 기능**
  - 동작: VTEP, multicast, Local Redirect Policy, Pod annotation. 개념 위주의 짧은 챕터.
  - 코드: `bpf/lib/vtep.h`, `bpf/lib/mcast.h`, `bpf/lib/lrp.h`의 진입 부분만.

### 보안

- **15 Network policy 기본**
  - 동작: identity 할당, label과 entity와 CIDR 기반 L3, L4, default deny가 생기는 조건, policy enforcement mode, audit mode.
  - 코드: `pkg/identity`, `pkg/policy`, `bpf/lib/policy.h`, `bpf/lib/identity.h`.
  - 커널: policy로 drop된 패킷이 커널에서 어떻게 버려지고 drop 이벤트가 어떻게 올라오는지.
- **16 L7 policy와 DNS**
  - 동작: proxy redirect 경로, HTTP 규칙, DNS proxy와 toFQDNs, host firewall.
  - 코드: `pkg/fqdn`, `pkg/proxy`, `bpf/lib/host_firewall.h`.
  - 커널: DNS 응답이 ipcache 갱신으로 이어지는 시점과 그 사이에 오는 패킷의 처리.
- **17 암호화**
  - 동작: WireGuard, IPsec, node-to-node encryption, 키 교체.
  - 코드: `bpf/bpf_wireguard.c`, `bpf/lib/wireguard.h`, `bpf/lib/ipsec.h`, `bpf/lib/encrypt.h`, `pkg/wireguard`.
  - 커널: WireGuard 장치의 송신 경로, xfrm state와 policy, mark로 IPsec 경로를 고르는 방식.

### 관측

- **18 Hubble과 metrics**
  - 동작: flow의 구조, Hubble relay와 UI, flow 필터, Hubble metrics, Prometheus와 Grafana.
  - 코드: `bpf/lib/trace.h`, `bpf/lib/drop.h`, `pkg/monitor`, `pkg/hubble`.
  - 커널: BPF 프로그램이 perf event buffer로 이벤트를 올리는 방식과 그 비용.

### 운영

- **19 트러블슈팅**
  - 동작: `cilium-dbg` 명령 체계, sysdump, 자주 나는 장애 유형.
  - 코드: `bpf/lib/drop_reasons.h`.
  - 커널: pwru와 `kfree_skb` drop reason으로 패킷이 사라진 위치를 찾는 방법.
- **20 성능**
  - 동작: netkit, BIG TCP, bandwidth manager와 BBR, XDP, host routing 모드에 따른 차이 측정.
  - 코드: `bpf/lib/edt.h`.
  - 커널: fq qdisc와 EDT, GSO와 GRO 크기, netkit이 veth보다 줄이는 단계.

### 내부 구조 정리

- **21 agent 내부 정리**: 앞 장에서 읽은 agent 코드를 hive와 cell, StateDB, reconciler, datapath loader 기준으로 묶어 전체 구조로 정리한다.
- **22 BPF datapath 정리**: 앞 장에서 읽은 `bpf_lxc.c`, `bpf_host.c`, `bpf_overlay.c`, `bpf_sock.c`의 흐름을 tail call 구조와 함께 한 장의 지도로 정리한다.

### 선택

- **23 Tetragon**: Cilium과 별개 프로젝트다. 필요할 때 다룬다.
