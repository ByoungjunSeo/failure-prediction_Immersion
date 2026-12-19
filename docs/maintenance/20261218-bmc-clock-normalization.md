# BMC 시계 / 호스트 timezone 통일 절차

작성 2026-12-18 · 대상 node1~node5 BMC + 호스트
관련 [failure-types.md](failure-types.md) 유형 7 (조회 아티팩트) ·
[20261218-restart-procedure.md](20261218-restart-procedure.md) 부록 A

> **왜 필요한가:** node4 의 CPU 차단 시각이 오래 "미확정" 으로 남아 있었던 원인이
> **BMC 시각 기준 차이**였습니다. SEL 타임스탬프를 그대로 비교하면 **최대 5시간**
> 어긋납니다. 사건 재구성이 매번 어긋나므로 통일해 둡니다.

---

## 1. 현재 상태 (2026-12-18 23:54 UTC 대조, 실측)

| 노드 | BMC `sel time get` | 기준 | 판정 |
|---|---|---|---|
| node1 | 12/18/2026 **19:54:13** | **UTC − 4** | ★ **오설정** |
| node2 | 12/18/2026 23:53:59 | UTC (−12초) | 정상 |
| node3 | 12/18/2026 23:53:58 | UTC (−13초) | 정상 |
| node4 | 12/18/2026 **18:54:15** | **UTC − 5** | 일관 (호스트와 동일) |
| node5 | 12/18/2026 23:54:16 | UTC (+5초) | 정상 |

### ★ node1 이 왜 오설정인가

| | |
|---|---|
| node1 **호스트** | `America/New_York` → 12월은 **EST = UTC−5** |
| node1 **BMC** | **UTC−4 = EDT** |

**12월에 EDT 를 쓰고 있습니다.** BMC 는 일광절약시간을 자동으로 따라가지 않으므로,
**EDT 기간(~2026-11-01)에 한 번 맞춰 놓고 그대로 둔 것**으로 보입니다.
호스트와도 1시간 어긋나 있습니다.

### 호스트 timezone

| 노드 | timezone | NTP | 확인 |
|---|---|---|---|
| node1 | `America/New_York` (EST, −0500) | active, synchronized | **확인** (실측) |
| node2 | — | — | **미확인** (전원 차단) |
| node3 | — | — | **미확인** (전원 차단) |
| node4 | — | — | **미확인** (전원 차단) |
| node5 | `Etc/UTC` (UTC, +0000) | active, synchronized | **확인** (실측) |

node2~4 는 전원이 꺼져 있어 확인할 수 없습니다. **추정하지 않습니다** —
기동 후 `timedatectl` 로 확인하십시오.

---

## 2. ★ 순서 — SEL 반출이 **먼저**입니다

**시계를 바꾸면 그 이후 기록의 해석 기준이 달라집니다.** 기존 SEL 을 지금 기준으로
해석해 둔 분석(12-10~11 사건 재구성 등)과 섞이면 되돌릴 수 없습니다.

| 순서 | 작업 | 상태 |
|---|---|---|
| 1 | **전 노드 SEL 반출** | ★ **완료** — `/home/archive/20261218-tranche1/bmc-sel/node{1..5}-sel.txt` |
| 2 | 반출본에 **현재 기준을 기록** | ★ **완료** — 꾸러미 `00-README.md` §3 |
| 3 | 시계 통일 | **미실시** (아래 3절) |
| 4 | 통일 후 SEL 재반출 (기준선) | 미실시 |

> 1·2 가 끝나 있으므로 **지금 3을 진행해도 과거 기록은 보존됩니다.**

---

## 3. BMC 시계 통일 절차 — 전 노드 UTC

### 3-a. 권장 기준: **UTC**

| 안 | 장점 | 단점 |
|---|---|---|
| **UTC (권장)** | Prometheus·journal(`date -u`)·k8s CronJob 과 동일 기준. 변환 불필요 | 현장에서 로컬 시각으로 읽을 때 환산 필요 |
| 로컬 (America/New_York) | 현장 가독성 | **DST 때문에 1년에 2번 어긋납니다** — node1 이 지금 그 상태 |

node2·3·5 가 이미 UTC 이므로 **node1·node4 만 바꾸면 통일됩니다.**

### 3-b. 실행 (전원 상태와 무관 — BMC 대기 전력으로 동작)

```bash
set -a; . /root/.ipmi_creds; set +a

for N in node1 node4; do
  case "$N" in node1) IP=10.100.231.130 ;; node4) IP=10.100.231.133 ;; esac
  U="IPMI_USER_${N}"; P="IPMI_PASS_${N}"

  # 변경 전 기록 (반드시 남길 것)
  echo -n "$N before: "
  IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H "$IP" -U "${!U}" -E sel time get

  # UTC 로 설정 — 형식은 MM/DD/YYYY HH:MM:SS
  IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H "$IP" -U "${!U}" -E \
    sel time set "$(date -u '+%m/%d/%Y %H:%M:%S')"

  # 검증
  echo -n "$N after : "
  IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H "$IP" -U "${!U}" -E sel time get
  echo "       UTC: $(date -u '+%m/%d/%Y %H:%M:%S')"
done
```

### 3-c. 검증

| | 확인 | 정상 |
|---|---|---|
| □ | 5노드 `sel time get` 이 UTC 와 **±60초 이내** | 통일 완료 |
| □ | 변경 전후 값을 작업 기록에 남김 | 과거 SEL 재해석의 근거 |
| □ | 통일 후 SEL 재반출 | 새 기준선 |

> ★ `sel time set` 은 SEL **엔트리를 지우지 않습니다.** 기존 엔트리의 타임스탬프도
> 바뀌지 않습니다 — **앞으로 기록될 것만 새 기준을 따릅니다.** 따라서 통일 시각을
> 기록해 두어야 "이 시각 이전은 구 기준, 이후는 UTC" 로 해석할 수 있습니다.

---

## 4. ★ 과거 SEL 해석의 남은 불확실성 — 검증 방법

BMC 가 **고정 오프셋**을 쓴다면 과거 엔트리도 같은 보정으로 해석됩니다.
그러나 **중간에 누군가 시계를 맞춘 적이 있다면 그 시점에 불연속이 생깁니다.**
변경 이력이 남지 않으므로 값만 봐서는 알 수 없습니다.

### 교차 검증 — 독립 타임스탬프와 대조

SEL 의 전원 투입/부팅 이벤트를, **그 이벤트의 독립 기록**과 맞춰 봅니다.

```bash
# 1) SEL 에서 전원 투입 이벤트를 뽑는다
ipmitool ... sel elist | grep -iE 'Power Unit|System Boot|Power On'

# 2) 같은 부팅의 독립 기록
#    (a) 호스트 journal
journalctl --list-boots           # 부팅 시각 (호스트 timezone 기준, UTC 환산)
#    (b) Prometheus — 가장 신뢰도 높음 (UTC 고정)
#        node_boot_time_seconds{instance="10.100.230.13X:9100"}
```

| 결과 | 해석 |
|---|---|
| 차이가 현재 오프셋과 **같음** | 고정 오프셋 — 과거 엔트리도 같은 보정으로 해석 가능 |
| 차이가 **다름** | 그 사이에 시계 변경이 있었음 → **해당 구간은 보정값을 따로 구해야 함** |

> 2026-12-10~11 사건 재구성(node4 CPU 98 °C **7시간 23분**, node5 CPU 약 12시간,
> node1 스로틀 12시간 23분)은 **현재 오프셋 기준**입니다. 위 교차 검증으로
> 고정 오프셋임이 확인되면 그대로 유지되고, 불연속이 발견되면 **그 구간만**
> 재계산하면 됩니다. 사건 자체(임계 초과가 있었다는 사실)는 바뀌지 않습니다.

---

## 5. 호스트 timezone 통일 — 권장 `Etc/UTC`

### 5-a. 영향 점검 (2026-12-18 node1 실측)

| 대상 | 상태 | 영향 |
|---|---|---|
| root crontab | **없음** (`no crontab for root`) | 없음 |
| systemd timer | `logrotate` `mlocate-updatedb` `raid-check` `dnf-makecache` `systemd-tmpfiles-clean` | 실행 시각이 5시간 이동. **전부 무해** |
| k8s CronJob | 항상 **UTC** (timezone 무관) | 없음 |
| 저장소 스크립트 | `TZ=`·`KST`·`America/New_York` 리터럴 **0건** | 없음 |
| 열 감시 스크립트 | `date -u` + `TZ=Asia/Seoul` **명시** | **없음 — 변경에 안전** |
| journal 타임스탬프 | 저장은 UTC, 표시만 로컬 | 표시 형식만 변경 |

**바뀌면 곤란한 것이 발견되지 않았습니다.**

### 5-b. 실행

```bash
# 노드별로 (전원이 켜진 노드에서만)
timedatectl set-timezone Etc/UTC
timedatectl                      # Time zone: Etc/UTC (UTC, +0000) 확인
systemctl list-timers --no-pager # 타이머 다음 실행 시각이 UTC 기준으로 재계산됐는지
```

| | 확인 | 정상 |
|---|---|---|
| □ | `Universal time` 과 `Local time` 이 동일 | 통일 완료 |
| □ | `System clock synchronized: yes` / `NTP service: active` | 유지 |
| □ | `journalctl -n 5` 타임스탬프가 UTC | 표시 확인 |

### 5-c. ★ 권장 시점

**node2·3·4 는 기동 직후**(재가동 절차서 C-2 각 단계에서 Ready 확인 직후)에
`timedatectl` 로 **현재 값을 먼저 확인**하고 통일하십시오.
지금은 전원이 꺼져 있어 확인도 변경도 불가능합니다.

---

## 6. 작업 기록 양식 (변경 시 여기에 추가)

| 일시(UTC) | 대상 | 변경 전 | 변경 후 | 수행자 |
|---|---|---|---|---|
| — | — | — | — | *(미실시)* |
