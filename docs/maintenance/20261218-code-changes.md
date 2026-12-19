# 코드 수정 이력 — 보고서 확정 이후

> 작성 규칙 (작성자 지시, 2026-12-18): **보고서는 실증 기간
> 2026-06-10 ~ 12-09 의 시스템 상태를 기술하는 문서**이므로, 그 이후의 코드 수정은
> 보고서 본문에 반영하지 않고 **이 파일에 별도로 기록**합니다.
> 보고서 독자가 "현재 코드와 보고서 기술이 다르다" 고 지적할 경우의 근거 문서입니다.

---

## 변경 1 — ESXi 경로의 `llm_embedding` 호출 제거 (2026-12-18)

### 무엇을

`k8s/rayserve/ensemble_app.py`

| | 변경 전 | 변경 후 |
|---|---|---|
| `_predict_single` (ESXi 경로) | `("llm_embedding", self.llm_embed.predict.remote(ce_values))` 호출 | **호출 없음** (주석으로 사유 기록) |
| `self.weights` | `..., "llm_embedding": 0.0` | **항목 삭제** (합계 1.00 불변) |

`_predict_node_single` (액침 노드 경로, 가중치 0.15) 는 **변경 없음**.

### 왜

- 가중치 0 이므로 `_ensemble_score:79` (`weighted = [m for m, w in weights.items() if w > 0]`)
  에서 **`used`/`excluded` 양쪽 어디에도 들어가지 않습니다** → 점수에 아무 기여가 없음
- ★ **2026-12-19 정정:** 당초 "사이클마다 NPU 임베딩 요청 4건을 점유하므로
  9건 → 5건" 으로 적었으나 **틀렸습니다.** `self-pred-push` 는
  `/predict/esxi/all` 을 **2026-05-18 부터 호출하지 않습니다**
  (`self-pred-push.yaml:83-89` 주석 처리, 가동본 일치 확인). 저장소 전체에
  다른 호출자도 없습니다
- VictoriaMetrics 에 `target_type="esxi"` 계열이 **존재하지 않습니다** — 독립 확증
- 따라서 **이 변경은 실행 시점에 아무것도 바꾸지 않습니다.** 사이클당 임베딩
  요청은 처음부터 5건이었습니다. **죽은 코드 제거이지 용량 개선이 아닙니다**

근거: `docs/maintenance/20261218-xgboost-nonoperation.md` §11

### 영향 — ★ 메트릭 계열이 하나 사라집니다

| 계열 | 변경 전 | 변경 후 |
|---|---|---|
| `failure_pred_model_score{target_type="esxi", model="llm_embedding"}` | ★ **존재한 적 없음** (ESXi 경로 미호출) | 변화 없음 |
| `failure_pred_model_ok{target_type="esxi", model="llm_embedding"}` | **원래 없음** (가중치 0 → `used`/`excluded` 미포함) | 없음 (변화 없음) |
| `failure_pred_score{target_type="esxi"}` | — | **값 불변** (가중치 0 이었으므로) |
| 액침 노드 경로 전 계열 | — | 변화 없음 (가용률은 개선 예상) |

★ 실증 기간에 ESXi `llm_embedding` 점수 이력은 **애초에 없습니다.**
`failure_pred_score` 는 전 기간 `target_type="node"` 5계열뿐이었습니다.

### 적용 상태

| 단계 | 상태 |
|---|---|
| 저장소 파일 수정 | **완료** (`py_compile` 통과) |
| ConfigMap `failure-prediction/ensemble-app` 갱신 | **완료** — 갱신 후 저장소 파일과 **바이트 단위 일치 확인** |
| Ray Serve 재배포 | **미실시** — `serve-deployer` CronJob 이 `suspend=true` 이므로 자동 반영되지 않습니다 |
| 효과 관측 (node3/4/5 `model_ok`) | **미실시** — node2·3·4 전원 차단 상태 |

> ★ **단계적 재가동 시 Serve 재배포 시점에 자동 반영됩니다.** 재배포 전에는
> 가동 중인 replica 가 옛 코드를 들고 있습니다.
> 갱신 전 ConfigMap 과 저장소 파일은 **이 수정 2곳 외에 차이가 없었습니다**
> (유형 10 drift 없음 — `ensemble_app.py` 는 저장소본과 가동본이 일치).

### ★ 효과 판정 — **미확정입니다**

제거 전후 측정(§11 결과 2)은 **부하 발생기를 끈 조건**에서 수행했습니다.
★ **이 변경으로는 아무것도 개선되지 않습니다** — ESXi 경로가 호출된 적이
없기 때문입니다 (위 '왜' 항목의 정정). 임베딩 큐를 실제로 채우는 것은
`self-pred-push`(5건/분)·`inference-watchdog`(10건/분, 30초 주기)·
부하 발생기(약 50건/분)입니다.

### 관측 계획 (재가동 후) — C-2 포함

| # | 확인 | 기대 / 판정 |
|---|---|---|
| 1 | `failure_pred_model_ok{target_type="node",model="llm_embedding"}` 노드별 비율 | node3/4/5 가 0 에서 상승. **24시간 이상 연속 관측** |
| 2 | `count(failure_pred_model_score{model="llm_embedding"})` | 9 → 5 |
| 3 | 앙상블 `/health` 응답시간 | 5.0초(watchdog 임계) 미만 유지 |
| 4 | `failure_pred_score{target_type="esxi"}` | 변경 전후 동일 |
| 5 | ★ **발생기 ON** 상태 동시 5건 지연 분포 | **3건 이상 → 개선됨 / 2건 이하 → 구조적 한계**. ★ 사전 등록 예측: **2건** (근거 문서 13절) |
| 7 | ★ `inference-watchdog` ON/OFF 두 조건에서 `queue` 측정 | watchdog 의 기여분 분리 |
| 6 | ★ `npu-embed` 큐 지연 추이 | `THROTTLE_LATENCY_SEC=5.0` 의 실제 억제 진입 수준 확인 |

판정 기준과 구조적 한계 시의 검토 3안(발생기 `INTERVAL_SEC` 상향 / 요청
우선순위 분리 / 앙상블 호출 주기 조정)은
`20261218-xgboost-nonoperation.md` §11 결과 6 에 사전 고정해 두었습니다.

---

## 변경 2 — `NPU_EMBED_TIMEOUT_S` 3 → 10 : **적용하지 않음**

지시(2026-12-18, 조치 3번)의 조건은 "1·2 후에도 남아 있을 때만" 이었습니다.
조치 1·2 수행 결과 **이 조치는 적용해도 효과가 없음**이 확인되어 보류합니다.

타임아웃이 ① aiohttp 3초 ② Ray `MODEL_TIMEOUT_SEC` 4.0초
③ watchdog `THRESHOLD_SECONDS` 5.0초 로 중첩되어 있고 **바깥쪽이 더 짧습니다.**
①만 10으로 올리면 ②가 먼저 중단시키므로 **읽히지만 도달하지 않는 값**이 됩니다
(유형 9 를 새로 만드는 셈). 상세: §11 결과 5.

---

## 변경 3 — 중복 ConfigMap `monitoring/dashboard-pue-gpu-load` 삭제 (2026-12-18)

대시보드 uid `pue-gpu-load` 를 선언한 ConfigMap 이 2개 있어 Grafana sidecar 가
**기동 순서에 따라 다른 쪽을 채택**했습니다 (방치본은 `Hostname=~"node3|node4"`
하드코딩 → node2 누락). 캡처 전에 양쪽을 저장소본으로 동일하게 맞춘 뒤,
캡처 완료 후 방치본을 삭제했습니다.

- 삭제 전 매니페스트 보존:
  `/home/archive/20261218-tranche1/k8s-live/DELETED-cm-dashboard-pue-gpu-load.yaml`
- 삭제 후 전수 점검: 4개 네임스페이스 대시보드 JSON **7개 uid, 중복 0건**
- 유형 등록: `failure-types.md` 유형 11

---

## 보류 중 (실행 금지)

`20261218-xgboost-nonoperation.md` §8 개선 과제 A1~A5 / B1~B3.
**보고서 제출 완료 후 별도 승인 시 착수합니다.**
