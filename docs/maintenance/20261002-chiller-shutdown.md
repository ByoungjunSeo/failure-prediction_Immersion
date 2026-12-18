# 2026-10-02 (금) 칠러 분기 작업 — 액침탱크 셧다운/재가동 절차서

> **당일에는 이 문서 하나만 보고 진행합니다.**
> 인쇄해서 체크박스에 표시하며 쓰세요.

---

## 0. 작업 개요

| 항목 | 내용 |
|---|---|
| 일시 | 2026-10-02 (금) 오전 |
| 목적 | DLC 서버 입고에 따른 칠러 분기 작업 |
| 영향 | 해당 칠러가 액침탱크와 연동 → 액침 냉각 중단 → **탱크 내 서버 전체 정상 종료 필요** |
| 대상 | node1 ~ node5 (5대 전부 액침탱크 내부) |
| 서비스 중단 | AI 장애예측 추론, PUE 측정, 모니터링(Grafana/Prometheus) 전면 중단 |
| 사전 백업 | 2026-10-01 수행 (§G 참조) |

### 대상 노드

| 노드 | IP | BMC IP | 역할 | 가속기 |
|---|---|---|---|---|
| node1 | 10.100.230.130 | 10.100.231.130 | control-plane + Ray head | RTX 5060 Ti |
| node2 | 10.100.230.131 | 10.100.231.131 | GPU worker | RTX 5060 Ti |
| node3 | 10.100.230.132 | 10.100.231.132 | GPU worker | RTX 5060 Ti |
| node4 | 10.100.230.133 | 10.100.231.133 | GPU worker | **RTX 5080 (360W)** |
| node5 | 10.100.230.134 | 10.100.231.134 | NPU worker | Furiosa RNGD |

BMC IP는 2026-09-30 `chassis power status` 5/5 성공으로 검증 완료.
**노드마다 BMC 계정/비밀번호가 다릅니다.** 자격증명은 `~/.ipmi_creds`에 노드별로 있습니다.

---

## F. 실행 위치 — ★ 먼저 읽으세요 (2026-09-30 검증 확정)

### 두 호스트

| 호스트 | 정체 | 접속 | 홈 | 용도 |
|---|---|---|---|---|
| **node1** | control-plane (액침탱크 **안**) | `ssh node1` (10.100.230.130) | `/root` | kubectl 작업 전부 |
| **10.100.250.103** | 관리 서버 (액침탱크 **밖**, 서버실 망) | 계정 `mlcommons` | `/home/mlcommons` | BMC/IPMI 전원 조작 |

`10.100.250.103`은 사무실 PC가 아니라 **서버실 망의 리눅스 서버**입니다.
`ipmitool 1.8.18` 설치됨, BMC 망(10.100.231.x) ping **0.25ms**, 5노드 IPMI 조회 전부 성공.

저장소 실제 경로는 **`/home/mlcommons/failure_prediction`** 입니다.
(과거 문서의 `/mlcommons_cm/failure_prediction`은 존재하지 않는 경로 — 부록 참조)

### 단계별 실행 위치 (확정)

| # | 단계 | 실행 위치 | 명령 |
|---|---|---|---|
| 1 | 서버 종료 | **node1** | `./scripts/maintenance/shutdown_all.sh` |
| 2 | 전원 OFF 확인 | **10.100.250.103** | `~/verify_power_standalone.sh --expect-off` |
| 3 | 냉각 작업 | 현장 | SDT 절차 2~8 (§A-3 ~ A-8) |
| 4 | 전원 ON | **10.100.250.103** | `~/verify_power_standalone.sh --power-on` |
| 5 | 클러스터 복구 | **node1** (부팅 후) | `./scripts/maintenance/startup_all.sh --skip-power-on` |
| 6 | PUE 부하 재개 | **node1** | `./scripts/pue/start_99.sh` |

> **왜 나누는가:** 전원이 다 꺼진 상태에서는 node1에서 아무것도 할 수 없으므로
> 전원 인가(4)는 탱크 밖에서 해야 합니다. 반대로 kubectl 작업(5)은 node1에서
> 로컬로 도는 것이 가장 안전합니다(검증된 경로).

### 자격증명

모든 IPMI 명령 전에:
```bash
. ~/.ipmi_creds        # 노드별 IPMI_USER_nodeN / IPMI_PASS_nodeN
```
**노드마다 BMC 계정/비밀번호가 다릅니다.** node1 자격증명으로 node2~5에 붙으면
`Unable to establish IPMI v2 / RMCP+ session` 인증 실패가 납니다.

### 사전 준비 체크

- [x] 10.100.250.103에 `ipmitool` 설치됨 — **확인 완료 (1.8.18)**
- [x] 10.100.250.103 → BMC 망 도달 — **확인 완료 (ping 0.25ms)**
- [x] 10.100.250.103에 `verify_power_standalone.sh` + `~/.ipmi_creds` 복사 — **완료**
- [x] 10.100.250.103에서 5노드 IPMI 조회 — **5/5 성공**
- [x] node1 → node2~5 SSH 키 인증 — **4/4 정상** (Phase E 정상 동작 전제 충족)
- [ ] **`verify_power_standalone.sh`를 최신판으로 다시 복사** (`--power-on` 기능 추가됨)
      ```bash
      scp node1:/home/mlcommons/failure_prediction/scripts/maintenance/verify_power_standalone.sh ~/
      ```
- [x] 10/1 백업 완료 및 무결성 OK 확인 (§G) — **완료 2026-10-01 14:24 KST**
      전량 44G, 무결성 4/4 OK, ULID 15블록/wal/chunks_head 확인, PUE 원복 확인

---

## A. 종료 절차 (10/2 오전)

### A-1. [스크립트 / node1] 서버 전체 종료

```bash
ssh node1
source /root/.ipmi_creds
cd /home/mlcommons/failure_prediction
./scripts/maintenance/shutdown_all.sh
```

**예상 소요: 20~25분** (최악 40분)

대화형으로 각 Phase마다 확인을 묻습니다. 확인 없이 진행하려면 `--yes`.
단 **마지막 node1 종료 확인만은 `--yes`로도 생략되지 않습니다** — `SHUTDOWN`을 타이핑해야 합니다.

| Phase | 내용 | 예상 |
|---|---|---|
| A | 상태 스냅샷 저장 (복원 근거) | ~5초 |
| B | PUE 부하 정지 → GPU 0% 확인 → CronJob 중지 → Serve/앱 정지 | 2~3분 |
| C | 모니터링 정지 → **파드 완전 종료 대기(flush)** → Longhorn detach | 5~12분 |
| D | node5→4→3→2 drain | 3~6분 |
| E | node5→4→3→2 OS 정상 종료 | 3~6분 |
| F | (정상 종료 실패분만) IPMI 강제 차단 — 보통 스킵 | - |
| G | 전원 상태 확인 → node1 종료 예약(+2분) | 2분 |

체크:
- [ ] Phase A 스냅샷 저장 성공 (`/home/backup/shutdown-state-*/state.json`)
      → **실패하면 스크립트가 중단됩니다. 복원 근거가 없으므로 정상 동작입니다.**
- [ ] Phase C에서 Longhorn 볼륨 6개 전부 `detached` 확인
      → detach 안 되면 경고 후 진행 여부를 묻습니다. 가급적 기다리세요.
- [ ] Phase E에서 node2~5 전부 종료됨
- [ ] `SHUTDOWN` 입력 후 node1 종료 예약 확인
      → **취소하려면 즉시 `shutdown -c`** (2분 여유)

### A-2. [스크립트 / 10.100.250.103] 전원 OFF 확정 확인 ★

node1이 꺼진 뒤(약 2분 대기) **10.100.250.103** 에서:

```bash
cd ~ && . ~/.ipmi_creds
~/verify_power_standalone.sh --expect-off
```

- [ ] **5노드 전부 `POWER OFF` 확인** (exit 0)

```
  node1  10.100.231.130   POWER OFF
  node2  10.100.231.131   POWER OFF
  node3  10.100.231.132   POWER OFF
  node4  10.100.231.133   POWER OFF
  node5  10.100.231.134   POWER OFF
```

> ⚠ **이 확인이 끝나기 전에는 A-3으로 넘어가지 마세요.**
> SDT 절차 1번("서버 정상 종료 및 전원 OFF 확인")이 여기서 완결됩니다.

---

### A-3. [수동] 액침 냉각 시스템 정지 + Chiller 정지
- [ ] 액침 냉각 시스템 작동 정지
- [ ] Chiller 작동 정지

### A-4. [수동] 유량 0 확인
- [ ] 액침유 유량 = 0
- [ ] 냉각수 유량 = 0

> ⚠ **0이 아니면 다음 단계로 넘어가지 마세요.**

### A-5. [수동] 액침탱크 PDU OFF
- [ ] 액침탱크 PDU OFF

### A-6. [수동] CDU 산업용 PC 종료
- [ ] CDU 산업용 PC 정상 종료
- [ ] CDU 산업용 PC 전원 OFF

### A-7. [수동] CDU 내 PDU OFF
- [ ] CDU 내 PDU OFF

### A-8. [수동] 냉각수 라인 밸브 CLOSE
- [ ] 냉각수 라인 In 확인
- [ ] 냉각수 라인 Out 확인
- [ ] 밸브 CLOSE

### A-9. 칠러 분기 작업 가능 상태
- [ ] 위 전부 완료 → 칠러 분기 작업 진행

---

## B. 재가동 절차

> ## ⚠ 미확정 — SDT 회신 대기 중
> 아래는 **A의 역순으로 작성한 초안**입니다. SDT(이석주님) 회신을 받아
> 확정한 뒤 사용하세요. 특히 **B-7 안정화 대기 시간**은 SDT 안내값을 따라야 합니다.

### B-1. [수동] 냉각수 라인 밸브 OPEN
- [ ] 밸브 OPEN (In/Out)

### B-2. [수동] CDU 내 PDU ON
- [ ] CDU 내 PDU ON

### B-3. [수동] CDU 산업용 PC 부팅
- [ ] CDU 산업용 PC 전원 ON
- [ ] 정상 부팅 확인

### B-4. [수동] 액침탱크 PDU ON
- [ ] 액침탱크 PDU ON

### B-5. [수동] Chiller 기동
- [ ] Chiller 기동
- [ ] 정상 운전 확인

### B-6. [수동] 액침 냉각 시스템 기동
- [ ] 액침 냉각 시스템 기동

### B-7. [수동] 순환 안정화 확인 ★ 가장 중요

- [ ] 액침유 유량 정상 (> 0)
- [ ] 냉각수 유량 정상 (> 0)
- [ ] 액침유 온도 정상
- [ ] 안정화 대기 — SDT 안내 시간 / **미확인 시 최소 15분**

> ⚠ **이 확인 없이 서버를 켜면 GPU가 과열됩니다.**
> 2026-07 사고 이력: node4(RTX 5080, TDP 360W)는 부하 시 75°C까지 올라가며,
> 냉각이 없으면 TEMP_LIMIT 83°C에 도달해 thermal throttle에 진입합니다.

### B-8. [스크립트 / 10.100.250.103] 노드 전원 ON

> ⚠ **B-7 순환 안정화 확인이 끝난 뒤에만** 실행하세요.

**경로 A (권장) — 스크립트**

```bash
cd ~ && . ~/.ipmi_creds
~/verify_power_standalone.sh --power-on
```

`POWERON` 을 타이핑해야 실행됩니다. node1을 먼저 켜고 부팅(ping/SSH)을 확인한 뒤
node2~5를 켜고, 마지막에 5노드 전원 상태를 출력합니다. **예상 8~12분**

- [ ] `POWERON` 입력 후 node1 부팅 확인
- [ ] node2~5 전원 ON 및 부팅 확인
- [ ] 마지막 상태 출력에서 5노드 전부 `POWER ON`

**경로 A' — 수동 복붙 (스크립트가 없거나 개별 노드만 켤 때)**

노드별로 계정이 다르므로 자격증명 파일을 읽는 방식입니다. 아래를 그대로 칠 수 있습니다.

```bash
cd ~ && . ~/.ipmi_creds

# ── node1 (control-plane) 먼저 ──
N=node1; IP=10.100.231.130
U="IPMI_USER_${N}"; P="IPMI_PASS_${N}"
IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H $IP -U "${!U}" -E chassis power on

# node1 부팅 확인 (ping 응답 → SSH 접속 가능)
until ping -c1 -W2 10.100.230.130 >/dev/null 2>&1; do sleep 10; echo -n .; done; echo " ping OK"
ssh -o ConnectTimeout=5 node1 'uptime'     # SSH 되면 부팅 완료

# ── node2 ──
N=node2; IP=10.100.231.131
U="IPMI_USER_${N}"; P="IPMI_PASS_${N}"
IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H $IP -U "${!U}" -E chassis power on

# ── node3 ──
N=node3; IP=10.100.231.132
U="IPMI_USER_${N}"; P="IPMI_PASS_${N}"
IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H $IP -U "${!U}" -E chassis power on

# ── node4 ──
N=node4; IP=10.100.231.133
U="IPMI_USER_${N}"; P="IPMI_PASS_${N}"
IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H $IP -U "${!U}" -E chassis power on

# ── node5 ──
N=node5; IP=10.100.231.134
U="IPMI_USER_${N}"; P="IPMI_PASS_${N}"
IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H $IP -U "${!U}" -E chassis power on

# ── 부팅 확인 (node2~5) ──
for ip in 10.100.230.131 10.100.230.132 10.100.230.133 10.100.230.134; do
  until ping -c1 -W2 $ip >/dev/null 2>&1; do sleep 10; done; echo "$ip ping OK"
done

# ── 전원 상태 최종 확인 ──
~/verify_power_standalone.sh --expect-on
```

> `IPMI_PASSWORD` 환경변수 + `-E` 를 쓰는 이유: `-P <비밀번호>` 로 넘기면
> ipmitool이 도는 동안 `ps aux` 에 평문으로 보입니다.

- [ ] 5노드 전부 `POWER ON` (`--expect-on` exit 0)

---

### B-8b. [스크립트 / node1] 클러스터 복구

node1 부팅이 끝난 뒤 **node1** 에서:

```bash
ssh node1
cd /home/mlcommons/failure_prediction
./scripts/maintenance/startup_all.sh --skip-power-on
```

**예상 소요: 15~30분**

시작하자마자 **냉각 확인 프롬프트**가 뜹니다. `yes`를 입력해야 진행됩니다
(`--yes`로도 생략 불가, `--skip-cooling-check`를 명시해야만 우회 — 권장하지 않음).

| Phase | 내용 | 예상 |
|---|---|---|
| 0 | 냉각 확인 게이트 | 1분 |
| 1 | **건너뜀** (`--skip-power-on`) — 노드 SSH 도달성만 확인 | ~10초 |
| 2 | 전 노드 Ready + uncordon | 3~5분 |
| 3 | Longhorn → 데이터 STS → 모니터링 (Prometheus WAL 재생) | 5~12분 |
| 4 | Ray 재생성 → 앱 복원 → CronJob suspend 복원 → Serve 복구 | 5~12분 |
| 5 | GPU 온도 idle 확인 | 1분 |
| 6 | PUE 부하 — **기본 OFF 유지** | - |
| 7 | 스냅샷 대조 리포트 | 1분 |

체크:
- [ ] Phase 1: 5노드 SSH OK
- [ ] Phase 2: 5노드 전부 Ready
- [ ] Phase 3: Prometheus 파드 Ready (64GB TSDB WAL 재생에 시간이 걸립니다)
- [ ] Phase 4: Ray gpu-workers 3대가 **node2/3/4**에 배치됨
- [ ] Phase 4: CronJob suspend 상태가 종료 전과 동일
      (`ce-simulator`, `esxi-collector`, `esxi-edac`, `esxi-response` = **suspend 유지**)
- [ ] Phase 5: GPU 온도 idle (node1~3 ≤40°C, node4 ≤45°C)
- [ ] Phase 7: 스냅샷 대조 "차이 없음" 또는 PUE 부하 2건만 차이

### B-9. [수동] PUE 부하 재개

기본값은 부하 OFF입니다. **온도가 안정된 것을 확인한 뒤** 재개하세요.

```bash
ssh node1
cd /home/mlcommons/failure_prediction
./scripts/pue/start_99.sh          # 종료 전과 동일 (TARGET=99, INTERVAL=0.2)
```
또는 `startup_all.sh --restore-load`

- [ ] 부하 재개 후 3분 대기
- [ ] GPU 사용률 90%대 / 총 전력 ~590W 확인
- [ ] GPU 온도 75°C 이하 유지 확인

---

## C. 문제 발생 시

### C-1. 서버가 정상 종료되지 않음
```bash
./scripts/maintenance/shutdown_all.sh --force
```
정상 종료 실패한 노드만 IPMI `chassis power off`로 강제 차단합니다.
`--force` 없이 실행하면 대화형으로 물어봅니다.

### C-2. Longhorn 볼륨이 detach 되지 않음 (Phase C)
- 어떤 볼륨이 남았는지 화면에 출력됩니다.
- 해당 PVC를 쓰는 파드가 남아 있는지 확인: `kubectl get pod -A -o wide | grep <노드>`
- 강제 진행하면 기동 시 **replica rebuild**가 발생합니다(데이터 손실은 아니나 시간 소요).

### C-3. 유량이 0으로 떨어지지 않음
→ **SDT 문의.** 임의 진행 금지.

### C-4. 재가동 후 노드가 안 올라옴
```bash
# [10.100.250.103]
cd ~ && . ~/.ipmi_creds
~/verify_power_standalone.sh                 # 전원 상태 확인
```
- `POWER OFF` 인 노드가 있으면 → `--power-on` 재실행, 또는 §B-8 경로 A'의 해당 노드 블록만 실행
- 전원은 ON인데 SSH가 안 되면 → IPMI SOL 또는 콘솔로 부팅 로그 확인
  ```bash
  N=node3; IP=10.100.231.132
  U="IPMI_USER_${N}"; P="IPMI_PASS_${N}"
  IPMI_PASSWORD="${!P}" ipmitool -I lanplus -H $IP -U "${!U}" -E sol activate
  # 빠져나오기: ~.  (틸드 + 점)
  ```

### C-5. 재가동 후 GPU 온도 비정상
```bash
ssh node1 'kubectl -n failure-prediction scale deploy pue-gpu-load npu-load-generator --replicas=0'
```
- [ ] 즉시 PUE 부하 정지
- [ ] 냉각 재점검 (유량/온도)
- [ ] 정상화 전까지 부하 재개 금지

### C-6. Longhorn 볼륨 손상 의심 → 10/1 백업에서 복원
- **백업 위치: `/home/backup/cluster-snapshot-20261001-0400/`** (전량, 44G)
  → `-quick` 디렉토리에는 Prometheus가 없으니 쓰지 마세요
- 복원 절차: 해당 디렉토리의 `MANIFEST.txt` **[복원 방법]** 항목
- 상세: `docs_immersion/data-retention/backup-procedure.md`, `phase2-setup.md`
- 체크섬 선확인: `cd /home/backup/cluster-snapshot-20261001-0400 && sha256sum -c checksums.sha256`

**복구 가능 범위**
| 대상 | 복구 가능 여부 |
|---|---|
| Prometheus TSDB (인프라 메트릭) | ✅ 10/1 백업 시점까지 |
| VictoriaMetrics (AI 예측 점수, PUE) | ✅ 10/1 백업 시점까지 |
| Grafana 대시보드/데이터소스 | ✅ |
| RayCluster/PUE/Prometheus 설정 | ✅ |
| **2026-10-01 05:24Z(KST 14:24) 이후 ~ 셧다운 사이 데이터** | ❌ **복구 불가** |
| MinIO / PostgreSQL / MLflow | ❌ **백업 제외 결정됨** (아래) |

> **MinIO(500Gi) / PostgreSQL / MLflow 는 백업 대상에서 제외하기로 결정했습니다.**
> 근거: 정상 종료 절차를 거치고 Longhorn 3-replica가 있으며, 하루짜리 계획 작업이라
> 볼륨 손상 확률이 낮습니다. Prometheus/VM은 재생성 불가한 실증 데이터라 성격이 다릅니다.
> → 이 세 가지는 Longhorn 3-replica에만 의존합니다.

### C-7. 전원 조작 대체 경로 (경로 A 실패 시)

**경로 A = `ipmitool` (확정 주경로, 2026-09-30 검증 완료)**
10.100.250.103에서 5노드 IPMI 조회 성공. 정상 상황에서는 이것만 쓰면 됩니다.

아래는 **예비 수단**입니다.

#### 경로 B — BMC 웹 UI (예비)

`ipmitool`은 안 되는데 BMC 망 자체는 살아있는 경우.

```
브라우저에서 https://10.100.231.130   (node1)
            https://10.100.231.131   (node2)
            https://10.100.231.132   (node3)
            https://10.100.231.133   (node4)
            https://10.100.231.134   (node5)
```
- 로그인: `~/.ipmi_creds`의 **해당 노드** `IPMI_USER_nodeN` / `IPMI_PASS_nodeN`
  (노드마다 계정이 다릅니다)
- 메뉴: Remote Control → Power Control → Power On / Power Off
- 강제 차단이 필요하면 **Power Off** (즉시) / 정상 종료는 **Graceful Shutdown**

#### 경로 C — 현장 물리 조작 (최후 수단)

BMC 망 자체에 닿지 않는 경우.

**종료 시**
1. `shutdown_all.sh`는 SSH `shutdown -h now`로 OS를 정상 종료합니다 (IPMI 불필요).
   node1→node2~5 SSH 키 인증은 2026-09-30 4/4 정상 확인되었으므로 이 경로는 동작합니다.
2. 전원 OFF 확인은 **현장에서 각 서버의 전원 LED를 육안 확인**
3. OS가 안 내려가는 노드는 **전원 버튼 5초 이상 길게 눌러** 강제 차단

**기동 시**
1. **현장에서 5대의 전원 버튼을 직접 누름** (node1 먼저, 부팅 확인 후 node2~5)
2. node1 부팅 후 `startup_all.sh --skip-power-on` 실행 — 전원 인가 Phase를
   건너뛰므로 IPMI 없이도 나머지 복구가 전부 자동 진행됩니다

- [ ] 현장 접근 가능 인원 확보 (경로 C 필요 시)

---

## D. 연락처

| 구분 | 이름 | 연락처 | 비고 |
|---|---|---|---|
| SDT (액침탱크) | 이석주 | _________________ | 절차 안내, 유량 이상 시 |
| 칠러 작업 담당 | _________ | _________________ | |
| 데이터센터 현장 | _________ | _________________ | IPMI 불가 시 물리 조작 |
| 시스템 담당 | _________ | _________________ | |

---

## E. 타임라인

### 10/1 (목) — 사전 백업 ✅ 완료
| 시각 (KST) | 작업 | 결과 |
|---|---|---|
| 12:58 ~ 12:59 | `--quick` 핵심 백업 (node1) | ✅ 52M, 무결성 3/3 |
| 13:00 ~ 14:24 | 전량 백업 (node1) | ✅ 44G, 무결성 4/4, PUE 원복 |

### 10/2 (금) — 종료
| 시각 | 작업 | 담당 | 소요 |
|---|---|---|---|
| T+0 | A-1 `shutdown_all.sh` (**node1**) | 시스템 | 20~25분 |
| T+25 | A-2 전원 OFF 확정 확인 (**10.100.250.103**) | 시스템 | 2분 |
| T+30 | A-3 냉각 시스템 + Chiller 정지 | 사용자 | — |
| T+— | A-4 유량 0 확인 | 사용자 | — |
| T+— | A-5 액침탱크 PDU OFF | 사용자 | — |
| T+— | A-6 CDU PC 종료 | 사용자 | — |
| T+— | A-7 CDU PDU OFF | 사용자 | — |
| T+— | A-8 밸브 CLOSE | 사용자 | — |
| T+— | A-9 칠러 분기 작업 | 칠러 담당 | — |

### 10/2 (금) — 재가동
| 시각 | 작업 | 담당 | 소요 |
|---|---|---|---|
| R+0 | B-1 ~ B-6 냉각 계통 복구 | 사용자 | — |
| R+— | B-7 순환 안정화 확인 | 사용자 | 최소 15분 |
| R+— | B-8 전원 ON (**10.100.250.103**) | 시스템 | 8~12분 |
| R+— | B-8b `startup_all.sh --skip-power-on` (**node1**) | 시스템 | 15~30분 |
| R+— | B-9 PUE 부하 재개 (**node1**) | 시스템 | 5분 |

> 소요 시간은 dry-run 및 각 단계 대기 상한을 근거로 한 **추정치**입니다.
> 실측이 아니므로 여유를 두고 계획하세요.

---

## G. 백업 기록 — ✅ 2026-10-01 완료

칠러 배수 일정이 앞당겨질 가능성에 대비해 **2단계로 수행**했습니다.

### G-1. 긴급 핵심 백업 (`--quick`, Prometheus 제외) ✅

| 항목 | 값 |
|---|---|
| 실행 | 2026-10-01 12:58:20 ~ 12:59:48 KST (**1분 27초**) |
| 위치 | `/home/backup/cluster-snapshot-20261001-0358-quick/` |
| `victoria_metrics_20261001.tar.gz` | 32M (2,554 entries) |
| `grafana_20261001.tar.gz` | 21M (9 entries) |
| `cluster-config_20261001.tar.gz` | 70K (10 entries) |
| 총 크기 | **52M** |
| 무결성 | ✅ 3/3 OK |
| Prometheus | ★ 제외 (디렉토리명 `-quick` 접미사로 구분) |

### G-2. 전량 백업 ✅

| 항목 | 값 |
|---|---|
| 실행 | 2026-10-01 13:00:03 ~ 14:24:22 KST (**84분 17초**) |
| 위치 | `/home/backup/cluster-snapshot-20261001-0400/` |
| `prometheus_20261001.tar.gz` | **44G** (213 entries) — 원본 64.5G, 압축률 68% |
| `victoria_metrics_20261001.tar.gz` | 32M (2,554 entries) |
| `grafana_20261001.tar.gz` | 21M (9 entries) |
| `cluster-config_20261001.tar.gz` | 70K (10 entries) |
| 총 크기 | **44G** |
| 무결성 검증 | ✅ **4/4 전부 OK** (`tar tzf`) |
| Prometheus 내용 검증 | ✅ **ULID 블록 15개 / wal yes / chunks_head yes** |
| Prometheus 백업 방식 | 라이브 TSDB tar (snapshot API는 HTTP 500 — admin API 비활성) |
| 데이터 범위 | **2026-06-12 00:00:00Z ~ 2026-10-01 05:24:21Z** |
| `/home` 여유 (백업 후) | **558G** (271G 사용, 33%) |
| PUE 부하 원복 | ✅ `replicas=1 / TARGET_GPU_UTIL=99 / INTERVAL_SEC=0.2`, GPU 293% 복귀 확인 |
| 체크섬 | `checksums.sha256` (SHA256 4개) |

소요 분해: Prometheus tar 58분 + 무결성/내용 검증 26분 (44GB gzip 목록 추출)

**6월 백업 대비:** Prometheus 3.8G → 44G (약 11.6배. 6/22 Phase 2에서 500Gi PVC +
retention 730d 적용으로 데이터가 누적된 결과)

### 보존 중인 백업 (삭제하지 않음 — 다중 시점)

| 디렉토리 | 크기 | 비고 |
|---|---|---|
| `cluster-snapshot-20260622-0023` | 3.9G | 6/22 Phase 1 백업 |
| `cluster-snapshot-20261001-0358-quick` | 52M | 10/1 긴급 1차 (Prometheus 없음) |
| `cluster-snapshot-20261001-0400` | 44G | **10/1 전량 — 복구 시 이것을 사용** |

> 복구가 필요하면 **`cluster-snapshot-20261001-0400`** 을 쓰세요.
> `-quick` 디렉토리에는 Prometheus가 없습니다.
> 복원 절차는 각 디렉토리의 `MANIFEST.txt` **[복원 방법]** 항목 참조.

---

## H. 미확정 / 확인 필요 항목

### 남은 미확정

| # | 항목 | 상태 |
|---|---|---|
| 1 | **재가동 절차(§B-1~B-7)** — SDT 회신 대기. 현재는 A의 역순 초안 | ⚠ **미확정** |
| 2 | **B-7 안정화 대기 시간** — SDT 안내값 필요. 미확인 시 최소 15분 | ⚠ **미확정** |
| 4 | **연락처(§D)** — 미기입 | ⚠ **확인 필요** |
| 5 | 소요 시간 — dry-run 및 대기 상한 기반 추정치이며 실측 아님 | 참고 |

### 해소된 항목

| # | 항목 | 결과 |
|---|---|---|
| 3 | 관리 서버 ipmitool + BMC 망 도달성 | ✅ **해소 (2026-09-30)** |
| 6 | MinIO/PostgreSQL/MLflow 백업 | ✅ **제외 결정됨** |

**3번 검증 내역 (2026-09-30)**
- 10.100.250.103은 액침탱크 밖 **서버실 망 리눅스 서버** (사무실 PC 아님)
- `ipmitool 1.8.18` 설치 확인
- BMC 망 10.100.231.x 도달 — **ping 0.25ms**
- `verify_power_standalone.sh` + `~/.ipmi_creds` 복사 완료 (홈 `/home/mlcommons`)
- **5노드 IPMI `chassis power status` 전부 성공** → **경로 A 확정**
- 경로 B(BMC 웹 UI)는 §C-7 예비 수단으로 유지, 경로 C(현장 물리)는 최후 수단
- 부수 확인: node1 → node2~5 SSH 키 인증 **4/4 정상** → Phase E(OS 정상 종료)
  정상 동작 전제 충족. Phase F(IPMI 강제 차단)는 예비 수단

**6번 결정 근거** — §C-6 참조. 정상 종료 + Longhorn 3-replica + 하루짜리 계획 작업으로
볼륨 손상 확률이 낮음. Prometheus/VM은 재생성 불가한 실증 데이터라 성격이 다름.

---

## 부록 1. 경로 표기 주의

**저장소 실제 경로는 `/home/mlcommons/failure_prediction` (node1) 입니다.**

과거 문서(`docs_immersion/02_cluster_nodes.md`)에 있던
`/mlcommons_cm/failure_prediction` 은 **존재하지 않는 경로**입니다.
2026-09-30 확인 결과 디렉토리도, 심볼릭 링크도, 마운트도 아니며
`scp`가 "No such file" 로 실패합니다. 과거 문서의 오기로 판단되어 수정했습니다.
당일에 이 경로를 쓰지 마세요.

| 호스트 | 경로 |
|---|---|
| node1 (저장소) | `/home/mlcommons/failure_prediction` |
| node1 (백업/스냅샷) | `/home/backup/` |
| node1 (자격증명) | `/root/.ipmi_creds` |
| 10.100.250.103 (홈) | `/home/mlcommons` |
| 10.100.250.103 (자격증명) | `~/.ipmi_creds` |

---

## 부록 2. 스크립트 옵션

### shutdown_all.sh
| 옵션 | 설명 |
|---|---|
| `--dry-run` | 실제 종료 없이 순서/대상만 출력 |
| `--snapshot-only` | Phase A(스냅샷)만 수행. 무해 |
| `--yes` | Phase 확인 생략 (**node1 최종 확인은 생략 불가**) |
| `--force` | 정상 종료 실패 시 IPMI 강제 차단 자동 수행 |

### startup_all.sh
| 옵션 | 설명 |
|---|---|
| `--skip-power-on` | **Phase 1(전원 인가) 건너뜀 → node1에서 실행할 때 쓰는 옵션** |
| `--power-on-only` | Phase 1만 수행 후 종료 → 탱크 밖에서 실행할 때 |
| `--dry-run` | 실제 변경 없이 순서만 출력 |
| `--yes` | 확인 생략 (**냉각 확인은 생략 불가**) |
| `--skip-cooling-check` | 냉각 확인 우회 — **권장하지 않음** |
| `--restore-load` | 종료 전 PUE 부하까지 자동 재개 |
| `--snapshot <dir>` | 사용할 스냅샷 지정 (기본: 최신) |

### verify_power_standalone.sh
| 옵션 | 설명 |
|---|---|
| (없음) | 5노드 전원 상태 조회 |
| `--expect-off` | 전부 off 아니면 exit 1 |
| `--expect-on` | 전부 on 아니면 exit 1 |
| `--power-on` | **전원 ON** (node1 먼저 → 부팅 확인 → node2~5). `POWERON` 타이핑 필요 |
| `--creds <file>` | 자격증명 파일 경로 |
| `--node <n>=<bmc>` | BMC IP 덮어쓰기 |

> 전원을 **끄는** 기능은 이 스크립트에 없습니다 (종료는 `shutdown_all.sh` 담당).

### pre_shutdown_backup.sh
| 옵션 | 설명 |
|---|---|
| `--dry-run` | 대상/예상 크기만 |
| `--skip-pue-stop` | PUE 정지 없이 백업 (비권장) |
| `--yes` | 확인 생략 |
