#!/bin/bash
# npu-embed 용량 측정 — C-2 측정군 (재가동 즉시 실행용)
#
# 측정 1  동시 요청 지연 분포        → latency
# 측정 2  부하 발생기 실측 속도·억제 → queue
# 측정 3  model_ok 가용률 (24시간)   → modelok
#
# ★ 판정 기준은 측정 전에 고정되어 있습니다 (측정 후에 정하면 결과에 맞춰 움직입니다):
#     발생기 ON 상태 동시 5건 중 3건 이상이 3초 이내 → 개선됨
#                                  2건 이하          → 구조적 한계
#   ★ 사전 등록 예측(13절): 2건 = 구조적 한계.
#     ESXi 경로는 호출된 적이 없으므로 조치 1 의 효과는 0 입니다(12절).
#   근거: docs/maintenance/20261218-xgboost-nonoperation.md §11
#
# ★ 발생기 ON/OFF 를 반드시 함께 기록합니다. 2026-12-18 측정은 OFF 조건이었고,
#   그 조건의 결과를 실가동 성능으로 제시하면 안 됩니다.
set -uo pipefail

NS=failure-prediction
OUTDIR="${OUTDIR:-/home/backup/npu-embed-measure}"
TS="$(date -u '+%Y%m%dT%H%M%SZ')"

# 가동 코드가 보내는 것과 동일한 본문 (ensemble_app.py:419, _series_to_text 출력 형식)
PAYLOAD_TEXT='CE counts last 60 minutes: mean=0.05, max=0, std=0.01, slope=0.00, nonzero_frac=1.00'
MODEL_ID='qwen3-embed'

# 타임아웃 3중 구조 (ensemble_app.py:395 / :35 / inference-watchdog env)
T_AIOHTTP=3.0    # NPU_EMBED_TIMEOUT_S
T_RAY=4.0        # MODEL_TIMEOUT_SEC
T_WATCHDOG=5.0   # THRESHOLD_SECONDS

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "  $*"; }

# ---------------------------------------------------------------- 환경 수집

resolve() {
  EMBED_IP=$(kubectl -n "$NS" get svc npu-embed-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  [ -n "$EMBED_IP" ] || die "npu-embed-svc 를 찾을 수 없습니다"
  EMBED_URL="http://${EMBED_IP}:8000/v1/embeddings"
  HEALTH_URL="http://${EMBED_IP}:8000/health"

  VM_IP=$(kubectl -n "$NS" get svc victoria-metrics-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  VM_URL="${VM_IP:+http://${VM_IP}:8428}"

  EMBED_READY=$(kubectl -n "$NS" get deploy npu-embed -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  EMBED_READY="${EMBED_READY:-0}"

  GEN_SPEC=$(kubectl -n "$NS" get deploy npu-load-generator -o jsonpath='{.spec.replicas}' 2>/dev/null)
  GEN_READY=$(kubectl -n "$NS" get deploy npu-load-generator -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  GEN_SPEC="${GEN_SPEC:-0}"; GEN_READY="${GEN_READY:-0}"
  GEN_INTERVAL=$(kubectl -n "$NS" get deploy npu-load-generator \
      -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="INTERVAL_SEC")].value}' 2>/dev/null)
  GEN_THROTTLE=$(kubectl -n "$NS" get deploy npu-load-generator \
      -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="THROTTLE_LATENCY_SEC")].value}' 2>/dev/null)
  GEN_INTERVAL="${GEN_INTERVAL:-0.2(기본값)}"; GEN_THROTTLE="${GEN_THROTTLE:-5.0(기본값)}"

  if [ "$GEN_READY" -ge 1 ]; then GEN_STATE="ON"; else GEN_STATE="OFF"; fi
}

header() {
  mkdir -p "$OUTDIR"
  echo "=================================================================="
  echo " npu-embed 용량 측정   $TS"
  echo "=================================================================="
  info "npu-embed        : ready=${EMBED_READY}  ${EMBED_URL}"
  info "부하 발생기      : ★ ${GEN_STATE}  (spec=${GEN_SPEC} ready=${GEN_READY})"
  info "  INTERVAL_SEC          = ${GEN_INTERVAL}"
  info "  THROTTLE_LATENCY_SEC  = ${GEN_THROTTLE}"
  info "VictoriaMetrics  : ${VM_URL:-미발견}"
  info "결과 파일        : ${OUTDIR}/${TS}-*.tsv"
  echo
  if [ "$GEN_STATE" = "OFF" ]; then
    echo "  ★ 발생기 OFF 조건입니다. 이 결과는 기준선(baseline)이며"
    echo "    실가동 성능이 아닙니다. C-6 판정에는 쓸 수 없습니다."
    echo
  fi
  [ "$EMBED_READY" -ge 1 ] || die "npu-embed 가 Ready 가 아닙니다 (기동 후 약 6분 23초 소요)"
}

# ------------------------------------------------------- 측정 1: 지연 분포

one_request() {   # → "<http_code> <seconds>"
  curl -s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 30 \
    -X POST "$EMBED_URL" -H 'Content-Type: application/json' \
    -d "{\"model\":\"${MODEL_ID}\",\"input\":\"${PAYLOAD_TEXT}\"}"
}

stats() {   # stdin: "<code> <sec>" 행들 ; $1 = 라벨
  python3 -c '
import sys
label = sys.argv[1]
t_aio, t_ray = float(sys.argv[2]), float(sys.argv[3])
rows = [l.split() for l in sys.stdin if l.strip()]
ok = sorted(float(r[1]) for r in rows if r[0] == "200")
bad = len(rows) - len(ok)
if not ok:
    print(f"  {label:>10} : 성공 0건 / 실패 {bad}건")
    sys.exit()
n = len(ok)
med = ok[n//2] if n % 2 else (ok[n//2-1]+ok[n//2])/2
over_a = sum(1 for x in ok if x > t_aio)
over_r = sum(1 for x in ok if x > t_ray)
print(f"  {label:>10} : 성공 {n}건 실패 {bad}건  "
      f"최단 {ok[0]:.3f}s  중앙값 {med:.3f}s  최장 {ok[-1]:.3f}s  "
      f"| {t_aio:.0f}s초과 {over_a}건  {t_ray:.0f}s초과 {over_r}건")
' "$1" "$T_AIOHTTP" "$T_RAY"
}

measure_latency() {
  local f="${OUTDIR}/${TS}-latency.tsv"
  echo -e "concurrency\tidx\thttp\tseconds\tgenerator" > "$f"

  echo "── 측정 1. 동시 요청 지연 분포 ──────────────────────────────"
  curl -s -o /dev/null -w '  health: HTTP %{http_code} (%{time_total}s)\n' --max-time 20 "$HEALTH_URL"

  # 순차 20회 — 단일 요청 기준선
  local tmp; tmp=$(mktemp)
  for i in $(seq 1 20); do one_request >> "$tmp"; done
  awk -v c=1 -v g="$GEN_STATE" '{print c"\t"NR"\t"$1"\t"$2"\t"g}' "$tmp" >> "$f"
  stats "순차 20회" < "$tmp"
  rm -f "$tmp"

  # 동시 5건 = 실제 사이클 (self-pred-push 또는 watchdog 1회 버스트)
  # 동시 9건 = 두 버스트가 겹칠 때에 가까운 조건
  local c
  for c in 5 9; do
    tmp=$(mktemp)
    for i in $(seq 1 "$c"); do one_request >> "$tmp" & done
    wait
    awk -v c="$c" -v g="$GEN_STATE" '{print c"\t"NR"\t"$1"\t"$2"\t"g}' "$tmp" >> "$f"
    stats "동시 ${c}건" < "$tmp"
    [ "$c" = 5 ] && cp "$tmp" "${OUTDIR}/.c5.tmp"
    rm -f "$tmp"
  done

  # ★ 사전 고정된 판정 — 발생기 ON 일 때만
  echo
  if [ "$GEN_STATE" = "ON" ] && [ -s "${OUTDIR}/.c5.tmp" ]; then
    python3 -c '
import sys
ok = [float(l.split()[1]) for l in open(sys.argv[1]) if l.split()[0] == "200"]
within = sum(1 for x in ok if x <= 3.0)
print(f"  ★ 판정 (발생기 ON, 동시 5건): 3초 이내 {within}/5 건")
print("     → 개선됨 (기준: 3건 이상) — 단 조치 1 의 효과는 아닙니다(12절)" if within >= 3
      else "     → 구조적 한계 (기준: 2건 이하)")
print("       구조적 한계 시 검토 3안: ㄱ 발생기 INTERVAL_SEC 상향(PUE 측정과 상충) /")
print("       ㄴ 요청 우선순위 분리 / ㄷ 앙상블 호출 주기 조정")
' "${OUTDIR}/.c5.tmp"
  else
    echo "  판정 보류 — 발생기 OFF 조건에서는 C-6 판정을 내리지 않습니다."
  fi
  rm -f "${OUTDIR}/.c5.tmp"
  echo "  → $f"
  echo
}

# ------------------------------- 측정 2: 발생기 실측 속도 + 억제 진입 수준

measure_queue() {
  local mins="${1:-10}"
  local f="${OUTDIR}/${TS}-queue.tsv"

  echo "── 측정 2. 부하 발생기 실측 속도 / 억제 진입 (${mins}분) ────────"
  if [ "$GEN_STATE" != "ON" ]; then
    echo "  발생기가 OFF 입니다 — 이 측정은 ON 상태에서만 의미가 있습니다."
    echo
    return
  fi

  # ★ 발생기는 blocking 순차 루프입니다 (npu-load-generator.yaml).
  #   while True: 요청 1건 완료 → sleep(interval)
  #   따라서 실제 속도는 1/INTERVAL 이 아니라 1/(지연 + interval) 입니다.
  #   가정하지 않고 발생기 자신의 로그에서 reqs 증가분으로 실측합니다.
  echo -e "utc\treqs\terrors\tavg_latency\tinterval\tthrottled" > "$f"

  local pod
  pod=$(kubectl -n "$NS" get pod -l app=npu-load-generator \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  [ -n "$pod" ] || { echo "  발생기 파드를 찾을 수 없습니다"; return; }

  local i=0
  while [ "$i" -lt "$mins" ]; do
    local line
    line=$(kubectl -n "$NS" logs "$pod" --tail=200 2>/dev/null | grep -E 'reqs=[0-9]+' | tail -1)
    if [ -n "$line" ]; then
      python3 -c '
import re, sys, datetime
l = sys.argv[1]
m = dict(re.findall(r"(reqs|errors|avg_latency|interval)=([0-9.]+)", l))
base = float(sys.argv[2])
thr = "YES" if float(m.get("interval", base)) > base * 1.01 else "no"
print("\t".join([datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                 m.get("reqs","-"), m.get("errors","-"),
                 m.get("avg_latency","-"), m.get("interval","-"), thr]))
' "$line" "${GEN_INTERVAL%%(*}" >> "$f"
    fi
    i=$((i+1))
    [ "$i" -lt "$mins" ] && python3 -c 'import time; time.sleep(60)'
  done

  python3 -c '
import sys, datetime
rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1])][1:]
rows = [r for r in rows if len(r) >= 6 and r[1].isdigit()]
if len(rows) < 2:
    print("  표본 부족 — 로그 주기(LOG_EVERY=30 요청)보다 측정 구간이 짧습니다")
    sys.exit()
t0 = datetime.datetime.strptime(rows[0][0], "%Y-%m-%dT%H:%M:%SZ")
t1 = datetime.datetime.strptime(rows[-1][0], "%Y-%m-%dT%H:%M:%SZ")
dt = (t1 - t0).total_seconds()
dn = int(rows[-1][1]) - int(rows[0][1])
de = int(rows[-1][2]) - int(rows[0][2])
if dt > 0:
    print(f"  실측 요청 속도 : {dn/dt:.2f} 건/초  ({dn/dt*60:.0f} 건/분)   "
          f"[구간 {dt/60:.1f}분, 요청 {dn}건, 오류 {de}건]")
print(f"  평균 지연      : {rows[-1][3]} s")
print(f"  현재 interval  : {rows[-1][4]} s   (설정값 대비 상승 = 억제 진입)")
thr = sum(1 for r in rows if r[5] == "YES")
print(f"  억제 진입 표본 : {thr}/{len(rows)}")
if thr:
    print("  ★ 억제가 실제로 걸렸습니다 — 단일 요청이 THROTTLE_LATENCY_SEC 를 넘었다는 뜻입니다")
else:
    print("  억제 미진입 — 단일 요청이 THROTTLE_LATENCY_SEC 를 넘지 않았습니다")
' "$f"
  echo "  → $f"
  echo
}

# ------------------------------------------- 측정 3: model_ok 가용률 (24h)

measure_modelok() {
  local hours="${1:-24}"
  local f="${OUTDIR}/${TS}-modelok.tsv"

  echo "── 측정 3. model_ok 가용률 (최근 ${hours}시간) ──────────────────"
  [ -n "${VM_URL:-}" ] || { echo "  VictoriaMetrics 서비스를 찾을 수 없습니다"; return; }
  # ★ failure_pred_model_ok 는 Prometheus 가 아니라 VictoriaMetrics 에 있습니다.

  local q='avg_over_time(failure_pred_model_ok{target_type="node",model="llm_embedding"}['"$hours"'h])'
  echo -e "node\tavailability\thours" > "$f"
  curl -s -G "${VM_URL}/api/v1/query" --data-urlencode "query=${q}" --max-time 30 \
    | python3 -c '
import json, sys
h = sys.argv[1]
try:
    d = json.load(sys.stdin)
except Exception:
    print("  질의 실패"); sys.exit()
res = d.get("data", {}).get("result", [])
if not res:
    print(f"  결과 없음 — 최근 {h}시간 데이터가 아직 없을 수 있습니다")
    sys.exit()
rows = sorted((r["metric"].get("target_id", "?"), float(r["value"][1])) for r in res)
print("  노드별 llm_embedding 가용률:")
for n, v in rows:
    bar = "#" * int(v * 40)
    print(f"    {n:<7} {v:.3f}  {bar}")
print()
print("  비교 (2026-12-18 이전, 조치 1 적용 전):")
print("    node1 0.856 / node2 0.810 / node3 0.011 / node4 0.001 / node5 0.000")
print("  → 호출 순서(큐 위치)에 따른 단조 감소가 완화됐는지 확인하십시오.")
with open(sys.argv[2], "a") as fh:
    for n, v in rows:
        fh.write(f"{n}\t{v:.6f}\t{h}\n")
' "$hours" "$f"
  echo "  → $f"
  echo
}

# ---------------------------------------------------------------- 진입점

usage() {
  cat <<'USAGE'
사용법: measure_npu_embed.sh <측정> [옵션]

  latency              동시 요청 지연 분포 (순차 20 / 동시 5 / 동시 9)
  queue [분]           발생기 실측 속도 + 억제 진입 수준 (기본 10분)
  modelok [시간]       model_ok 가용률 (기본 24시간, VictoriaMetrics)
  all                  latency → queue(10분) → modelok(24시간)

환경변수: OUTDIR (기본 /home/backup/npu-embed-measure)

실행 시점:
  C-4-7  추론 서비스 복구 직후, 발생기 OFF → latency  (기준선 확보)
  C-6-2  발생기 ON 직후           → latency  (★ 판정)
  C-6-3  발생기 ON 상태           → queue 10
  C-6-4  24시간 경과 후           → modelok 24
USAGE
}

case "${1:-}" in
  latency)  resolve; header; measure_latency ;;
  queue)    resolve; header; measure_queue "${2:-10}" ;;
  modelok)  resolve; header; measure_modelok "${2:-24}" ;;
  all)      resolve; header; measure_latency; measure_queue 10; measure_modelok 24 ;;
  *)        usage; exit 1 ;;
esac
