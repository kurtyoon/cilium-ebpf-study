# cilium-ebpf-study

Cilium v1.20.2와 eBPF를 커널 수준까지 따라가는 공부 기록이다. 장마다 기능의 동작, 그 동작을 재현하는 스크립트, Cilium 코드, 커널 함수 경로를 다룬다. 장 목록과 범위는 `ROADMAP.md`에 있다.

## 실험 환경

| 항목 | 값 |
|---|---|
| 호스트 | macOS, Apple silicon |
| VM | colima, 4 CPU, 8 GiB |
| VM OS | Ubuntu 24.04.4 |
| 커널 | 6.8.0-117-generic, 패키지 hold |
| bpftool | linux-tools 6.8.0-117.117 |
| bpftrace | 0.20.2 |
| kind | v0.33.0 |
| Kubernetes | v1.36.4 |
| Cilium | 1.20.2 |
| Go | 1.26 |
| clang | 22, Homebrew llvm |
| cilium/ebpf | v0.22.0 |

버전은 `versions.env` 한 곳에서 고정한다. 내려받은 CLI, kubeconfig, 커널과 Cilium 소스, `vmlinux.h`는 저장소 밖의 `~/.cache/cilium-ebpf-study/`에 둔다. 커널 소스에는 대소문자만 다른 파일이 있으므로, `src/`에는 대소문자를 구분하는 sparse image `src.sparseimage`를 마운트한다. 재부팅 뒤에는 `make env`가 다시 마운트한다. VM에는 k3s를 비활성화하고 tracing 도구만 설치한다. eBPF 프로그램은 macOS에서 linux/arm64로 빌드하고 VM에서 실행한다.

## 실행

```sh
make env                 # CLI, VM 도구, 소스 준비와 빌드 도구 확인
make up CHAPTER=01       # kind 클러스터와 Cilium 준비
make apply CHAPTER=01    # 장의 workload 적용
make observe CHAPTER=01  # 관찰, 출력은 chapters/01-*/logs/
make down CHAPTER=01     # 클러스터 삭제
make test                # hack/ 스크립트 시험
```

## 구성

- `chapters/NN-<slug>/`: 장 본문 `README.md`, 재현 스크립트 `run.sh`, 실행 기록 `logs/`(단계마다 `logs/<단계>.log` 하나이며, 다시 실행하면 교체된다. 로그의 시각은 시를 `hh`로 표기한다)
- `hack/`: 장 스크립트가 공유하는 함수, kind 설정, Cilium 기본 values, 환경 준비 스크립트
- `versions.env`: 버전 고정
