# XGBoost 미운용 사유 — 코드 기반 확정 (2026-12-18)

> 실증보고서의 "AI 모델 5종 앙상블" 기술에 대한 수정 근거.
> **모든 항목은 소스코드·모델파일·클러스터 조회로 확인한 것이며, 추정은 별도 표기했습니다.**

---

## 0. 결론 한 줄

**XGBoost 는 ESXi 서버 4대의 메모리 정정오류(CE) 시계열 전용으로 학습된 모델이고,
액침 노드에는 그 입력이 원리적으로 존재하지 않습니다.
코드가 액침 노드 추론 시 XGBoost 를 가중치 0 의 dummy 로 호출하도록 명시적으로 작성되어 있습니다.**

즉 **"데이터 수집 누락" 이 아니라 "대상 하드웨어에 해당 지표가 없음"** 입니다.

---

## 1. 핵심 증거 — 코드가 명시하고 있습니다

`k8s/rayserve/ensemble_app.py:554-566` (액침 노드 추론 경로)

```python
async def _predict_node_single(self, node_name):
    """노드 자원사용률 기반 추론. 첫 단계는 CPU usage 시계열을 모든
    시계열 predictor에 전달, XGBoost는 dummy(weight 0)."""
    ...
    ("xgboost", self.xgboost.predict.remote({})),   # 노드용 학습 모델 없음 — dummy
```

`k8s/rayserve/ensemble_app.py:449-460` (가중치)

```python
# ESXi 추론 — 기존 4 predictor 가중치
self.weights = {
    "chronos": 0.25, "moirai": 0.15, "xgboost": 0.35,
    "anomaly_transformer": 0.25, "llm_embedding": 0.0,
}
# 노드 self-monitoring 가중치 — XGBoost는 노드용 학습 모델 없어 0 (dummy).
self.weights_node = {
    "chronos": 0.30, "moirai": 0.25,
    "anomaly_transformer": 0.30, "llm_embedding": 0.15,
    "xgboost": 0.0,
}
```

`k8s/rayserve/ensemble_app.py:183-186` (빈 입력 처리)

```python
if not features:
    # 노드 추론 경로는 노드용 학습 모델이 없어 features={} 로 호출된다.
    # 가중치 0이라 앙상블에 영향이 없으므로 경고 없이 조용히 제외.
    return {"anomaly_score": None, "model": "xgboost", "error": "no features"}
```

→ **액침 노드에서 실제로 앙상블에 참여하는 모델은 4종입니다**
(chronos 0.30 / moirai 0.25 / anomaly_transformer 0.30 / llm_embedding 0.15 = 1.00).
ESXi 대상 추론에서는 5종 중 XGBoost 가 **최대 가중치(0.35)** 로 참여합니다.

---

## 2. 항목별 확인 결과

| # | 확인 항목 | 결과 | 근거 | 구분 |
|---|---|---|---|---|
| 1 | XGBoost 입력 피처 | **18개** (CE 기반 9 + 하드웨어/워크로드 9) | `scripts/retrain_xgboost.py:27-33` | 확인 |
| 1 | 조회 메트릭 | **`memory_errors_correctable{server="…"}` 단 1종** | `retrain_xgboost.py:86`, `ensemble_app.py:268` | 확인 |
| 1 | 대상 서버 | **`vmgnode18, vmgnode23, vmgnode26, vmgnode30`** (ESXi 4대) | `retrain_xgboost.py:178`, `ensemble_app.py:461` | 확인 |
| 1 | 하드웨어/워크로드 9개 피처 | 학습·추론 모두 **NaN 고정** (XGBoost missing-value routing 의존) | `retrain_xgboost.py:62-67`, `ensemble_app.py:330-331` | 확인 |
| 1 | 45개 피처 중 사용분 | `src/features/feature_pipeline.py` 의 45개(CE 20 + HW 10 + 워크로드 10 + ESXi 5) 중 **XGBoost 학습에 쓰이는 것은 18개**, 그중 실제 값이 들어가는 것은 **CE 계열 9개뿐** | 동 파일 + `FEATURE_COLS` 대조 | 확인 |
| 2 | 레이블 정의 (설계) | **rasdaemon UE(정정불가 메모리오류) 이벤트** 발생 전 6/12/24/48/72h 를 Positive, 정상구간 랜덤을 Negative (1:10) | `src/labeling/label_generator.py:1-26, 87-119` | 확인 |
| 2 | 레이블 정의 (실제 재학습 스크립트) | **`ce_count_24h` 의 85 분위수 초과 = 1** 로 자가라벨 | `retrain_xgboost.py:115-116, 182` | 확인 |
| 2 | ★ 두 방식이 다릅니다 | 설계 문서상 레이블(UE 기반)과 운용 스크립트 레이블(CE 분위수)이 **서로 다른 체계**입니다 | 위 두 항목 | 확인 |
| 2 | 액침 노드에서 성립 가능한가 | **불가**. UE 레이블은 DIMM UE 이벤트가 필요한데 전 노드 EDAC CE/UE = **0** (12-10 손상평가). CE 분위수 레이블은 `memory_errors_correctable` 시계열 자체가 없음 | 12-10 손상평가 기록 + §3 | 확인 |
| 3 | 액침 GPU 의 ECC | **node1 RTX 5060 Ti: `ecc.mode.current = N/A`.** `nvidia-smi -q -d ECC` 의 Volatile/Aggregate SRAM·DRAM 전 항목 **N/A** | node1 직접 조회 (12-18) | 확인 |
| 3 | node2~4 | 소비자용 카드(RTX 5060 Ti ×3 / RTX 5080)이므로 동일하게 미지원 | 전원 off 로 직접 조회 불가 — **동일 제품군 추정** | **추정** |
| 3 | DCGM 의 ECC 메트릭 | 경보 규칙이 `DCGM_FI_DEV_ECC_DBE_VOL_TOTAL` 을 참조하나, **하드웨어가 N/A 이므로 값이 생성되지 않음** | `k8s/monitoring/alerts/failure-pred-rules.yaml:101` | 확인 |
| 3 | ★ 의미 | GPU ECC 는 **수집 실패가 아니라 하드웨어에 지표가 존재하지 않는 것**입니다 | | 확인 |
| 4 | `xgboost_model.json` 존재 | **있음.** 22,908 B, **2026-06-18 생성** (이후 갱신 없음) | `ls -la models/checkpoints/` | 확인 |
| 4 | `num_feature` | **18** | 모델 JSON `learner_model_param` | 확인 |
| 4 | `feature_names` | `ce_count_1h, ce_count_24h, ce_count_72h, ce_slope_24h, ce_burst_ratio, ce_burst_flag, ce_max, ce_std, ce_acceleration, cpu_temp_mean_1h, cpu_temp_slope_6h, psu_voltage_stddev_1h, fan_rpm_anomaly, system_uptime_days, power_consumption, cpu_usage_mean_1h, memory_used_pct, swap_usage_pct` | 모델 JSON | 확인 |
| 4 | 액침 노드 추론 가능 여부 | **원리적으로 불가.** 18개 중 핵심 9개가 `memory_errors_correctable{server="node*"}` 를 요구하는데 그 시계열이 존재하지 않음. 코드는 차원 불일치 대신 **빈 dict 로 호출하여 명시적으로 제외**함 | `ensemble_app.py:563` | 확인 |
| 4 | ★ `best_score = 1.0`, `best_iteration = 0` | 모델 속성에 기록됨 | 모델 JSON `attributes` | 확인 |
| 5 | CronJob `lastSuccessfulTime` | **없음(빈 값)** — 재확인했습니다 | `kubectl get cj retrain-xgboost -o json` | 확인 |
| 5 | `lastScheduleTime` | 2026-11-16T02:00:00Z | 동일 | 확인 |
| 5 | 남아 있는 Job/이벤트 | **0건.** Job 이력·이벤트 모두 없음(보존기간 경과) → 마지막 시도의 에러 메시지는 **확보 불가** | `kubectl get jobs/events` | 확인 |
| 5 | 실패 사유 추정 | 스크립트는 `df.empty` 시 `RuntimeError("시뮬레이터에서 샘플을 가져오지 못했습니다.")` 로 종료됨. VictoriaMetrics 조회 대상이 ESXi 서버이므로 **"입력 데이터 없음" 계열**로 보이나, 로그가 없어 "레지스트리 접근 불가" 를 배제할 수 없음 | `retrain_xgboost.py:202-203` | **추정** |
| 6 | 지도학습용 레이블 건수 | **Positive 0건** (UE 기준). 액침 노드의 DIMM UE 이벤트 = 0 | 12-10 전노드 손상평가 (EDAC CE/UE 0, MCE 0) | 확인 |

---

## 3. 왜 액침 노드에는 CE 시계열이 없는가

`memory_errors_correctable` 를 생성하는 주체는 **두 곳뿐**이고, 둘 다 ESXi 서버만 다룹니다.

| 생성 주체 | 레이블 | 대상 |
|---|---|---|
| `k8s/cronjobs/ce-simulator.yaml:54` | `source="sim"` | `vmgnode18 / 23 / 26 / 30` |
| `esxi-collector` CronJob | `source="real"` | 동일 4대 (vCenter 조회) |

```python
# ce-simulator.yaml:40-43 — 시뮬레이터가 생성하는 4대
"vmgnode18": {"ce_base": 0.5, "ce_ramp": 0.0,  "ue_p": 0.0},
"vmgnode23": {"ce_base": 4.0, "ce_ramp": 0.05, "ue_p": 0.0},
"vmgnode26": {"ce_base": 8.0, "ce_ramp": 0.8,  "ue_p": 0.02},   # 열화 DIMM 모사
"vmgnode30": {"ce_base": 0.3, "ce_ramp": 0.0,  "ue_p": 0.0},
```

→ **`server="node1"`~`"node5"` 레이블을 가진 CE 시계열은 생성된 적이 없습니다.**
액침 노드는 호스트 OS 의 EDAC 로 메모리 오류를 보지만, 그 값은 전 기간 **0** 이고
`memory_errors_correctable` 메트릭으로 변환되지도 않습니다.

---

## 4. ★ 추가로 확인된 사항 — 모델 성능 수치를 보고서에 쓰면 안 됩니다

모델 파일에 `best_score = 1.0`, `best_iteration = 0` 이 기록되어 있습니다.

재학습 스크립트의 레이블 정의가

```python
threshold = float(df["ce_count_24h"].quantile(pos_quantile))   # :115
df[LABEL_COL] = (df["ce_count_24h"] > threshold).astype(int)    # :116
```

이고, `ce_count_24h` 는 **입력 피처 18개 중 2번째 항목**입니다
(`FEATURE_COLS[1]`, 모델 `feature_names[1]`).

→ **레이블이 입력 피처의 단조 함수로 정의되어 있습니다(label leakage).**
첫 번째 트리에서 AUC-PR 1.0 에 도달하고 early stopping 이 iteration 0 에서 멈춘 것은
학습이 잘 된 결과가 아니라 **문제가 자명하기 때문**입니다.

**→ 이 모델의 F1·AUC-PR·Recall 수치는 예측 성능의 근거로 인용할 수 없습니다.**
보고서에 XGBoost 성능 지표가 인용되어 있다면 함께 수정이 필요합니다.
(이 항목은 질의 범위 밖이지만 대외 제출물이므로 보고합니다.)

---

## 5. 실증기간(2026-06-10 ~ 12-09) 장애 사례 — 레이블 규모 근거

### 5-1. 문서로 확인되는 사건

| 시점 | 사건 | 유형 | DIMM UE? |
|---|---|---|---|
| 2026-07-27 | XID 래치로 GPU 전면 정지 | GPU | 아니오 |
| 2026-08-10 | npu-embed 장애 (1차) | NPU 서비스 | 아니오 |
| 2026-09-28 ~ 10-01 | 5노드 llm_embedding 100% 제외 (전면) | 서비스 | 아니오 |
| 2026-10-02 | 칠러 셧다운 | 설비(계획) | 아니오 |
| 2026-10-30 03:24 | node1 GPU XID 79 + XID 154, PCIe 탈락 | GPU | 아니오 |
| 2026-11-16 | node2 GPU 고장 / npu-embed (3차) | GPU·NPU | 아니오 |
| 2026-11-25 | 설비 인터록 전원차단 + 약 15시간 중단 | 설비 | 아니오 |
| 2026-11-30 ~ 12-01 | 냉각 조건 전환으로 72h KPI 시험 중단 | 설비 | 아니오 |
| 2026-12-04 | npu-embed 장애 (4차) | NPU 서비스 | 아니오 |

**합계 9건** (문서 기준). 이 중 설비 기인 3건, GPU 3건, NPU/서비스 3건.

### 5-2. 지도학습 레이블로 쓸 수 있는 건수

| 레이블 체계 | 요구 조건 | 액침 노드 가용 건수 |
|---|---|---|
| 설계(`label_generator.py`) | DIMM **UE** 이벤트 | **0건** |
| 운용(`retrain_xgboost.py`) | `memory_errors_correctable` 시계열 | **0건** (시계열 부재) |

→ **XGBoost 가 요구하는 유형의 레이블은 액침 클러스터에 0건입니다.**
위 9건은 전부 GPU·NPU·설비 사건이며, 메모리 오류 사건이 아닙니다.

### 5-3. 한계 — 이 수치는 문서 기준입니다

Prometheus 와 VictoriaMetrics 가 현재 **응답 불가**입니다
(두 서비스 모두 12-11 에 전원을 내린 노드에 배치되어 있었습니다).
따라서 5-1 은 **메트릭 조회가 아니라 운영 문서 기록을 집계한 것**이며,
문서화되지 않은 경미한 사건은 누락되었을 수 있습니다.
노드 재가동 후 메트릭 기반으로 재집계할 수 있습니다.

---

## 5-4. ★ 대상별 가중치 전문 — 각주 근거

### 변수명 주의: `weights_esxi` 라는 변수는 없습니다

ESXi 경로 가중치의 변수명은 **`self.weights`** 입니다 (대상 접미사 없음).
노드 경로만 `self.weights_node` 로 구분되어 있습니다.

**`k8s/rayserve/ensemble_app.py:449-460`** (클래스 `AnomalyEnsemble.__init__`)

```python
# ESXi 추론 — 기존 4 predictor 가중치 (llm_embedding은 Phase A 로깅만).
self.weights = {
    "chronos": 0.25, "moirai": 0.15, "xgboost": 0.35,
    "anomaly_transformer": 0.25, "llm_embedding": 0.0,
}
# 노드 self-monitoring 가중치 — XGBoost는 노드용 학습 모델 없어 0 (dummy).
# 시계열 predictor들에 가중치 재배분, llm_embedding 검증 가중치 부여 시작.
self.weights_node = {
    "chronos": 0.30, "moirai": 0.25,
    "anomaly_transformer": 0.30, "llm_embedding": 0.15,
    "xgboost": 0.0,
}
```

### 대상별 비교표

| 모델 | ESXi 서버 (`self.weights`) | 액침 노드 (`self.weights_node`) |
|---|---|---|
| Chronos | 0.25 | **0.30** |
| MOIRAI | 0.15 | **0.25** |
| XGBoost | **0.35** | **0.00** ← dummy |
| Anomaly Transformer | 0.25 | **0.30** |
| LLM Embedding (NPU) | **0.00** ← 로깅 전용 | **0.15** |
| **합계** | **1.00** | **1.00** |

### ★ 양쪽 모두 "가중 참여" 는 4종입니다 — 보고서 표기에 주의

`_ensemble_score` (`ensemble_app.py:69-85`) 는 **가중치 0 인 모델을 집계에서 완전히 제외**합니다.

```python
weighted = [m for m, w in weights.items() if w > 0]      # :79  ← 0 은 여기서 탈락
used     = [m for m in weighted if scores.get(m) is not None]
total_w  = sum(weights[m] for m in used)
return sum(scores[m] * weights[m] for m in used) / total_w, used, excluded   # :85 재정규화
```

| 대상 | 호출되는 모델 | **가중 참여** | 가중치 0 (호출되나 점수 미반영) |
|---|---|---|---|
| ESXi 서버 | 5종 | **4종** (합 1.00) | `llm_embedding` |
| 액침 노드 | 5종 | **4종** (합 1.00) | `xgboost` |

→ **"ESXi 는 5종" 이라고 쓰면 같은 지적을 받습니다.** ESXi 경로에서도 실제로 확률에
기여하는 모델은 4종이고, 0 인 모델이 XGBoost 가 아니라 LLM Embedding 일 뿐입니다.
정확한 기술은 **"양 경로 모두 4종 가중 참여, 가중치 0 인 모델이 서로 다름"** 입니다.

### LLM Embedding 의 처리 — README 기술과 코드가 다릅니다

| | 기술 내용 | 근거 |
|---|---|---|
| README.md:116 / `docs_immersion/03_ai_models.md:14,23` | "(간접)" / "Qwen3-Embedding-4B 벡터로 **XGBoost 피처 보강**" | 문서 |
| **실제 코드** | **독립 predictor 입니다.** CE 시계열 → 텍스트 요약 → NPU 임베딩 → baseline 과의 거리 → anomaly score. XGBoost 피처에 전혀 들어가지 않습니다 | `ensemble_app.py:380-415` |

```python
class LLMEmbeddingAnomalyPredictor:
    """CE 시계열을 텍스트로 요약 → Qwen3-Embedding(NPU) 임베딩 → baseline 거리 → anomaly score."""   # :381
```

호출도 다른 4종과 **동일한 위치에서 독립적으로** 이루어집니다
(`ensemble_app.py:538` ESXi / `:565` 노드).
XGBoost 의 입력은 `_compute_xgb_features(ce_values)` 가 만든 18개뿐이며
(`:532`), 임베딩 벡터가 들어갈 경로 자체가 없습니다.

→ **"XGBoost 피처 보강" 은 문서의 오기입니다. 보고서가 이 표현을 인용했다면 수정 대상입니다.**
정확한 기술: **NPU LLM Embedding 은 독립 이상탐지 모델이며, 액침 노드 경로에서만
실질 가중치(0.15)를 가집니다. ESXi 경로에서는 로깅 전용(0.00)입니다.**

---

## 5-5. ★ 성능 수치 인용처 전수 검색 결과 (2026-12-18)

### 검색 범위와 방법

| 범위 | 방법 | 결과 |
|---|---|---|
| 오피스·한글·PDF 문서 | `find` 로 `pptx/xlsx/docx/ppt/xls/doc/pdf/hwp/hwpx` 전수 | **0건 — 저장소에 해당 형식 파일이 없습니다** |
| 현재 작업트리 전체 텍스트 | `F1/AUC/AUC-PR/Recall/Precision/정확도/재현율/정밀도` + 숫자 동반 | **0건** |
| git 이력 전체 (28 커밋, 삭제분 포함) | 동일 + `AUC-PR 1.0`, `F1 1.0` | **2개 파일에서 발견 — 아래** |
| MLflow 실험 기록 | node3 배치, **현재 다운** | **미확인 — 재가동 후 확인 필요** |

### 현재 작업트리 — 성능 "수치" 는 없습니다

`F1`·`AUC-PR`·`Recall` 문자열은 아래에만 나타나며, **전부 포맷 문자열·지표 컬럼명·docstring** 입니다.
숫자가 박힌 곳은 없습니다.

| 파일 | 성격 |
|---|---|
| `scripts/retrain_xgboost.py:7,150,159,161,208-209` | docstring, `eval_metric="aucpr"`, 지표 dict 키, `logger.info("...F1=%.4f...")` |
| `src/models/xgboost_predictor.py:10,62,78,98-99,146,160-161,208,226,301,307,309` | 동일 (학습/파인튜닝/HPO 로깅) |
| `docs/maintenance/20261218-xgboost-nonoperation.md` | **본 문서** (문제를 서술한 것) |

### git 이력 — 삭제된 설계문서 2종에 수치가 있었습니다

```
auc_pr: 0.82,  recall: 0.88,  f1: 0.79
```

| 항목 | 내용 |
|---|---|
| 파일 | `docs/04_model.md:254-255`, `docs/HPC_장애예측_통합개발문서.md:833-834` |
| 문맥 | **"MLflow 실험 관리" 절의 사용 예시 코드 블록** 내부 `mlflow.log_metrics({...})` 인자 |
| 성격 | **실측 결과가 아니라 코드 예시의 예시값**입니다. 모델도 XGBoost 가 아닌 `chronos_zero_shot` run 입니다 |
| 현재 상태 | **두 파일 모두 HEAD 에 없습니다** — `b876238 "Refactor: ESXi 레거시 파일 제거"` 에서 삭제됨 |
| 평가 | label leakage 모델의 성능 수치가 아니며, 대외 인용 위험 **없음** |

### 결론

**label leakage 모델(`best_score 1.0`)에서 나온 성능 수치가 인용된 곳은 저장소 어디에도 없습니다.**
`best_score = 1.0` 은 모델 파일(`xgboost_model.json`)의 `attributes` 에만 존재하고,
그 값을 문서로 옮긴 흔적이 없습니다. **대외 문서로 나가지 않았다고 판단됩니다.**

### ★ 다만 — 실제 노출 위험은 다른 곳에 있습니다

성능 수치 대신 **ESXi 경로의 가중치가 "이 시스템의 산식" 으로 대상 구분 없이 기술**되어 있습니다.

| 위치 | 기술 내용 | 문제 |
|---|---|---|
| `README.md:119` | `failure_probability = 0.25 x Chronos + 0.15 x MOIRAI + 0.35 x XGBoost + 0.25 x AnomalyTransformer` | 대상 명시 없음 — ESXi 전용 산식 |
| `README.md:114` | "XGBoost \| 0.35 \| CE 통계 피처로 장애 확률 산출" | 동일 |
| `README.md:116` | "NPU LLM Embedding \| (간접) \| … XGBoost 피처 보강" | **코드와 불일치** (§5-4) |
| `docs_immersion/03_ai_models.md:12,21` | 동일 산식 + "XGBoost \| 0.35 \| **가장 신뢰도 높은 신호**" | 대상 명시 없음 + 액침에서는 미참여 |
| `docs_immersion/03_ai_models.md:14,23` | "NPU Embedding: 피처 벡터로 XGBoost에 공급" | **코드와 불일치** |

→ 실증보고서가 이 문서들을 참조했다면 **"5종 0.35" 표기의 출처가 여기**입니다.
오기가 아니라 **대상 명시 누락**이므로, §6 문안으로 교체하면 해소됩니다.
`docs_immersion/03_ai_models.md` 와 `README.md` 자체도 함께 고치는 것이 맞습니다 (별도 승인 대기).

---

## 5-6. ★★ LLM Embedding 의 실제 입력 — 모순은 해소되지만 구현에 문제가 있습니다

### 결론: 두 경로는 **서로 다른 입력**을 받습니다. CE 를 쓰는 것은 ESXi 경로뿐입니다

| 경로 | 호출 | 전달 인자 | 실제 내용 | 단위 |
|---|---|---|---|---|
| ESXi | `ensemble_app.py:538` | `ce_values` | `_get_ce_values(server_id)` → `memory_errors_correctable` | CE 건수 (정수 0..N) |
| **액침 노드** | `ensemble_app.py:565` | **`cpu_series`** | `_get_node_cpu_series(node_name, 60)` → `1 - avg(rate(node_cpu_seconds_total{mode="idle"}))` | **CPU 사용률 (0.0~1.0)** |

```python
# :531-538  ESXi
ce_values = _get_ce_values(server_id)
    ("llm_embedding", self.llm_embed.predict.remote(ce_values)),

# :559-565  액침 노드
cpu_series = _get_node_cpu_series(node_name, 60)   # 60분, 1-min step
    ("llm_embedding", self.llm_embed.predict.remote(cpu_series)),
```

→ **LLM Embedding 은 액침 노드에서 CE 를 쓰지 않습니다. CPU 사용률을 씁니다.**
따라서 XGBoost 의 제외 사유(CE 부재)가 LLM Embedding 에는 적용되지 않습니다.
**지적하신 모순은 성립하지 않습니다.**

### 그러나 — docstring·파라미터명·생성 텍스트가 전부 CE 서술로 남아 있습니다

| 위치 | 내용 | 평가 |
|---|---|---|
| `:381` docstring | "**CE 시계열**을 텍스트로 요약 → Qwen3-Embedding(NPU) 임베딩 → baseline 거리" | **ESXi 시절 서술. 노드 경로와 불일치** |
| `:424` 파라미터명 | `async def predict(self, ce_values)` | 동일 |
| `:412-414` 생성 텍스트 | `f"CE counts last 60 minutes: mean=…"` — **하드코딩** | ★ **노드 경로에서 CPU 사용률을 "CE counts" 로 선언합니다** |

`_series_to_text` 는 받은 값이 무엇이든 **"CE counts" 라는 문구를 붙입니다.**
즉 액침 노드에서는 CPU 사용률 0.43 이 `"CE counts last 60 minutes: mean=0.43…"` 로
임베딩됩니다. 이는 README 의 "XGBoost 피처 보강" 오기와 **같은 계열의 문제**이며,
이쪽은 문서가 아니라 **운영 코드가 생성하는 문자열**이라는 점에서 더 중요합니다.

### ★ 단위 불일치가 실제 정보 손실을 일으킵니다 (함수 그대로 실행해 확인)

```
baseline(고정)  : CE counts last 60 minutes: mean=0.00, max=0, std=0.00, slope=0.00, nonzero_frac=0.00
ESXi(CE 카운트) : CE counts last 60 minutes: mean=0.70, max=3, std=1.00, slope=0.00, nonzero_frac=0.40
노드 유휴 3%    : CE counts last 60 minutes: mean=0.03, max=0, std=0.00, slope=0.00, nonzero_frac=1.00
노드 부하 43%   : CE counts last 60 minutes: mean=0.43, max=0, std=0.02, slope=0.06, nonzero_frac=1.00
노드 포화 99%   : CE counts last 60 minutes: mean=0.99, max=0, std=0.00, slope=0.00, nonzero_frac=1.00
노드 100% 고정  : CE counts last 60 minutes: mean=1.00, max=1, std=0.00, slope=0.00, nonzero_frac=1.00
```

5개 필드 중 **2개가 노드 경로에서 상수가 됩니다.**

| 필드 | 노드 경로에서의 거동 | 원인 |
|---|---|---|
| `max` | **항상 `0`** (사용률이 정확히 100% 일 때만 1) | `max={int(recent.max())}` — 0.0~1.0 을 정수 절단 (`:413`) |
| `nonzero_frac` | **항상 `1.00`** (CPU 사용률이 정확히 0 인 경우는 없음) | `(recent > 0).mean()` (`:414`) |
| `mean` / `std` / `slope` | 유효 | — |

### baseline 은 전 경로 공용 상수이고, **액침 노드용 baseline 은 없습니다**

```python
BASELINE_TEXT = ("CE counts last 60 minutes: mean=0.00, max=0, std=0.00, "    # :387
                 "slope=0.00, nonzero_frac=0.00")
...
if self._baseline is None:                      # :426
    self._baseline = await self._embed(self.BASELINE_TEXT)   # :427  액터당 1회, 양 경로 공용
```

- 노드별·대상별 baseline 분기가 **없습니다**. ESXi 와 액침 노드가 **같은 기준 벡터**를 씁니다
- 이 텍스트의 의미는 "CE 0 건" 입니다. 노드 경로에 대입하면 **"CPU 사용률 0 = 완전 유휴 노드"** 가 기준이 됩니다
- 점수는 `1 − cos(현재 텍스트, 기준 텍스트)` (`:429-431`)

**→ 평가(확인이 아닌 해석):** 액침 노드 경로의 `llm_embedding` 점수는 구조상
**"노드가 유휴 상태에서 얼마나 벗어나 있는가" 에 반응**합니다. 부하가 높은 정상
노드가 높은 점수를 받게 되며, 장애 전조와의 관계는 설계상 보장되지 않습니다.
PUE 부하 시험 중에는 전 노드가 고부하이므로 이 점수가 상시 높게 나올 수 있습니다.

### 참고 — 노드 경로의 **4개 모델이 전부** `cpu_series` 를 받습니다

```python
("chronos",             self.chronos.predict.remote(cpu_series)),      # :561
("moirai",              self.moirai.predict.remote(cpu_series)),       # :562
("anomaly_transformer", self.anomaly_t.predict.remote(cpu_series)),    # :564
("llm_embedding",       self.llm_embed.predict.remote(cpu_series)),    # :565
```

나머지 3종도 CE 전제가 코드에 남아 있습니다 (파라미터명 전부 `ce_values`).

| 모델 | CE 전제의 흔적 |
|---|---|
| Chronos | `score = min(1.0, peak / (mean + 1e-9) / 20.0)` (`:125`) — CE 버스트 비율 기준으로 `/20` 정규화 |
| Anomaly Transformer | 체크포인트 `threshold` 사용, 주석 "**CE 분포 변동에 따라 재보정**", `AT_THRESHOLD` 환경변수 오버라이드 (`:204,216,228`) |
| MOIRAI | 파라미터명 `ce_values` |

→ **액침 노드 경로는 CE 기준으로 보정된 모델에 CPU 사용률을 입력합니다.**
이것은 "지표가 없어 제외" 와는 다른 종류의 문제(**입력 의미 불일치**)이며,
보고서의 모델별 "설명" 칸을 쓸 때 이 사실을 반영해야 합니다.

### 수정 대상 → **§8 개선 과제 목록으로 이관. 실행하지 않습니다**

보고서는 **실증 기간(2026-06-10 ~ 12-09)의 시스템 상태**를 기술하는 문서이므로,
지금 코드를 고치면 보고서 기술과 실제 코드가 다시 어긋납니다.
**순서: 보고서 확정 → 코드 수정 → 수정 이력 별도 기록.** §8 참조.

---

## 6. 보고서 문안 제안

> 본 장애예측 시스템은 **대상에 따라 앙상블 구성이 다르다.** 구현은 5종의
> 예측 모델을 모두 호출하되, 대상별 가중치 표에 따라 가중치 0 인 모델을
> 집계에서 제외한다. 그 결과 **양 경로 모두 4종이 확률 산출에 기여**하며,
> 제외되는 모델만 서로 다르다.
>
> | 모델 | ESXi 서버 대상 | 액침 노드 대상(본 실증) |
> |---|---|---|
> | Chronos | 0.25 | 0.30 |
> | MOIRAI | 0.15 | 0.25 |
> | XGBoost | 0.35 | **0.00 (제외)** |
> | Anomaly Transformer | 0.25 | 0.30 |
> | NPU LLM Embedding | **0.00 (로깅 전용)** | 0.15 |
> | 합계 | 1.00 | 1.00 |
>
> 액침 노드에서 XGBoost 가 제외되는 것은 구현 결함이나 데이터 수집 누락이
> 아니라 해당 모델의 입력 정의에 따른 것이다. XGBoost 는 메모리 정정오류(CE)
> 시계열에서 산출한 18개 피처로 학습된 모델이며, 실제 값이 부여되는 9개가
> 모두 CE 기반이다. 액침 노드에 탑재된 GPU 는 소비자용 제품으로 ECC 를
> 지원하지 않아(`nvidia-smi` ECC 전 항목 N/A) 해당 지표가 하드웨어 수준에서
> 생성되지 않으며, 호스트 메모리 정정오류 역시 실증기간 전체에 걸쳐 0건이었다.
> 따라서 액침 노드에 대해서는 입력 피처가 원리적으로 구성되지 않으며,
> 구현 또한 이를 반영하여 해당 모델을 가중치 0 으로 제외한다.
>
> 한편 NPU LLM Embedding 은 입력 시계열의 통계 요약을 텍스트로 구성하여
> Qwen3-Embedding-4B 로 임베딩하고 정상 기준 벡터와의 코사인 거리를 이상점수로
> 산출하는 **독립 예측 모델**이며, 액침 노드 경로에서만 실질 가중치(0.15)를
> 가진다. 즉 **NPU 가 장애확률 산출에 직접 기여하는 것은 액침 노드 경로뿐이다.**
>
> 경로별 입력 시계열은 다음과 같이 다르다. ESXi 서버 대상 경로는 메모리
> 정정오류(CE) 건수 시계열을, 액침 노드 대상 경로는 노드 CPU 사용률
> 시계열(1분 간격, 60분)을 입력으로 사용한다. 즉 액침 노드 경로의 시계열
> 모델들은 CE 가 아닌 자원 사용률을 관측 대상으로 한다.

### ★ 보고서 "설명" 칸 작성 시 주의 — 액침 노드 경로의 입력은 CPU 사용률입니다

| 모델 | 액침 노드 경로의 실제 입력 | 보고서 "설명" 칸 권장 문구 |
|---|---|---|
| Chronos | CPU 사용률 60분 시계열 | 자원 사용률 시계열의 단기 예측 피크/현재 평균 비율 |
| MOIRAI | 동일 | 자원 사용률 시계열의 예측 편차 |
| Anomaly Transformer | 동일 | 자원 사용률 시계열의 재구성 오차 |
| NPU LLM Embedding | 동일 (통계 요약 텍스트로 변환 후 임베딩) | 자원 사용률 요약의 임베딩과 정상 기준 벡터 간 거리 |
| XGBoost | **입력 없음 (제외)** | CE 기반 18 피처 — 액침 노드에 해당 지표 부재 |

⚠ **"CE 통계 피처 기반" 으로 쓰면 안 됩니다.** 그 표현은 ESXi 경로에만 해당하며,
`README.md:114` / `docs_immersion/03_ai_models.md:21` 의 해당 서술이 그대로
인용되었을 가능성이 있습니다 (§5-5).

### 각주 근거 (작성자 확인용)

| 각주 대상 | 파일·라인 | 인용 |
|---|---|---|
| ESXi 가중치 | `k8s/rayserve/ensemble_app.py:450-453` | `self.weights = {"chronos":0.25, "moirai":0.15, "xgboost":0.35, "anomaly_transformer":0.25, "llm_embedding":0.0}` |
| 액침 노드 가중치 | `k8s/rayserve/ensemble_app.py:456-460` | `self.weights_node = {"chronos":0.30, "moirai":0.25, "anomaly_transformer":0.30, "llm_embedding":0.15, "xgboost":0.0}` |
| 주석 (ESXi) | `ensemble_app.py:449` | `# ESXi 추론 — 기존 4 predictor 가중치 (llm_embedding은 Phase A 로깅만).` |
| 주석 (노드) | `ensemble_app.py:454-455` | `# 노드 self-monitoring 가중치 — XGBoost는 노드용 학습 모델 없어 0 (dummy).` |
| dummy 호출 | `ensemble_app.py:563` | `("xgboost", self.xgboost.predict.remote({})),   # 노드용 학습 모델 없음 — dummy` |
| 빈 입력 처리 | `ensemble_app.py:183-186` | `if not features: ... return {"anomaly_score": None, "model": "xgboost", "error": "no features"}` |
| 가중치 0 제외 로직 | `ensemble_app.py:79` | `weighted = [m for m, w in weights.items() if w > 0]` |
| 재정규화 | `ensemble_app.py:85` | `return sum(scores[m]*weights[m] for m in used) / total_w, used, excluded` |
| 18 피처 정의 | `scripts/retrain_xgboost.py:27-33` | `FEATURE_COLS = [...]` (18개) |
| 하드웨어 9개 NaN | `scripts/retrain_xgboost.py:62-67`, `ensemble_app.py:330-331` | `f[k] = float("nan")` |
| 대상 서버 | `retrain_xgboost.py:178`, `ensemble_app.py:461` | `["vmgnode18","vmgnode23","vmgnode26","vmgnode30"]` |
| CE 메트릭 질의 | `ensemble_app.py:268` | `sum by (server) (memory_errors_correctable{server="…"})` |
| CE 생성 주체 | `k8s/cronjobs/ce-simulator.yaml:40-43,54` | `vmgnode18/23/26/30` 만 생성 |
| LLM Embedding 독립성 | `ensemble_app.py:380-415` | `class LLMEmbeddingAnomalyPredictor: """CE 시계열을 텍스트로 요약 → Qwen3-Embedding(NPU) 임베딩 → baseline 거리 → anomaly score."""` |
| 모델 입력 차원 | `models/checkpoints/xgboost_model.json` | `num_feature = 18`, `feature_names` 18개 |

---

## 7. 남은 조치

| 항목 | 상태 |
|---|---|
| node2~4 ECC 미지원 직접 확인 | 전원 투입 후 `nvidia-smi -q -d ECC` 재확인 → "추정" 을 "확인" 으로 격상 |
| 실증기간 장애 사례 메트릭 기반 재집계 | Prometheus/VM 복구 후 |
| **MLflow 실험 기록의 성능 수치 확인** | node3 배치, 현재 다운. **재가동 후 `memory_failure_pred` 실험의 log_metrics 전수 확인** — §5-5 에서 유일하게 미확인으로 남은 범위 |
| `README.md` / `docs_immersion/03_ai_models.md` 정정 | ESXi 산식의 대상 명시 누락 + "XGBoost 피처 보강" 오기 (§5-4, §5-5) — **별도 승인 대기** |
| retrain-xgboost CronJob 처리 방침 | 현재 `suspend: true`. **액침 전용 운용이라면 비활성 유지가 타당** — 판단 필요 |
| (5) 재학습 실패 사유 | **추정으로 종결** (로그 소실, 결론에 영향 없음) — 추가 조사하지 않음 |

---

## 8. 개선 과제 목록 — **실행하지 않습니다 (보고서 확정 후)**

> 보고서는 실증 기간(2026-06-10 ~ 12-09)의 시스템 상태를 기술하는 문서입니다.
> 지금 코드를 고치면 보고서 기술과 실제 코드가 다시 어긋납니다.
> **순서: ① 보고서 확정 → ② 코드 수정 → ③ 수정 이력을 별도 문서로 기록.**
> 아래 항목은 ②의 작업 목록이며, 현 시점에서는 기록만 합니다.

### 8-1. 코드 — 입력 의미 불일치 (A군)

| # | 대상 | 내용 | 비고 |
|---|---|---|---|
| A1 | `ensemble_app.py:381` docstring, `:424` 파라미터명 `ce_values` | 입력이 CE 에 한정되지 않음을 반영 (`series` 등) | 서술 정정 |
| A2 | `ensemble_app.py:412-414` `_series_to_text` | 지표명을 인자로 받아 생성 (`f"{metric} last 60 minutes: …"`). 노드 경로는 `"CPU utilization"` | ★ 운영 코드가 CPU 사용률을 `"CE counts"` 로 선언 중 |
| A3 | `ensemble_app.py:413` `max={int(recent.max())}` | 정수 절단 제거 → `:.2f`. 현재 노드 경로에서 **항상 0** | 정보 손실 |
| A4 | `ensemble_app.py:387,426-427` `BASELINE_TEXT` | 대상별 baseline 분리. 현재 ESXi·액침 공용 단일 상수, 노드용 없음 | ★ 8-2 의 원인 |
| A5 | Chronos `:125` `/20.0`, AnomalyTransformer `:204,216` `threshold` | 노드 경로 입력(CPU 사용률)에 맞춘 재보정 필요 여부 검토 | **재보정 시험 필요** — 별건 |

### 8-2. 설계 — 모델 입력 구성 (B군)

| # | 내용 | 근거 |
|---|---|---|
| B1 | **MOIRAI 는 다변량 모델인데 단일 계열(CPU 사용률)만 입력받습니다** — 설계 의도 미달 | `ensemble_app.py:143` `target_dim=1, feat_dynamic_real_dim=0, past_feat_dynamic_real_dim=0` / 호출 `:562` |
| B2 | **입력 지표가 CPU 사용률 하나뿐입니다.** GPU 온도·전력·메모리, NPU 온도·전력이 모델 입력으로 들어가지 않습니다 — 모니터링은 수집하지만 예측에는 쓰이지 않습니다 | `_get_node_cpu_series` (`:311-324`) 가 노드 경로의 유일한 입력원 |
| B3 | ★ **baseline 이 "유휴 상태" 기준이라 고부하 정상 노드가 높은 점수를 받는 구조입니다** | `BASELINE_TEXT` = 전 필드 0 (`:387`), 점수 = `1 − cos(현재, 기준)` (`:429-431`) |

### 8-3. ★★ B3 의 실증 데이터 영향 — 재가동 후 확인 (최우선)

**실증 기간 중 PUE 부하가 상시 걸려 있었으므로, `llm_embedding` 점수가 그 영향을
받았을 가능성이 있습니다.** 가중치 0.15 로 `failure_pred_score` 에 직접 들어갑니다.

확인 항목:

| # | 확인할 것 | 방법 |
|---|---|---|
| 1 | 부하 구간 vs 유휴 구간의 `llm_embedding` 점수 분포 비교 | `failure_pred_model_score{model="llm_embedding"}` 를 PUE 부하 가동/정지 구간으로 분할. **VictoriaMetrics 조회** (Prometheus 아님) |
| 2 | 전체 `failure_pred_score` 에 미친 기여 | 0.15 × llm_embedding 성분을 분리하여 합산 점수와 비교 |
| 3 | 부하와의 상관 | 노드별 `llm_embedding` 점수 vs `pue:gpu_power_watts` / CPU 사용률 상관계수 |
| 4 | 유의하면 **보고서에 한계로 기술** | 판단은 작성자·귀하 |

구간 분할 기준은 §5-6 의 구조적 근거(baseline = 유휴)와 B2(입력이 CPU 사용률 단일)를
함께 제시해야 설명이 성립합니다.

### 8-4. 문서 — 대상 명시 누락·오기 (C군). 보고서 확정 후 **같은 문안으로 일괄 정정**

| 파일·라인 | 내용 |
|---|---|
| `README.md:114` | "XGBoost \| 0.35 \| CE 통계 피처로 장애 확률 산출" — 대상 명시 없음 |
| `README.md:116` | "NPU LLM Embedding \| (간접) \| **XGBoost 피처 보강**" — **오기** |
| `README.md:119` | `= 0.25×Chronos + 0.15×MOIRAI + 0.35×XGBoost + 0.25×AT` — ESXi 전용 산식을 시스템 산식으로 기술 |
| `docs_immersion/03_ai_models.md:12` | 동일 산식 |
| `docs_immersion/03_ai_models.md:14` | "NPU Embedding: 피처 벡터로 XGBoost에 공급" — **오기** |
| `docs_immersion/03_ai_models.md:21` | "XGBoost \| 0.35 \| … **가장 신뢰도 높은 신호**" — 액침 노드에서는 미참여 |
| `docs_immersion/03_ai_models.md:23` | "NPU LLM Embedding \| (간접)" — **오기** |

### 8-5. 그 외 확인 대기 (재가동 후)

| # | 항목 |
|---|---|
| D1 | node2~4 `nvidia-smi -q -d ECC` 직접 확인 → §2 (3)의 "추정" 을 "확인" 으로 격상 |
| D2 | 실증기간 장애 사례 **메트릭 기반 재집계** (§5-3 은 문서 기준) |
| D3 | MLflow `memory_failure_pred` 실험의 `log_metrics` 전수 확인 (§5-5 의 유일한 미확인 범위) |
| D4 | retrain-xgboost CronJob 처리 방침 — 현재 `suspend: true` |

---

## 9. ★ 가속기 지표 배제 확인 — **전부 없습니다. "입력은 CPU 사용률 단일 계열" 로 확정됩니다**

보고서에 "액침 노드 경로의 입력은 CPU 사용률" 로 명시하기 위한 배제 검증 결과입니다.

| # | 확인 항목 | 결과 | 근거 |
|---|---|---|---|
| 1 | `ensemble_app.py` 전체에서 `DCGM_FI_*` / `furiosa_npu_*` 조회 | **0건** | `grep -n "DCGM_FI\|furiosa_npu\|GPU_TEMP\|POWER_USAGE"` → 일치 없음 |
| 2 | predictor 클래스 내부의 추가 메트릭 조회 | **없음** | Chronos(`:102`) / MOIRAI(`:134`) / XGBoost(`:167`) / AnomalyTransformer(`:199`) 클래스에 HTTP·쿼리 호출 전무. `LLMEmbeddingAnomalyPredictor` 만 `aiohttp` 를 쓰나 대상은 **임베딩 서비스**(`npu_url` = `npu-embed-svc:8000/v1/embeddings`)이며 메트릭 엔드포인트가 아님 |
| 3 | `self-pred-push` 가 호출 시 전달하는 것 | **없음** | `requests.get(f"{API_URL}{path}", timeout=60)` — 쿼리 파라미터·본문 없는 단순 GET (`self-pred-push.yaml:36-39`) |
| 4 | 전처리에서 `cpu_series` 에 다른 지표를 합치는 곳 | **없음** | `cpu_series` 등장 위치 전수(`:559,561,562,564,565,570`). `:570` 의 `cpu_last` 는 응답 표시용 필드이며 모델 입력이 아님 |
| 5 | XGBoost 의 NaN 고정 9개 피처 목록 | **GPU/NPU 지표 0개** — 아래 | `retrain_xgboost.py:62-67` |

### 유일한 메트릭 조회 경로는 2개뿐입니다

| 함수 | 질의 | 사용처 |
|---|---|---|
| `_get_ce_values` (`:257`) | `sum by (server) (memory_errors_correctable{server="…"})` | **ESXi 경로 전용** (`:531`) |
| `_get_node_cpu_series` (`:311`) | `1 - avg by(instance)(rate(node_cpu_seconds_total{instance="…",mode="idle"}[1m]))` | **액침 노드 경로 전용** (`:559`) |

`_prom_query` (`:297`, 순간값 조회)는 **정의만 있고 호출처가 없습니다** — 미사용 함수입니다.
즉 잠재적인 추가 조회 경로도 없습니다.

### (5) NaN 고정 9개 — ★ 전부 호스트·BMC 레벨이고, 가속기 지표가 하나도 없습니다

| 인덱스 | 피처 | 계산 여부 | 지표 계층 |
|---|---|---|---|
| 0–8 | `ce_count_1h` / `ce_count_24h` / `ce_count_72h` / `ce_slope_24h` / `ce_burst_ratio` / `ce_burst_flag` / `ce_max` / `ce_std` / `ce_acceleration` | CE 시계열에서 계산 | 메모리 정정오류 |
| 9 | `cpu_temp_mean_1h` | **NaN 고정** | 호스트 CPU 온도 |
| 10 | `cpu_temp_slope_6h` | **NaN 고정** | 호스트 CPU 온도 |
| 11 | `psu_voltage_stddev_1h` | **NaN 고정** | BMC 전원 |
| 12 | `fan_rpm_anomaly` | **NaN 고정** | BMC 팬 |
| 13 | `system_uptime_days` | **NaN 고정** | 호스트 |
| 14 | `power_consumption` | **NaN 고정** | BMC 전력 |
| 15 | `cpu_usage_mean_1h` | **NaN 고정** | 호스트 워크로드 |
| 16 | `memory_used_pct` | **NaN 고정** | 호스트 메모리 |
| 17 | `swap_usage_pct` | **NaN 고정** | 호스트 메모리 |

**→ 설계 단계에서도 GPU·NPU 지표는 입력으로 상정되지 않았습니다.**
XGBoost 계열은 **호스트 DIMM 의 정정오류/정정불가오류 기반 메모리 장애 예측**
모델군이며, 가속기는 애초에 대상 범위가 아니었습니다.
따라서 "GPU 지표를 연결하지 않은 누락" 이 아니라 **"모델군의 대상 범위가
호스트 메모리였고, 가속기는 후속 확장 영역"** 으로 기술하는 것이 정확합니다.
(§8-2 B2 의 성격도 이에 따라 "누락" 이 아니라 "미확장" 으로 보아야 합니다.)

### 확정 문구

> 액침 노드 대상 자가진단 경로의 모델 입력은 **노드 CPU 사용률 단일 시계열**
> (`node_cpu_seconds_total` 기반, 1분 간격 60분)이다. GPU·NPU 지표는
> 모니터링 체계에서 수집·시각화·경보에는 활용되나, **예측 모델의 입력으로는
> 사용되지 않는다.** 이는 본 시스템의 예측 모델군이 호스트 메모리 오류
> (CE/UE)를 대상으로 설계된 데 따른 것이며, 가속기 지표의 입력 확장은
> 후속 과제이다.

---

## 10. 실측 근거 확보 과제 — 재가동 후 (보고서 한계 기술용)

> "가속기 장애가 예측 점수에 반영되지 않았다" 를 데이터로 보이기 위한 조회 설계.
> **숨길 내용이 아니라 후속 과제(가속기 지표 입력 확장)의 필요성 근거로 기술합니다.**

### 10-1. node2 GPU 사망 구간 (2026-10-30 ~ 11-25)

| # | 조회 | 비고 |
|---|---|---|
| 1 | `failure_pred_score{target_type="node"}` 전 노드, 해당 구간 | **VictoriaMetrics** (`10.233.12.48:8428`) — Prometheus 아님 |
| 2 | node2 점수 vs 나머지 4노드 점수 차이 (평균·분포) | 유의한 차이가 없으면 "반영되지 않음" 의 직접 근거 |
| 3 | GPU 사망 시점(10-30 03:24 UTC) 전후 점수 변화 | 계단 변화 유무 |
| 4 | 같은 구간 `failure_pred_model_score{model=…}` 4종 분해 | 어느 모델도 반응하지 않았는지 확인 |

★ 구조적 예측: node2 의 **CPU 사용률**은 GPU 사망과 무관하게 유지되었을 것이므로,
입력이 CPU 사용률 단일 계열인 이상 점수 변화가 없어야 합니다. 이것이 확인되면
§9 의 배제 확인과 합쳐 **"입력 설계상 가속기 장애는 반영될 수 없다"** 가 성립합니다.

### 10-2. XID 발생 시점 vs 점수 (실증 기간 전체)

| # | 조회 |
|---|---|
| 1 | XID 79 발생 4회의 정확한 시각 확정 (문서 + `DCGM_FI_DEV_XID_ERRORS` 계열 존재 구간) |
| 2 | 각 발생 전후 ±24h 의 `failure_pred_score` 추이 |
| 3 | 발생 전 6/12/24h 시점의 점수 — 설계상 Positive 윈도우(`label_generator.py:23`)와 대조 |

⚠ 주의: `DCGM_FI_DEV_XID_ERRORS` 계열은 **2026-10-15 02:20 ~ 11-25 04:30 구간에만
존재**하고 전 표본 값이 79.0 이었으며, 9초 정전으로 래치가 해제되며 사라졌습니다.
**계열 부재가 정상 상태**이므로, 조회 시 이 구간 제약을 함께 명시해야 합니다.

### 10-3. llm_embedding 부하 민감도 (§8-3 과 동일 건)

PUE 부하 가동/정지 구간으로 분할하여 `failure_pred_model_score{model="llm_embedding"}`
분포 비교. baseline 이 유휴 기준(§5-6)이므로 부하 구간에서 상시 높게 나왔을 가능성.

---

## 11. ★★ LLM Embedding 가용률 원인 — **추정이 실측으로 바뀌었습니다** (2026-12-18 측정)

§5-6 과 가용률 분석에서 "(다) 구조 + 용량" 으로 판정하되 **큐·타임아웃 기작은 추정**
이라고 명시했던 부분입니다. 2026-12-18 실측으로 **확인**으로 승격합니다.

### 측정 조건

| 항목 | 값 |
|---|---|
| 대상 | `npu-embed-svc` (10.233.27.220:8000) `/v1/embeddings` |
| 요청 본문 | `{"model":"qwen3-embed","input":"<노드 경로 생성 텍스트>"}` — 가동 코드(`:419`)와 동일 |
| 입력 토큰 | **41 tokens** (`usage.prompt_tokens`), 임베딩 차원 **2560** |
| 파드 | `npu-embed` 1 replica, node5, ★ **PUE 부하 발생기 정지 상태 (replicas=0)** |
| 모델 적재 | 기동 후 Ready 까지 **6분 23초** (artifact 7.5 GiB, `tp=8`) |

### 결과 1 — 단일 요청은 1초 미만입니다

| | 초 |
|---|---|
| 첫 호출 (cold, BASELINE_TEXT) | 0.736 |
| 순차 20회 최단 | **0.658** |
| 순차 20회 중앙값 | **0.800** |
| 순차 20회 최장 | **0.909** |

→ **"단일 추론이 3초를 넘어서 타임아웃" 은 사실이 아닙니다.** 1건만 보면 여유가 있습니다.

### 결과 2 — ★ 동시 요청은 직렬화됩니다. 여기서 깨집니다

| 동시 요청 수 | 성공 | 최단 | 최장 | **3초(`NPU_EMBED_TIMEOUT_S`) 초과** | 4초(`MODEL_TIMEOUT_SEC`) 초과 |
|---|---|---|---|---|---|
| 5 (실제 사이클 — 12절 참조) | 5/5 | 0.658s | 3.361s | **1건** | 0건 |
| 9 (가상 조건 — 두 버스트 충돌 시 상당) | 9/9 | 0.755s | **7.780s** | **6건** | 5건 |

최장 7.78초 ≈ 0.86초 × 9. **배치 처리가 없고 큐 위치에 비례해 선형 증가합니다.**

> ★ "9건" 은 당초 ESXi 4 + 노드 5 로 보았으나 **틀렸습니다** (12절). 실제
> 사이클은 5건이며, 9건은 `self-pred-push`(5건)와 `inference-watchdog`(5건)
> 버스트가 겹칠 때에 가까운 가상 조건으로 읽어야 합니다.
HTTP 는 전부 200 입니다 — **실패가 아니라 늦을 뿐이고, 늦은 것을 호출자가 버립니다.**

### 결과 3 — ★ 노드별 가용률의 단조 패턴이 설명됩니다

`_predict_node_single` 는 `asyncio.gather(*[... for n in self.nodes])` 로
`["node1","node2","node3","node4","node5"]` **순서대로** 요청을 투입합니다.
직렬 처리 + 큐 위치 비례 지연이면 **노드 순서 = 큐 순서 = 지연 순서**입니다.

| 노드 | 큐 위치 | 측정 가용률 |
|---|---|---|
| node1 | 1 | **0.856** |
| node2 | 2 | **0.810** |
| node3 | 3 | **0.011** |
| node4 | 4 | **0.001** |
| node5 | 5 | **0.000** |

3초 ÷ 0.8초 ≈ 3.75 — **절단면이 3번째 자리 부근에 오는 것이 실측과 일치합니다.**
node3 이하가 0 에 수렴한 것은 노드의 문제가 아니라 **호출 순서의 문제**입니다.

> 보고서에 노드별 수치는 넣지 않기로 확정했으므로(작성자 지시), 이 표는 docs 에만 둡니다.

### 결과 4 — 부하 발생기의 요청량 (★ 2026-12-18 정정)

> **정정 이력:** 최초 기술은 `INTERVAL_SEC=0.4` → **초당 2.5건 = 용량의 2배**
> 였습니다. **틀렸습니다.** 발생기 코드(`k8s/pue-load/npu-load-generator.yaml`)를
> 다시 읽어 확인한 결과, 루프가 **blocking 순차**입니다:
>
> ```python
> while True:
>     with urllib.request.urlopen(req, timeout=30) as resp:   # 완료까지 대기
>         resp.read()
>     ...
>     time.sleep(interval)
> ```
>
> 동시 요청을 쏘는 것이 아니라 **1건을 끝내고 나서 쉽니다.** 따라서 실제 속도는
> `1 / INTERVAL` 이 아니라 **`1 / (지연 + INTERVAL)`** 입니다.

| | 값 |
|---|---|
| 측정 처리 용량 | 1 ÷ 0.80초 = **초당 약 1.25건** (75 건/분) |
| 발생기 **산정** 속도 | 1 ÷ (0.80 + 0.40) = **초당 약 0.83건** (50 건/분) |
| 발생기 점유율 | 0.83 ÷ 1.25 = **약 67%** |

**"용량의 2배" 가 아니라 "용량의 약 2/3" 입니다.** 결론의 방향은 바뀌지 않지만
**기작이 다릅니다**:

| | 틀린 설명 | 맞는 설명 |
|---|---|---|
| 큐 상태 | 상시 포화 | **상시 2/3 점유. 평균적으로는 포화 아님** |
| 앙상블이 밀리는 이유 | 포화된 큐 뒤에 붙어서 | **앙상블이 매분 5건을 동시에 쏘고, 그 버스트가 진행 중인 발생기 요청 뒤에 줄 서기 때문** |

즉 문제는 **평균 처리량이 아니라 버스트 + 직렬화**입니다. 동시 5건의 마지막
요청은 진행 중인 발생기 요청 1건 + 앞선 앙상블 4건 = **5 × 0.8 = 4.0초**를
기다리게 됩니다 — 3초 절단면 바로 위입니다.

★ 그리고 발생기에는 **자기 억제**가 있습니다 (`THROTTLE_LATENCY_SEC=5.0`):
단일 요청이 5초를 넘으면 interval 을 1.5배씩 늘려 최대 2.0초까지 물러섭니다.
동시 9건 조건에서 최장 7.78초가 나왔으므로 **실가동에서는 억제가 실제로
걸렸을 가능성이 있습니다.** 걸렸다면 발생기 점유율은 67% 보다 낮아집니다.

> **위 수치는 전부 코드 기준 산정값입니다.** 발생기 쪽 요청 카운터 메트릭이
> 없어 **실측은 미확인**입니다. `scripts/maintenance/measure_npu_embed.sh queue`
> 가 발생기 자신의 로그(`reqs=` 증가분)에서 **실측**하도록 작성해 두었습니다 —
> 재가동 후 이 값으로 대체하십시오.

### ★ 결과 5 — `NPU_EMBED_TIMEOUT_S` 3 → 10 은 **적용해도 효과가 없습니다**

지시하신 조치 3번을 적용하지 않았습니다. 사유는 타임아웃이 3중으로 중첩되어
있고 **바깥쪽이 더 짧기** 때문입니다.

| 계층 | 값 | 설정 위치 | 초과 시 |
|---|---|---|---|
| ① aiohttp | `NPU_EMBED_TIMEOUT_S` = **3** | `ensemble_app.py:395` (env 미설정 → 코드 기본값) | 해당 모델만 이번 사이클 제외 |
| ② Ray 모델 호출 | `MODEL_TIMEOUT_SEC` = **4.0** | `ensemble_app.py:35` (env 미설정 → 코드 기본값) | 해당 모델만 제외 |
| ③ watchdog | `THRESHOLD_SECONDS` = **5.0** | `inference-watchdog` env (명시 설정) | 3회 연속 → **`pue-gpu-load` replicas=0, 자동 복구 없음** |

①을 10으로 올려도 ②가 4.0초에서 먼저 중단시킵니다. **읽히기는 하지만 도달하지
않는 값** — 유형 9(phantom knob)를 새로 만드는 셈입니다.
②를 10으로 올리면 ③의 5.0초를 넘겨 **PUE 측정이 멈추고 수동 복구가 필요합니다**
(11/25 사고와 같은 상태).

→ **실효 상한은 10초가 아니라 4초입니다.** 타임아웃을 올리는 것이 아니라
**큐에 넣는 건수를 줄이는 방향이 맞습니다.**

★ 다만 **ESXi 호출 제거로는 건수가 줄지 않습니다** — 그 경로는 호출된 적이
없습니다 (12절). 줄일 수 있는 것은 `inference-watchdog` 의 30초 주기 버스트와
부하 발생기 쪽입니다.

### ★★ 결과 6 — 조치 1 의 충분성은 **아직 확인되지 않았습니다**

0.8초 × 5건 = 4.0초라는 계산은 **부하 발생기를 끈 조건**에서만 성립합니다.
실가동에는 발생기가 **용량의 약 2/3**(초당 약 0.83건, 결과 4)을 상시 점유합니다. 위 "동시 5건"
표(3초 초과 1건)는 **발생기 OFF 측정값이므로 실가동 성능이 아닙니다.**

> **"조치 1 이 정확한 조치였다" 로 결론을 닫지 않습니다.**
> 발생기 ON 조건에서 재측정하기 전까지는 **미확정**입니다.
> 구조적 방향(큐 투입 건수 축소)이 맞다는 것까지만 확인된 상태입니다.

#### 재가동 후 측정 — C-2 추가분 (작성자 지시 2026-12-18)

| # | 측정 | 조건 |
|---|---|---|
| 1 | 동시 5건의 최단 / 중앙값 / 최장, **3초 초과 건수**, 4초 초과 건수 | **발생기 ON**, `INTERVAL_SEC=0.4` 현행 유지 |
| 2 | `npu-embed` 큐 지연 추이 — `THROTTLE_LATENCY_SEC=5.0` 이 **실제로 어느 수준에서 억제에 들어가는지** | 동일 |
| 3 | 조치 1 적용 후 node1~node5 `model_ok` 실측 가용률 비교 | **24시간 이상 연속 관측** |

#### ★ 판정 기준 (사전 고정)

| 결과 | 판정 | 후속 |
|---|---|---|
| 5건 중 **3건 이상**이 3초 안에 들어옴 | **조치 1 로 개선됨** | 현행 유지 |
| 여전히 **2건 이하** | **구조적 한계** | 아래 3안 중 검토 |

구조적 한계로 판정될 경우의 검토 대상:

| 안 | 내용 | ★ 상충 |
|---|---|---|
| ㄱ | 발생기 `INTERVAL_SEC` 상향 | **PUE 측정 부하와 직접 상충** — NPU 부하 수준이 바뀌면 측정 조건이 달라짐 |
| ㄴ | `npu-embed` 측 요청 **우선순위 분리** | 발생기와 예측 경로를 분리 (상충 없음, 구현 필요) |
| ㄷ | 앙상블 **호출 주기 조정** (`self-pred-push` 매분) | 예측 해상도 저하 |

기준을 **측정 전에 고정**합니다 — 측정 후에 기준을 정하면 결과에 맞춰 기준이
움직입니다.

### 근본 해결 후보 (실행하지 않음 — 개선 과제)

| # | 조치 | 효과 |
|---|---|---|
| 1 | `npu-load-generator` 와 앙상블의 **엔드포인트 분리** (전용 파드/큐) | PUE 부하가 예측 경로를 밀어내지 못하게 함 |
| 2 | `npu-embed` replicas 증설 또는 **배치 처리 활성화** | 직렬화 해소 |
| 3 | `asyncio.gather` 투입 순서 **라운드로빈/셔플** | 특정 노드가 상시 손해 보는 구조 제거 |
| 4 | `max_ongoing_requests` 설정 + 큐 깊이 메트릭 노출 | 포화를 관측 가능하게 함 |

> ★ 3번은 가용률을 고르게 만들 뿐 총량은 그대로입니다. **"node5 가 0.000" 이
> **"전 노드가 0.33" 으로 바뀌는 것**이므로, 1·2 없이 3만 하면 안 됩니다.

---

## 12. ★★★ 조치 1 의 효과 — **없습니다. ESXi 경로는 호출된 적이 없습니다**

작성자 지시(2026-12-18)로 "두 버스트가 겹치는가" 를 확인하다가, 그보다 앞선
전제가 틀렸음을 발견했습니다.

### 12-1. `self-pred-push` 는 ESXi 경로를 호출하지 않습니다

`k8s/cronjobs/self-pred-push.yaml:83-89` — **2026-05-18 부터 주석 처리**

```python
metrics.extend(emit_lines(fetch_predictions("/predict/node/all"), "node"))
# ESXi 추론 비활성 — CronJob suspend 와 함께 호출 라인 제거 (2026-05-18).
# /predict/esxi/* 엔드포인트와 코드는 유지(수동 호출 가능). 복귀 필요 시 주석 해제.
# try:
#     metrics.extend(emit_lines(fetch_predictions("/predict/esxi/all"), "esxi"))
```

| 확인 | 결과 |
|---|---|
| 가동본 CronJob == 저장소본 | **일치** (바이트 비교) |
| 가동본에 활성 `esxi` 호출 | **없음** |
| 가동본에 활성 `node` 호출 | 있음 |
| `/predict/esxi/all` 의 다른 호출자 | **없음** — 저장소 전체 grep. `inference-watchdog`·`scripts/pue/*` 는 전부 `/predict/node/all` |
| `esxi-collector`·`esxi-edac`·`esxi-response` CronJob | **전부 `suspend=true`** |

### 12-2. 메트릭이 독립적으로 확증합니다 (VictoriaMetrics, 2026-12-01 12:00 UTC)

```
count(failure_pred_score) by (target_type)        →  {target_type="node"} = 5
count(failure_pred_model_score{target_type="esxi"}) →  (결과 없음)
```

**`target_type="esxi"` 계열은 존재한 적이 없습니다.** 실증 기간 내내
`failure_pred_score` 가 5계열이었다는 기존 관측과 정확히 일치합니다.

### ★ 12-3. 따라서 조치 1 은 실행 시점에 아무것도 바꾸지 않습니다

| 제가 적었던 것 | 실제 |
|---|---|
| "사이클당 임베딩 요청 **9건 → 5건**" | ★ **처음부터 5건이었습니다.** 9건인 적이 없습니다 |
| "ESXi 4건이 노드 경로를 밀어냈다" | ★ **그 4건은 발생하지 않았습니다** |
| "`failure_pred_model_score{target_type="esxi",model="llm_embedding"}` 계열이 소멸한다" | ★ **그 계열은 애초에 없습니다.** 소멸할 것이 없습니다 |

**커밋 `73cf7f5` 는 죽은 코드와 무의미한 가중치 항목을 지운 것으로는 타당하지만,
NPU 용량에 대한 효과는 0 입니다.** 커밋 메시지의 "9건 → 5건" 기술은 틀렸습니다.

### 12-4. ★ 그런데 겹치는 버스트가 **따로 있습니다** — `inference-watchdog`

작성자가 물은 "두 버스트" 는 없지만, 다른 두 번째 호출자가 있습니다.

| 호출자 | 엔드포인트 | 주기 | 사이클당 임베딩 요청 |
|---|---|---|---|
| `self-pred-push` (CronJob) | `/predict/node/all` | **60초** (`* * * * *`) | 5 |
| **`inference-watchdog`** | `/predict/node/all` | ★ **30초** (`CHECK_INTERVAL=30`, env 명시) | 5 |

**분당 3회 버스트 × 5건 = 15 req/min** 입니다 (제가 적었던 9 req/min 이 아닙니다).

| 질문 | 답 |
|---|---|
| 동시(병렬)인가 | **아니오** — 서로 다른 프로세스가 독립적으로 호출합니다 |
| 연속(순차)인가 | **아니오** — 동기화 수단이 없습니다 |
| 서로 다른 주기인가 | ★ **예 — 60초 vs 30초.** 위상이 자유 표류하므로 **충돌은 무작위**입니다 |
| 간격이 0.8초 안인가 | **무작위로 그럴 때가 있습니다.** 표류하므로 주기적으로 겹칩니다 |

### 12-5. 수정된 기작 — ESXi 없이도 설명됩니다

`_predict_node_single` 가 `asyncio.gather` 로 `node1~node5` **순서대로** 투입하고,
`npu-embed` 가 직렬 처리(0.8초/건)하므로:

| 큐 위치 | 완료 시각 | 3초 절단 | 관측 가용률 |
|---|---|---|---|
| node1 | ~0.8s | 통과 | 0.856 |
| node2 | ~1.6s | 통과 | 0.810 |
| node3 | ~2.4s | **경계** | 0.011 |
| node4 | ~3.2s | 초과 | 0.001 |
| node5 | ~4.0s | 초과 | 0.000 |

여기에 **발생기 요청 1건이 진행 중이면 전체가 0.8초 밀립니다** (발생기 점유율
약 67% → 버스트의 약 2/3 이 해당). 그러면 절단면이 node2 와 node3 사이로
내려옵니다 — **관측과 일치합니다.**

★ 독립 확증: 2026-12-01 12:00 UTC 시점에 `llm_embedding` 은 **2계열**뿐이고
나머지 3개 모델은 5계열이었습니다. **그 순간 점수가 나온 노드는 node1·node2
둘뿐**이라는 뜻입니다.

---

## 13. ★ 사전 등록 예측 — C-6 측정 **전에** 적습니다

> 작성자 지시: "측정 전에 예상을 문서에 적어 두십시오 (사후 합리화 방지)."
> 아래는 **2026-12-19 00:50 UTC 기준, 측정 이전**에 작성한 것입니다.

### 예측 1 — 조치 1 의 효과: **없음**

12절의 근거로, 재가동 후 측정에서 **조치 1 적용 전후의 차이가 관측되지 않을
것**으로 예측합니다. 비교 대상 자체가 없습니다 (ESXi 호출은 원래 0건).

### 예측 2 — C-6 판정: **"2건 이하 = 구조적 한계" 분기**

| 측정 | 예측값 | 판정 |
|---|---|---|
| 발생기 ON, 동시 5건 중 **3초 이내** | **2건** (node1·node2 상당) | ★ **구조적 한계** |
| 발생기 OFF, 동시 5건 중 3초 이내 | 3~4건 | (기준선. 판정에 쓰지 않음) |
| `count(failure_pred_model_score{model="llm_embedding"})` | **5** (변화 없음) | "9→5" 가 아님 |
| 노드별 가용률 패턴 | **단조 감소 유지** (node1·2 높고 node3 이하 ≈0) | 완화되지 않음 |

**예측이 맞으면** 곧바로 구조적 한계 분기로 가고, 3안 중 **ㄴ(요청 우선순위
분리)** 이 유일하게 상충 없는 선택지입니다
(ㄱ 은 PUE 측정 부하와 상충, ㄷ 은 예측 해상도 저하).

**예측이 틀리면** — 즉 3건 이상이 3초 안에 들어오면 — 12절의 분석에 빠진 요인이
있다는 뜻이므로 **분석을 다시 해야 합니다.** 조치 1 의 효과로 해석하지 않습니다
(조치 1 은 호출되지 않는 경로를 지운 것이므로 효과가 있을 수 없습니다).

### 예측 3 — `inference-watchdog` 가 범인 쪽에 가깝습니다

30초 주기 버스트가 60초 주기 버스트보다 **2배 많은 요청을 넣습니다.**
watchdog 을 끄면 임베딩 요청이 15 → 5 req/min 으로 줄어듭니다.

**단, 끄면 안 됩니다** — watchdog 은 PUE 부하를 자동 차단하는 안전장치입니다.
대신 **watchdog 의 점검 대상을 `/predict/node/all` 에서 `/health` 로 바꾸는
것**이 후보입니다 (응답시간만 보면 되므로 전 노드 추론이 필요하지 않습니다).
→ **개선 과제로만 올립니다. 실행하지 않습니다.**

> ★ 이것도 예측입니다. watchdog 의 기여분은 측정으로 분리해야 확정됩니다
> (`measure_npu_embed.sh queue` 를 watchdog ON/OFF 두 조건에서 실행).
