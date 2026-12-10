# 01 Linux 커널 네트워킹

Cilium이 대체하거나 그 위에서 동작하는 커널 경로를 Cilium 없이 먼저 확인한다. Pod 하나의 네트워크 구성에서 시작하여 주소와 경로, Service, 커널 내부의 처리 위치 순서로 질문을 하나씩 확인한다.

실험 환경은 colima VM(Ubuntu 24.04.4 LTS, 커널 `6.8.0-117-generic`) 위의 kind 클러스터 `cil-a`다. control plane 1대와 worker 2대로 구성되며, CNI는 kindnet, kube-proxy는 `iptables` 모드다. 배경 개념은 Kubernetes 문서 「Services, Load Balancing, and Networking」을 참고한다.

```sh
make up CHAPTER=01
make apply CHAPTER=01
make observe CHAPTER=01 Q=pod     # 출력은 logs/observe-pod.log
make observe CHAPTER=01 Q=trace   # 출력은 logs/observe-trace.log
make down CHAPTER=01
```

## 1. Pod의 eth0과 노드의 veth는 어떤 관계이고, Pod마다 network namespace를 할당하는 이유는 무엇인가

### 처음 생각

Docker network와 동일하게 Pod에는 가상 NIC인 `eth0`이 있고, 노드 쪽 veth가 gateway router 역할을 한다고 생각하였다. Pod마다 network namespace를 두는 이유는 알지 못하였으며, cgroup처럼 격리를 위하여 Pod 단위로 분리하는 것으로 추정하였다.

### 확인 과정

근거는 `logs/observe-pod.log`이다. 컨테이너 두 개(`web`, `side`)로 구성된 Pod `pair`를 `cil-a-worker2`에 배포하고 노드에서 관찰하였다.

- **eth0과 veth**: Pod namespace에는 `eth0@if4`가 있고, 장치 종류는 `veth`다. 노드의 4번 장치 `vethfbcdd17b@if2`는 `link-netns cni-d7fb6c4b-3a70-9619-c00f-862937926a95`를 표시한다. 두 장치는 서로 다른 network namespace에 놓인 한 쌍이다.
- **gateway 주소**: Pod의 기본 경로는 `default via 10.244.1.1 dev eth0`이다. 노드에서 `10.244.1.1/32`는 `vethfbcdd17b`와 `veth20443cdf` 두 장치에 동일하게 할당되어 있다. 따라서 gateway는 장치 하나가 아니다. 각 Pod가 자신의 veth 건너편에서 동일한 주소를 보는 구조다.
- **경로 결정**: 다음 목적지는 노드 namespace의 라우팅 테이블이 결정한다.
  - 이 Pod로 가는 경로는 `10.244.1.3 dev vethfbcdd17b`다.
  - 다른 노드의 Pod로 가는 경로는 `10.244.2.0/24 via 172.18.0.4`다.
  - `net.ipv4.ip_forward = 1`이다.
  - 노드에는 bridge가 없다. Docker 기본 네트워크가 `docker0` bridge에 gateway 주소를 할당하는 방식과 다르다.
- **namespace 공유**:
  - pause(pid 803), web(pid 929), side(pid 1031)는 net, uts, ipc namespace가 동일하다. pid, mnt, cgroup namespace는 프로세스마다 다르다.
  - 세 프로세스가 동일한 net namespace를 공유한다. CNI는 sandbox(pause)를 생성하는 시점에 이 namespace를 구성한다.
- **cgroup**: 세 프로세스의 cgroup은 동일한 Pod slice(`kubelet-kubepods-besteffort-pod3be9ddae_40bb_4b40_aee4_c48a8ba58d10.slice`) 아래에 있다. 그 아래에서 컨테이너마다 별도의 scope(`cri-containerd-<ID>.scope`)를 가진다.
- **localhost 도달**:
  - `side`에서 `localhost:8080`으로 요청하면 `web`이 `pair (http 200)`으로 응답한다.
  - 다른 Pod인 `client`에서 동일한 요청을 전송하면 `curl exit 7`로 실패한다.
- **포트**: 동일한 노드의 echo Pod(10.244.1.2)는 endpoint 포트가 8080이고(`logs/observe-svc.log`), `web`(10.244.1.3)도 8080으로 응답하지만 충돌하지 않는다.
- **추가 질문 「Kubernetes 네트워크 모델이 Pod 자원의 격리를 요구하는가」**: 요구하지 않는다. 문서가 규정하는 요구 사항은 다음과 같다.
  - Pod마다 클러스터에서 고유한 IP를 가진다.
  - 동일한 Pod의 컨테이너는 network namespace를 공유하여 `localhost`로 통신한다.
  - 모든 Pod는 NAT 없이 서로 통신할 수 있다.
  - 노드의 agent는 그 노드의 Pod와 통신할 수 있다.

### 정리

- `eth0`이 가상 NIC라는 생각은 맞았다. `eth0`과 노드의 veth는 서로 다른 namespace에 놓인 veth 한 쌍이다.
- veth가 router라는 생각은 일부만 맞았다. 노드 쪽 veth는 gateway 주소를 보유할 뿐이다. 경로 결정과 전달은 노드 namespace의 라우팅 테이블과 `ip_forward`가 수행한다. kindnet은 bridge 없이 Pod마다 veth 하나와 /32 경로 하나를 구성한다.
- namespace와 cgroup은 별개의 기능이다. namespace는 프로세스에게 보이는 대상(장치, 주소, 경로, 프로세스, 파일시스템)을 분리한다. cgroup은 사용할 수 있는 자원의 양을 묶고 제한한다.
- Pod마다 net namespace를 할당하는 것은 접근을 차단하기 위한 격리가 아니다. Pod마다 고유한 IP와 포트 공간을 제공하기 위해서다. Pod 사이의 통신은 기본적으로 허용되며, 이를 제한하려면 NetworkPolicy를 별도로 적용한다.
- 적용할 때 볼 것:
  - 동일한 Pod의 컨테이너는 포트를 공유하므로 동일한 포트를 사용하면 충돌한다.
  - sidecar는 `localhost`로 본 컨테이너에 접근할 수 있다.
  - 서로 다른 Pod는 동일한 포트를 사용해도 무방하다.

## 2. 동일한 노드의 Pod A가 Pod B로 ping을 전송하면, 패킷은 어떤 장치를 차례로 지나는가

### 처음 생각

Pod A의 `eth0`, Pod A의 노드 쪽 veth, `10.244.1.1`, 노드의 라우팅 테이블, Pod B의 노드 쪽 veth, Pod B의 `eth0` 순서로 지날 것으로 생각하였다.

### 확인 과정

근거는 `logs/observe-ping.log`이다. `cil-a-worker2`에서 다음 두 Pod 사이에 ping 한 번을 전송하고 pwru로 추적하였다. 추적 직전에 경로상의 neighbor 테이블을 모두 비웠다.

- Pod A: `pair`의 `side` 컨테이너, `10.244.1.3`, 노드 쪽 장치 `vethfbcdd17b`
- Pod B: echo Pod, `10.244.1.2`, 노드 쪽 장치 `veth20443cdf`

pwru 출력의 NETNS 열에서 4026533081은 Pod A, 4026532449는 노드, 4026532963은 Pod B다.

- **추가 질문 「Pod마다 eth0과 veth가 1:1로 존재하는가」**:
  - 이 클러스터에서는 그렇다. `cil-a-worker2`에서 hostNetwork가 아닌 Pod 두 개(`pair`, echo)에 대응하여 노드에 veth 두 개가 있다.
  - 컨테이너가 두 개인 `pair`도 network namespace가 하나이므로 veth는 하나다.
  - 다음 두 항목은 실험이 아니라 Kubernetes PodSpec의 `hostNetwork` 필드 설명과 Multus CNI 문서에 근거한다.
    - `hostNetwork: true` Pod는 노드의 namespace를 사용하므로 veth가 생성되지 않는다.
    - Multus로 인터페이스를 추가한 Pod는 장치를 여러 개 가진다.
- **추가 질문 「다른 구조의 클러스터도 있는가」**: 노드 쪽 연결 방식은 CNI마다 다르다. 이 장에서는 kindnet의 경로를 기준으로 삼는다. 아래 내용은 실험이 아니라 각 CNI의 문서에 근거한다.
  - kindnet과 Calico는 bridge 없이 노드 라우팅으로 전달한다.
  - flannel과 CNI `bridge` plugin은 노드의 bridge에 veth를 연결한다.
  - OVN-Kubernetes는 OVS의 `br-int`에 veth를 연결한다.
  - Cilium은 veth 또는 netkit에 연결된 BPF 프로그램이 전달한다.
- **경로 조회**:
  - Pod A에서 `10.244.1.2`의 경로는 `10.244.1.2 via 10.244.1.1 dev eth0`이다.
  - 노드에서 `vethfbcdd17b`로 수신된 패킷의 경로는 `10.244.1.2 from 10.244.1.3 dev veth20443cdf`다.
  - 두 Pod가 동일한 `/24` 대역에 있어도 Pod A는 Pod B로 직접 전송하지 않고 gateway를 거친다.
- **요청 방향의 처리 순서**:
  1. Pod A에서 `ip_output`이 실행된다. 10.244.1.1의 neighbor 항목이 없으므로 `arp_solicit`로 ARP 요청을 전송한다. 노드의 `vethfbcdd17b`에서 `arp_process`가 응답한다.
  2. Pod A의 `veth_xmit`이 패킷을 노드의 `vethfbcdd17b`에 전달한다. 노드 namespace에서 `__netif_rx`, `enqueue_to_backlog`를 거쳐 `ip_rcv`부터 수신 처리가 다시 실행된다.
  3. 노드에서 다음 순서로 처리된다.
     - PRE_ROUTING의 conntrack(`nf_conntrack_in`)과 nat 체인
     - 경로 조회(`ip_route_input_slow`)와 `ip_forward`
     - FORWARD의 nf_tables 체인
     - `ip_output`
     - POST_ROUTING의 nat 체인과 conntrack 확정(`__nf_conntrack_confirm`)
  4. 노드에는 10.244.1.2의 neighbor 항목이 없으므로 `veth20443cdf`에서 다시 ARP 요청을 전송한다. 응답을 수신한 뒤 `veth_xmit`으로 Pod B에 전달한다.
  5. Pod B에서 `__netif_rx`, `ip_rcv`로 수신된다.
- **neighbor 테이블**: ping 이후 두 Pod 모두 `10.244.1.1`의 항목을 가진다.
  - Pod A의 항목은 `8e:b5:de:00:8e:82`다. 이는 `vethfbcdd17b`의 MAC이다.
  - Pod B의 항목은 `2a:8c:9a:68:cb:56`이다. 이는 `veth20443cdf`의 MAC이다.
- **TTL**: ping 응답은 `ttl=63`이다. 노드가 패킷을 한 번 전달하면서 TTL이 1 감소하였다.

### 정리

- 장치 순서는 처음 생각과 대체로 일치하였으나, `10.244.1.1`을 거치는 단계로 본 부분은 달랐다. 동일한 노드의 Pod 사이 통신도 노드를 router로 거치는 L3 전달이며, TTL 감소가 이를 나타낸다.
- `10.244.1.1`은 패킷이 거치는 단계가 아니다. Pod가 Ethernet 목적지 MAC을 얻기 위해 ARP로 조회하는 대상이다. IP 목적지는 처음부터 `10.244.1.2`로 유지되고, Ethernet 목적지만 노드 쪽 veth의 MAC으로 지정된다. 같은 `10.244.1.1`이라도 Pod마다 서로 다른 MAC으로 해석된다.
- 「라우팅 테이블」 단계에는 netfilter 처리가 포함된다. 동일한 노드의 Pod 사이 패킷도 노드의 PRE_ROUTING, FORWARD, POST_ROUTING을 모두 거치며 conntrack 항목을 생성한다.
- 첫 패킷은 ARP를 두 번 기다린다. Pod A가 gateway의 MAC을 조회하고, 노드가 Pod B의 MAC을 조회한다.
- 적용할 때 볼 것:
  - kindnet 같은 라우팅 방식에서는 Pod 사이의 모든 패킷이 노드의 iptables 규칙과 conntrack을 거친다. 따라서 노드의 iptables 규칙 수와 conntrack 사용량이 Pod 사이 통신에도 영향을 줄 가능성이 있으며, 이 장에서는 그 비용을 측정하지 않았다.
  - Cilium이 이 구간을 BPF 프로그램으로 어떻게 단축하는지는 07장과 09장에서 동일한 방식으로 추적하여 비교한다.

## 3. 처음 전송하는 패킷은 상대 MAC 주소를 모르는데, 커널은 그동안 이 패킷을 어떻게 처리하는가

### 처음 생각

ARP 응답을 기다리는 동안 패킷을 버퍼에 보관할 것으로 생각하였다. 버리지 않는 이유는 순서가 더 중요하기 때문으로 추정하였다.

### 확인 과정

근거는 `logs/observe-arp-ping.log`, `logs/observe-arp.log`와 커널 소스 `net/core/neighbour.c`(`Ubuntu-6.8.0-117.117`)다. 앞의 로그는 이 단계의 이전 버전(ping 전송)으로 실행한 결과이고, 뒤의 로그는 현재 `run.sh`의 UDP 전송 결과다. 실험은 VM의 namespace `cil01-a`에서 동일한 서브넷의 존재하지 않는 주소 `10.201.0.99`로 패킷을 전송하는 방식으로 진행하였다.

- **설정값**: `cil01-va`의 설정은 다음과 같다.
  - `unres_qlen_bytes = 212992`, `unres_qlen = 101`
  - `mcast_solicit = 3`, `retrans_time_ms = 1000`
- **ping 전송**: ping은 4개만 전송하였다(`pipe 4`). 4개는 약 3초 동안 대기한 뒤 모두 `SKB_DROP_REASON_NEIGH_FAILED`로 삭제되었고, ping은 `Destination Host Unreachable`을 수신하였다. 4개에서 멈춘 원인은 확인하지 않았다.
- **UDP 전송**: 1400바이트 UDP 패킷 150개를 각각 새 소켓으로 0.059초 동안 전송하였다.
  - 전송 직후 neighbor 항목은 `INCOMPLETE`였다.
  - 전송 중에 58개가 `SKB_DROP_REASON_NEIGH_QUEUEFULL`로 삭제되었다. 삭제 시점의 프로세스는 173676부터 173733까지 연속된 58개이며, 93번째 이후의 전송이 하나씩 삭제를 일으켰다. `arp_cache`의 `unresolved_discards` 합계도 58이다.
  - 이후 남은 92개가 `SKB_DROP_REASON_NEIGH_FAILED`로 삭제되었고, 항목은 `FAILED`가 되었다. 대기 시간은 `mcast_solicit` 3회와 `retrans_time_ms` 1000에 따라 약 3초로 예상되며, UDP 실행에서는 시간을 기록하지 않았다.
- **보관 위치와 한도**: `__neigh_event_send`(1176행)는 항목이 `NUD_INCOMPLETE`이면 패킷을 항목별 대기열 `arp_queue`의 끝에 추가한다. 한도는 바이트 단위의 `QUEUE_LEN_BYTES`이며, 기본값은 `SK_WMEM_MAX`(212992)다(`net/ipv4/arp.c:173`). 1400바이트 패킷 하나가 약 2.3KB를 차지하므로 101개가 아니라 92개가 보관되었다.
- **한도 초과 시**: 1228-1238행은 대기열 맨 앞의 가장 오래된 패킷을 꺼내 `NEIGH_QUEUEFULL`로 삭제하고 `unres_discards`를 증가시킨다.
- **해석 성공 시**: `__neigh_update`(1302행)의 1445행 반복문은 대기열 맨 앞부터 순서대로 꺼내 전송한다.
- **해석 실패 시**: `neigh_invalidate`(1046행)는 대기열의 패킷마다 `error_report`를 호출한 뒤 삭제한다. 송신 측은 ICMP unreachable을 수신한다.
- **추가 질문 「첫 패킷은 connection 수립 패킷을 의미하는가」**: 아니다. 대기열에 들어가는지는 프로토콜이나 연결이 아니라 다음 hop의 neighbor 항목 상태로 결정된다.
  - 항목이 `NUD_CONNECTED`이면 즉시 전송한다.
  - `NUD_STALE`이면 기존 MAC으로 즉시 전송하고 `NUD_DELAY`로 전환한다.
  - 항목이 없거나 `NUD_INCOMPLETE`일 때만 대기열에 추가한다.
  - ICMP와 UDP도 대기열에 들어갔다. TCP의 새 연결이라도 동일한 hop의 MAC을 이미 알고 있으면 SYN은 대기하지 않는다.

### 정리

- 버퍼에 보관한다는 생각은 맞았다. 보관은 neighbor 항목마다 존재하는 대기열에서 이루어지며, 한도는 패킷 수가 아니라 바이트로 정해진다.
- 순서가 중요하다는 생각은 일부만 맞았다.
  - 맞는 부분: 해석에 성공하면 대기열의 패킷이 들어온 순서대로 전송된다.
  - 다른 부분: 보관하는 주된 이유는 다음 hop의 MAC을 모르는 동안 전송된 패킷을 잃지 않기 위해서다.
    - 이 패킷을 삭제하면 TCP는 재전송 타이머를 기다려야 하고, UDP와 ICMP는 재전송되지 않는다.
    - RFC 1122는 주소 해석이 끝날 때까지 적어도 가장 최근의 패킷 하나를 보관하도록 규정한다(SHOULD).
    - 리눅스는 그보다 많이 보관하고, 한도를 넘으면 오래된 패킷부터 삭제하여 최근 패킷을 남긴다.
- Pod의 다음 hop은 항상 gateway 하나이므로, Pod에서는 시작 직후나 항목이 정리된 뒤의 패킷만 대기한다. 노드는 Pod마다 별도의 항목을 가지므로, 각 Pod에 처음 전달할 때 대기한다.
- 적용할 때 볼 것:
  - MAC이 해석되지 않은 상대에게 짧은 시간에 많은 패킷을 전송하면, 한도를 넘는 오래된 패킷부터 삭제된다. 1400바이트 기준으로 92개를 넘는 경우다.
  - 삭제된 Pod의 IP로 계속 전송하면, 패킷은 기본 설정 기준 약 3초 동안 대기한 뒤 모두 삭제되고 송신 측은 host unreachable을 수신한다.

## 4. 노드는 Pod 주소로 가는 경로를 어떻게 알고 있고, 그 경로는 누가 추가하는가

### 처음 생각

일반 네트워크에서는 호스트가 첫 router hop에서 DHCP로 IP를 할당받은 뒤 그 hop을 향해 전송한다고 생각하였다. Pod는 IP가 할당되는 방식이므로 경로를 누가 추가하는지는 알지 못하였다. 리눅스에서는 iptables가 이를 처리하고, Cilium에서는 eBPF map에 등록되는 것으로 알고 있었다.

### 확인 과정

근거는 `logs/observe-routes.log`이다. `cil-a-worker2`의 경로는 세 종류이며, 경로마다 추가한 주체가 다르다.

- **노드별 Pod 대역**:
  - kube-controller-manager가 `--allocate-node-cidrs=true`, `--cluster-cidr=10.244.0.0/16`에 따라 노드마다 /24 대역을 할당하고 Node의 `podCIDR`에 기록한다.
  - 할당 결과는 `cil-a-control-plane`이 `10.244.0.0/24`, `cil-a-worker`가 `10.244.2.0/24`, `cil-a-worker2`가 `10.244.1.0/24`다.
- **다른 노드의 Pod 대역으로 가는 경로**(`10.244.0.0/24 via 172.18.0.3`, `10.244.2.0/24 via 172.18.0.4`):
  - 노드의 network namespace에서 동작하는 kindnetd(`hostNetwork: true`)가 추가한다.
  - kindnetd 로그 기준으로, kindnetd는 Node 목록을 열람하고 다른 노드의 `podCIDR`마다 그 노드 IP를 gateway로 하는 경로를 추가한다. 로그에는 `Node cil-a-worker has CIDR [10.244.2.0/24]`와 `Adding route ... Dst: 10.244.2.0/24 ... Gw: 172.18.0.4`가 기록되어 있다.
  - 자기 노드에 대해서는 `handling current node`만 기록하고 경로를 추가하지 않는다.
  - 로그의 두 기록(`hh:42:20`, `hh:42:30`)으로 보아 이 확인은 10초 간격으로 반복된다.
- **동일한 노드의 Pod로 가는 /32 경로**(`10.244.1.2 dev veth20443cdf`, `10.244.1.3 dev vethfbcdd17b`):
  - CNI 설정 `10-kindnet.conflist`는 `ptp` plugin과 `host-local` IPAM을 사용하며, `subnet`은 이 노드의 `podCIDR`인 `10.244.1.0/24`다.
  - `host-local`은 할당한 주소마다 `/run/cni-ipam-state/kindnet/<주소>` 파일을 남긴다. `10.244.1.3` 파일에는 pair Pod의 sandbox ID `ac236f08d1ade...`가, `10.244.1.2` 파일에는 echo Pod의 sandbox ID가 기록되어 있다.
  - Pod 생성 시 CNI ADD로 호출된 `ptp`가 다음을 수행한다.
    - veth 한 쌍을 생성한다.
    - Pod 쪽 `eth0`에 주소를 할당하고, Pod 안에 `default via 10.244.1.1` 경로를 추가한다.
    - 노드 쪽 veth에 gateway 주소 `10.244.1.1/32`를 할당하고, 노드에 Pod 주소의 /32 경로를 추가한다.
  - 로그에 남긴 kindnetd 기록의 처음 8줄에는 /24 경로의 추가만 있다. 이 로그는 처음 8줄만 남기도록 필터링되었으므로, /32 경로를 kindnetd가 추가하지 않았다는 것을 로그로 단정할 수는 없다.
- **노드 네트워크의 경로**:
  - `172.18.0.0/16`은 `proto kernel`이다. `eth0`에 주소가 할당될 때 커널이 생성한 경로다.
  - default 경로(`default via 172.18.0.1 dev eth0 proto boot`)는 Docker가 노드 컨테이너에 설정한 것으로 보이며, 이 로그에는 설정 주체가 기록되지 않았다.
- **추가 질문 「kind 전용 CNI인 kindnet으로 확인한 결과가 기본 리눅스 동작과 다르지 않은가」**:
  - kindnet은 veth, 라우팅 테이블, netfilter 같은 커널 기능을 조합할 뿐 커널 동작을 대체하지 않는다. 1번에서 3번까지의 결과는 커널의 동작이다.
  - kindnet에 한정된 부분은 경로를 추가하는 주체와 bridge 없는 `ptp` 연결 방식이다. flannel은 자체 데몬이 VXLAN 장치와 경로를 생성하고, Calico는 BGP로 경로를 교환하며, bridge 방식에서는 동일한 노드의 Pod 사이 통신이 L2로 전달된다.
  - kind 노드는 VM 안의 컨테이너이므로, 노드의 `eth0`도 VM의 root namespace와 연결된 veth다. 드라이버 단계의 XDP나 NIC offload는 이 환경에서 확인할 수 없다.

### 정리

- DHCP와 비교하면 역할은 유사하나 방식이 다르다.
  - IP, gateway, 경로를 전달하는 역할은 `host-local` IPAM과 `ptp` plugin이 수행한다.
  - Pod가 네트워크로 요청하는 방식이 아니라, Pod 생성 시 CNI plugin이 Pod의 namespace에 직접 설정한다. Pod는 시작 시점부터 자신의 IP와 gateway를 알고 있다.
  - 일반 DHCP에서도 클라이언트는 ARP로 자신의 MAC을 먼저 알리지 않는다. 출발 주소 `0.0.0.0`으로 DHCPDISCOVER를 broadcast하고, 주소를 할당받은 뒤 ARP를 사용한다.
- 일반 router의 경로 정보와 대응시키면 다음과 같다.
  - 직접 연결된 대역의 경로에 해당하는 것은 CNI가 Pod마다 추가하는 /32 경로다.
  - 라우팅 프로토콜로 학습하는 경로에 해당하는 것은 kindnetd가 Node의 `podCIDR`을 근거로 추가하는 경로다.
- 경로는 iptables가 아니라 커널의 라우팅 테이블에 있다. 2번 추적에서도 경로 조회(`ip_route_input_slow`)와 netfilter 처리(`nf_hook_slow`, `nft_do_chain`)는 별개의 단계였다. iptables는 패킷을 선별하거나 주소를 변환하는 규칙이며, Service 처리에서 사용된다.
- 노드가 Pod 주소를 아는 방법은 CNI마다 다르며, 여기서 확인한 것은 kindnet의 방식이다. Node의 `podCIDR`을 근거로 누군가 경로를 추가해야 한다는 요구는 대부분의 CNI에 공통이다. Cilium은 소스 기준으로 Pod 주소와 위치를 BPF map에 기록하고 BPF 프로그램이 이를 조회하며, 설정에 따라 라우팅 테이블도 함께 사용한다. 이는 05장과 07장에서 확인한다.
- 적용할 때 볼 것:
  - 로그에서 확인한 kindnetd의 재확인 주기는 10초다. 노드 추가를 이벤트로도 처리하는지는 확인하지 않았으므로, 노드를 추가한 직후 최대 10초 동안 다른 노드에 새 노드의 Pod 대역 경로가 없을 수 있다.
  - 노드 사이 Pod 통신이 되지 않을 때는 Node의 `podCIDR`, 각 노드의 경로, CNI 데몬의 로그를 순서대로 확인한다.

## 5. ClusterIP는 어느 장치에도 없는 주소인데, 요청이 어떻게 Pod에 도착하는가

### 처음 생각

NAT로 처리된다고 생각하였다. Pod를 떠나기 전에 테이블에서 해당 IP에 대응하는 IP를 찾아 변경하고, 출발 주소의 변경은 masquerade가 수행한다고 생각하였다.

### 확인 과정

근거는 `logs/observe-svc.log`와 커널 소스 `net/netfilter/nf_nat_proto.c`(`Ubuntu-6.8.0-117.117`)다.

- 대상은 다음과 같다.
  - Service `echo`의 ClusterIP는 `10.96.212.191:80`이다. endpoint는 `10.244.1.2:8080`(`cil-a-worker2`)과 `10.244.2.3:8080`(`cil-a-worker`)이다.
  - `client` Pod(`10.244.2.2`, `cil-a-worker`)에서 요청을 한 번 전송하였다. 전송 전에 해당 conntrack 항목을 삭제하였다.
  - 응답은 `http 200 from 10.96.212.191:80`이었고, 선택된 endpoint는 `10.244.1.2`다.
- **Pod 안**:
  - `client` namespace의 nat 테이블과 nftables ruleset은 비어 있다.
  - ClusterIP로 가는 경로는 `10.96.212.191 via 10.244.2.1 dev eth0`이다. Pod는 ClusterIP를 목적지로 그대로 전송한다.
- **요청 방향**: pwru 추적에서 주소는 `cil-a-worker`의 노드 namespace에서 변경되었다.
  - veth로 수신한 직후 `nf_conntrack_in`, `nf_nat_inet_fn`, `nf_nat_manip_pkt`가 실행되었다.
  - 이때 목적지가 `10.96.212.191:80`에서 `10.244.1.2:8080`으로 변경되었다. 변경은 `ip_forward`보다 앞에서 이루어졌다.
  - 이후 패킷은 VM의 root namespace에서 두 veth를 거쳐(bridge 장치는 로그에 나타나지 않는다) `cil-a-worker2`에서 echo Pod로 전달되었고, 주소는 다시 변경되지 않았다.
- **변경 규칙**: `cil-a-worker`의 nat 테이블은 다음 순서로 동작한다.
  - `KUBE-SERVICES`는 목적지 `10.96.212.191`, 포트 80인 패킷을 `KUBE-SVC-HV6DMF63W6MGLRDE`로 이동시킨다.
  - `KUBE-SVC-...`는 확률 0.5 규칙으로 endpoint를 선택한다.
  - `KUBE-SEP-E5N75UJ6YD3SRFGF`는 `DNAT --to-destination 10.244.1.2:8080`을 수행한다. `KUBE-SVC-...`에서 이 chain으로 이동하는 규칙의 카운터가 1이다.
- **응답 방향**:
  - echo Pod는 `10.244.1.2:8080`에서 `10.244.2.2`로 응답하였다.
  - 응답이 `cil-a-worker`에서 client의 veth로 나가기 직전에 `nf_nat_manip_pkt`가 실행되어, 출발 주소가 `10.96.212.191:80`으로 변경되었다.
- **conntrack 항목**: `src=10.244.2.2 dst=10.96.212.191 sport=34562 dport=80 src=10.244.1.2 dst=10.244.2.2 sport=8080 dport=34562`가 기록되었다.
  - 앞의 네 값은 요청 방향의 원래 주소다.
  - 뒤의 네 값은 기대하는 응답의 주소다.
  - 응답이 뒤의 값과 일치하면 커널이 앞의 주소로 복원한다.
- **masquerade**:
  - echo Pod가 수신한 요청의 출발 주소는 `10.244.2.2` 그대로였다.
  - `KUBE-SVC-...`에서 `KUBE-MARK-MASQ`로 이동하는 규칙의 카운터는 0이었고, pwru 출력에 `masquerade_tg`는 나타나지 않았다.
  - masquerade는 표시 `0x4000`이 설정된 패킷에만 적용된다(`KUBE-POSTROUTING`). 표시는 두 경우에 설정된다.
    - 출발 주소가 `10.244.0.0/16` 밖인 경우다.
    - endpoint Pod가 자신의 Service를 거쳐 자신에게 돌아오는 경우다(`KUBE-SEP`의 `-s <자기 IP>` 규칙).
- **추가 질문 「그러면 노드에서 출발지 IP를 변경하는가」**:
  - 요청에서는 변경하지 않는다. 노드는 목적지만 변경한다.
  - 응답에서는 출발지를 변경한다. 이는 새 규칙이 아니라 요청에 적용한 DNAT를 conntrack 항목으로 복원한 것이다.
  - masquerade는 요청의 출발지를 노드 IP로 변경하는 SNAT이며, 이 경우 응답의 목적지가 변경된다.
- **추가 질문 「패킷 기준으로 보면 어떻게 캡슐화되는가」**:
  - 이 경로에는 캡슐화가 없다.
  - `nf_nat_ipv4_manip_pkt`(353행)는 `l4proto_manip_pkt`로 TCP 포트와 TCP checksum을 먼저 변경한다. 그 뒤 IP 주소와 IP checksum(`csum_replace4`)을 변경한다. 헤더를 추가하지 않으므로 패킷 길이는 그대로다.
  - IP와 TCP 헤더는 NAT가 일어난 노드에서 한 번 변경된다. Ethernet 헤더는 router 역할을 하는 노드를 지날 때마다 다음 hop의 MAC으로 새로 작성되고, TTL은 1씩 감소한다. 구간별 MAC과 TTL은 경로 규칙에서 추론한 것이며, 이 로그에는 기록되지 않았다.
  - kindnet은 노드 네트워크가 Pod 대역을 직접 라우팅하므로 캡슐화가 필요 없다. 노드 사이 네트워크가 Pod 주소를 알지 못하는 경우에는 VXLAN이나 Geneve 같은 터널 모드를 사용한다. 이때 원래 패킷 전체 바깥에 Ethernet, IP(노드 사이), UDP, 터널 헤더가 추가되고 그만큼 MTU가 감소한다. 이는 07장에서 비교한다.

### 정리

- NAT라는 생각은 맞았다. 정확히는 목적지를 변경하는 DNAT이며, 대응하는 주소는 kube-proxy의 nat 체인(`KUBE-SERVICES`, `KUBE-SVC`, `KUBE-SEP`)이 선택한 endpoint Pod의 IP다.
- Pod를 떠나기 전에 변경한다는 생각은 달랐다. Pod 안에는 규칙이 없다. 변경은 요청을 전송한 Pod가 있는 노드에서, 패킷이 veth로 수신된 직후 경로 조회보다 먼저 이루어진다. 따라서 노드는 변경된 Pod IP를 기준으로 경로를 조회한다.
- 출발 주소의 변경을 masquerade로 본 생각은 이 요청에는 해당하지 않았다.
  - 응답의 출발 주소가 ClusterIP로 변경되는 것은 conntrack이 DNAT를 복원한 결과다.
  - masquerade는 클러스터 밖에서 들어온 요청이나 자기 Service를 거쳐 자신에게 돌아오는 요청에만 적용된다.
- 적용할 때 볼 것:
  - endpoint Pod는 Pod 대역 안에서 온 요청의 출발 주소를 client Pod IP 그대로 수신한다. 출발 주소 기반의 접근 제어나 로그는 client Pod IP를 기준으로 동작한다.
  - 노드나 클러스터 밖에서 온 요청은 노드 IP로 SNAT되므로, endpoint에서는 원래 출발 주소가 보이지 않는다.
  - Service 문제를 확인할 때는 요청을 전송한 Pod가 있는 노드의 nat 체인과 conntrack 항목을 확인한다.

## 6. kube-proxy는 왜 endpoint를 확률 규칙으로 고르고, endpoint가 수백 개가 되면 무엇이 문제가 되는가

### 처음 생각

질문의 의미를 파악하기 어려워 kube-proxy의 역할을 먼저 확인하였다. 그 뒤 endpoint가 3개라면 0.33, 0.33, 0.34처럼 동일하게 나누어 설정할 것으로 생각하였다.

### 확인 과정

근거는 `logs/observe-prob.log`와 커널 소스 `net/netfilter/xt_statistic.c`(`Ubuntu-6.8.0-117.117`)다.

- **추가 질문 「kube-proxy의 역할은 무엇인가」**:
  - kube-proxy는 노드마다 실행되는 DaemonSet이며, 노드의 network namespace를 사용한다(`hostNetwork: true`). 이 항목은 Kubernetes 문서 기준이며 이 장의 로그에는 기록되지 않았다.
  - API 서버에서 Service와 EndpointSlice를 감시하고, 그 내용을 노드의 nat 규칙으로 작성한다. 이 클러스터의 `kind.yaml`은 `kubeProxyMode: iptables`이고, 규칙은 `iptables-save`의 `KUBE-*` chain으로 확인된다.
  - 5번에서 본 `KUBE-SERVICES`, `KUBE-SVC`, `KUBE-SEP` 체인이 kube-proxy가 작성한 규칙이다.
  - 패킷의 주소 변경은 커널의 netfilter가 수행한다. 5번 추적에도 kube-proxy 프로세스는 나타나지 않는다.
  - 따라서 kube-proxy가 중단되어도 이미 작성된 규칙으로 Service 통신은 계속되고, 이후의 변경만 반영되지 않을 것으로 예상된다. 중단 실험은 하지 않았다.
- **endpoint 3개**: echo를 3개로 늘린 뒤 `KUBE-SVC-HV6DMF63W6MGLRDE`는 다음과 같았다.
  - 1번째 규칙은 `probability 0.33333333349`로 `10.244.1.2`를 선택한다.
  - 2번째 규칙은 `probability 0.50000000000`으로 `10.244.2.3`을 선택한다.
  - 3번째 규칙은 확률 조건 없이 `10.244.2.4`를 선택한다.
- **분포**: 체인 카운터를 초기화한 뒤 client에서 새 연결 300개를 전송하였다. 세 endpoint가 각각 110, 92, 98번 선택되었다.
- **endpoint 100개**:
  - 체인은 101줄이었다. masquerade 표시 규칙 1줄과 endpoint 100줄이다.
  - 확률은 앞에서부터 `0.00999999978`(1/100), `0.01010101009`(1/99)이고, 마지막 세 줄은 1/3, 1/2, 조건 없음이다.
  - 노드의 nat 테이블 전체는 478줄이었다.
  - kube-proxy의 동기화 시간은 노드에서 metrics 주소(10249)를 열람하지 못하여 측정하지 못하였다.
- **커널의 확률 판정**: `xt_statistic.c:37`은 규칙을 평가할 때마다 `get_random_u32() & 0x7FFFFFFF`로 31비트 난수를 생성한다. 이 값이 규칙에 저장된 정수보다 작으면 일치로 판정한다.
  - 규칙에 저장되는 값은 `__u32 probability`다(`include/uapi/linux/netfilter/xt_statistic.h:26`).
  - 로그의 `0.33333333349` 같은 값은 「확률 × 2^31」 정수를 소수로 변환한 값과 일치한다. 2^31을 곱하는 변환은 iptables 명령이 수행하며, 이 장에서는 iptables 소스를 확인하지 않았다.
  - 동일한 파일 40행에는 n번째마다 일치하는 `XT_STATISTIC_MODE_NTH`도 있다. kube-proxy가 이 방식 대신 난수 방식을 택한 이유는 이번에 확인한 자료에서 찾지 못하였다.

### 정리

- endpoint를 동일한 비율로 선택한다는 목표는 맞았다. 300개 연결이 110, 92, 98로 분배되었다.
- 0.33, 0.33, 0.34라는 값은 달랐다.
  - 규칙은 위에서부터 차례로 평가되며, 각 규칙은 앞 규칙에 일치하지 않고 남은 연결만 평가한다.
  - 1번째 규칙은 전체의 1/3을 선택한다. 2번째 규칙은 남은 2/3의 절반, 즉 전체의 1/3을 선택한다. 3번째 규칙은 남은 1/3을 모두 선택한다.
  - 따라서 각 규칙의 확률은 그 규칙을 포함하여 아래에 남은 endpoint 수의 역수다.
  - 0.33, 0.33, 나머지로 설정하면 실제 비율은 33%, 22%, 45%가 된다.
- kube-proxy는 규칙을 작성할 뿐 패킷을 처리하지 않는다. 선택은 커널이 새 연결마다 규칙을 평가하면서 수행한다.
- endpoint가 많을 때의 문제는 다음과 같다.
  - 새 연결마다 커널은 체인을 위에서부터 평가하고 규칙마다 난수를 생성한다. endpoint가 n개면 평균 n/2개 정도의 규칙을 평가한다. 다만 이 평가는 연결의 첫 패킷에만 적용되며, 이후 패킷은 conntrack으로 처리된다(7번 질문).
  - 규칙 수는 Service 수와 endpoint 수에 비례하여 증가하고, endpoint가 변경될 때마다 kube-proxy가 규칙을 다시 작성한다.
- 적용할 때 볼 것:
  - Service나 endpoint가 많은 클러스터에서는 nat 규칙 수(`iptables-save -t nat | wc -l`)와 kube-proxy의 동기화 시간을 확인한다.
  - 규모가 커지면 kube-proxy의 nftables, IPVS 모드(Kubernetes 문서 「Virtual IPs and Service Proxies」)나 BPF map으로 endpoint를 조회하는 방식(Cilium의 kube-proxy replacement)을 검토한다. Cilium의 방식은 09장에서 확인한다.

## 7. NAT 규칙은 왜 연결의 첫 패킷에서만 평가되고, 그 사이 endpoint가 변경되면 기존 연결은 어떻게 되는가

### 처음 생각

같은 연결의 다음 패킷부터 nat 규칙을 다시 평가하면, 위에서부터 endpoint를 차례로 다시 내려가야 한다고 생각하였다. 연결이 사용하던 endpoint Pod가 삭제되면 다음 패킷이 규칙을 다시 보고 적절한 endpoint를 찾고, endpoint가 새로 추가되어도 이미 수립된 연결은 규칙을 보지 않고 원래 endpoint로 간다고 생각하였다.

### 확인 과정

근거는 `logs/observe-ct.log`와 커널 소스 `net/netfilter/nf_nat_core.c`, `net/netfilter/nf_conntrack_proto_tcp.c`(`Ubuntu-6.8.0-117.117`)다. client에서 ClusterIP로 TCP 연결 하나를 열고, 연결 시작 후 0, 15, 30, 50초에 동일한 연결로 HTTP 요청을 전송하였다. 요청 2와 3 사이에 endpoint를 4개로 늘리고, 요청 3과 4 사이에 이 연결의 endpoint Pod를 삭제하였다.

- **요청 1**: `echo-...-w645t`(`10.244.1.53`)가 응답하였다. 이 endpoint를 선택한 규칙 `KUBE-SEP-R432WIRIHOQIL6UR`의 카운터가 1이다.
- **요청 2**: 동일한 Pod가 응답하였고, 카운터는 1 그대로였다. 동일한 연결의 이후 패킷은 nat 규칙을 평가하지 않았다.
- **endpoint 추가**:
  - echo를 4개로 늘리자 kube-proxy가 체인을 1/4, 1/3, 1/2, 조건 없음으로 다시 작성하였고, 카운터가 모두 0이 되었다.
  - conntrack 항목은 계속 `10.244.1.53`을 가리켰다.
- **요청 3**: endpoint가 4개인 상태에서 동일한 Pod `w645t`가 응답하였다.
- **endpoint 삭제**: `w645t`를 삭제하자 EndpointSlice에서 `10.244.1.53`이 제외되었다.
- **요청 4**:
  - 응답 없이 읽기가 바로 종료되었다(`read exit 0`). Pod가 종료되면서 연결을 닫았다.
  - conntrack 항목은 `LAST_ACK` 상태로 삭제된 Pod의 IP `10.244.1.53`을 계속 가리켰다.
  - 연결은 다른 endpoint로 옮겨 가지 않았다.
- **새 연결**: 새로 연 연결은 규칙을 다시 평가하여(`KUBE-SEP-UERKAKE77SDA7ZM5` 카운터 1) `echo-...-jg9pf`(`10.244.1.54`)로 전달되었다.
- **커널의 평가 조건**: `nf_nat_inet_fn`(910행)은 다음과 같이 동작한다.
  - conntrack 상태가 `IP_CT_NEW`, `IP_CT_RELATED`, `IP_CT_RELATED_REPLY`이고 해당 방향의 NAT가 아직 초기화되지 않은 경우에만 nat 체인을 실행한다.
  - ESTABLISHED 상태의 패킷은 체인을 실행하지 않고, 기록된 결정을 `nf_nat_packet`(872행)으로 적용한다.
- **conntrack 시간 제한**:
  - ESTABLISHED 항목의 시간 제한은 `nf_conntrack_tcp_timeout_established = 86400`(24시간)이다.
  - kube-proxy 로그에 `Set sysctl ... nf_conntrack_tcp_timeout_established value=86400`이 기록되어 있다.
  - 커널 기본값은 5일이다(`nf_conntrack_proto_tcp.c:64`).
- **추가 질문 「기존 endpoint가 삭제되어도 그 endpoint로 보내고, 도달하지 못하면 재시도하는가」**:
  - 커널은 재시도하지 않는다. conntrack 항목이 남아 있는 동안 기존 연결의 패킷을 옛 endpoint로 계속 변환한다. TCP 재전송도 동일한 연결이므로 동일한 endpoint로 향한다.
  - 응용 프로그램이 연결을 사용할 수 없게 된 것을 감지하고 새 연결을 연다. 새 연결의 첫 패킷은 conntrack 항목이 없으므로 nat 규칙을 평가하며, kube-proxy가 삭제된 endpoint를 규칙에서 제외했으므로 살아 있는 endpoint가 선택된다.
  - 감지 방식은 종료 방식에 따라 다르다. 이번처럼 Pod가 종료되면서 연결을 닫으면 응용 프로그램은 즉시 연결 종료를 수신한다. Pod가 연결을 닫지 못하고 사라진 경우는 확인하지 않았으며, 이때는 응답이 없으므로 TCP 재전송 시간이나 응용 프로그램의 timeout이 지나야 감지될 것으로 예상된다.

### 정리

- 다음 패킷마다 다시 평가하면 비용이 든다는 생각은 맞았다. 더 근본적인 이유는 선택이 난수로 이루어진다는 점이다. 패킷마다 다시 선택하면 한 TCP 연결의 패킷이 서로 다른 Pod로 분산되고, 각 Pod는 그 연결의 상태를 알지 못하므로 연결이 성립하지 않을 것이다. 따라서 선택은 연결의 첫 패킷에서 한 번 이루어지고 conntrack 항목에 고정된다.
- endpoint가 추가되어도 기존 연결은 원래 endpoint로 간다는 생각은 맞았다.
- endpoint가 삭제되면 다음 패킷이 새 endpoint를 찾는다는 생각은 달랐다.
  - 커널은 기존 연결의 패킷을 conntrack 기록대로 옛 endpoint로 전달한다.
  - 응용 프로그램이 연결을 정리하고 새 연결을 열 때 비로소 nat 규칙을 다시 거쳐 살아 있는 endpoint로 전달된다.
- 적용할 때 볼 것:
  - endpoint를 늘려도 기존의 긴 연결은 새 endpoint로 분산되지 않는다. keep-alive 연결이나 gRPC처럼 연결을 오래 유지하는 클라이언트는 scale-out 직후에도 기존 Pod에 부하가 몰릴 수 있다.
  - endpoint를 제거할 때는 Pod가 연결을 정리하고 종료하도록 하고(graceful shutdown), 클라이언트에는 timeout과 새 연결로의 재시도를 설정한다.
  - kube-proxy는 ESTABLISHED conntrack 항목의 시간 제한을 24시간으로 설정한다.

## 8. iptables 규칙이 없는 namespace에서도 netfilter 함수가 실행되는 이유는 무엇인가

### 처음 생각

패킷에 목적지 IP가 포함되어 있으므로 커널이 `NF_HOOK`을 호출하고, 그 시점에 추가되어 있는 endpoint 규칙과 연결되는 구조라고 예상하였다.

### 확인 과정

근거는 `logs/observe-ping.log`, `logs/observe-hooks.log`와 커널 소스(`Ubuntu-6.8.0-117.117`)다. 앞의 로그는 질문 2의 ping 추적이고, 뒤의 로그는 Pod A(`pair`), 노드, VM의 namespace `cil01-a`에서 `nft list ruleset`과 `nft list hooks ip`를 실행한 결과다. `cil01-a`는 `up`이 Kubernetes와 관계없이 생성한 namespace다.

- **추가 질문 「netfilter 함수는 어떤 함수인가」**:
  - IPv4 처리 코드는 다섯 지점에서 `NF_HOOK()` 또는 `nf_hook()`을 호출한다. `PRE_ROUTING`(`net/ipv4/ip_input.c:569`), `LOCAL_IN`(`ip_input.c:254`), `FORWARD`(`net/ipv4/ip_forward.c:162`), `LOCAL_OUT`(`net/ipv4/ip_output.c:118`, `nf_hook()`), `POST_ROUTING`(`ip_output.c:399`)이다.
  - inline 함수 `nf_hook()`(`include/linux/netfilter.h:223`)이 해당 지점에 등록된 hook 목록을 조회하고, 목록이 있으면 `nf_hook_slow()`(`net/netfilter/core.c:619`)가 등록된 함수를 우선순위 순서로 실행한다.
  - 등록되는 함수에는 `ipt_do_table()`(`net/ipv4/netfilter/ip_tables.c:223`), conntrack의 `ipv4_conntrack_in()`(`net/netfilter/nf_conntrack_proto.c:203`), NAT hook 등이 있다.
- **추가 질문 「규칙이 없어도 패킷에 출발지 IP, 출발지 MAC, 목적지 IP가 포함되어 있는가」**:
  - IP 주소는 IP 헤더의 `saddr`, `daddr` 필드(`include/uapi/linux/ip.h:105-106`)이며, 규칙 유무와 관계없이 항상 포함되어 있다. ping 로그의 IP 패킷 줄에는 요청 방향 `10.244.1.3:0->10.244.1.2:0(icmp)` 또는 그 역방향(응답)이 기록되어 있고, ARP 줄에는 주소가 기록되어 있지 않다.
  - 수신 방향에서는 `eth_type_trans()`(`net/ethernet/eth.c:155`)가 Ethernet 헤더의 위치를 기록한 후 데이터 시작점을 IP 헤더로 이동한다. 따라서 MAC 헤더는 버퍼에 남아 있다.
  - 송신 방향에서는 `LOCAL_OUT`, `POST_ROUTING`을 지날 때 Ethernet 헤더가 아직 존재하지 않는다. `neigh_resolve_output()`이 `dev_hard_header()`(`net/core/neighbour.c:1563`)를 호출하여 헤더를 기록하며, 로그에서 LEN이 `neigh_resolve_output`의 84에서 `__dev_queue_xmit`의 98로 14바이트 증가한다.
- **namespace별로 실행된 netfilter 함수** (`observe-ping.log`):
  - Pod A namespace: `__ip_local_out` 다음이 `ip_output`이며, `LOCAL_OUT`에서는 `nf_hook_slow`가 실행되지 않았다. `ip_output` 다음에 `nf_hook_slow`, `apparmor_ip_postroute`가 실행되었다.
  - 노드 namespace: `ip_rcv` 다음에 `nf_hook_slow`, `ipv4_conntrack_in`, `nf_nat_ipv4_pre_routing`, `nft_do_chain_inet`가 실행되었다.
- **hook 실행 여부를 결정하는 위치**: `nf_hook()`은 시스템 전체에 해당 지점의 hook이 없으면 static key로 즉시 반환한다(232-235행). hook이 있으면 패킷이 속한 namespace의 목록 `net->nf.hooks_ipv4[hook]`을 조회하고(241행), 목록이 비어 있지 않을 때만 `nf_hook_slow()`를 호출한다(263-268행). `NF_HOOK()`의 호출은 코드 위치로 결정되며, 목적지 IP를 근거로 하지 않는다.
- **namespace별 hook 목록** (`observe-hooks.log`):
  - Pod A: `nft list ruleset`과 `iptables-legacy-save`의 출력이 없다. hook 목록에는 `hook postrouting`의 `-0000000225 apparmor_ip_postroute` 하나만 있다.
  - `cil01-a`: Pod A와 동일하게 `apparmor_ip_postroute` 하나만 있다.
  - 노드: prerouting에 `ipv4_conntrack_defrag`(-400), `ipv4_conntrack_in`(-200), `nf_nat_ipv4_pre_routing`(-100), kindnet chain이 있고, postrouting에 `apparmor_ip_postroute`(-225), kindnet chain, `nf_nat_ipv4_out`(+100), `nf_confirm`(+2147483647)이 있다. input, forward, output에는 `chain ip filter` chain이 있다.
  - 우선순위 -225는 `NF_IP_PRI_SELINUX_FIRST`(`include/uapi/linux/netfilter_ipv4.h:35`)이다.
- **추가 질문 「AppArmor는 규칙이 없어도 이를 파악하여 hook을 생성하는가」**:
  - AppArmor는 커널 이미지에 포함된 LSM이다. `logs/observe-hooks.log`에 VM 커널의 `CONFIG_SECURITY_APPARMOR=y`, `/sys/module/apparmor/parameters/enabled`의 `Y`, `/sys/kernel/security/lsm`의 `lockdown,capability,landlock,yama,apparmor`가 기록되어 있다.
  - 부팅 시 `apparmor_nf_ip_init()`(`security/apparmor/lsm.c:2546`)이 `register_pernet_subsys(&apparmor_net_ops)`(2553행)를 호출한다. 이 함수는 기존 namespace에 즉시 적용하고(`net/core/net_namespace.c:1268-1269`), 이후 생성될 namespace를 위해 pernet 목록에 등록한다.
  - 새 network namespace가 생성되면 `copy_net_ns()`(`net_namespace.c:495`), `setup_net()`(320행)이 pernet 목록을 순회하여 `ops_init()`을 호출하고(342-343행), `apparmor_nf_register()`(`lsm.c:2529`)가 `POST_ROUTING`에 `apparmor_ip_postroute`를 등록한다(2512-2518행).
  - 이 과정에는 규칙을 확인하는 코드가 없다. AppArmor는 규칙을 파악하여 hook을 생성하는 것이 아니며, namespace가 생성되면 조건 없이 hook을 등록한다.
  - `apparmor_ip_postroute()`(2489행)는 secmark 정책이 없거나 패킷에 secmark가 없으면 즉시 `NF_ACCEPT`를 반환한다(2496-2497행). Pod namespace의 로그에서 이 함수 다음이 `ip_finish_output`이므로, 이 분기에서 반환되었다고 판단하였다. pwru는 반환 위치를 기록하지 않으므로 이 판단은 로그와 소스를 대조한 추론이다.
- **추가 질문 「conntrack과 iptables는 언제 등록되는가」**:
  - kind 노드의 iptables는 iptables-nft이며, 규칙은 nf_tables의 table과 chain에 기록된다. ruleset 출력에 `table ip nat is managed by iptables-nft`가 기록되어 있다.
  - filter chain: `nf_tables_addchain()`(`net/netfilter/nf_tables_api.c:2447`)이 hook 지점을 가진 기본 chain을 생성할 때 `nf_tables_register_hook()`(2575행)을 호출하고, 해당 namespace에만 hook을 등록한다(361행).
  - NAT: nat 타입 chain은 `nf_nat_ipv4_register_fn()`(`net/netfilter/nf_nat_proto.c:859`)으로 NAT hook을 등록하고(`net/netfilter/nft_chain_nat.c:51`), nat chain은 이 hook 안에서 실행된다. 따라서 hook 목록에 kube-proxy의 nat chain은 별도로 나타나지 않는다.
  - conntrack: NAT 규칙(`nft_nat.c:257`, `nft_masq.c:70`, `xt_MASQUERADE.c:31`)이나 연결 상태 match(`nft_ct.c:508`, `xt_conntrack.c:270`)가 `nf_ct_netns_get()`(`nf_conntrack_proto.c:582`)을 호출할 때 등록된다. `nf_ct_netns_do_get()`(438행)은 사용자 수를 계산하여 첫 사용자일 때 defrag(451행)와 conntrack hook(457행)을 등록하고, 사용자가 0이 되면 해제한다(534행).
  - 노드에는 `table ip mangle`이 존재하지만 hook 목록에 mangle이 없다. hook은 table이 아니라 hook 지점을 가진 기본 chain을 생성할 때 등록된다.
  - iptables-legacy는 부팅 시 `xt_register_template()`으로 table의 형식만 등록하고(`net/ipv4/netfilter/iptable_filter.c:80`), namespace에서 table을 처음 조회할 때 `xt_find_table_lock()`이 `table_init()`을 호출하여 hook을 등록한다(`net/netfilter/x_tables.c:1259`). 이 실습에서 사용하지 않는 경로이며, 소스로만 확인하였다.

### 정리

- endpoint 규칙과 연결되는 위치가 netfilter hook 안이라는 생각은 맞았다. 노드 namespace의 `PRE_ROUTING`에서 `nf_nat_ipv4_pre_routing`이 kube-proxy의 nat chain을 실행한다.
- 목적지 IP 때문에 `NF_HOOK`이 호출된다는 생각은 달랐다.
  - `NF_HOOK`은 IP 처리 코드의 정해진 위치에서 항상 호출된다.
  - 실제로 함수가 실행되는지는 그 namespace의 hook 목록에 등록된 함수가 있는지로 결정된다.
- 규칙이 없는 namespace에서 netfilter 함수가 실행되는 이유는 AppArmor다. AppArmor는 network namespace가 생성될 때마다 `POST_ROUTING`에 hook을 등록한다.
- hook이 등록되는 방식은 두 가지다.
  - namespace 생성과 함께 조건 없이 등록되는 hook: AppArmor
  - 규칙이나 기본 chain이 생성될 때 해당 namespace에만 등록되는 hook: nf_tables의 기본 chain, NAT, conntrack
- 적용할 때 볼 것:
  - 규칙이 없어도 hook 목록이 비어 있다고 단정할 수 없다. `nft list hooks`로 namespace별로 등록된 함수를 확인한다.
  - 기본 chain을 하나 생성하면 그 namespace의 모든 패킷이 해당 지점에서 hook을 거친다. conntrack을 사용하는 규칙을 하나 추가하면, 그 namespace의 패킷 전체가 연결 추적 대상이 된다.

## 9. 다른 namespace로 전달된 패킷이 수신 처리를 다시 거치는 비용은 어디서 생기고, Cilium은 이를 어떻게 줄이는가

### 처음 생각

Pod에서 처리한 패킷을 노드에서 다시 처리하는 형태로 처리가 반복된다고 생각하였다. Cilium은 노드에서 eBPF map으로 이를 관리하므로 다시 처리하지 않는다고 알고 있었다.

### 확인 과정

근거는 `logs/observe-ping.log`, 커널 소스(`Ubuntu-6.8.0-117.117`), Cilium 소스(v1.20.2)다. 이 장의 환경에는 Cilium이 없으므로, Cilium 쪽은 코드와 커널 소스로 확인하였으며 실행으로 확인하지 않았다.

- **kindnet에서 ping 요청 하나가 지나는 IP 계층**: 패킷은 IP 계층을 세 번 지난다.
  - Pod A namespace: `ip_output`, `neigh_resolve_output`, `__dev_queue_xmit`, `veth_xmit`
  - 노드 namespace: `__netif_rx`, `enqueue_to_backlog`, `ip_rcv`, `PRE_ROUTING` hook(conntrack, NAT chain), `ip_route_input_slow`, `fib_validate_source`, `ip_forward`, `FORWARD` hook, `ip_output`, `POST_ROUTING` hook, `neigh_resolve_output`, `__dev_queue_xmit`, `veth_xmit`
  - Pod B namespace: `__netif_rx`, `enqueue_to_backlog`, `ip_rcv`, `ip_route_input_slow`, `ip_local_deliver`, `icmp_rcv`
- **namespace를 건널 때마다 반복되는 처리**:
  - backlog 큐: `veth_forward_skb()`(`drivers/net/veth.c:320`)가 `__netif_rx()`를 호출하면 패킷은 CPU별 backlog 큐(`enqueue_to_backlog()`, `net/core/dev.c:4872`)에 저장되고, softirq가 `process_backlog()`(6058행)에서 다시 꺼내어 처리한다. 로그에서 두 번 기록되어 있다.
  - skb 정리: `__dev_forward_skb`가 namespace를 건널 때마다 `skb_scrub_packet`을 실행한다.
  - 노드의 IP 계층: 출발지와 목적지가 동일한 노드의 Pod여도 노드가 수신, netfilter hook 세 지점, 경로 조회, 이웃 조회, qdisc를 모두 실행한다.
- **Cilium의 목적지 조회**: 노드 쪽 veth의 tc ingress에서 실행되는 `bpf_lxc`가 목적지 IP로 `__lookup_ip4_endpoint()`를 호출한다(`bpf/bpf_lxc.c:1241`). 이 함수는 `cilium_lxc` map을 조회하며(`bpf/lib/eps.h:76-83`), 동일한 노드의 endpoint이면 `ipv4_local_delivery()`(`bpf_lxc.c:1256`)를 호출한다. 소스 기준으로, 이 조회가 노드의 경로 조회와 이웃 조회를 대체한다.
- **Cilium의 namespace 이동**: `should_redirect_peer()`(`bpf/lib/local_delivery.h:85-87`)가 BPF host routing 활성화, `!from_host`, netkit 조건을 확인하고, `redirect_ep()`(91-105행)가 `ctx_redirect_peer()`를 호출한다. 커널의 `skb_do_redirect()`(`net/core/filter.c:2512`)는 `BPF_F_PEER`이면 `skb->dev`를 다른 namespace의 상대 veth로 변경하고 `skb_scrub_packet()`을 실행한 후 `-EAGAIN`을 반환한다(2524-2535행). `sch_handle_ingress()`가 이를 수신하여 `another`를 설정하고(`net/core/dev.c:4118-4120`), `__netif_receive_skb_core()`가 `another_round`(5499행)로 이동하여 같은 softirq 안에서 Pod B의 `eth0`가 수신한 패킷으로 처리한다. Cilium 코드 주석에도 "both redirect() and redirect_peer() only traverse the CPU backlog queue once."(`local_delivery.h:82-83`)라고 기술되어 있다.
- **BPF host routing의 조건**: 기본값은 활성화다(`pkg/defaults/defaults.go:219`의 `EnableHostLegacyRouting = false`). kube-proxy replacement가 비활성화되어 있거나 iptables masquerade를 사용하면 legacy host routing으로 전환된다(`pkg/kpr/initializer/kube_proxy_replacement.go:46-58`). iptables masquerade는 masquerade가 활성화되어 있고 BPF masquerade가 비활성화된 경우다(`pkg/option/config.go:2043-2044`).
- **추가 질문 「실험하지 않아도 되는가」**: kindnet 쪽은 로그로 확인한 사실이지만, Cilium 쪽에서 노드 namespace의 `ip_rcv`가 사라지고 backlog 큐를 한 번만 거친다는 것은 소스로 본 예상이다. Cilium 설치 설정에 따라 경로가 달라지므로, 07장에서 같은 노드 Pod 사이의 ping을 legacy host routing과 BPF host routing에서 pwru로 추적하여 확인한다.

### 정리

- Pod와 노드에서 처리가 반복된다는 생각은 맞았다. kindnet에서는 동일한 노드의 Pod 사이 패킷도 노드의 IP 계층 전체와 backlog 큐 두 번을 거친다.
- Cilium이 노드에서 eBPF map으로 목적지 endpoint를 찾는다는 생각은 소스 기준으로 맞았다.
- map이 처리를 생략한다는 생각은 소스 기준으로 달랐다.
  - map은 목적지 endpoint를 찾는 데 사용된다.
  - 노드의 IP 계층을 생략하는 것은 tc 단계에서 `bpf_redirect_peer`가 패킷을 Pod B namespace로 직접 이동시키기 때문이다.
- 처리가 모두 사라지는 것도 아니다. 소스 기준으로 생략되는 것은 노드 namespace의 처리와 backlog 큐 한 번이며, Pod A의 송신 처리와 Pod B의 `ip_rcv`는 남는다. 이 정리의 Cilium 부분은 07장에서 pwru로 확인한다.
- 적용할 때 볼 것:
  - BPF host routing은 kube-proxy replacement가 활성화되어 있어야 하며, masquerade를 사용하는 경우 BPF masquerade여야 한다. 조건이 맞지 않으면 legacy host routing으로 전환되며, Cilium agent 로그의 `Falling back to legacy host routing`으로 확인한다.

## 10. tc와 XDP가 netfilter보다 앞에 있는 위치는 Cilium에게 왜 중요한가

### 처음 생각

패킷은 XDP, tc, netfilter 순서로 처리된다고 생각하였다. Cilium은 netfilter 이전에 eBPF map을 통해 처리하므로 스택을 덜 거치는 구조라고 생각하였다.

### 확인 과정

근거는 커널 소스(`Ubuntu-6.8.0-117.117`)와 Cilium 소스(v1.20.2)다. 이 장의 환경에는 XDP와 tc 프로그램이 없으므로 로그로는 확인하지 않았다.

- **추가 질문 「XDP, tc, netfilter는 어떤 역할을 가지는가」**:
  - XDP는 커널이 `sk_buff`를 생성하기 전의 프레임을 처리하는 eBPF 프로그램 위치이며, 수신 방향에만 있다. 프로그램은 `struct xdp_md`(`include/uapi/linux/bpf.h:6349`)로 프레임 데이터와 수신 장치만 열람할 수 있고, 결과는 `XDP_DROP`, `XDP_PASS`, `XDP_TX`, `XDP_REDIRECT`, `XDP_ABORTED`(6338-6344행) 중 하나다.
  - tc는 장치 계층에서 `sk_buff`(`include/linux/skbuff.h:853`)를 처리하는 위치이며, 장치마다 ingress와 egress가 있다. 결과는 `TC_ACT_OK`, `TC_ACT_SHOT`, `TC_ACT_REDIRECT`(`include/uapi/linux/pkt_cls.h:64-71`) 등이다. 6.6 이후에는 qdisc 없이 연결하는 tcx(`tcx_run()`, `net/core/dev.c:4066`)도 있다.
  - netfilter는 IP 계층 안의 다섯 지점에서 등록된 hook을 실행하며, 판정, 연결 추적, NAT를 담당한다.
- **수신 방향의 순서**:
  - XDP: 드라이버가 지원하면 드라이버 안에서 실행된다. veth는 `veth_xdp_rcv_skb()`에서 `bpf_prog_run_xdp()`를 호출한다(`drivers/net/veth.c:864`). 지원하지 않는 장치는 `__netif_receive_skb_core()` 앞부분의 generic XDP(`net/core/dev.c:5457`)에서 실행된다.
  - tc ingress: 동일한 함수에서 `sch_handle_ingress()`가 실행된다(5496-5499행).
  - netfilter: 이후 `deliver_ptype_list_skb()`(5587행)가 `ip_packet_type`을 선택하고(`net/ipv4/af_inet.c:1950`), `__netif_receive_skb_one_core`가 `ip_rcv`를 호출하며(`net/core/dev.c:5636`), `ip_rcv` 안에서 `PRE_ROUTING` hook이 실행된다(`net/ipv4/ip_input.c:569`).
- **송신 방향의 순서**: `ip_output()`의 `POST_ROUTING`(`net/ipv4/ip_output.c:399`)이 먼저 실행되고, 이후 `__dev_queue_xmit()`에서 `sch_handle_egress()`(`net/core/dev.c:4395`)가 실행된다. 송신 방향에는 XDP가 없다.
- **Cilium이 Pod 트래픽을 처리하는 위치**: `cil_from_container`는 노드 쪽 veth의 tc ingress에 연결된다(`pkg/datapath/loader/endpoint.go:236-238`, `HANDLE_MIN_INGRESS`). Pod가 송신한 패킷은 노드 쪽 veth에서 수신 방향으로 들어오므로, Cilium은 노드의 netfilter보다 앞에서 판단한다. Pod 자신의 송신 처리는 이미 완료된 상태다.
- **netfilter의 기능을 대체하는 map**:
  - policy: BPF 변수 `cilium_policy`(`bpf/lib/policy.h:172`). 실제 map은 endpoint마다 `cilium_policy_v3_<id>`로 생성된다(`pkg/maps/policymap/policymap.go:46`).
  - Service 부하 분산: `cilium_lb4_services_v2`(`bpf/lib/lb.h:284`)
  - 연결 추적: `cilium_ct4_global`(`bpf/lib/conntrack_map.h:111`)
  - 목적지 조회: `cilium_lxc`, `cilium_ipcache_v2`(`bpf/lib/eps.h:126`)
- **XDP 단계의 처리**: prefilter가 설정된 경우, prefilter는 출발지 주소를 `cilium_cidr_v4_fix`, `cilium_cidr_v4_dyn` map에서 조회하여 일치하면 폐기한다(`bpf/bpf_xdp.c:175-199`). NodePort 부하 분산도 XDP에서 처리할 수 있다(`tail_lb_ipv4`, 130행, `nodeport_lb4`, 146행). native XDP는 `sk_buff`를 생성하기 전에 실행되므로 폐기 비용이 가장 작다.
- Cilium 쪽 동작은 소스로 본 내용이다. tc 단계의 부하 분산과 XDP 가속은 09장, host routing 비교는 07장에서 재현한다.

### 정리

- 수신 방향의 순서가 XDP, tc, netfilter라는 생각은 맞았다.
- 송신 방향은 netfilter가 tc보다 먼저 실행되며, XDP는 없다. 다만 Pod의 송신 트래픽은 노드 쪽 veth의 ingress에서 처리되므로, Cilium은 노드의 netfilter보다 앞에 위치한다.
- Cilium이 netfilter 이전에 eBPF map으로 처리하여 스택을 덜 거친다는 생각은 맞았다. 보완할 점은 다음과 같다.
  - 스택을 생략하는 것은 그 위치에서 실행되는 동작(redirect, 폐기, `XDP_TX`)이다.
  - map은 netfilter가 보유하던 상태(규칙, NAT, 연결 추적)를 Cilium 쪽에 보관하는 역할이다.
  - 프로그램이 `TC_ACT_OK`로 통과시키면 패킷은 netfilter를 그대로 거친다.
- 적용할 때 볼 것:
  - Cilium에서 정책이나 Service 동작을 확인할 때는 iptables 규칙이 아니라 BPF map을 확인한다.
  - native XDP는 `sk_buff` 생성 전에 처리하므로, 대량의 패킷을 폐기하거나 NodePort를 처리하는 데 비용이 가장 작다.

## 출처

- Kubernetes 문서: 「Services, Load Balancing, and Networking」의 Kubernetes network model, 「Cluster Networking」
- CNI 문서: Calico 「Networking」, flannel 「Backends」, CNI plugins 「bridge plugin」, 「ptp plugin」, 「host-local IP address management plugin」, OVN-Kubernetes 「Architecture」
- RFC 2131 「Dynamic Host Configuration Protocol」
- RFC 1122 「Requirements for Internet Hosts: Communication Layers」의 ARP Packet Queue
- Linux `Ubuntu-6.8.0-117.117`: `net/core/neighbour.c`, `net/ipv4/arp.c`, `net/netfilter/nf_nat_proto.c`, `net/netfilter/xt_statistic.c`, `include/uapi/linux/netfilter/xt_statistic.h`, `net/netfilter/nf_nat_core.c`, `net/netfilter/nf_conntrack_proto_tcp.c`, `include/linux/netfilter.h`, `include/uapi/linux/netfilter_ipv4.h`, `include/uapi/linux/ip.h`, `net/netfilter/core.c`, `net/ipv4/ip_input.c`, `net/ipv4/ip_forward.c`, `net/ipv4/ip_output.c`, `net/ethernet/eth.c`, `security/apparmor/lsm.c`, `net/core/net_namespace.c`, `net/netfilter/nf_tables_api.c`, `net/netfilter/nft_chain_nat.c`, `net/netfilter/nf_conntrack_proto.c`, `net/netfilter/x_tables.c`, `net/ipv4/netfilter/iptable_filter.c`, `net/ipv4/netfilter/ip_tables.c`, `drivers/net/veth.c`, `net/core/dev.c`, `net/core/filter.c`, `net/ipv4/af_inet.c`, `include/uapi/linux/bpf.h`, `include/uapi/linux/pkt_cls.h`, `include/linux/skbuff.h`
- Cilium v1.20.2: `bpf/bpf_lxc.c`, `bpf/lib/eps.h`, `bpf/lib/local_delivery.h`, `pkg/defaults/defaults.go`, `pkg/kpr/initializer/kube_proxy_replacement.go`, `pkg/option/config.go`, `bpf/bpf_xdp.c`, `bpf/lib/policy.h`, `bpf/lib/lb.h`, `bpf/lib/conntrack_map.h`, `pkg/datapath/loader/endpoint.go`, `pkg/maps/policymap/policymap.go`
- Kubernetes 문서: PodSpec의 `hostNetwork`, 「Virtual IPs and Service Proxies」. Multus CNI 문서
- 실행 기록: `logs/up.log`, `logs/apply.log`, `logs/observe-pod.log`, `logs/observe-ping.log`, `logs/observe-arp-ping.log`, `logs/observe-arp.log`, `logs/observe-routes.log`, `logs/observe-svc.log`, `logs/observe-prob.log`, `logs/observe-ct.log`, `logs/observe-hooks.log`
