# 시험환경 버전 목록 — 실측 (2026-12-18)

> 보고서 2장(기술 스택) · 4장(Pre-Requisite) 공용. **표기를 하나로 통일했습니다.**
> 수집 방법: `kubectl get nodes -o json`, 컨트롤러 `spec.template.spec.containers[].image`,
> 가동 파드 내부 `importlib.metadata`, 레지스트리 manifest, 호스트 명령.
> **확인되지 않은 것은 "미확인" 으로 두었습니다.**

---

## 1. 노드 기본 — ★ **node5 의 kubelet·containerd 는 다른 노드와 같습니다**

| 노드 | kubelet | containerd | OS | 커널 |
|---|---|---|---|---|
| node1 | **v1.35.4** | **2.2.3** | Rocky Linux 9.7 (Blue Onyx) | 5.14.0-611.47.1.el9_7.x86_64 |
| node2 | v1.35.4 | 2.2.3 | Rocky Linux 9.7 | 5.14.0-611.47.1.el9_7.x86_64 |
| node3 | v1.35.4 | 2.2.3 | Rocky Linux 9.7 | 5.14.0-611.47.1.el9_7.x86_64 |
| node4 | v1.35.4 | 2.2.3 | Rocky Linux 9.7 | 5.14.0-611.47.1.el9_7.x86_64 |
| **node5** | **v1.35.4** | **2.2.3** | ★ **Ubuntu 22.04.5 LTS** | ★ **6.5.0-45-generic** |

→ **쿠버네티스·런타임 버전은 5노드 전부 동일합니다. 차이는 OS 배포판과 커널뿐입니다.**
(`kube-proxy` 버전 필드는 전 노드 비어 있음 — DaemonSet 이미지 태그 `v1.35.4` 로 확인)

---

## 2. 구성요소 버전 — 보고서 표기용

| 구성요소 | 버전 | 배치 노드 |
|---|---|---|
| **Kubernetes (kubelet/kube-proxy)** | v1.35.4 | 전 노드 |
| **containerd** | 2.2.3 | 전 노드 |
| runc | 1.4.2 | node1 (타 노드 미확인) |
| crictl | v1.35.0 | node1 (타 노드 미확인) |
| **nerdctl** | 2.2.2 | node1 (타 노드 미확인) |
| **buildkitd / buildctl** | v0.15.2 | node1 (타 노드 미확인) |
| **Prometheus** | **v3.11.3** | node5 (고정 아님 — §4) |
| **Alertmanager** | **v0.32.1** | node5 (고정 아님 — §4) |
| prometheus-operator | v0.90.1 | node2 |
| prometheus-config-reloader | v0.90.1 | node5 |
| **Grafana** | **13.0.1** | **node1** (`monitoring-grafana`) |
| Grafana 사이드카 (k8s-sidecar) | 2.7.1 | node1 |
| **VictoriaMetrics** | **v1.158.0** (이미지 태그 `:latest`, 실측 바이너리 기준) | node5 |
| vmalert | v1.108.0 | node3 (고정 아님) |
| **DCGM Exporter** | **4.5.1-4.8.0-distroless** | node1~node4 |
| NVIDIA GPU Operator | v26.3.1 | node3 (고정 아님) |
| NVIDIA device-plugin / GFD | v0.19.0 | node1~node4 |
| NVIDIA container-toolkit | v1.19.0 | node1~node4 |
| NVIDIA 드라이버 | **580.126.20** (호스트 사전 설치, `driver=pre-installed`) | node1~node4 |
| CUDA | **13.2** (node1 `nvidia-smi` 기준) | node1~node4 |
| **Furiosa Metrics Exporter** | **2026.1.0** | **node5 전용** |
| Furiosa device-plugin | 2026.1.0 | node5 전용 |
| Furiosa feature-discovery | 2026.1.0 | node5 전용 |
| **node-exporter** | **v1.11.1** | 전 노드 |
| **smartctl-exporter** | **v0.14.0** | 전 노드 |
| kube-state-metrics | v2.18.0 | node1 |
| **Longhorn** | **v1.11.2** (manager·engine·ui) | 전 노드 |
| **MLflow** | **v2.9.0** | node3 (고정 아님) |
| **MinIO** | ★ **미확인** (`minio/minio:latest`, 현재 `ImagePullBackOff` 로 digest 확인 불가) | node5 |
| **PostgreSQL** | **15-alpine** | node5 |
| **Ray** | **2.40.0** (이미지 `failure-pred:gpu-latest`) | head=node1, worker=node2~4(gpu)·node1(cpu) |
| **KubeRay Operator** | **v1.6.1** | node2 |
| Loki | 2.6.1 | node3 (고정 아님) |
| promtail | 3.5.1 | 전 노드 |
| Calico | v3.31.5 | 전 노드 |
| CoreDNS | v1.12.4 | node1·node2 (부동) |
| NFD (node-feature-discovery) | v0.15.0 | 전 노드 |
| NFD (furiosa 계열) | v0.18.3 | 전 노드 |
| 컨테이너 레지스트리 | registry:2 | node1 |
| Grafana (failure-prediction NS, 별개 인스턴스) | ★ **미확인** (`grafana/grafana:latest`, replicas=0) | 부동 |

---

## 3. 컨테이너 이미지 내부 패키지

### 3-1. Ray 이미지 (`failure-pred:gpu-latest`) — ★ **보고서 2장 수정 필요**

| 패키지 | 실측 버전 | 보고서 기재 | 판정 |
|---|---|---|---|
| ray | **2.40.0** | — | |
| **torch (PyTorch)** | ★ **2.7.0+cu128** | **2.1** | ★ **불일치 — 수정 필요** |
| **xgboost** | ★ **2.1.4** | **2.0** | ★ **불일치 — 수정 필요** |
| transformers | 4.57.6 | — | |
| **chronos-forecasting** | **2.2.2** | — | |
| **uni2ts (MOIRAI)** | **1.2.0** | — | |
| gluonts | 0.16.2 | — | |
| pandas | 2.1.4 | — | |
| numpy | 1.26.4 | — | |
| scikit-learn | 1.6.1 | — | |
| fastapi | 0.108.0 | — | |
| aiohttp | 3.13.5 | — | |

**Anomaly Transformer 는 독립 패키지가 아닙니다** — 저장소 내부 구현(`src/models/`)이며 체크포인트
`models/checkpoints/anomaly_transformer.pt` (8.4 MB, 2026-06-18)를 사용합니다. 별도 버전 없음.

### 3-2. npu-embed 이미지 (`failure-pred:npu-latest`)

| 패키지 | 버전 |
|---|---|
| **furiosa-llm** | **2026.2.1** |
| **furiosa-native-runtime** | **2026.2.1** |
| torch | **2.10.0** |
| transformers | **5.1.0** |
| fastapi | 0.128.0 |
| uvicorn | 0.30.6 |
| furiosa-sdk / furiosa-smi / furiosa-llm-models | **미설치** (컨테이너 내부 기준) |

> 수집 방법: NPU 자원을 요청하지 않는 1회성 파드로 `importlib.metadata` 조회
> (`npu-embed` 는 replicas=0 이므로 가동 파드가 없음). NPU 점유·부하 없음.

### 3-3. 커스텀 이미지 빌드 시각 (레지스트리 image config `created`)

| 태그 | 빌드 시각 | digest (가동 파드 기준) |
|---|---|---|
| `failure-pred:gpu-latest` | 2026-05-12T16:51:04+09:00 | `sha256:994e1fdd9555…5425ea2` |
| `failure-pred:cpu-latest` | 2026-05-11T01:30:06-04:00 | 미확인 (가동 파드에 imageID 없음) |
| `failure-pred:npu-latest` | 2026-05-13T20:36:17-04:00 | 미확인 |

---

## 4. ★ Prometheus·Alertmanager 의 node5 배치 — **고정이 아닙니다**

```
Prometheus CR   nodeSelector: 없음 / nodeAffinity: 없음
Alertmanager CR nodeSelector: 없음 / nodeAffinity: 없음
StatefulSet     nodeSelector: 없음
                affinity: podAntiAffinity (preferred, weight 100)
                          — 같은 StatefulSet 의 다른 레플리카와 노드를 분리하려는 것일 뿐
                          topologyKey: kubernetes.io/hostname
```

→ **노드 고정 설정이 전혀 없습니다. node5 배치는 스케줄러 결정이며 재현 시 달라질 수 있습니다.**
4장 Pre-Requisite 에서는 **"고정 설정 없는 워크로드" ※ 에 포함**해야 합니다.

**같은 범주(부동):** `mlflow`, `vmalert`, `pue-data-exporter`, `loki`, `longhorn-ui`,
`csi-*`, `coredns`, `gpu-operator`, `failure-prediction/grafana`

**노드가 고정된 것(재현성 보장):**

| 워크로드 | 고정 노드 | 고정 수단 |
|---|---|---|
| `pue-gpu-load` / `pue-web` / `inference-watchdog` | node2 | `nodeSelector: kubernetes.io/hostname=node2` |
| **`npu-load-generator`** | **node1** | `nodeSelector: kubernetes.io/hostname=node1` |
| `npu-embed` | node5 | `nodeSelector: furiosa.ai/npu.family=rngd` |
| 레지스트리 | node1 | `nodeSelector: node-role.kubernetes.io/control-plane` |
| DCGM Exporter 등 GPU 계열 | node1~4 | `nodeSelector: nvidia.com/gpu.deploy.*=true` |
| Ray gpu-workers | node2~4 | nodeAffinity (2026-06-27 적용) |

---

## 5. ★★ npu-load-generator — **실증 기간 내내 가동됐습니다**

`kube_deployment_spec_replicas{deployment="npu-load-generator"}` (Prometheus 보존 데이터):

| 시점 | spec | available |
|---|---|---|
| 2026-06-20 / 07-15 / 08-15 / 09-15 | 1 | 1 |
| 2026-10-15 / 11-15 / 12-01 / **12-09** | 1 | 1 |

**8개 표본 전부 `replicas=1, available=1`** — 실증 기간(06-17 배포 ~ 12-09) 전 구간 가동입니다.

### 무슨 부하인가

```
image : 10.100.230.130:5000/failure-pred:gpu-latest
env   : NPU_URL=http://npu-embed-svc.failure-prediction:8000/v1/embeddings
        INTERVAL_SEC=0.4   THROTTLE_LATENCY_SEC=5.0   LOG_EVERY=30
docstring: "NPU load generator — continuous embedding requests for PUE measurement.
            Sends embedding requests at configurable intervals.
            Self-throttles if inference latency exceeds threshold."
```

**`npu-embed` 의 `/v1/embeddings` 를 직접 호출합니다** — 장애예측 앙상블과 **같은 엔드포인트**이되
**별도 경로**입니다(앙상블을 거치지 않음).

### ★ 요청량 비교 — NPU 부하의 대부분은 부하 발생기입니다

> ★ **2026-12-18 정정.** 최초 기술은 `INTERVAL_SEC=0.4` → **150 req/min (94%)**
> 였습니다. **틀렸습니다.** 발생기 루프가 **blocking 순차**(요청 1건 완료 후
> `sleep(interval)`)이므로 실제 속도는 `1/INTERVAL` 이 아니라
> **`1/(지연 + INTERVAL)`** 입니다. 단일 요청 실측 0.80초를 넣으면:

| 출처 | 산정 근거 | 분당 |
|---|---|---|
| **npu-load-generator** | 1 ÷ (0.80 + 0.40) = 0.83 req/s | ★ **약 50 req/min** |
| 장애예측 앙상블 — `self-pred-push` (`* * * * *`) | 노드 5 (ESXi 는 호출 안 함) | 약 **5 req/min** |
| 장애예측 앙상블 — ★ `inference-watchdog` (`CHECK_INTERVAL=30`) | 노드 5 × 2회/분 | 약 **10 req/min** |

→ **NPU 요청의 약 77% 가 PUE 측정용 부하 발생기에서 나옵니다** (50 ÷ 65).

> ★ 2026-12-19 재정정: 앙상블 측을 9 req/min 으로 적었으나 틀렸습니다.
> `self-pred-push` 는 ESXi 경로를 호출하지 않으므로 5건이고, 대신
> `inference-watchdog` 가 30초마다 `/predict/node/all` 을 쳐서 10건을 더합니다.
> 합계 **15 req/min**. 근거: `20261218-xgboost-nonoperation.md` 12절.
"대부분" 이라는 판정 자체는 유지됩니다.

(전부 **설정값·실측 지연 기준 산정값**입니다. `npu-embed` 측 요청 카운터 메트릭이
없어 **실측은 미확인**입니다. 재가동 후
`scripts/maintenance/measure_npu_embed.sh queue` 가 발생기 자신의 로그에서
실측하므로 그 값으로 대체하십시오.)

> 추가로, 발생기에는 자기 억제가 있습니다 (`THROTTLE_LATENCY_SEC=5.0` → interval 을
> 1.5배씩 최대 2.0초까지). 단일 요청이 5초를 넘으면 발동하므로, 실증 기간 중
> 혼잡 구간에서는 **50 req/min 보다 낮았을 수 있습니다.**

### "NPU 열원 = 추론" 판정에 대한 영향

| | |
|---|---|
| **유지되는 것** | NPU 온도·전력이 **추론 작업량과 직접 연동**된다는 사실 (3개 창 일관: peak 82→49 °C, 전력 151→49 W) |
| ★ **정정되는 것** | 그 추론 요청의 **출처는 장애예측 서비스가 아니라 PUE 측정용 부하 발생기**입니다 |
| 결과 | 보고서 2장 **(부하 제어)** 에 **NPU 부하 발생기도 함께 기술**해야 합니다 |

**ok=0 구간에서 NPU 전력이 49 W 로 떨어진 것은 부하 발생기가 멈춰서가 아니라
`npu-embed` 자체가 응답 불가여서 양쪽 요청이 모두 실패했기 때문입니다.**
(부하 발생기 replicas 는 그 구간에도 1 이었음)

### 2장 (부하 제어) 보완 문안 제안

> (부하 제어) pPUE는 서버에 일정한 부하가 걸린 상태에서 측정해야 한다. 이를 위해
> GPU 부하를 목표 수준에 자동으로 맞춰 주는 제어기(PI 제어)를 적용하였으며, 대상은
> GPU 노드 3대(node2~node4)이다. node1은 클러스터 제어 노드(control-plane)이므로
> 부하 대상에서 제외하였다. **NPU 노드(node5)에 대해서는 임베딩 추론 요청을 일정
> 간격으로 연속 전송하는 부하 발생기를 적용하였다.**
