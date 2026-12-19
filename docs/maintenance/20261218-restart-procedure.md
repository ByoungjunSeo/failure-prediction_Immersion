# 단계적 재가동 절차서 (C-1 ~ C-6)

작성 2026-12-18 · 대상 **node2·node3·node4 전원 차단 상태로부터의 복귀**
선행 문서 [20261211-cooling-failure-briefing.md](20261211-cooling-failure-briefing.md) ·
[failure-types.md](failure-types.md) · [node2-cold-cycle-checklist.md](node2-cold-cycle-checklist.md)

> **★ 이 절차서는 아직 실행 승인 대상이 아닙니다.**
> 냉각 전환 10회와 2026-12-10~11 사건의 **원인이 미확정**입니다.
> **설비팀 회신 + DLC 담당자 날짜 대조 전에는 부하를 거는 재가동을 하지 않습니다.**
> node4 CPU **98 °C 7시간 23분**이 그 미확정 상태에서 발생했습니다.

---

## 0. 현재 상태 (2026-12-18 기준) — 여기서 출발합니다

| 구분 | 상태 |
|---|---|
| 전원 ON | **node1, node5** |
| 전원 OFF | **node2, node3, node4** |
| k8s | node1·node5 Ready / node2·3·4 NotReady |
| CronJob | **8건 전부 `suspend=true`** |
| Deployment | **9건 전부 `replicas=0`** (grafana, inference-watchdog, mlflow, npu-embed, npu-load-generator, pue-data-exporter, pue-gpu-load, pue-web, vmalert) |
| Ray | `gpu-workers` **0** / `cpu-workers` 1 / head 1 (node1) |
| Ray Serve | `ensemble` 배포돼 있으나 **UNHEALTHY** (GPU 3종 STARTING) |
| Longhorn | 6볼륨 중 **3 degraded** (node2·3·4 부재가 원인 — 정상 상태 아님이 **정상**) / 전 노드 `allowScheduling=true`, `evictionRequested=false` |
| 열 감시 | **`scripts/maintenance/thermal_guard.sh` 가동 중** (2026-12-19 00:10 UTC 교체, 만료 2027-03-31). 노드별 사다리 + BMC 센서 래치 탐지 포함 |
| node1 온도 | CPU 53~59 °C / 냉각수 대리 **35 °C** — 평형 유지 |

### ★ 미해결로 남겨둘 것 (재가동과 무관, 혼동 방지용)

| 항목 | 상태 |
|---|---|
| `minio-0` | `ImagePullBackOff` — 이미지 태그 `:latest` 소실. **MLflow 아티팩트 저장에 영향** |
| 12-04 이후 node1·node2 `llm_embedding` 0 | 별건 미해명 |
| `pue:gpu_util_percent:raw` | 룰 없음 (추가 보류 중) |

---

## C-1. 사전조건 — **하나라도 미충족이면 진행하지 않습니다**

### C-1-a. 설비 측 (★ 차단 조건)

| | 확인 | 판정 |
|---|---|---|
| □ | 설비팀 회신 수령 — 냉각 전환 10회의 **원인** | 미수령이면 **중단** |
| □ | DLC 담당자 작업 날짜와 전환 날짜 **대조 완료** | 미완료면 **중단** |
| □ | 12-10~11 사건의 **재발 방지 조치** 확인 | 미확인이면 **부하 금지** (무부하 기동까지만) |
| □ | 칠러 설정 변경 **사전 공유 체계** 합의 | 미합의면 **부하 금지** |

> 근거: 11/25 에 공지 없는 칠러 시험으로 15시간 중단, 12-10 에 원인 미상 전환으로
> node4 가 98 °C 에서 7시간 23분. **두 번 다 설비 조건 변동이 선행했습니다.**

### C-1-b. 냉각 평형 (★ 차단 조건)

| | 확인 | 판정 |
|---|---|---|
| □ | 냉각수 대리지표 **30분 이상 평탄** (±1 °C 이내) | 미충족이면 대기 |
| □ | 그 값이 **40 °C 이하** | **40 °C 초과 고원이면 재가동하지 마십시오** |
| □ | 직전 6시간 내 전환 이력 없음 | 있으면 대기 |

### C-1-c. 근무자 공지 (★ 차단 조건)

| | 확인 |
|---|---|
| □ | 재가동 시작 시각·예상 소요·연락처를 사내 채널에 **사전** 공지 |
| □ | **"온도가 올라가도 임의로 클러스터를 끄지 말 것"** 명시 + 연락처 |
| □ | 자동 조치가 켜져 있음을 공지 (사람이 손댈 필요 없음) |

> 11/25 에 동료가 온도를 보고 클러스터 전체를 강제 종료해 15시간 중단됐습니다.
> 11/30 에는 **자동 조치가 작동해서 막았습니다.** 공지는 자동 조치의 대체재가
> 아니라 **중복 조치를 막기 위한 것**입니다.

### C-1-d. ★ BMC 센서 래치 점검 (유형 1 센서 판본 — 2026-12-18 등록)

기동 **전후로 각각** 수행합니다.

```bash
# 각 노드에 대해
ipmitool ... chassis power status          # 전원 상태를 먼저 확인
ipmitool ... sdr | grep -E 'CPU[01]_(TEMP|DTS)|DIMMG[0-3]_TEMP'
# 90초 후 재조회하여 값이 "완전히 동일" 하면 래치 의심
#   ★ BMC 로 읽는 값에만 해당합니다. coretemp 는 평형 상태에서
#     정수값이 수십 분 불변인 것이 정상입니다.
```

| | 확인 | 정상 |
|---|---|---|
| □ | 전원 OFF 인 노드가 온도를 `ok` 로 보고하지 않는지 | `no reading [ns]` 여야 함 |
| □ | 90초 간격 2회 표본이 **완전히 동일하지 않은지** | ±1 °C 흔들림이 정상 |
| □ | CPU 온도가 DIMM·냉각수와 **물리적으로 모순되지 않는지** | 무부하 CPU 는 냉각수에 수렴 |

> ★ **node3 는 현재 전원 OFF 인데 CPU 64/75 °C, DIMM 34/35 °C 를 `ok` 로 보고합니다**
> (90초 2회 표본 비트 단위 동일 = 래치 확정). node2·node4 는 `no reading` 입니다.
> **node3 기동 후 이 값이 살아나는지 반드시 확인하십시오.** 정지된 채로 올라오면
> node3 의 BMC 온도는 **감시에 쓸 수 없습니다.**

### C-1-e. 열 감시 스크립트 — ★ **반영 완료** (2026-12-19)

`scripts/maintenance/thermal_guard.sh` 에 반영했습니다.

| | 반영된 것 | 상태 |
|---|---|---|
| ☑ | BMC 온도 채택 전 `chassis power status == on` 확인 | 완료 (판본 가 대응) |
| ☑ | 연속 표본 30분 불변 시 **경보 + "온도 미상" 전환 + 부하 상승 금지** | 완료 (판본 나 대응) |
| ☑ | 적용 범위를 **BMC 계열(`BMC_SRC`)로 한정** | 완료 — `coretemp` 는 래치 기구가 없습니다 |
| ☑ | 1차 데이터 무필터 기록 + `bmc_latched_n`·`bmc_latched` 별도 열 | 완료 (2026-11-27 합의) |

> ★ 첫 구현에서 전 노드에 적용하고 창을 10분으로 두어 **node1·node5 를 래치로
> 오판**했고, 1차 데이터를 `nan` 으로 덮어썼습니다. 셋 다 수정했습니다.
> 상세: [failure-types.md](failure-types.md) 유형 1 자가 실패 기록.

---

## C-2. 노드 기동 — 순서·간격 고정

**순서: node2 → node3 → (30분) → node4 → (30분) → node5(이미 ON)**
PUE 부하는 **C-5 에서 마지막**에 겁니다.

| 단계 | 대상 | 간격 | 각 단계 확인 항목 |
|---|---|---|---|
| C-2-1 | **node2** 전원 투입 | — | SSH 응답 · `kubectl get node node2` Ready · `coretemp` 읽힘 · CPU 온도가 냉각수+25 °C 이내 |
| C-2-2 | **node3** 전원 투입 | node2 Ready 후 즉시 | 위와 동일 **+ ★ BMC 래치 해소 확인 (C-1-d)** |
| C-2-3 | **30분 대기** | — | 두 노드 CPU 온도 평탄 · 냉각수 대리 상승폭 **+3 °C 이내** |
| C-2-4 | **node4** 전원 투입 | 30분 경과 후 | Ready · **BMC CPU 온도 읽힘** (`k10temp` 미적재 확인) · 2회 표본 변동 확인 |
| C-2-5 | **30분 대기** | — | 냉각수 대리 상승폭 **+3 °C 이내** · node4 CPU < 85 °C |
| C-2-6 | node5 | 이미 ON | 평시 온도 기록 (아래 C-2-7) |
| C-2-7 | **★ node5 임계 조정** | — | 벤더 non-critical 이 **89 °C** 이므로, 평시 온도를 확인한 뒤 사다리를 조정 |

### ★★ C-2-x. 각 노드 기동 직후 — **반출을 먼저 합니다** (부하 투입 전)

노드가 Ready 가 되면 **온도 확인 다음, 다음 노드로 넘어가기 전에** 아래 둘을
수행합니다. 둘 다 조회만 하므로 부하를 만들지 않습니다.

| # | 작업 | 명령 | 왜 먼저인가 |
|---|---|---|---|
| ① | **journal 반출** | `ssh node<N> 'journalctl -o short-iso --no-pager \| gzip -6' > /home/archive/20261219-tranche2/journal/node<N>-journal-<범위>.log.gz` | **2026-12-10~11 냉각 실패 당시의 OS 로그**가 여기에만 있습니다. 영속 저장이 꺼져 있거나 재부팅으로 회전하면 **소실**됩니다 |
| ② | **시험환경 증적 수집** | `./scripts/maintenance/collect_evidence.sh node<N>` | 현재 `node2-evidence.txt`~`node4-evidence.txt` 는 호스트 항목이 "전원 차단 중" 으로 비어 있습니다. 같은 명령으로 다시 돌리면 채워집니다 |

| | 확인 | 정상 |
|---|---|---|
| □ | journal gz 가 생성되고 `gzip -t` 통과 | 행 수를 기록 |
| □ | **12-10~11 구간이 실제로 들어 있는지** | `zcat ... \| grep -c '^2026-12-1[01]'` 가 0 이 아닐 것 |
| □ | `node<N>-evidence.txt` 에 "전원 차단 중" 문구가 사라졌는지 | 호스트 항목 채워짐 |
| □ | 증적 파일 수집 후 `SHA256SUMS` 재생성 | `/home/archive/20261219-evidence/` |

> ★ journal 이 12-10~11 을 담고 있지 않으면 **그 사실 자체를 기록**하십시오
> (영속 저장 미설정 근거). BMC SEL 은 전 노드분이 이미 반출되어 있으므로
> 사건 시각 재구성은 SEL 로 가능합니다 — 단 **노드별 시각 기준이 다릅니다**
> ([20261218-bmc-clock-normalization.md](20261218-bmc-clock-normalization.md)).

### ★ 중단 조건 (C-2 전 구간)

| 조건 | 조치 |
|---|---|
| 냉각수 대리지표가 **한 단계에서 +3 °C 초과 상승** | 다음 노드를 올리지 말고 **30분 추가 관측** |
| 냉각수 대리지표 **40 °C 초과** | **기동 중단**. 올린 노드를 역순으로 내립니다 |
| 어느 노드든 CPU **82 °C 도달** (node4 는 89) | **기동 중단** |
| BMC 온도가 래치로 판정됨 | 그 노드는 **부하 대상에서 제외**, 기동은 계속 가능 |
| `coretemp` 미적재 (node4 외) | 그 노드 **부하 금지** — 온도 감시 불가 |

---

## C-3. 열 사다리 — **노드별 분리본**

★ 2026-12-18 실측으로 확정: **`CPU_TEMP + DTS = 90`** 이 node1·node3 모두에서 성립.
Intel 계열의 **Tjmax = 90 °C** 가 확인되었습니다. 85/88 은 Tjmax 까지 2 °C 를 남깁니다.

### C-3-a. node1 · node2 · node3 — Intel `coretemp`

| 단계 | 임계 | 조치 |
|---|---|---|
| 경고 | **82 °C** | Slack 통보. 부하 상승 중지 |
| PUE 부하 정지 | **85 °C** | `kubectl scale deploy pue-gpu-load --replicas=0` |
| 전원 차단 | **88 °C** | 해당 노드 `shutdown -h now` |
| (참조) Tjmax | 90 °C | `coretemp` crit — 여기 닿으면 이미 스로틀 중 |

판정값: **CPU Package 최대값** (코어 최대 아님). 2분 간격, 16:20~17:40 KST 는 60초.

### C-3-b. node4 — AMD EPYC 9254, **BMC 경유** (★ `coretemp` 없음)

| 단계 | 임계 | 조치 |
|---|---|---|
| 경고 | **89 °C** | Slack 통보. 부하 상승 중지 |
| PUE 부하 정지 | **92 °C** | `pue-gpu-load --replicas=0` |
| 전원 차단 | **95 °C** | node4 `shutdown -h now` |
| (참조) 벤더 임계 | non-critical **95** / critical **98** | 2026-12-10 에 **98 °C 에서 7시간 23분** |

판정값: `CPU0_TEMP` / `CPU1_TEMP` 중 **최대값 + 1 °C 보정**.
**★ 전원 상태 확인과 래치 탐지를 통과한 값만 씁니다 (C-1-d).**

> node4 를 GPU 60 °C 대리지표로 보호하려던 기존 설계는 **작동하지 않습니다.**
> 12-10 당시 CPU 가 98 °C 인 동안 GPU 는 64 °C 였습니다 — 대리지표는 발동하지
> 않았을 것입니다. BMC 가 처음부터 진짜 CPU 온도를 갖고 있었습니다.

### C-3-c. node5 — Xeon, ★ **기동 후 조정 필요**

| 단계 | 임계 (잠정) | 조치 |
|---|---|---|
| 경고 | **82 °C** | Slack 통보 |
| PUE 부하 정지 | **85 °C** | (node5 는 PUE 부하 대상 아님 — NPU 부하 정지) |
| 전원 차단 | **88 °C** | node5 `shutdown -h now` |
| (참조) 벤더 임계 | non-critical **89** / critical **90** | **여유가 1 °C 뿐** |

**★ node5 는 벤더 non-critical 이 89 °C 로 다른 노드보다 낮습니다.**
전원 차단선 88 이 벤더 경고선 89 바로 아래에 붙습니다. 기동 후 **평시 온도를
확인한 뒤** 사다리를 조정하십시오.

| | 확인 | 조정 기준 |
|---|---|---|
| □ | 무부하 평시 CPU 온도 | 2026-12-18 실측 **51~54 °C** (냉각수 35, 모니터링 스택만) |
| □ | NPU 부하 투입 후 CPU 온도 | 12-10 이전 실측 **−7 °C 차** (NPU 부하 정지 시) |
| □ | 평시가 70 °C 를 넘으면 | 88 까지 여유 18 °C — **사다리를 낮춰야 합니다** |

### C-3-d. NPU (node5) — 변경 없음

| 조건 | 조치 |
|---|---|
| peak **≥ 90 °C** 즉시 | node5 전원 차단 |
| 6분 평균 **≥ 88 °C** 2회 연속 | node5 전원 차단 |

---

## C-4. 추론 서비스 복구 + 검증 (부하 없음)

| 단계 | 작업 | 확인 |
|---|---|---|
| C-4-1 | Longhorn 볼륨 **6개 전부 `healthy`** 대기 | degraded 가 남아 있으면 **다음으로 가지 않습니다** |
| C-4-2 | `npu-embed` replicas 0→1 | Ready 까지 **약 6분 23초** (artifact 7.5 GiB). 조급하게 재시작하지 마십시오 |
| C-4-3 | Ray `gpu-workers` replicas 0→3 | node2·3·4 에 1개씩 |
| C-4-4 | `serve-deployer` CronJob **suspend 해제** | 커밋 `73cf7f5` 가 반영됩니다. ★ **동작 변화는 없습니다** — ESXi 경로는 호출된 적이 없습니다 (근거 문서 12절) |
| C-4-5 | `serve status` **전 deployment HEALTHY** | Chronos·MOIRAI·AnomalyTransformer 가 STARTING 에서 벗어나야 함 |
| C-4-6 | `self-pred-push` suspend 해제 | `failure_pred_score` 5계열 생성 확인 |
| C-4-7 | ★ **C-2 측정군 실행** (`scripts/maintenance/measure_npu_embed.sh`) | **부하 발생기 OFF 기준선** 확보 |
| C-4-8 | **30분 안정 확인** | 온도 평탄 · Serve 응답 **< 5.0초** |
| C-4-9 | `inference-watchdog` replicas 0→1 | ★ **Serve 가 3/3 으로 올라온 뒤에** 켭니다 |

> ★ C-4-9 를 앞당기지 마십시오. 2/3 상태에서 켜면 응답이 5초를 넘겨
> `pue-gpu-load` 가 0 으로 내려가고 **자동 복구되지 않습니다.**

---

## C-5. PUE 부하 단계 투입 — **설비 회신 수령 후에만**

| 단계 | target | 대기 | ★ 측정·판정 |
|---|---|---|---|
| C-5-1 | **30%** | 30분 | **노드별 부하 상태 CPU−냉각수 offset 측정** → 85% 예상값 외삽 |
| C-5-2 | 판정 | — | **예상 CPU > 80 °C 이면 85% 로 올리지 말고 50% 에서 멈춥니다** |
| C-5-3 | **50%** | 30분 | offset 재측정. 30% 외삽과 비교 |
| C-5-4 | **85%** | — | `MAX_TARGET_UTIL = 85` 가 상한. 그 이상은 코드 수정 없이는 불가 |

```bash
kubectl -n failure-prediction set env deploy/pue-gpu-load TARGET_GPU_UTIL=30
kubectl -n failure-prediction scale deploy pue-gpu-load --replicas=1
```

- 부하 대상은 **node2·3·4 3대**입니다. node1 은 `INCLUDE_HEAD_NODE=0` 으로 제외
  (control-plane 보호). `NODE_TDP["node1"]` 항목은 **아무 효과가 없습니다** (유형 9)
- 각 단계에서 **냉각수 대리지표 상승폭을 기록**하십시오. 구간이 달라지면 이전
  구간 데이터와 이어 붙일 수 없습니다

---

## C-6. NPU 부하 복구 + 24시간 관측

| 단계 | 작업 | 확인 |
|---|---|---|
| C-6-1 | `npu-load-generator` replicas 0→1 | `INTERVAL_SEC` **현행 0.4 유지** (상향 금지 — PUE 측정 부하와 상충) |
| C-6-2 | ★ **C-2 측정군 재실행 (발생기 ON)** | 동시 5건 중 **3건 이상 3초 이내 / 2건 이하 → 구조적 한계**. ★ 사전 등록 예측은 **2건(구조적 한계)** 입니다 — 근거 문서 13절 |
| C-6-3 | `npu-embed` 큐 지연 추이 | `THROTTLE_LATENCY_SEC=5.0` 의 실제 억제 진입 수준 |
| C-6-4 | **24시간 이상 연속 관측** | node1~node5 `model_ok` 가용률 비교 |
| C-6-5 | 나머지 CronJob suspend 해제 판단 | `ce-simulator`·`esxi-*`·`retrain-xgboost` 는 **계속 suspend 권장** |

판정 기준과 구조적 한계 시의 3안은
[20261218-xgboost-nonoperation.md](20261218-xgboost-nonoperation.md) §11 결과 6 에
**측정 전에 고정**해 두었습니다.

---

## 중단 시 복구 절차

### 부하 단계에서 중단 (C-5 이후)

```bash
kubectl -n failure-prediction scale deploy pue-gpu-load --replicas=0
kubectl -n failure-prediction scale deploy npu-load-generator --replicas=0
# 온도 하강 확인 후 원인 규명. 같은 target 으로 재투입하지 마십시오.
```

### 기동 단계에서 중단 (C-2)

**올린 역순으로 내립니다.** node4 → node3 → node2.
각 노드는 `shutdown -h now` 를 먼저 시도하고, 응답이 없을 때만 IPMI 강제 차단.

```bash
# 정상 종료 대기는 넉넉히 — 60초는 부족합니다 (기존 확인)
ssh node<N> 'shutdown -h now'; sleep 180
ipmitool ... chassis power status       # off 확인 후에만 다음 노드
```

### 전원 차단이 자동으로 발동한 경우

1. **자동 조치를 끄지 마십시오.** 11/30 에 자동 조치가 막았고 11/25 에는 사람이 놓쳤습니다
2. 어느 임계에서 발동했는지 `/home/backup/thermal-20261211/thermal-guard.tsv` 와
   `journalctl -t thermal-guard` 로 확인 (`bmc_latched` 열에 래치 의심 노드가, `bmc_latched_n` 에 그 개수가 기록됩니다.
   ★ 00:35 UTC 이전 행은 17열 판본이라 마지막 열 이름이 `stale` 입니다)
3. **센서 래치(유형 1)에 의한 오발동 가능성을 먼저 배제**하십시오 — 발동 직전 표본이
   계속 동일했는지 확인
4. 냉각 평형 회복 전에는 재기동하지 않습니다 (C-1-b)

---

## 부록 A. BMC 시계 — ★ 재가동 전에 통일 권장

별도 문서: [20261218-bmc-clock-normalization.md](20261218-bmc-clock-normalization.md)

| 노드 | BMC 시계 (2026-12-18 23:54 UTC 대조) | 판정 |
|---|---|---|
| node1 | **UTC − 4** | ★ **오설정** — 12월에 EDT. 호스트는 EST(−5) |
| node2 | UTC (−12초) | 정상 |
| node3 | UTC (−13초) | 정상 |
| node4 | **UTC − 5** | 호스트 `America/New_York` 와 일치 |
| node5 | UTC (+5초) | 정상 |

**기동 전에 통일해 두면 사건 시각 대조가 쉬워집니다.** 다만 **SEL 은 통일 전에
반드시 반출**하십시오 — 시계를 바꾸면 이후 기록의 해석 기준이 달라집니다.

## 부록 B. 이 절차서가 전제하는 확정 사실

| 사실 | 근거 |
|---|---|
| `CPU = 냉각수 대리 + 24 °C` (자기 발열 ≈ 0 조건) | 35~63 °C 4개 표본에서 정확히 성립 |
| Intel Tjmax = 90 °C | `CPU_TEMP + DTS = 90` (node1·node3) |
| node4 는 센서 사각지대가 **아님** | BMC SEL 이 CPU0 Upper Critical 을 기록 |
| 12-11 복구는 **외부 2단계 변화** | −54 °C/h → 244분 표류 → −22 °C/h |
| 2차 변화는 상승 개시 **23시간 58분 후** | 사람의 수동 조작으로 2분 오차는 불가 |
| PUE 부하 대상은 **3대** (node2·3·4) | `pue_gpu_load.py:655` `INCLUDE_HEAD_NODE=0` |
