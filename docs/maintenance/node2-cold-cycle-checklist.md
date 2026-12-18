# node2 GPU cold cycle (G) — 실행 체크리스트

작성 2026-11-24 · 실행 위치 **10.100.250.103** (node2 위에서는 실행 불가, node1 은 경고)
스크립트 `scripts/maintenance/recover_gpu_node.sh` · 소요 **35~55분**

> 대상 확인: node2 GPU `98:00.0` 가 `rev ff` (버스 탈락). `rev a1` 이면 복구 대상이 아니므로
> 스크립트가 0단계에서 스스로 멈춥니다.

---

## 사전 (09:50)

| | 확인 | 정상 판정 |
|---|---|---|
| □ | `ssh node2 'lspci -nn \| grep 98:00.0'` | `(rev ff)` |
| □ | `kubectl get nodes` | 5대 Ready |
| □ | `kubectl -n longhorn-system get volumes.longhorn.io` | 6개 전부 `healthy` |
| □ | `kubectl -n longhorn-system get nodes.longhorn.io` | 전 노드 `allowScheduling=true`, `evictionRequested=false` |
| □ | `grep IPMI_PASS_node2 ~/.ipmi_creds` | 항목 존재 (값은 보지 말 것) |
| □ | `ipmitool -I lanplus -H 10.100.231.131 -U <user> -E chassis power status` | `Power is on` |
| □ | **dry-run 먼저** `./scripts/maintenance/recover_gpu_node.sh node2 --dry-run` | 9단계까지 ERROR 없이 완주 |

**중단 조건 (하나라도 걸리면 실행하지 말 것)**
- 어느 볼륨이든 `degraded` — 재구축 중이므로 겹치면 데이터 위험
- node1/3/4/5 중 하나라도 `NotReady`
- `rev ff` 가 아님 (이미 복구됐거나 다른 문제)

---

## 실행 (10:00) — `./scripts/maintenance/recover_gpu_node.sh node2 --execute`

각 단계 완료를 한 줄로 보고하고 다음으로 넘어갑니다.

### 0 · 사전 점검 — 1분
성공: `GPU 가 rev ff — 복구 대상이 맞습니다` + `IPMI 응답 정상 — 현재 전원 ON`
중단: IPMI 무응답 / `rev ff` 아님 → 스크립트가 알아서 멈춥니다

### 1b · 원복 파일 생성 + 자동화 정지 — 1분
```
★★★ 원복 파일: /tmp/recover_gpu_node2_REVERT_<시각>.sh
```
**이 경로를 적어두십시오.** 이후 어느 단계에서든 스크립트가 죽으면 `bash <그 파일>` 하나로 전부 원복됩니다.

무엇을 멈추는가 — 세 개 다 G 를 깨뜨리는 것들입니다:
- `serve-deployer` (매분): `/health` 5초 초과 시 `serve.shutdown()` + 전체 재배포
  → 추론이 2/3 가 아니라 **0** 이 되고, GPU worker 2대에 `num_replicas=3` 재배포로 replica 1개 영구 Pending
- `inference-watchdog` (30초): 응답 5.0s × 3회 → `pue-gpu-load` 를 0 으로. **자동 복구 안 함**
  → 복구가 끝나도 PUE 측정이 멈춘 채 남습니다. 평시 응답이 이미 1.7~4.1s 입니다
- `self-pred-push` (매분): 복구 구간 `models_used` 저하가 제외율 통계를 오염

성공: `자동화 정지 완료. 복구 중 pue-gpu-load 기준값: replicas=1`
중단: `serve-deployer suspend 실패` 또는 `watchdog 정지 실패` → 스크립트가 die. 진행 금지

### 2 · Ray gpu-workers 분리 — 3~5분
replicas 3→2, affinity 에서 node2 제거.
성공: `node2 의 gpu-worker 잔여: 0`
이후 각 모델이 2/3 로 운영됩니다. 추론은 계속됩니다 (`_no_score` 제외 + 재정규화).

### 3 · Longhorn replica 철수 — **4~10분** (최대 45분 대기)
node2 에 replica 를 둔 볼륨 4개, 합계 **24.61GB**:

| 볼륨 | attach 위치 | 크기 |
|---|---|---|
| pvc-victoria-metrics | node5 | 12.50GB |
| pvc-minio | node3 | 9.75GB |
| grafana-data | node3 | 1.25GB |
| pvc-mlflow | node2 | 1.11GB |

> **attach 위치와 무관합니다.** instance-manager PDB 는 그 노드에 replica 가 하나라도
> running 이면 유지됩니다. 2026-11-19 리허설에서 `pvc-mlflow` 를 detach 시킨 뒤에도
> PDB 가 170초간 `disruptionsAllowed=0` 이었습니다. `node-drain-policy=block-if-contains-last-replica`
> 인데도 막힙니다 — node2 는 어느 볼륨의 last replica 도 아닙니다.

시간 근거 (2026-11-23 실측): 노드간 실효 대역 **112.1 MB/s** (1Gb/s NIC 의 90%)
→ 24.61GB ÷ 112MB/s = **220초**. node1 은 replica 0개 / 여유 2.6TB 이고,
수신 가능 여부를 실제 배치로 검증했습니다 (grafana-data 4번째 replica, 878MB, 6초 미만 RW 도달).

성공: eviction dry-run 이 통과 — `pod/instance-manager-... evicted (dry run)`
중단: `PDB 가 여전히 eviction 을 막습니다` → **drain 하지 마십시오. `--force` 금지 (2026-10-15 사고)**
      25분을 넘기면 스케줄링이 막힌 것 → `kubectl -n longhorn-system logs -l app=longhorn-manager | grep -i schedul`

### 4 · cordon + drain — 3~5분
`--ignore-daemonsets --delete-emptydir-data --timeout=300s`, **`--force` 없음**
성공: `drained`
중단: drain 실패 → 스크립트가 die. `--force` 로 넘기지 마십시오

### 5 · IPMI 전원 차단 → 방전 90초 → 재투입 — 2분
성공: `Power is off` 확인 → 90초 → `Power is on`
※ 일반 reboot 으로는 XID 79 가 복구되지 않습니다. 커패시터 방전이 핵심입니다 (검증 최소 60초)

### 6 · 기동 대기 — 5~10분 (최대 600초)
성공: SSH 응답 + `kubectl get node node2` 가 `Ready`

### 7 · GPU 복구 판정 — 1분
성공: `GPU 가 버스에 복귀했습니다: ... (rev a1)` + `nvidia-smi 정상`
**중단: 아직 `rev ff` → 재시도 금지. 즉시 중단하고 원복.**
스크립트가 원복 명령을 전부 출력합니다. 또는 `bash /tmp/recover_gpu_node2_REVERT_<시각>.sh`
→ 하드웨어 교체 검토 단계입니다 (카드 재장착 / 슬롯 변경 / 교체)

### 8 · 클러스터 복귀 — 5~10분
uncordon → Longhorn 철수 원복 → gpu-workers 3 / affinity node2,node3,node4 복원
→ **Serve 3/3 대기** → 응답시간 3회 측정 → 자동화 재가동

> ★ watchdog 은 Serve 가 3/3 으로 올라온 **뒤에** 켭니다. 2/3 에서 켜면
> 응답이 5s 를 넘겨 `pue-gpu-load` 가 꺼지고, 자동 복구되지 않습니다.
> 측정값이 5.0s 를 넘으면 **켜지 말고 원인을 먼저 보십시오.**

성공: `allowScheduling=true evictionRequested=false` + gpu-worker 3대 + 응답 < 5.0s

### 9 · 검증
| | 확인 | 정상 | 시점 |
|---|---|---|---|
| □ | `pue:gpu_latched:count` | **0** | 복구 +30분 |
| □ | `stddev_over_time(DCGM_FI_DEV_POWER_USAGE{Hostname="node2"}[30m])` | **≠ 0** | 복구 +30분 |
| □ | `pue:gpu_power_watts:raw` | 복구 전보다 node2 유령값(126.9W)만큼 감소 | 복구 +30분 |
| □ | Serve replica | 3/3, Pending 0 | 즉시 |
| □ | `DCGM_FI_DEV_XID_ERRORS{Hostname="node2"}` | 재발 없음 | +24시간 |

※ 기록 규칙은 자가 치유입니다 — 래치가 풀리면 노드가 자동 재편입됩니다 (노드명 하드코딩 없음).

★ **`pue:gpu_power_watts:valid` 는 복구 판정에 쓰지 마십시오.** `unless on(Hostname, gpu)`
조인이 계열 분할 상황에서 정상 GPU 까지 제외합니다 (2026-11-16 실측 raw 572.61 W →
valid 286.07 W, 49.96%). 정상 복구를 실패로 오판합니다. 판정은 **`:raw` + `pue:gpu_latched:count`**
병기로 하십시오. (`failure-types.md` 유형 8)

---

## 종료 후 반드시 (원복 누락 점검)

```bash
kubectl -n longhorn-system get nodes.longhorn.io \
  -o custom-columns=NODE:.metadata.name,SCHED:.spec.allowScheduling,EVICT:.spec.evictionRequested
# → 전 노드 true / false 여야 합니다.
#   node2 가 false/true 로 남으면 스토리지에서 영구 제외됩니다.

kubectl -n failure-prediction get cronjob serve-deployer self-pred-push   # SUSPEND=false
kubectl -n failure-prediction get deploy inference-watchdog pue-gpu-load  # 둘 다 1/1
kubectl -n longhorn-system get volumes.longhorn.io                        # 6개 healthy
```

중단으로 끝났어도 **위 네 줄은 반드시 확인하십시오.**

## 겹치는 자동 작업
`registry-gc` 03:00 (UTC) 1일 1회 — 10:00 KST 작업과 겹치지 않음.
`ce-simulator` / `esxi-*` / `retrain-xgboost` 는 suspend 상태.
`self-pred-push` · `serve-deployer` 는 매분이지만 1b 에서 멈춥니다.

## 관련 기록
- [node2 GPU 탈락 + 전력 데이터 오염](20261116-node2-gpu-failure.md) — 유령값, 보정 PromQL, XID 79 상관관계
- node3 가 다음 후보입니다 (동일 모델·슬롯·VBIOS 3대 중 2대 발생)
