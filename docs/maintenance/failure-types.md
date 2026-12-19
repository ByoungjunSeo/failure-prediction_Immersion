# 관측·운영 실패 유형 등록부

> **대상은 하드웨어 고장이 아닙니다.** "조회·설정·문서가 사실과 어긋나서
> 잘못된 결론에 이른" 유형을 모읍니다. 하드웨어 장애는
> [09. 트러블슈팅](../../docs_immersion/09_troubleshooting.md).

작성 2026-11-29 · 우선순위 D군 8 진행 중 (유형 1~6 은 기존 문서에서 통합 예정)

---

## 유형 1 — ★★ 래치 (latch): 값이 멈췄는데 정상으로 보임

**정의:** 데이터 출처가 **갱신을 멈춘 값을 계속 정상값으로 제공**하는 것.
계열이 끊기지 않고 임계 판정도 통과하므로, **감시 체계가 아무 이상을 못 느낍니다.**

| | 결측(NaN)·계열 부재 | **래치** |
|---|---|---|
| 값 | 없음 | **있음** |
| 상태 | 미수집으로 보임 | **`ok`** |
| 탐지 | 계열 수·결측률로 보임 | **값만 봐서는 안 보임** |

---

### 판본 가 — GPU 전력 래치 (2026-07-27 발견)

XID 79 로 GPU 가 버스에서 탈락한 뒤, DCGM 이 **마지막 전력값(126.9 W)을 계속
보고**했습니다. 죽은 GPU 가 전력을 쓰는 것으로 집계되어 PUE 가 오염됐습니다.

| | |
|---|---|
| 판별 | **`stddev_over_time(DCGM_FI_DEV_POWER_USAGE{...}[30m]) == 0`** — 연속 표본 불변 |
| 진단 지표 | **`pue:gpu_latched:count`** (recording rule) |
| ★ 원칙 | **1차 데이터는 무필터** (`pue:gpu_power_watts:raw`). 래치 수는 **별도 지표**로 병기합니다 (2026-11-27 합의) |

`pue:gpu_power_watts:valid` 로 "걸러낸 값" 을 만들려던 시도는 실패했습니다 —
`unless on(Hostname, gpu)` 조인이 계열 분할(유형 8) 상황에서 **정상 GPU 까지
제외**해 raw 의 49.96% 로 붕괴시켰습니다. 판정에 쓰지 않습니다.

상세: [node2 GPU 탈락 + 전력 데이터 오염](20261116-node2-gpu-failure.md)

---

### 판본 나 — ★ BMC 센서 래치 (2026-12-18 발견)

node3 는 2026-12-11 이후 **전원 차단 상태**인데 BMC 가 온도를 `ok` 로 보고합니다.

```
node3 (Chassis Power is off)
  CPU0_TEMP = 64 [ok]   CPU1_TEMP = 75 [ok]
  DIMMG0~3  = 34~35 [ok]   CPU0_DTS = 26   CPU1_DTS = 15
```

같은 조건의 **node2·node4 는 `no reading [ns]`** 를 반환합니다. node3 만 다릅니다.

#### 래치임을 확정한 근거 3가지

| # | 근거 |
|---|---|
| 1 | **90초 간격 2회 표본이 비트 단위 동일** — 8개 값 전부 |
| 2 | **물리적으로 불가능** — 같은 탱크에서 DIMM 이 34~35 °C 인데 CPU 가 75 °C 일 수 없습니다. 전원이 꺼진 CPU 는 냉각수(35 °C)에 수렴해야 합니다 |
| 3 | **`CPU_TEMP + DTS = 90`** 이 node1(53+37, 59+31)·node3(64+26, 75+15) 모두에서 성립 → BMC 가 **Tjmax 90 에서 DTS 를 빼서** CPU_TEMP 를 만들고 있고, **그 DTS 레지스터가 멈춰 있습니다** |

> 근거 3 은 **생성 경로를 짚는 데에만 유효합니다.** 항등식은 래치된 값에서도
> 성립하므로 **탐지에는 쓸 수 없습니다.** 탐지는 판본 가와 같은
> "연속 표본 불변" 으로 합니다.
>
> 부수 소득: **Intel Tjmax = 90 °C 확정.** 85/88 사다리가 Tjmax 까지 2 °C 를
> 남긴다는 근거입니다.

#### ★ node4 위험 시나리오 — 둘로 나눠서 봅니다

node4 는 AMD EPYC 9254 라 `coretemp` 가 없고 **BMC 로만** CPU 온도를 읽습니다.
따라서 이 판본의 직접 영향권입니다. 다만 **두 시나리오를 섞으면 대응이 흐려집니다.**

| | 시나리오 | 관측 | 열 관리상 위험 |
|---|---|---|---|
| **(가)** | **전원 off 상태에서 마지막 값 유지** | ★ **node3 에서 관측됨** | **낮습니다** — 전원이 꺼져 있으므로 과열할 CPU 자체가 없습니다. 위험은 "꺼진 노드를 켜진 것으로 오독" 하는 쪽 |
| **(나)** | **가동 중 레지스터 정지** | **미관측 — 가설입니다** | ★ **높습니다** — 과열이 진행되는데 안전값을 계속 읽습니다 |

**(나) 가 진짜 위험입니다.** 다만 반례가 있습니다:

> **2026-12-10 사건에서 node4 BMC 는 CPU0 Upper Critical(98 °C)을 정상적으로
> 기록·보고했습니다.** 7시간 23분 동안 assert 상태를 유지했고 전원 차단 시점에
> deassert 됐습니다. **즉 가동 중에는 정상 동작한 전례가 있습니다.**
> (나)는 아직 **근거 없는 가설**이며, 그렇게 표기합니다.

대응도 분리합니다:

| 시나리오 | 대응 |
|---|---|
| (가) | BMC 온도 채택 전 **`chassis power status == on` 확인**. 꺼져 있으면 값을 쓰지 않습니다 |
| (나) | **연속 표본 불변 탐지** + `bmc_latched` 진단 지표. 걸리면 "온도 미상" 으로 전환하고 **부하 상승 금지** |

#### 탐지 — ★ 새 로직을 만들지 않습니다

판본 가의 판별(연속 표본 불변)을 **BMC 온도 계열로 확장**합니다.

| | |
|---|---|
| 창 | **30분** — GPU 전력 래치의 `[30m]` 과 동일 (2분 간격 × 15회) |
| 적용 대상 | ★ **BMC 에서 읽은 값만** (`scripts/maintenance/thermal_guard.sh` 의 `BMC_SRC`) |
| 진단 지표 | **`bmc_latched_n` / `bmc_latched`** — `pue:gpu_latched:count` 과 같은 역할 |
| 1차 데이터 | ★ **무필터 기록.** 판정용 사본에서만 제외합니다 |

#### ★ 자가 실패 기록 — 2026-12-19 00:28~00:34 UTC

첫 구현에서 **두 가지를 틀렸습니다.**

| # | 무엇을 틀렸는가 | 결과 |
|---|---|---|
| 1 | 래치 판별을 **전 노드**에 적용 | **node1·node5 를 래치로 오판**했습니다. `coretemp` 는 매번 MSR 에서 새로 읽어 래치 기구가 **없고**, 평형 상태에서 정수값이 수십 분 불변인 것이 **정상**입니다 |
| 2 | **1차 데이터를 필터** (`C[$n]=nan` 으로 덮어씀) | `thermal-guard.tsv` 2행의 `cpu1` 이 `nan` 으로 기록됐습니다 — **원본이 소실**됐습니다 |
| 3 | 창이 10분(5회)으로 **너무 짧음** | 평형 상태를 래치로 보기에 충분한 시간 |

2번이 더 나쁩니다. **래치를 잡으려다 래치와 같은 일(1차 데이터 왜곡)을
저질렀습니다.** 2026-11-27 합의("1차 데이터는 무필터, 제외는 별도 지표")가
정확히 이것을 막기 위한 것이었는데 같은 구현에서 어겼습니다.

→ 셋 다 수정. 해당 2행은 삭제하지 않고 `thermal-guard-action.log` 에 사유를
기록했습니다 (1차 데이터는 지우지 않습니다).

---

## 유형 2~6 — **통합 예정 (D군 8)**

기존 문서에 흩어져 있는 사례를 이 등록부로 모으는 작업이 남아 있습니다.
**추측으로 채우지 않습니다.** 각 유형의 정의와 사례는 아래 문서에서
근거를 확인한 뒤 옮깁니다.

| 후보 출처 |
|---|
| [칠러 설정온도 상향 시험](20261125-chiller-setpoint-test.md) |
| [09. 트러블슈팅](../../docs_immersion/09_troubleshooting.md) |

> 유형 6(설정 적용 ≠ 기능 동작)은 유형 9·유형 12 와의 대비표에서 이미 참조되고
> 있습니다. 정의를 옮길 때 그 표와 어긋나지 않게 하십시오.
---

## 유형 7 — 조회 아티팩트

**정의:** 대상은 정상인데 **조회 방법 때문에** 빈 결과·왜곡된 값이 나오고,
그것을 대상의 성질로 오독하는 것.

**원칙:** 조회 결과가 기대와 다르면, **대상이 아니라 조회 방법을 먼저
의심한다.**

### 7-a. `step` 이 사건보다 긴 경우

`query_range` 의 `step=3600` 으로 분 단위 사건을 조회해 "없다" 고 결론.
→ 사건 지속시간보다 짧은 step 을 쓸 것.

### 7-b. `journalctl -k` 는 현재 부팅만 봅니다

`-k` 는 `--dmesg` 의 별칭이므로 **현재 부팅으로 암묵 한정**됩니다.
`-k --since <과거>` 는 재부팅 이후라면 아무것도 반환하지 않습니다.

```bash
# 틀림 — 재부팅이 있었으면 빈 결과
journalctl -k --since "2026-09-27" | grep NPU0
# 맞음
journalctl --no-pager | grep "kernel: NPU0"
```

**실제 피해:** "9월 사건에 NPU 커널 에러가 한 건도 없다 → 다른 고장 유형"
이라는 결론을 냈고 **틀렸습니다.** 바로잡은 뒤 동일 서명 고장이
**3회**(08-10 / 09-27 / 11-18) 발생했음이 드러났습니다.

### 7-c. recording rule 평가 시각 ≠ 조회 격자

recording rule 은 자체 주기(group `interval`)로 평가되어 **그 순간의 값**을
저장합니다. `query_range` 의 정렬된 격자로 조회하면 다른 순간의 표본이
돌아옵니다. **rule 을 그 rule 의 표현식과 "같은 시각" 에 비교해도 같은 값이
나오지 않습니다.**

**실제 피해:** 30 W 의 가짜 괴리를 보고했고, 제외량을 −316.5 W 로 잘못
산정했습니다(실제 −286.5 W).

### 7-d. 재부팅 흔적을 휘발성 정리로 오독

node2·node3 저널이 04:4x 부터 시작하는 것을 "휘발성 로그 정리" 로 해석했으나
**재부팅 흔적**이었습니다.

### 탐지

```promql
# 조회 격자 문제 자가점검: 같은 식을 rule 과 instant 로 비교할 때는
# rule 의 평가 시각에 맞춰 조회해야 함
pue:gpu_power_watts:raw
  unless on() (sum(max by (Hostname,gpu) (DCGM_FI_DEV_POWER_USAGE)))
```

---

## 유형 8 — 계열 분할 (series split)

**정의:** 같은 물리 대상의 메트릭이 **식별 라벨 차이**로 여러 계열로 갈라져,
합계·조인·제외 연산이 의도와 다르게 동작하는 것.

### 원인

DCGM 계열이 `exported_pod` / `exported_container` / `exported_namespace` /
`instance` 만 다른 중복으로 존재합니다. 파드 재생성·노드 재부팅마다 발생합니다.

**안정 키:** `Hostname`, `UUID`, `gpu`, `pci_bus_id`
**DCGM 에는 `node` 라벨이 없습니다.** 익스포터별로 키가 다릅니다 —
DCGM `Hostname`, node-exporter `instance`, furiosa `hostname`.

### 피해

| 증상 | 결과 |
|---|---|
| Grafana 범례에 같은 노드가 2~3개 | 표시 문제 (경미) |
| `unless on(Hostname, gpu)` 붕괴 | 래치된 낡은 계열과 정상 신규 계열이 **조인 키를 공유**해, 전자를 제외하면 후자까지 제외됨 → `valid` 가 raw 의 ~50% 로 붕괴 |
| CSV 추출 조용한 덮어쓰기 | `table[ts][node] = val` 로 **마지막 계열이 이김**, 순서 보장 없음 |
| `failure_pred_model_ok` 이중 경로 | scrape(`job=ray-serve`) 와 push 가 서로 다른 값 → 제외율 0.5% vs 17.3% |

### 대책

```promql
# 합계는 반드시 안정 키로 중복 제거 후
sum(max by (Hostname, gpu) (DCGM_FI_DEV_POWER_USAGE))
```

### 탐지

```promql
# 같은 (Hostname,gpu) 에 계열이 2개 이상이면 분할 발생
count by (Hostname, gpu) (DCGM_FI_DEV_POWER_USAGE) > 1
```

---

## 유형 9 — ★ 존재하지 않는 손잡이 (phantom knob)

**정의:** 설정 명령이 **성공으로 보이는데 아무 효과가 없는** 것.
읽는 코드가 없는 키를 설정하거나, 코드가 읽지 않는 경로로 값을 주는 경우.

### 유형 6(설정 적용 ≠ 기능 동작) 과의 차이

| | 유형 6 | **유형 9** |
|---|---|---|
| 손잡이 | **존재한다** | **존재하지 않는다** |
| 증상 | 설정은 반영됐지만 추가 단계가 빠져 기능이 안 돎 | 설정이 애초에 읽히지 않음 |
| 예 | journald `Storage=persistent` 후 `journalctl --flush` 누락 / Alertmanager 매처 불일치 | `MAX_GPU_UTIL` ConfigMap 패치 |

유형 9 가 더 교묘합니다 — **유형 6 은 기능을 들여다보면 드러나지만, 유형 9 는
설정 쪽을 아무리 봐도 정상으로 보입니다.**

### 사례 — `MAX_GPU_UTIL` (2026-11-29 발견)

문서 2곳(`docs_immersion/05_pue_measurement.md`, `scripts/pue/README.md`)이
안내하던 명령:

```bash
kubectl -n failure-prediction patch cm pue-gpu-load-config \
  --type merge -p '{"data":{"MAX_GPU_UTIL":"99"}}'
```

- `kubectl` 은 `configmap/... patched` 를 출력합니다 (성공으로 보입니다)
- **`MAX_GPU_UTIL` 을 읽는 코드가 없습니다.** 실제 상한은
  `pue_gpu_load.py:67` 의 모듈 상수 `MAX_TARGET_UTIL = 85`
- 따라서 "99% 로 올렸다" 고 믿고 측정했을 경우 그 데이터는 **85% 클램프
  상태의 데이터**입니다

### 실행 여부 확인 (2026-11-29)

| 확인 | 결과 |
|---|---|
| 현재 ConfigMap `data` 에 키 존재? | **없음** |
| `last-applied-configuration` 에 존재? | **없음** |
| node1 bash history 에 흔적? | **없음** |
| 저장소 내 다른 참조? | 문서 2곳뿐 (둘 다 수정 완료) |

> `kubectl patch --type merge` 로 추가된 키는 이후의 `kubectl apply` 로
> 삭제되지 않습니다(last-applied 에 없으므로 prune 대상이 아님). 즉
> **한 번이라도 실행됐다면 지금도 `data` 에 남아 있어야 합니다.**
> 남아 있지 않으므로 **실행된 적이 없다고 판단**합니다.
> → 이 경로로 오염된 측정 데이터는 없습니다.

**단, ConfigMap 변경 이력이 없어 절대적 확증은 불가능합니다.**
기록 없는 변경 패턴의 여섯 번째 사례입니다.

### 전수 점검 결과 (2026-11-29, `failure-prediction` 전 서비스)

| 점검 | 결과 |
|---|---|
| ConfigMap 의 env 성격 키 중 코드가 읽지 않는 것 | **없음** |
| ConfigMap 사본과 저장소 사본의 드리프트 | **없음** — ensemble_app 605/605, pue_gpu_load 959/959, exporter 349/349, pue-web app 675/675, retrain 223/223 (전부 diff 0) |
| **코드가 읽는데 아무 데도 설정되지 않은 키** (기본값만 동작) | **9개** — 아래 |
| **저장소에 없고 ConfigMap 안에만 있는 서비스 코드** | **2개** — 아래 |
| **소스가 이미지에만 있어 검증 불가한 서비스** | **2개** — 아래 |

#### (가) 기본값으로만 동작하는 키 — 결함은 아니지만 문서가 오해를 줄 수 있음

| 파일 | 키 | 유효 기본값 |
|---|---|---|
| `ensemble_app.py` | `MODEL_TIMEOUT_SEC` | **4.0 초** ← 모델 제외를 좌우합니다 |
| | `NPU_EMBED_TIMEOUT_S` | 3 초 |
| | `NPU_EMBED_URL` / `NPU_EMBED_MODEL` | 코드 기본값 |
| | `AT_THRESHOLD` | 미설정 (override 없음) |
| `pue_gpu_load.py` | `XID_EXCLUDE_SEC` | 300 초 |
| | `GPU_NODES` | 코드 내 기본 목록 |
| | `INCLUDE_HEAD_NODE` | `0` (head 제외) |

→ **"설정되어 있다" 고 쓰지 말고 "코드 기본값이 유효하다" 고 써야 합니다.**
  특히 `MODEL_TIMEOUT_SEC=4.0` 은 제외율 조사(C군 5)의 입력 조건입니다.

#### (나) ★★ 초판 정정 — 제 점검에 맹점이 있었습니다 (유형 7 자가 사례)

초판에 "`watchdog.py` 와 `deploy_serve.sh` 가 저장소에 없다", "npu-load-generator
와 self-pred-push 는 소스가 이미지에만 있다" 고 썼습니다. **둘 다 틀렸습니다.**

원인: 점검 스크립트가 **독립 `.py`/`.sh` 파일만 찾고, YAML 의 인라인 코드
(`data:` 블록, `args:` 배열)를 보지 않았습니다.** 조회 방법 때문에 없는 것으로
보였을 뿐입니다 — **유형 7 을 제가 범한 사례**입니다.

| 대상 | 초판 | 실제 |
|---|---|---|
| `watchdog.py` (258행) | 저장소 없음 | **`k8s/pue-load/inference-watchdog.yaml` 의 `data:` 에 내장. 가동본과 diff 0** |
| `npu-load-generator` | 소스 이미지에만 | **`k8s/pue-load/npu-load-generator.yaml` 의 `args:` 에 인라인** |
| `self-pred-push` | 소스 이미지에만 | **`k8s/cronjobs/self-pred-push.yaml` 에 존재** |
| `deploy_serve.sh` (29행) | 저장소 없음 | **맞음 — 저장소에 없음.** 다만 **어떤 워크로드도 마운트하지 않는 고아** (2026-05 유물) |

→ **점검 절차 수정:** 인라인 코드를 포함해야 합니다. YAML 의 `data:`,
  `command:`, `args:` 안을 함께 뒤져야 합니다.

#### (다) ★★ 실제 문제는 더 넓었습니다 — 가동 워크로드 10건이 저장소에 없음

파일 단위가 아니라 **워크로드 단위**로 대조하니 다른 결과가 나왔습니다.

| 가동 워크로드 | 저장소 매니페스트 |
|---|---|
| **`cronjob/serve-deployer`** | **★ 없음** — 매분 Serve 재배포, 인라인 파이썬 32행. **G일 지뢰 본체** |
| `cronjob/esxi-collector` / `esxi-edac` / `esxi-response` | **★ 없음** — 매분 ESXi 4대에 root SSH |
| `deployment/pue-data-exporter` | ★ 없음 (코드는 저장소에 있고 매니페스트만 없음) |
| `deployment/grafana` / `mlflow` | ★ 없음 |
| `statefulset/minio` / `postgresql` / `victoria-metrics` | ★ 없음 |

**`cronjob/esxi-*` 3건은 커밋 `b876238 "ESXi 레거시 파일 제거"` 로 저장소에서
지워졌지만 클러스터에서는 계속 매분 돌고 있습니다.** 저장소가 "제거됨" 이라고
말하는 것이 실제로는 가동 중입니다.

→ 2026-12-02 에 11건을 가동본에서 내려받아 저장소화했습니다
  (`k8s/cronjobs/`, `k8s/infra/`, `k8s/pue-load/`, 고아는 `k8s/_unused/`).
  **큐레이션 전 상태이며 적용 전 검토가 필요합니다.**

#### (라) ★★ 그 과정에서 평문 자격증명 발견 — 별건, 즉시 보고 대상

`esxi-collector` · `esxi-edac` 의 인라인 파이썬에:

```python
ESXI_PASS = os.getenv("ESXI_PASSWORD", "<ESXi root 평문 비밀번호>")
```

- `secretKeyRef`(`esxi-credentials/password`)는 **정상적으로 설정되어 있습니다.**
  평문은 **fallback 기본값**입니다 → 시크릿이 사라지면 조용히 평문으로 동작
- 네임스페이스 읽기 권한만 있으면 `kubectl get cronjob -o yaml` 로 노출됩니다
- **같은 값이 저장소 추적 파일 2곳과 git 이력 3개 커밋에 있습니다**
  (`scripts/metrics_pusher.py:196,216`, `tests/integration/test_full_pipeline.py:68`;
  커밋 `c072096`(최초), `3bcd5f6`, `b876238`)
- **`origin/master` 가 로컬 HEAD 와 동일하므로 GitHub 에 이미 푸시되어 있습니다**

→ 내려받은 매니페스트에서는 `__REDACTED_SEE_SECRET__` 로 치환했습니다.
  **추적 파일·이력 처리와 비밀번호 교체는 운영자 판단 사항입니다.**

### 사례 2 — `NODE_TDP["node1"]` (2026-12-18 발견)

`k8s/pue-load/pue_gpu_load.py:457`

```python
NODE_TDP = {"node1": 180, "node2": 180, "node3": 180, "node4": 360}
```

node1 항목이 표에 있으므로 **"node1 도 부하 대상"처럼 읽힙니다.** 실제로는:

| 확인 | 결과 |
|---|---|
| 소비 지점 | `:478` `tdp = self.NODE_TDP.get(hn, 180)` |
| node1 이 `hn` 으로 도달하는가 | **도달하지 않음** — `:654-655` 에서 head pod 을 먼저 건너뜀 (`INCLUDE_HEAD_NODE` 기본 `"0"`) |
| 도달한다면 값이 달라지는가 | **달라지지 않음** — `.get` 의 기본값도 180 |

**손잡이가 두 겹으로 없습니다.** 경로가 막혀 있고, 뚫려도 값이 기본값과 같습니다.
그런데 표에 적혀 있다는 이유만으로 "node1 4대 부하" 로 오독될 수 있었습니다
(실제 PUE 부하 대상은 **node2·3·4 3대**).

> 유형 9 의 변종입니다. 사례 1(`MAX_GPU_UTIL`)은 **읽는 코드가 없는** 경우,
> 이쪽은 **읽는 코드는 있으나 그 코드에 값이 도달하지 않는** 경우입니다.
> 둘 다 설정 쪽만 보면 정상입니다.

### 탐지 — 표준 절차로 등록

```bash
# 0) 테이블/딕셔너리에 있는 키가 실제로 조회되는지 — 조회 지점의 상위 가드까지 따라갈 것
# 1) 설정됐는데 읽히지 않는 키
#    워크로드/ConfigMap 의 env 키 목록 vs 코드의 os.getenv/${VAR} 목록 차집합
# 2) ConfigMap 사본과 저장소 사본의 diff
# 3) ConfigMap 에만 있는 .py/.sh 목록
# 스크립트: scratchpad/sweep2.py (저장소로 이동 예정)
```

**문서에 설정 명령을 쓸 때는 그 키를 읽는 코드 위치(`파일:행`)를 함께
적습니다.** 이것이 유형 9 의 재발 방지책입니다.

---

## 관련 원칙

> **1차 데이터는 보존하고, 해석은 소비 시점으로 미룬다.**
> (recording rule 에서 제외·필터를 하지 않고, 원본과 판정을 분리)

> **조회 결과가 기대와 다르면, 대상이 아니라 조회 방법을 먼저 의심한다.**
> (유형 7)

> **문서가 안내하는 설정은, 그것을 읽는 코드 위치를 함께 적는다.**
> (유형 9)

---

## 유형 7-e — ★ **Operator 가 생성한 설정 ≠ 운영자가 넣은 설정** (2026-12-18, 자가 사례)

### 무엇을 잘못 봤는가

Alertmanager 설정을 확인하면서 **`alertmanager-monitoring-kube-prometheus-alertmanager`**
시크릿을 읽고 `receivers: [{name: "null"}]`, `route.receiver: "null"` 을 보고
**"기존 경보가 아무 데도 가지 않는다" 고 보고했습니다. 틀렸습니다.**

Prometheus Operator 환경에서 실제로 Alertmanager 가 **로드하는** 설정은
**`...-generated` 시크릿의 `alertmanager.yaml.gz`** 입니다. 앞의 시크릿은
운영자가 넣는 *기본* 설정이고, operator 가 여기에 `AlertmanagerConfig` CR 들을
병합하여 `-generated` 를 만듭니다.

```
alertmanager-...-alertmanager            ← helm 기본값. receiver "null" 뿐  (내가 본 것)
alertmanager-...-alertmanager-generated  ← 실제 로드본. Slack 수신자 포함    (봤어야 할 것)
```

### 실제 로드되는 설정 (2026-12-18 확인)

```yaml
route:
  receiver: "null"                                  # 기본 경로
  routes:
  - receiver: monitoring/failure-pred-slack/slack-warning
    matchers: [category=~"failure-prediction|gpu|npu|disk"]
    continue: true
    routes:
    - receiver: monitoring/failure-pred-slack/slack-critical
      matchers: [severity="critical"]
    - receiver: monitoring/failure-pred-slack/slack-warning
      matchers: [severity="warning"]
  - receiver: "null"
    matchers: [alertname = "Watchdog"]
receivers:
- name: "null"
- name: monitoring/failure-pred-slack/slack-warning   # channel '#failure-pred'
- name: monitoring/failure-pred-slack/slack-critical  # channel '#failure-pred-critical'
```

→ **`AlertmanagerConfig/failure-pred-slack` (214일 전 생성) 이 정상 병합되어 있고,
`failure-pred-rules` 의 경보 레이블(`category`, `severity`)과 매처가 일치합니다.**
즉 Alertmanager + Slack 경로는 **설정상 성립합니다.**

### 탐지 — 표준 절차로 등록

| 확인 대상 | 올바른 명령 |
|---|---|
| 실제 로드되는 Alertmanager 설정 | `kubectl -n monitoring get secret <am>-generated -o go-template='{{index .data "alertmanager.yaml.gz"}}' \| base64 -d \| gunzip` |
| 병합된 CR 목록 | `kubectl get alertmanagerconfigs -A` |
| 기본 설정(참고용) | `kubectl -n monitoring get secret <am> -o go-template='{{index .data "alertmanager.yaml"}}' \| base64 -d` |

**원칙:** operator 가 설정을 합성하는 구성요소는 **합성 결과물을 봐야 합니다.**
입력 쪽만 보고 판정하면 "설정이 없다" 는 반대 방향의 오진이 나옵니다.
유형 7(조회 아티팩트)의 변종이며, 유형 6(설정 적용 ≠ 기능 동작)의 **거울상**입니다 —
이쪽은 *적용됐는데 안 됐다고 판정*한 경우입니다.

---

## 유형 10 — 저장소본 ≠ 가동본 (configuration drift)

### 사례 — Alertmanager Slack 채널명 (2026-12-18 발견)

| | 값 |
|---|---|
| 저장소 `k8s/monitoring/alerts/alertmanager-slack.yaml:33,49` | `channel: "#액침서버_장애예측_알람"` |
| **클러스터 가동본** (`AlertmanagerConfig/failure-pred-slack`) | **`#failure-pred` / `#failure-pred-critical`** |

커밋 `e68895c "Phase 3: Alertmanager + vmalert + Slack 라우팅 완성"` 으로 저장소에
기록되어 있으나, **가동 중인 CR 의 채널명이 다릅니다.** 저장소본이 적용된 적이 없거나,
적용 후 클러스터에서 직접 수정된 것입니다. 어느 쪽인지는 확인할 수 없습니다
(CR 생성 214일 전, 그 사이 변경 이력 없음).

### 왜 위험한가

- 저장소본을 그대로 `apply` 하면 **알림이 다른 채널로 바뀝니다** — 근무자가 보는
  채널이 조용해집니다
- 보고서·인수인계 문서가 저장소본을 근거로 작성되면 채널명이 틀립니다

### 같은 계열

**미버전관리 가동 워크로드 10건** (2026-12-10 발견, 8건 커밋 `545678a`)과
같은 계열입니다. 그쪽은 "저장소에 없음", 이쪽은 "저장소에 있으나 내용이 다름" 입니다.

### ★ 역방향 사례 — 가동본에만 있고 커밋되지 않은 변경 (2026-12-18 발견·해소)

유형 10 은 보통 "저장소본을 적용하면 가동본이 바뀐다" 는 방향으로 위험합니다.
**반대 방향이 더 위험한 경우가 있습니다.**

| | |
|---|---|
| 대상 | `k8s/rayserve/ensemble_app.py` |
| 규모 | **223행** (전체 변경 233행 중) |
| 상태 | ConfigMap `failure-prediction/ensemble-app` 에만 존재, **커밋 안 됨** |
| 포함 내용 | `_no_score` 명시적 실패 표현, `_ensemble_score` 재정규화, 노드 self-monitoring 추론 경로, `LLMEmbeddingAnomalyPredictor` 전체 |

**★ 파드 재시작 시 ConfigMap 이 저장소 기준으로 재적용됐다면 이 223행은 소멸합니다.**
즉 장애예측 서비스의 핵심 로직 상당 부분이 **재적용 한 번으로 사라질 수 있는
상태로 6개월간 가동**됐습니다. 같은 파일을 쓰는 `k8s/pue-load/pue_gpu_load.py`,
`failure-pred-rules.yaml` 도 동일 상태였습니다.

실증 기간 중 실제로 소멸하지 않은 것은 **운이 좋았기 때문**입니다 — 그 기간
`kubectl apply -f k8s/` 를 저장소 기준으로 돌린 적이 없었을 뿐입니다.

→ 2026-12-18 커밋 `b0345d2` 로 해소. 반영 시점에 **가동본과 저장소본이 파일
단위로 일치함을 확인**한 뒤 커밋했습니다 (`ensemble_app.py` 는 바이트 단위).

| 방향 | 증상 | 손실 |
|---|---|---|
| 저장소본 → 가동본 (정방향) | apply 하면 동작이 바뀜 | 설정이 의도와 달라짐 |
| **가동본 → 저장소본 (역방향)** | **apply 하면 코드가 사라짐** | **가동 중인 로직 자체** |

### 탐지 — 역방향

```bash
# ConfigMap 에 담긴 코드와 저장소 파일을 전부 대조 (정방향·역방향 동시 탐지)
./scripts/maintenance/drift_audit.py
# 코드를 ConfigMap 으로 배포하는 모든 워크로드가 대상입니다.
```

### 탐지

| 대상 | 방법 |
|---|---|
| AlertmanagerConfig | `kubectl get alertmanagerconfig <n> -o yaml` vs 저장소 파일 diff |
| PrometheusRule | `kubectl get prometheusrule <n> -o yaml` vs 저장소 (※ `failure-pred-rules` 는 record 4개로 **일치 확인됨**) |
| ConfigMap·Deployment | 전수 export 후 diff — 2026-12-10 에 1회 수행, **정기화 필요 (D군)** |

---

## 유형 11 — ★ 동일 식별자 중복 정의 (identifier collision)

**정의:** 같은 식별자를 선언한 정의가 둘 이상 존재하고, 수집기가 **마지막에 쓴 쪽을
채택**하는 것. 어느 쪽이 이길지는 **기동 순서에 달려 있어 재시작마다 달라집니다.**

### 사례 — Grafana 대시보드 uid `pue-gpu-load` (2026-12-18 발견·해소)

| | ConfigMap | 내용 |
|---|---|---|
| 유지보수본 | `monitoring/grafana-pue-gpu-load` | 전 노드 집계 |
| **방치본** | `monitoring/dashboard-pue-gpu-load` | **`Hostname=~"node3\|node4"` 하드코딩 (8 패널)** |

둘 다 JSON 안에 `"uid": "pue-gpu-load"` 를 선언합니다. Grafana sidecar 는
`NAMESPACE=ALL` 로 네임스페이스 전체를 훑어 **같은 uid 를 발견하면 나중에 쓴 파일로
덮어씁니다.**

### ★ 왜 "가끔 node2 가 사라진다" 로 보였는가

- sidecar 가 ConfigMap 을 읽는 순서는 **보장되지 않습니다**
- 방치본이 이기면 `node3|node4` 만 보입니다 → **node2 누락**
- 유지보수본이 이기면 전 노드가 보입니다
- **같은 URL, 같은 패널, 같은 질의인데 Grafana 를 재시작할 때마다 결과가 바뀝니다**

재현되지 않는 증상이었던 이유가 이것입니다. "어제는 보였는데 오늘은 없다" 는
관측자 착오가 아니라 **구조적 비결정성**이었습니다.

### 왜 위험한가

- 저장소본을 고쳐서 배포해도 **지는 쪽만 고치면 화면은 그대로입니다**
  (유형 10 과 겹칠 때 가장 교묘합니다)
- 패널이 조용히 노드를 빠뜨리므로, **보고서용 캡처에 노드 하나가 없는 채로 들어갑니다**
- 어느 쪽이 이겼는지는 Grafana 에 남지 않습니다 — ConfigMap 쪽에서만 확인됩니다

### 조치 (2026-12-18)

1. 캡처 전에 양쪽 사본을 **저장소본으로 동일하게 맞춤** (경합해도 같은 결과가 되게)
2. 캡처 완료 후 방치본 삭제 — 매니페스트는
   `/home/archive/20261218-tranche1/k8s-live/DELETED-cm-dashboard-pue-gpu-load.yaml` 에 보존
3. 전수 점검: 4개 네임스페이스 대시보드 JSON **7개 uid, 중복 0건**

### 탐지

```bash
# 네임스페이스 전체에서 대시보드 uid 중복 — Grafana 가 아니라 ConfigMap 쪽에서 봐야 한다
kubectl -n <ns> get cm -o json \
  | python3 -c 'import json,sys,re,collections; ...'   # scratchpad/uidsweep.py
```

> 같은 구조가 적용되는 곳: PrometheusRule 의 `record` 이름, Alertmanager `receiver`
> 이름, Serve application 이름, Recording rule group 이름.
> **"수집기가 여러 소스를 합치는" 모든 지점**이 후보입니다.

---

## 유형 12 — ★★ 시한부 설정이 만료되어 **무음으로 종료**

**정의:** 설정도 적용돼 있고 프로세스도 살아 있는데, **시간이 지났다는 이유만으로
기능이 사라지는** 것. 아무 오류도, 아무 알림도 나지 않습니다.

### 유형 6(설정 적용 ≠ 기능 동작) 과의 차이 — 시간 축

| | 유형 6 | **유형 12** |
|---|---|---|
| 처음부터 | 안 돎 | **돎** |
| 어느 시점부터 | 계속 안 돎 | **갑자기 안 돎** |
| 발견 계기 | 기능을 확인할 때 | **아무도 모릅니다** — 알림이 없으므로 |

유형 12 가 더 교묘합니다 — **"어제까지 잘 되던 것" 이므로 아무도 다시 확인하지
않습니다.**

### 사례 1 — 열 감시 `END_EPOCH` (2026-12-18 발견·해소)

2026-12-11 주말 감시용으로 만든 스크립트에 종료 시각이 박혀 있었습니다.

```bash
END_EPOCH=$(date -d '2026-12-21 09:00:00 KST' +%s)
while [ "$(date +%s)" -lt "$END_EPOCH" ]; do ... done
```

- 재가동이 **무기한 연기**되면서 감시는 계속 필요해졌는데
- **2026-12-21 09:00 KST 에 조용히 종료**될 예정이었습니다
- 프로세스는 정상 종료하므로 **오류도 알림도 없습니다**
- 마지막 로그 한 줄(`정상 종료`)만 남고, 아무도 보지 않으면 끝입니다

→ `GUARD_UNTIL` 환경변수로 바꾸고 기본값을 2027-03-31 로 연장
(`scripts/maintenance/thermal_guard.sh`). **근본 해결은 아닙니다** — 더 먼
시한일 뿐입니다. 만료 전 경고를 넣는 것이 다음 과제입니다.

### ★ 사례 2 — kubeadm 인증서 (2026-12-18 발견, **미해소**)

전수 조사 중 더 큰 것이 나왔습니다.

```
CERTIFICATE                EXPIRES                  RESIDUAL TIME
admin.conf                 Apr 24, 2027 08:45 UTC   126d
apiserver                  Apr 24, 2027 08:45 UTC   126d
apiserver-kubelet-client   Apr 24, 2027 08:45 UTC   126d
controller-manager.conf    Apr 24, 2027 08:45 UTC   126d
scheduler.conf             Apr 24, 2027 08:45 UTC   126d
super-admin.conf           Apr 24, 2027 08:45 UTC   126d
front-proxy-client         Apr 24, 2027 08:45 UTC   126d
```

| | |
|---|---|
| 만료 | **2027-04-24** (잔여 **126일**) |
| 영향 | `kubectl` 불가, 컨트롤 플레인 정지 — **클러스터 전체** |
| 자동 갱신 | **없습니다.** kubelet 클라이언트 인증서는 자동 회전하지만 위 7건은 `kubeadm certs renew` 또는 업그레이드 시에만 갱신됩니다 |
| CA | 2036-04-21 (9년) — CA 는 문제없습니다 |

**정확히 유형 12 입니다.** 설정은 정상이고 프로세스도 살아 있는데, 날짜가 지나면
멈춥니다. 알림은 없습니다.

> 실증 종료(2026-12-09) 이후이므로 **보고서에는 영향이 없습니다.** 그러나
> 후속 운영에서는 **반드시 조치해야 합니다.** 조치 자체는 간단합니다
> (`kubeadm certs renew all` + 컨트롤 플레인 재시작). **만료 전에 하는 것이
> 전부입니다.**

### 전수 조사 결과 (2026-12-18, 저장소 + 가동 설정)

| 대상 | 결과 |
|---|---|
| 저장소의 하드코딩 만료 시각 | **`END_EPOCH` 1건뿐** (나머지 날짜는 전부 주석·기록용) |
| 상대 시간(`time.time() + N`) | 2건 (`pue_gpu_load.py` warmup) — **만료 아님, 안전** |
| kubeadm 인증서 | ★ **7건, 126일 남음** |
| Prometheus retention | 730d + 400GB — 과거 10d 에서 변경됨, 현재 안전 |
| VictoriaMetrics retention | `-retentionPeriod=24` (24개월) — 안전 |

### 탐지 — 표준 절차로 등록

```bash
# 1) 인증서 — 분기 1회
kubeadm certs check-expiration
# 2) 저장소의 하드코딩 만료 시각
grep -rnE 'END_EPOCH|UNTIL|EXPIR|deadline|20[2-9][0-9]-[0-9]{2}-[0-9]{2}' \
     --include=*.sh --include=*.py --include=*.yaml scripts/ k8s/
# 3) 보존기간 — 데이터가 조용히 사라지는 같은 계열
kubectl -n monitoring get prometheus -o jsonpath='{..spec.retention}'
```

> **시한을 넣을 때는 만료 전 경고를 함께 넣습니다.** 이것이 유형 12 의 재발
> 방지책입니다. 시한 자체를 없앨 수 없다면, 최소한 **만료가 다가오는 것이
> 보이게** 해야 합니다.
## 유형 조합 — ★ 단독보다 조합이 위험합니다

**통합 예정 (D군 8).** 이미 확인된 조합:

| 조합 | 결과 |
|---|---|
| 유형 8(계열 분할) + `unless` 제외 로직 | `valid` 가 raw 의 50% 로 붕괴하고, **그 상태가 정상처럼 보임** |
| 유형 7-c(평가 시각) + 유형 8 | 괴리를 잘못 계산하고, 그 값으로 다시 제외 로직을 평가 |
| 유형 9(손잡이 없음) + 기록 없는 변경 | 설정했다고 믿은 조건으로 측정하고, 변경 이력이 없어 사후 확인도 불가 |
| **유형 11(식별자 중복) + 유형 10(저장소본≠가동본)** | 저장소본을 고쳐 배포해도 **지는 쪽만 고치면 화면이 안 바뀝니다.** 고쳤다고 믿고 캡처하면 노드가 빠진 그림이 보고서에 들어갑니다 |
| **유형 11 + 재시작** | 증상이 재현되지 않습니다. "관측자 착오" 로 치부되고 원인 추적이 중단됩니다 |
| **유형 1(래치) + 자동 조치** | 자동 종료·부하 차단이 **멈춘 값을 보고 판단**합니다. 과열이 진행돼도 발동하지 않습니다 — 2026-11-25 에 사람이 놓쳐서 못 막았던 것과 같은 결과를 기계가 냅니다 |
| **유형 1 + 유형 10(역방향)** | 멈춘 값으로 판정한 결과가 가동본에만 기록되고, 그 가동본이 커밋되지 않아 **사후 재구성도 안 됩니다** |
| **유형 12(시한 만료) + 유형 1** | 감시가 조용히 끝난 뒤 센서가 래치되면, **멈춘 값을 아무도 보지 않습니다.** 두 무음이 겹칩니다 |
