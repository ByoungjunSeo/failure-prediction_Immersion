# 외부 관측·자동조치 감시자 설계안 (250.103)

작성 2026-11-26 · 상태: **설계안, 미구현** · 승인 후 구현

## 왜 재설계하는가

2026-11-25 에 같은 결함이 두 번 나타났습니다.

| | 무엇이 실패했나 |
|---|---|
| 캡처 루프 | **node1 에서 돌렸고 node1 이 종료 대상이었습니다.** 09:10 전원 차단과 동시에 캡처도 죽어, 1차 때 없던 고해상도 데이터를 또 얻지 못했습니다 |
| 사전승인 조치 | node1 43 °C(08:50)·NPU ambient 40 °C(07:50) 조건이 충족됐으나 **조치가 실행되지 않았습니다.** 감시 주체가 다른 작업(journald 적용) 중이었습니다 |

**공통 원인: 감시가 감시 대상 안에 있었고, 조치가 사람/에이전트의 주기적 확인에 의존했습니다.**

→ 원칙 두 가지:
1. **관측점은 관측 대상 밖에 둔다.** node5 도 안전하지 않습니다 — 1차(11/25 04:35)에서 node5 가 **가장 먼저** 꺼졌습니다.
2. **조건 충족 시 조치까지 자동화한다.** 사전 승인된 범위 안에서만, 전부 로그를 남기고.

---

## 1. 배치 위치와 접근 경로 (3-d 확인 결과)

### 250.103 의 상태

```
ping 10.100.250.103        → 응답 0.37ms (도달 가능)
ssh root@10.100.250.103    → Permission denied (publickey,password)
```

**node1 에서 250.103 으로 SSH 할 수 없습니다.** 따라서 제가 설치할 수 없고,
이 문서의 설치 절차를 운영자가 250.103 에서 직접 실행해야 합니다.

### 채널 4개 — 견고한 순서대로

| # | 채널 | 대상 | 의존성 | 노드 꺼져도? |
|---|---|---|---|---|
| **1** | **IPMI/BMC** `10.100.231.130~134` | 섀시 온도·전력·전원상태·SEL | **없음** (BMC 전용 전원) | **동작함** |
| 2 | SSH `10.100.230.130~134` | node1 유휴 GPU 온도, node5 PE별 온도(sysfs) | 해당 노드 OS | 불가 |
| 3 | Grafana NodePort `:31618` | Prometheus 전체 쿼리 (datasource proxy) | 클러스터 | 불가 |
| 4 | kube-apiserver `10.100.230.130:6443` | **조치 실행** | node1(control-plane) | 불가 |

**채널 1이 핵심입니다.** BMC 는 노드 전원과 무관하게 살아 있으므로, 전원이 차단되는
순간에도 끊기지 않습니다. 이번에 잃은 데이터가 정확히 이 구간입니다.

### BMC 가 제공하는 온도 (실측, 2026-11-26)

```
node1:  REAR_TEMP 39 | DIMMG0~3 35~36 | CPU0 52 CPU1 58 | CPU0_DTS 38 CPU1_DTS 32
        PCH 41 | 10GLAN 34 | M2_0_MB 39 M2_1_MB 32 | PSU1_HOTSPOT 33
node5:  CPU0 69 CPU1 68 | DIMMG0~3 35~36 | CPU0_DTS 22 CPU1_DTS 23
        SLOT3/7/8/9_GPU_TEMP → "No Reading" (ns)
```

- **`REAR_TEMP`** 와 **`DIMMG*_TEMP`** 가 냉각수 상태의 대리지표 후보입니다
  (발열이 작은 부품이므로 부하 영향이 작습니다).
- `SLOT*_GPU_TEMP` 는 판독되지 않습니다 → GPU/NPU 온도는 채널 2·3 이 필요합니다.

> ★ **BMC 센서는 현재 Prometheus 에 수집되지 않습니다.** 과거 이력이 없어
> REAR_TEMP 가 1차·2차 사건에서 어떻게 움직였는지 소급 확인이 불가능합니다.
> 이 감시자가 기록을 시작하는 것이 곧 그 공백을 메우는 일입니다.

### ⚠ 검증 필요 — 운영자가 250.103 에서 확인해야 하는 것

이 설계는 아래를 가정합니다. **구현 전에 확인해 주십시오.**

```bash
# (1) kubectl 접근
kubectl --server=https://10.100.230.130:6443 get nodes       # 또는 기존 kubeconfig
# (2) IPMI 자격증명이 250.103 에 있는가
ls -l ~/.ipmi_creds && grep -c IPMI_PASS ~/.ipmi_creds
# (3) 노드 SSH 키
for n in 10.100.230.130 10.100.230.134; do ssh -o BatchMode=yes $n hostname; done
# (4) Grafana 도달
curl -s -o /dev/null -w '%{http_code}\n' http://10.100.230.130:31618/api/health
# (5) Slack webhook 직접 발송 가능한가 (외부 인터넷)
#     → 불가하면 알림은 Alertmanager 경유만 가능하고, 클러스터 다운 시 알림이 없습니다
```

---

## 2. 감시 루프 구조

```
250.103
└── thermal-watcher.service (systemd)
    ├── [30초 주기] 채널 1 — IPMI 5노드
    │     chassis power status / dcmi power reading / sdr type Temperature
    │     → capture/ipmi_YYYYMMDD.tsv   (한 줄 = 한 시점, TSV)
    ├── [60초 주기] 채널 2 — SSH
    │     node1: nvidia-smi 유휴 GPU 온도
    │     node5: /sys/class/hwmon/hwmon*/temp1..12_input  (PEAK·PE0~7·MEM·AMBIENT)
    │     → capture/node_YYYYMMDD.tsv
    ├── [60초 주기] 채널 3 — Grafana proxy
    │     DCGM 온도/전력/util, furiosa_*, pue:* 기록규칙, thermal_slowdown
    │     → capture/prom_YYYYMMDD.jsonl
    ├── [이벤트] SEL 변화 감지
    │     마지막 엔트리 ID 를 기억하고 새 엔트리가 생기면 전문 기록 + 알림
    │     → capture/sel_YYYYMMDD.log
    └── [조건 평가] → 자동 조치 (3절)
          → action_YYYYMMDD.log  (조건·근거값·명령·결과·소요시간)
```

**설계 원칙**

- 각 채널은 **독립 실패**합니다. 채널 3·4 가 죽어도 1·2 는 계속 기록합니다.
- 기록은 **250.103 로컬 디스크**에 TSV/JSONL 로 append. 클러스터 전원과 무관.
- 모든 외부 호출에 `timeout` 을 걸어 한 채널의 지연이 루프를 멈추지 않게 합니다.
- IPMI 비밀번호는 `IPMI_PASSWORD` 환경변수로만 전달 (`-E`). **명령 문자열에 넣지 않습니다** — 2026-11-19 유출 사례 참조.
- 로그 파일은 `umask 077`.

---

## 3. 자동 조치 — 사전 승인된 범위만

### 조치 사다리 (GPU 측)

| 단계 | 발동 조건 | 조치 | 되돌리기 |
|---|---|---|---|
| G1 | node1 유휴 GPU **> 41 °C** 가 **5분 지속** | `TARGET_GPU_UTIL=50` | env 복원 |
| G2 | node1 유휴 GPU **> 43 °C** 가 **3분 지속** | `TARGET_GPU_UTIL=30` | env 복원 |
| G3 | node1 유휴 GPU **> 44.5 °C** (즉시) | `pue-gpu-load` **replicas=0** | `replicas=1` |

근거: 1차 차단은 node1 **45 °C**, 2차 수동종료 직전 **44 °C** 였습니다.
G3 를 44.5 °C 에 두어 인터록 발동선 바로 앞에서 멈춥니다.

### 조치 사다리 (NPU 측)

| 단계 | 발동 조건 | 조치 | 되돌리기 |
|---|---|---|---|
| N1 | NPU **ambient > 40 °C** 가 3분 지속 | `furiosa-smi governor -p powersave` | `-p performance` |
| N2 | NPU **peak > 88 °C** 가 3분 지속 | 동일 (N1 과 동일 조치) | 동일 |
| N3 | N1·N2 적용 후에도 ambient **> 43 °C** | `npu-load-generator` `INTERVAL_SEC=0.4` | `0.2` |

`peak > 85 °C` 는 **발동 조건으로 쓰지 않습니다** — 평시 0.24% 비율로 발생하는
정상 스파이크입니다 (역대 최고 88.96 °C, `NpuTempCritical` 실제 발화 0건).

### 이중 대리지표 교차 검증 (오탐 억제)

```
node1 유휴 GPU ↑  AND  NPU ambient ↑   →  냉각 계통 문제. 조치 발동
node1 유휴 GPU ↑  AND  NPU ambient 평탄 →  국소 또는 센서 이상. 조치 보류 + 알림만
둘 다 평탄 AND  GPU peak 만 ↑           →  부하 증가. 정상. 조치 없음
node1 전력 stddev == 0 (30m)            →  래치 의심. 그 노드의 온도 경보 inhibit
```

**단일 지표 임계로는 이번 사건을 잡지 못했다는 것이 이미 입증됐습니다**
(냉각수 32→45 °C 상승 중 발화한 경보는 node4 10분짜리 warning 1건 +
죽은 node2 의 래치값에 의한 140분 거짓양성 1건).

### ★ 추가 감지 — 냉각 조건 계단 변화 (조치 없음, 기록·알림만)

2026-11-27 분석에서 **액침 냉각 조건이 5.5개월간 4회 계단형으로 바뀌었고
기록이 어디에도 없다**는 것이 확인되었습니다(10-13 / 10-28 / 11-06 / 11-26,
전부 15~16시 KST, IT 부하 불변). 계절·외기 효과는 배제되었습니다.

**설비에 접근하지 않고도 클러스터 쪽에서 감지할 수 있습니다.**

```promql
# 냉각 대리지표의 계단 변화 — 30분 평균 vs 6시간 평균의 괴리
#   두 지표가 같은 방향으로 1.5°C 이상 벌어지면 냉각 조건이 바뀐 것
( avg_over_time(max(DCGM_FI_DEV_GPU_TEMP{Hostname="node1"})[30m:1m])
  - avg_over_time(max(DCGM_FI_DEV_GPU_TEMP{Hostname="node1"})[6h:1m]) )

( avg_over_time(max(furiosa_npu_hw_temperature{label="ambient"})[30m:1m])
  - avg_over_time(max(furiosa_npu_hw_temperature{label="ambient"})[6h:1m]) )
```

판정 규칙 (이중 대리지표 교차 검증과 동일한 구조):

| node1 괴리 | ambient 괴리 | 판정 | 동작 |
|---|---|---|---|
| ≥ \|1.5\| | 같은 방향 ≥ \|1.0\| | **냉각 조건 변경** | 기록 + 알림 |
| ≥ \|1.5\| | 반대 방향 또는 ~0 | 국소·센서 이상 | 기록만 |
| ~0 | ≥ \|1.5\| | node5 국소 이상 | 기록만 |

- **자동 조치는 하지 않습니다.** 설정 변경은 정당한 운영 행위일 수 있습니다.
  기록되지 않는 것이 문제이지 변경 자체가 문제가 아닙니다

#### ★ 알림 내용 — "무엇이 바뀌었는지" 추정치를 담습니다

사후에 설비 기록과 대조할 수 있어야 하므로, 발화 시 아래를 함께 보냅니다.

```
[냉각 조건 변경 감지]  2026-MM-DD HH:MM UTC (= HH:MM KST)

 대리지표 변화
   node1 유휴 GPU   32 °C → 34 °C   (+2.0)
   NPU ambient      31 °C → 33 °C   (+2.0)
   두 지표 동일 방향 → 냉각 조건 변경으로 판정

 추정 전환 구간
   시작  HH:MM UTC   (6시간 평균에서 벗어나기 시작한 시각)
   완료  HH:MM UTC   (30분 평균이 다시 평탄해진 시각)
   소요  NN 분        (과거 4회: 20~90분)

 IT 부하 (변경 아님을 확인)
   GPU 합계  583 W → 581 W   (−2 W)
   NPU       152 W → 152 W
   → 부하 기여는 < 0.20 °C/100 W 이므로 이 온도 변화를 설명하지 못함

 조치 없음. 설비 측 작업 기록과 대조 필요.
 참고: 과거 전환 4회 — 10-13 / 10-28 / 11-06 / 11-26 (전부 15~16시 KST)
```

산출 방법:

| 항목 | 산출 |
|---|---|
| 전/후 값 | 6시간 평균(전) vs 30분 평균(후), 소수 1자리 |
| 전환 시작 | 괴리가 0.5 °C 를 처음 넘은 시각 (1분 해상도로 역탐색) |
| 전환 완료 | 30분 이동 표준편차가 다시 0 이 된 시각 |
| IT 부하 전/후 | 같은 두 창에서의 `pue:gpu_power_watts:raw` 및 NPU 전력 평균 |

- 기록 내용은 알림과 동일하게 파일로도 남깁니다 (설비 회신까지 수 주 걸릴 수
  있으므로 Slack 이력에만 의존하지 않습니다)
- 1.5 °C 임계 근거: 관측된 4회 전환의 변화량이 1~2 °C 이고, 센서 분해능은
  1 °C, 부하 기여는 < 0.20 °C/100 W 이므로 부하로 오탐될 여지가 없습니다
- 전환 소요시간은 20~90분이므로 30분 창이 적절합니다

→ 이 감지는 **시험 공지 체계(우선순위 13번)의 "설비 조작 기록" 부분**을
  설비 접근 없이 구현하는 수단입니다. 기록 없는 변경이 다섯 번째로 반복된
  사례이므로 ⓓ 경보 설계의 정식 항목으로 포함합니다.
  상세: [칠러 설정온도 상향 시험 3-C-5](20261125-chiller-setpoint-test.md)

### 안전장치

- **조치는 단계마다 1회만.** 같은 단계를 반복 적용하지 않습니다 (플래핑 방지)
- **자동 복구 없음.** 온도가 내려가도 스스로 되돌리지 않습니다 — 사람이 확인 후 복원.
  (inference-watchdog 의 `no auto-restart` 와 같은 원칙)
- **쿨다운 10분.** 연속 단계 상승 사이 최소 간격
- **드라이런 모드 필수.** `--dry-run` 으로 조건 평가만 하고 조치는 로그에만 기록.
  최초 가동은 반드시 `--dry-run` 으로 24시간 관찰
- **채널 4(API) 불가 시**: 조치를 시도하지 않고 **그 사실을 로그·알림에 남깁니다.**
  node1 이 꺼져 있으면 어떤 조치도 불가능합니다 — 이 한계를 숨기지 않습니다

### 필요한 RBAC — 기존 Role 로 충분합니다

`pue-web-role` 이 이미 필요한 권한을 갖고 있습니다:

```
configmaps            get, patch          ← TARGET_GPU_UTIL
deployments           get, patch          ← env 변경
deployments/scale     get, patch          ← replicas 0
```

NPU governor 는 `pods/exec create` 가 추가로 필요합니다 (`registry-gc` Role 에 선례 있음).
**전용 ServiceAccount `thermal-watcher` 를 만들어 위 권한만 부여**하고, 그 토큰을
250.103 의 kubeconfig 에 넣는 것을 권합니다 — 관리자 kubeconfig 를 외부 호스트에
두지 않기 위해섭니다.

---

## 4. 전원 차단 재발 시 확보되는 데이터

이번에 못 얻은 것이 다음에는 남습니다.

| 데이터 | 1차·2차 | 이 설계 적용 후 |
|---|---|---|
| 차단 직전 30초 해상도 섀시 온도·전력 | **없음** | IPMI, 끊기지 않음 |
| 차단 순간의 SEL | 사후 조회만 | 실시간 감지 + 전문 기록 |
| GPU/NPU 온도 (차단 직전) | 10분 해상도 Prometheus | 60초 해상도 로컬 사본 |
| PE별 온도 | 없음 | 60초 해상도 |
| 차단 시각 (노드별) | BMC 시계 편차로 node4 미확정 | 250.103 단일 시계로 기록 |
| 조치 이력 | 없음 | `action_*.log` |

**BMC 시계 편차 문제도 해소됩니다** — 모든 기록이 250.103 의 단일 시계를
기준으로 찍히므로, node4 차단 시각 미확정 같은 결손이 생기지 않습니다.

---

## 5. 구현·배포 절차 (운영자 실행)

```bash
# 1단계: 1절의 검증 5개를 먼저 수행
# 2단계: 전용 SA 생성 (클러스터 측, node1 에서)
#        → 승인 시 manifest 를 별도 제출합니다
# 3단계: 250.103 에 설치
sudo mkdir -p /opt/thermal-watcher/capture
sudo install -m 700 thermal-watcher.sh /opt/thermal-watcher/
sudo install -m 600 watcher.env /opt/thermal-watcher/      # IPMI·kubeconfig 경로
sudo systemctl enable --now thermal-watcher
# 4단계: 최초 24시간은 --dry-run. 조건 평가 로그만 확인
# 5단계: 드라이런 결과 검토 후 자동 조치 활성화
```

## 6. 미해결 / 한계

- **node1(control-plane)이 꺼지면 자동 조치가 불가능합니다.** 관측만 계속됩니다.
  control-plane 다중화는 별도 과제입니다.
- **칠러·CDU 자체는 여전히 계측되지 않습니다.** BMC 는 섀시 온도까지만 보여줍니다.
  시험 조건(칠러 설정값)은 수동 입력으로라도 기록해야 합니다 (별도 제안).
- **250.103 에서 Slack 직접 발송이 가능한지 미확인.** 불가하면 클러스터가 꺼진
  동안에는 알림이 나가지 않습니다 — 그때가 가장 알림이 필요한 때입니다.
- BMC 센서를 Prometheus 로도 넣으려면 `ipmi_exporter` 가 필요합니다. 다만
  그것을 클러스터 안에 두면 같은 결함이 재발하므로, **250.103 에 두고
  Prometheus 가 스크랩**하는 구조가 맞습니다.

## 관련 문서

- [칠러 설정온도 상향 시험](20261125-chiller-setpoint-test.md)
- [node2 GPU 탈락 + NPU 고장 이력](20261116-node2-gpu-failure.md)
