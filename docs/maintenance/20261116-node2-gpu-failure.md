# node2 GPU 탈락 (XID 79) 과 전력 데이터 오염 — 2026-11-16 기록

## 요약

node2 GPU 가 **2026-10-30 03:24:32 UTC** 에 PCIe 버스에서 탈락했는데(XID 79),
DCGM 이 탈락 직전 값을 그대로 계속 보고해 **17일간 아무도 알아채지 못했습니다.**

그 결과 **2026-10-30 ~ 2026-11-16 구간의 GPU 전력 집계가 +126.9W 과대계상**되어
있습니다. 이 구간 데이터를 쓸 때는 반드시 보정이 필요합니다.

---

## ★ 데이터 보정 지침 (이 문서의 핵심)

### 영향 구간
```
시작: 2026-10-30 08:24 UTC   (DCGM 값이 76%/126.925W/84C 로 고정된 시점)
끝  : node2 GPU 복구 시점     (2026-11-16 기준 미복구)
```

정확히는 10-30 03:24(XID 발생) ~ 08:24 사이에 값이 98% → 77% → 76% 로 흘러내린 뒤
고정되었습니다. **03:24 이후 구간 전체를 신뢰할 수 없습니다.**

### 고정된 유령값
| 메트릭 | 유령값 | 비고 |
|---|---|---|
| `DCGM_FI_DEV_GPU_UTIL{Hostname="node2"}` | `76` | 실제 0 (GPU 없음) |
| `DCGM_FI_DEV_POWER_USAGE{Hostname="node2"}` | `126.925` | 실제 0 |
| `DCGM_FI_DEV_GPU_TEMP{Hostname="node2"}` | `84` | 실제 측정 불가 |
| `DCGM_FI_DEV_XID_ERRORS{Hostname="node2"}` | `79` | 래치된 에러코드 |

### 보정 방법
해당 구간의 합계에서 **node2 를 빼십시오.**
```promql
# 보정된 전력 (과거 구간 조회 시)
sum(DCGM_FI_DEV_POWER_USAGE{Hostname!="node2"})

# 보정된 util
sum(DCGM_FI_DEV_GPU_UTIL{Hostname!="node2"})
```

**현재 시점 이후로는 기록 규칙을 쓰십시오** (노드 하드코딩 불필요, 자가 치유):
```promql
pue:gpu_power_watts:valid     # 래치된 GPU 를 자동 제외한 전력 합계
pue:gpu_util_percent:valid    # 같은 기준의 util 합계
pue:gpu_power_watts:raw       # 보정 전 원값 (과거 비교용)
pue:gpu_latched:count         # 래치된 GPU 수. 0 이면 전원 정상
```
정의: `k8s/monitoring/alerts/failure-pred-rules.yaml` 의 `failure-pred-gpu-valid` 그룹.

### 실측 대조 (2026-11-16 03:4x UTC)
```
pue:gpu_power_watts:raw     570.87 W    ← 오염된 값
pue:gpu_power_watts:valid   443.94 W    ← 보정된 값
차이                        126.93 W    = node2 유령값
```

### pue-data-exporter CSV
`services/pue-data-exporter/exporter.py` 의 출력은 **노드별 wide-format** 이라
합계를 만들지 않습니다. 따라서 CSV 자체에는 "오염된 합계" 가 없습니다.

**다만 `gpu_power_w.csv` / `gpu_usage_pct.csv` / `gpu_temperature_c.csv` 의
`node2` 열이 위 유령값으로 채워져 있습니다.** 이 CSV 를 받아 합산하는 쪽은
node2 열을 제외해야 합니다. CSV 스키마에는 유효성 표시가 없습니다.

---

## 타임라인

```
2026-10-02 01:10 UTC  node2 부팅 (칠러 작업 후 재가동)
2026-10-30 03:24:32   NVRM: Xid (PCI:0000:98:00): 79, pid=3957780,
                      name=ray::IDLE, GPU has fallen off the bus.
2026-10-30 03:24:32   NVRM: Xid 154, GPU recovery action changed
                      from 0x0 (None) to 0x2 (Node Reboot Required)
2026-10-30 07:24      GpuTempWarning 발화 시작 (래치된 84C 때문)
2026-10-30 07:29      KubePodCrashLooping 발화 (gpu-feature-discovery)
2026-10-30 08:24      DCGM util 76 으로 고정 — 이후 17일간 불변
2026-11-09 21:23:54   inference-watchdog 이 pue-gpu-load 를 0 으로 (별건)
2026-11-16 01:45      사용자 관측: "node2 만 76%, node3/4 는 0%"
2026-11-16 02:xx      진단: node2 가 유일하게 고장난 노드임이 드러남
```

## 왜 17일간 몰랐는가

**경보는 발화했지만 Slack 에 전달된 적이 없습니다.**

`AlertmanagerConfig failure-pred-slack` 이 `monitoring` 네임스페이스에 있고,
Prometheus Operator 의 `alertmanagerConfigMatcherStrategy` 기본값 `OnNamespace` 가
라우트에 `namespace="monitoring"` 매처를 자동 주입합니다. 그런데 실제 경보의
namespace 는 `gpu-operator` / `failure-prediction` / `kube-system` 이므로
**단 하나도 매칭되지 않았습니다.**

```
2026-11-16 03:0x UTC 실측 — 발화 중 16건 전부 receivers=['null']
```

→ 2026-11-16 에 `OnNamespaceExceptForAlertmanagerNamespace` 로 변경해
  **182일 만에 첫 발송이 성공**했습니다. `/home/backup/alerting-20261116/` 에
  변경 전 상태를 보관했습니다.

## Grafana 가 정상으로 보인 이유

DCGM 은 XID 뿐 아니라 **util·power·temp 도 래치**합니다. 죽은 GPU 가
"76% 가동, 126.9W, 84C" 로 계속 표시되므로, 그래프만 보면 **가장 건강한
노드처럼 보입니다.** 2026-10-15 node1 사례에서 이미 확인된 현상입니다.

**→ 래치 감지 경보(`stddev_over_time(POWER[30m]) == 0`)가 필요한 이유입니다.**
살아있는 GPU 는 유휴여도 계측 노이즈가 있습니다:

| 노드 | 상태 | 전력 stddev 30m | 2h | 6h |
|---|---|---|---|---|
| node2 | **사망** | **0** | **0** | **0** |
| node1 | 유휴 (PUE 제외) | 0.107 | 0.125 | 0.127 |
| node3 | 가동 | 3.64 | 3.36 | 30.4 |
| node4 | 가동 | 5.89 | 6.63 | 59.9 |

util 은 유휴 시 0 고정이 정상이라 판별에 쓸 수 없습니다. **반드시 전력 기준.**

## 추론 품질에 대한 영향 (별도 확인 필요)

Ray 가 node2 worker 를 `GPU=1.0` 으로 계속 광고해, Serve replica 가 죽은 GPU
위에 배치되어 있었습니다.

```
ChronosPredictor              node2, node3, node4   ← node2 replica 는 CUDA 불가
MOIRAIPredictor               node2, node3, node4
AnomalyTransformerPredictor   node2, node3, node4

node2 worker 안에서:  torch.cuda.is_available() == False
```

**각 모델의 3개 replica 중 1개가 17일간 CUDA 없이 동작**했습니다. 추론은
HTTP 200 을 반환했지만 응답시간이 3.1s ↔ 4.1s 로 흔들렸습니다(평상시 3.11s 고정).
이 구간의 `failure_pred_score` 품질 평가가 별도로 필요합니다.

## XID 79 상관관계 — node3 가 다음 후보

| 노드 | GPU | PCIe 슬롯 | VBIOS | XID 79 이력 |
|---|---|---|---|---|
| node1 | RTX 5060 Ti | `98:00.0` | `98.06.4E.00.8F` | **3회** |
| node2 | RTX 5060 Ti | `98:00.0` | (조회 불가) | **1회** |
| **node3** | **RTX 5060 Ti** | **`98:00.0`** | **`98.06.4E.00.8F`** | 0회 |
| node4 | RTX 5080 | `62:00.0` | `98.03.3B.40.11` | 0회 (XID 31 ×1, 별개) |

**동일 모델·슬롯·VBIOS 3대 중 2대(67%)에서 발생. 상이 구성 1대는 0회.**
개별 카드 불량이 아니라 보드/슬롯/액침 환경 요인을 의심할 근거입니다.
node3 가 추가로 고장나면 GPU 가 1대만 남습니다.

복구 절차는 node1 사례와 동일합니다 (실행 절차: [node2-cold-cycle-checklist.md](node2-cold-cycle-checklist.md),
스크립트: `scripts/maintenance/recover_gpu_node.sh`) — 일반 reboot 으로는
복구되지 않고, IPMI 전원 차단 후 **60초 이상 커패시터 방전**이 필요합니다.
node2 BMC: `10.100.231.131`.

---

# 추가 — node5 NPU 부하 공백 (2026-11-18~) 과 전력 데이터

2026-11-24 추가 기록. **node2 건과 성격이 다르므로 보정 방법도 다릅니다.**

## 구간

```
시작: 2026-11-18 14:40 UTC  (= 11/18(수) 23:40 KST)
      직전 마지막 정상 표본 14:35 UTC, furiosa_npu_core_utilization = 99.90%
끝  : 미복구 (2026-11-24 07:00 UTC 기준 5.68일 / 136.4시간)
```

## ★★ 원인 — 같은 고장이 3번째입니다 (주기 약 50일)

`pe_ipc waiting timeout` 이 보존 기간(2026-07-29~) 안에 **3회** 발생했고,
**매번 정확히 3건, 매번 PE0 ×2 + PE4 ×1** 이라는 동일한 서명입니다.

```
Aug 10 07:53:03  PE4 drv_hdr(3358804)   PE0 drv_hdr(16794016)  PE0 drv_hdr(16794019)
Sep 27 22:55:59  PE0 drv_hdr(29797711)  PE4 drv_hdr(5959543)   PE0 drv_hdr(29797708)
Nov 18 14:37:23  PE0 drv_hdr(18328881)  PE0 drv_hdr(18328884)  PE4 drv_hdr(3665777)
```

| 발생 | 간격 | 알려진 결과 |
|---|---|---|
| 2026-08-10 07:53 | — | **2026-08-10 npu-embed 장애** — llm_embedding 이 상수 0.5 를 반환해 은폐된 그 사건 |
| 2026-09-27 22:55 | 48일 15시간 | **2026-09-28~10-01 전면 장애** (5노드 llm_embedding 100% 제외). 10-02 노드 재부팅으로 종료 |
| 2026-11-18 14:37 | 51일 15시간 | 엔진 종료, 5.7일 미탐지. 11-24 파드 재시작으로 복구 |

**평균 간격 50.1일 → 다음 예상 2027-01-07 (±3일).**

→ 과거 두 사건이 **같은 하드웨어/펌웨어 고장**이었습니다. 별개 사건으로
  처리해 온 것을 정정합니다. 재발은 사실상 확정이며 시점도 추정됩니다.

### 고착 해소 경로

```
08-10 → 08-24 14:40:53  "pe_ipc is aborted" PE0 drv_hdr(16794021)      342.8시간 후
09-27 → 10-01 06:07:17  "pe_ipc is aborted" PE0 drv_hdr(29797713)       79.2시간 후
11-18 → 11-20 05:42:01  "invalid drv hdr from pert" ×3 (고착된 같은 ID)  39.1시간 후
```

해소 시 drv_hdr 이 직전 고착 ID 의 바로 다음 번호입니다
(16794019→16794021, 29797708/711→29797713).

### 11-20 05:42 의 전력 서명 — 펌웨어가 39시간 활성 상태로 묶여 있었습니다

```
11-18 14:40 ~ 11-20 05:42 (39.03h)  NPU 전력 48.00 W 고정 (고유값 1개, 79표본)  peak 48.62°C
11-20 05:42 ~ 11-24 08:30           NPU 전력 41.00 W 고정 (고유값 1개, 197표본) peak 45.67°C
                                     차이 정확히 +7.00 W / +2.95°C
```

node5 journal 의 11-20 05:30~06:00 전체를 확인했으나 **외부 트리거가 없습니다**
(파드 재시작·cron·드라이버 이벤트·전원/온도 변화 없음). 펌웨어가 스스로
39시간 뒤 정리했고 그 순간 7W 가 빠졌습니다. **완전히 죽은 것이 아니라
고착된 상태로 전력을 계속 쓰고 있었습니다.**

### ★ 조사 방법 교훈 — `journalctl -k` 는 현재 부팅만 봅니다

초판에서 "9월 구간에 NPU 커널 에러가 한 건도 없다 → 다른 고장 유형" 이라고
기록했는데 **틀렸습니다.** `journalctl -k` 는 `--dmesg` 의 별칭이고 현재
부팅으로 한정됩니다. node5 가 11-25 04:46 에 재부팅됐으므로
`-k --since 2026-09-26` 은 0건을 돌려줬고, 그 빈 결과를 "사건 없음" 으로
읽었습니다.

```
journalctl -k --no-pager            | grep -c "NPU0"          →  0   (현재 부팅만)
journalctl    --no-pager            | grep -c "kernel: NPU0"  → 17   (전 부팅)
journalctl --list-boots             | wc -l                   →  3   (보존된 부팅 수)
```

**과거 구간을 조회할 때는 `-k` 를 쓰지 말 것.** 빈 결과가 "사건 없음" 인지
"조회 범위 밖" 인지 먼저 확인해야 합니다 — step=3600 집계 아티팩트와 같은
계열의 오류입니다.

## 원인 (직접 증상)

npu-embed 의 **네이티브 추론 엔진이 종료**되었습니다. HTTP 서버는 생존.

```
ERROR:furiosa_llm.server.serving_embedding: Error in embedding generation: engine terminated
  File ".../furiosa_llm/llm_engine.py", line 670, in encode
    native_outputs = await self.native_engine.encode(...)
ValueError: engine terminated
→ POST /v1/embeddings  400 Bad Request   (전 요청)
```

파드는 `1/1 Running`, **restarts=0**. readiness probe 가 `/health` 만 보므로
5.68일간 녹색이었습니다. `furiosa_npu_alive == 1` 이라 `NpuDown` 경보도
**원리상 발화할 수 없었습니다.**

## 전력 영향 (실측)

| 항목 | 11/18 14:40 이전 | 이후 | 차이 |
|---|---|---|---|
| `furiosa_npu_hw_power{node5}` | **157.01 W** | **43.01 W** | **−114.09 W** |
| node5 ACPI 노드 전력 | 561.06 W | 408.30 W | −152.75 W (−27.2%) |
| `sum(DCGM_FI_DEV_POWER_USAGE)` | 567.95 W | 569.21 W | −1.26 W (노이즈) |
| `pue:gpu_power_watts:valid` | 440.53 W | 442.54 W | −2.01 W (노이즈) |

`docs_immersion/05_pue_measurement.md` 의 NPU 전력 기준표와 대조하면 명확합니다:

```
OFF(idle) 45W | 30% 84W | 50% 102W | 90% 155W | 99% 156W
실측 이후 43.01W (41~48W)  → 기준표의 OFF/idle 수준
실측 이전 157.01W (max 170) → 기준표의 풀가동 수준
```

**GPU 부하는 정상 가동 중이었습니다** (`target=85%` 연속). NPU 만 유휴였습니다.
누적 전력 결손 약 **15.6 kWh** (114.09W × 136.4h).

## ★ node2 건과의 차이 — 보정 방법이 다릅니다

| | node2 GPU | node5 NPU |
|---|---|---|
| 센서 | **거짓값 보고** (죽은 GPU 를 126.9W 로) | **정직** (43W 를 43W 로) |
| 실체 | 측정값이 틀렸다 | 측정값은 맞다. **부하가 없었다** |
| 방향 | 과대계상 | 의도한 측정조건 대비 결손 |
| 보정 | 합계에서 node2 를 **빼면 됨** | **산술 보정 불가.** 구간을 버리거나 재측정 |

node2 는 데이터를 고칠 수 있지만, node5 는 "NPU 풀가동 조건의 PUE" 로
쓸 수 없는 구간입니다. 사후 보정이 불가능합니다.

## ★★ 두 오차가 합계에서 거의 상쇄됩니다 — 가장 위험한 점

구간 중 가속기 전력을 `sum(DCGM) + sum(furiosa)` 로 집계하면:

```
보고되는 값   569.21 + 43.01 = 612.22 W
물리적 실제   442.54 + 43.01 = 485.55 W   (node2 유령 제거)
의도한 조건   442.54 + 157.10 = 599.64 W  (유령 제거 + NPU 풀가동)

node2 유령      +126.67 W
NPU 부하 결손   −114.09 W
────────────────────────
순 오차          +12.58 W  (의도한 조건 대비 +2.1%)
```

**합계만 보면 2% 차이라 정상으로 보입니다.** 두 개의 큰 오염이
반대 방향으로 상쇄되어 서로를 가립니다. 총계 기준의 타당성 검사로는
절대 잡히지 않습니다. **구성요소별로 봐야 합니다.**

## 오염된 CSV (pue-data-exporter)

구간을 포함해 내려받은 CSV 는 아래 열이 오염돼 있습니다.

| 파일 | 열 | 상태 |
|---|---|---|
| `npu_power_w.csv` | node5 | 157W → 43W (유휴) |
| `npu_usage_pct.csv` | node5 | 99.9% → 0% |
| `npu_temperature_c.csv` | node5 | peak 온도 하락 |
| `npu_memory_used_mb.csv` | node5 | 사용량 하락 |
| `gpu_power_w.csv` | node2 | 126.925W 유령 (10-30~) |
| `gpu_usage_pct.csv` | node2 | 76% 유령 (10-30~) |
| `gpu_temperature_c.csv` | node2 | 84C 유령 (10-30~) |

CSV 스키마에 유효성 표시가 없습니다. exporter 는 요청 시 생성·스트리밍하며
파일을 보관하지 않으므로(`/tmp` 비어 있음), **클러스터에 보관된 산출물은 없습니다.**
구간 중 누가 내려받았는지는 시스템에서 알 수 없습니다.

## node2 GPU 복구 (2026-11-25) — 의도적 냉각 조건 시험의 부산물

**★ 이 절은 사고 기록이 아닙니다.** 2026-11-25 의 노드 전원 차단은 설비 고장이
아니라 **운영자가 칠러 설정 온도를 40°C 로 올려 수행한 의도적 냉각 조건 시험**의
결과입니다. 상세는 [액침 냉각 조건 시험 기록](20261125-chiller-setpoint-test.md).

그 시험 중 node2 의 전원이 **9초간** 차단되었고, 그것으로 10-30 부터 25일간
지속된 XID 79(`rev ff`)가 해소되었습니다.

```
2026-11-25 04:39:17 UTC  node2 BMC SEL: Power Unit | Power off/down | Asserted
2026-11-25 04:39:26 UTC  node2 BMC SEL: Power Unit | Power off/down | Deasserted   (9초)
2026-11-25 04:41:04 UTC  OS 부팅 완료
→ 98:00.0 ... (rev a1), nvidia-smi 정상, pue:gpu_latched:count=0
→ pue:gpu_power_watts:raw = :valid = 594.8W  (유령 126.9W 소멸)
```

### 기존 교훈과의 관계 — 반증이 아닙니다

"일반 reboot 으로는 XID 79 가 복구되지 않는다"(2026-10-15 node1)는 **유지됩니다.**
이번 것은 OS reboot 이 아니라 **실제 전원 단절**이었고, BMC SEL 이 그것을
`Power Unit | Power off/down` 으로 명시합니다.

**다만 차단 시간이 9초였습니다.** 문서의 "60초 이상 커패시터 방전" 보다 훨씬
짧은데도 복구되었습니다. 60초는 node1 경험에서 나온 값이며, **실제 하한은 더
낮을 수 있습니다.** 단 표본 1건이고 의도적으로 설계한 전원 사이클이 아니라
시험의 부산물이므로, 복구 절차의 권고값은 **90초를 그대로 유지합니다**
(`recover_gpu_node.sh` 의 `DISCHARGE_SECONDS=90`).

## 덤으로 발견한 계측 공백 2건

NPU 영향을 산정하려고 노드 전체 전력을 보다가 확인했습니다.

| 노드 | ACPI 전력 센서 | 24h stddev | 판정 |
|---|---|---|---|
| node1 | 있음 | 6.83 | 정상 |
| node2 | 있음 | 45.39 | 정상 |
| **node3** | 있음 | **0.0000** | **60일 전 구간 586.00W 고유값 1개** |
| **node4** | **없음** | — | **계측 불가** |
| node5 | 있음 | 29.43 | 정상 |

- **node3**: 보존 기간(60일) 전체가 586.00W 단일값입니다. node2 처럼 특정 시점에
  래치된 것이 아니라 **처음부터 측정값이 아닙니다** (전력 상한 등 고정값 추정).
  node3 는 PUE GPU 부하를 90% 로 돌리는 노드인데 노드 전력이 불변입니다.
- **node4**: 센서 자체가 없습니다. PUE 부하의 주력 노드입니다.

→ **노드 전체 전력 기준의 클러스터 IT 전력 합계는 신뢰할 수 없습니다.**
  node1·node2·node5 만 실측값입니다. 다행히 pue-data-exporter 의 CSV 에는
  노드 전체 전력 항목이 없어(가속기 전력만) CSV 는 이 건의 영향을 받지 않습니다.
  다만 PUE 의 IT 전력을 노드 전력으로 산정했다면 재검토가 필요합니다.

