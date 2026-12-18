#!/bin/bash
##
## 셧다운 전 최종 백업 — 2026-10-02 칠러 분기 작업 대비
##
## 10/2 셧다운 중 Longhorn 볼륨이 손상될 경우를 대비해, 직전에 전체
## 모니터링 데이터와 복구에 필요한 클러스터 설정을 백업합니다.
##
## 절차 근거: docs_immersion/data-retention/backup-procedure.md
##            (2026-06-22 실제 수행 + 복원 성공 전례)
##
## Usage:
##   ./pre_shutdown_backup.sh [옵션]
##
## 옵션:
##   --quick           ★ 핵심만 빠르게 — VictoriaMetrics + Grafana + 클러스터 설정.
##                        Prometheus TSDB(64GB)를 제외하므로 ~100MB / 3분 이내.
##                        시간이 없을 때 1차 방어선으로 쓰고, 여유가 생기면
##                        옵션 없이 다시 실행해 전량 백업하세요.
##   --dry-run         대상과 예상 크기만 출력, 실제 백업 없음
##   --skip-pue-stop   백업 중 PUE 부하를 정지하지 않음 (비권장)
##   --yes             확인 프롬프트 생략
##   -h|--help         도움말
##
## 주의: PUE 부하는 백업 중 정지했다가 완료 후 반드시 원복합니다.
##       스크립트가 중단되어도 trap 으로 원복을 보장합니다.
##

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# 유지보수 스크립트의 공통 함수를 재사용합니다 (로깅/dry-run/kubectl 래퍼).
source "$SCRIPT_DIR/../maintenance/_common.sh"

SKIP_PUE_STOP=0
QUICK=0
while [ $# -gt 0 ]; do
  case "$1" in
    --quick)         QUICK=1 ;;
    --dry-run)       DRY_RUN=1 ;;
    --skip-pue-stop) SKIP_PUE_STOP=1 ;;
    --yes|-y)        ASSUME_YES=1 ;;
    -h|--help) sed -n '2,30p' "$0" | sed 's/^## \{0,1\}//'; exit 0 ;;
    *) die "알 수 없는 옵션: $1 (--help 참고)" ;;
  esac
  shift
done

BACKUP_ROOT="${BACKUP_ROOT:-/home/backup}"
STAMP="$(date -u +%Y%m%d-%H%M)"
# quick 백업은 Prometheus 가 없으므로 디렉토리명으로 즉시 구분되게 합니다.
# (전량 백업으로 오인하면 복구 계획이 틀어집니다)
if [ "$QUICK" = "1" ]; then
  BACKUP_DIR="$BACKUP_ROOT/cluster-snapshot-$STAMP-quick"
else
  BACKUP_DIR="$BACKUP_ROOT/cluster-snapshot-$STAMP"
fi
DATESTR="$(date -u +%Y%m%d)"

PROM_STS=prometheus-monitoring-kube-prometheus-prometheus
PROM_POD=""   # 실행 시점 조회
VM_POD=""
GRAF_POD=""

if [ "$QUICK" = "1" ]; then
  banner "긴급 핵심 백업 (--quick) — Prometheus 제외"
else
  banner "셧다운 전 최종 백업 (칠러 작업 대비) — 전량"
fi
info "시각(UTC): $(date -u)"
[ "$DRY_RUN" = "1" ] && info "*** DRY-RUN — 실제 백업 없음 ***"
if [ "$QUICK" = "1" ]; then
  warn "--quick: Prometheus TSDB(64GB)를 백업하지 않습니다."
  warn "         인프라 메트릭은 이 백업으로 복구할 수 없습니다."
  warn "         시간 여유가 생기면 옵션 없이 다시 실행해 전량 백업하세요."
fi

detect_run_mode

# ══════════════════════════════════════════════════════════════
# 0. 대상 파드 조회 (실행 시점 — 파드명 하드코딩 금지)
# ══════════════════════════════════════════════════════════════
phase_start "0. 대상 파드 조회"
PROM_POD=$(kube -n "$MON_NS" get pod -l app.kubernetes.io/name=prometheus \
             --field-selector=status.phase=Running \
             -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
VM_POD=$(kube -n "$NS" get pod -l app=victoria-metrics \
           --field-selector=status.phase=Running \
           -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
GRAF_POD=$(kube -n "$MON_NS" get pod -l app.kubernetes.io/name=grafana \
             --field-selector=status.phase=Running \
             -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)

info "  Prometheus:      ${PROM_POD:-<없음>}$([ "$QUICK" = 1 ] && echo '  (quick: 백업 제외)')"
info "  VictoriaMetrics: ${VM_POD:-<없음>}"
info "  Grafana:         ${GRAF_POD:-<없음>}"
if [ "$QUICK" != "1" ]; then
  [ -n "$PROM_POD" ] || die "Prometheus 파드를 찾을 수 없습니다 — 백업 중단"
fi
[ -n "$VM_POD" ]   || die "VictoriaMetrics 파드를 찾을 수 없습니다 — 백업 중단"
[ -n "$GRAF_POD" ] || warn "Grafana 파드 없음 — PVC 데이터는 건너뜁니다"
phase_end

# ══════════════════════════════════════════════════════════════
# 1. 용량 산정 — 여유가 필요량의 1.5배 미만이면 중단
# ══════════════════════════════════════════════════════════════
phase_start "1. 용량 산정"

_du_mb() {  # <ns> <pod> <container> <path> -> MB
  kube -n "$1" exec "$2" -c "$3" -- du -sm "$4" 2>/dev/null | awk '{print $1}'
}
PROM_MB=0
if [ "$QUICK" != "1" ] && [ -n "$PROM_POD" ]; then
  PROM_MB=$(_du_mb "$MON_NS" "$PROM_POD" prometheus /prometheus)
fi
VM_MB=$(kube -n "$NS" exec "$VM_POD" -- du -sm /storage 2>/dev/null | awk '{print $1}')
GRAF_MB=0
[ -n "$GRAF_POD" ] && GRAF_MB=$(_du_mb "$MON_NS" "$GRAF_POD" grafana /var/lib/grafana)

PROM_MB=${PROM_MB:-0}; VM_MB=${VM_MB:-0}; GRAF_MB=${GRAF_MB:-0}
NEED_MB=$(( PROM_MB + VM_MB + GRAF_MB ))
# TSDB 블록은 이미 압축되어 있어 gzip 이득이 거의 없습니다. 원본 크기로 잡습니다.
NEED_15_MB=$(( NEED_MB * 3 / 2 ))
AVAIL_MB=$(df -Pm "$BACKUP_ROOT" 2>/dev/null | awk 'NR==2{print $4}')
AVAIL_MB=${AVAIL_MB:-0}

if [ "$QUICK" = "1" ]; then
  info "  Prometheus      : (quick — 제외)"
else
  info "  Prometheus      : $(( PROM_MB / 1024 )) GiB  (${PROM_MB} MB)"
fi
info "  VictoriaMetrics : ${VM_MB} MB"
info "  Grafana         : ${GRAF_MB} MB"
info "  ────────────────────────────"
info "  필요(원본 기준) : $(( NEED_MB / 1024 )) GiB"
info "  필요 x1.5       : $(( NEED_15_MB / 1024 )) GiB"
info "  /home 여유      : $(( AVAIL_MB / 1024 )) GiB"

if [ "$AVAIL_MB" -lt "$NEED_15_MB" ]; then
  error "디스크 여유가 필요량의 1.5배 미만입니다."
  error "  여유 $(( AVAIL_MB / 1024 ))GiB < 필요x1.5 $(( NEED_15_MB / 1024 ))GiB"
  error "  기존 백업을 정리하거나 다른 위치를 쓰세요 (BACKUP_ROOT 환경변수)."
  error "  ※ 2026-06-22 백업은 다중 시점 보존을 위해 자동 삭제하지 않습니다."
  die "용량 부족 — 백업 중단"
fi
info "용량 판정: OK (여유가 필요량의 $(( AVAIL_MB * 10 / (NEED_MB>0?NEED_MB:1) ))/10 배)"

info "  기존 백업 (삭제하지 않음):"
ls -1d "$BACKUP_ROOT"/cluster-snapshot-* 2>/dev/null | while IFS= read -r d; do
  _emit "    $d  ($(du -sh "$d" 2>/dev/null | awk '{print $1}'))"
done
phase_end

if [ "$DRY_RUN" = "1" ]; then
  banner "DRY-RUN 요약"
  _emit "  백업 위치(예정): $BACKUP_DIR"
  _emit ""
  _emit "  [대상]"
  _emit "    1. victoria_metrics_${DATESTR}.tar.gz   ~${VM_MB} MB      (/storage 전체)"
  if [ "$QUICK" = "1" ]; then
    _emit "    2. prometheus — ★ 제외 (--quick)"
  else
    _emit "    2. prometheus_${DATESTR}.tar.gz         ~$(( PROM_MB / 1024 )) GiB  (TSDB 전량)"
    _emit "       - snapshot API 먼저 시도 → 실패 시 라이브 tar 폴백"
  fi
  _emit "    3. grafana_${DATESTR}.tar.gz            ~${GRAF_MB} MB      (대시보드+데이터소스+PVC)"
  _emit "    4. cluster-config_${DATESTR}.tar.gz     ~1 MB       (RayCluster/PUE/Prometheus CR/Longhorn)"
  _emit ""
  _emit "  [부하 처리]"
  if [ "$SKIP_PUE_STOP" = "1" ]; then
    _emit "    --skip-pue-stop: PUE 부하 정지하지 않음"
  else
    _emit "    백업 전 PUE 정지 → 완료 후 원복 (trap 으로 중단 시에도 보장)"
    _emit "    현재 TARGET_GPU_UTIL=$(kube -n "$NS" get cm pue-gpu-load-config -o jsonpath='{.data.TARGET_GPU_UTIL}' 2>/dev/null)"
    _emit "    현재 NPU INTERVAL_SEC=$(kube -n "$NS" get deploy npu-load-generator -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="INTERVAL_SEC")].value}' 2>/dev/null)"
  fi
  _emit ""
  if [ "$QUICK" = "1" ]; then
    _emit "  [예상 소요] 3분 이내"
  else
    _emit "  [예상 소요] Prometheus 64GB tar 스트리밍 — 30~60분"
  fi
  exit 0
fi

if [ "$QUICK" = "1" ]; then
  confirm "핵심 백업(--quick, Prometheus 제외)을 시작합니까? ~3분" || die "사용자 중단"
else
  confirm "전량 백업을 시작합니까? (Prometheus 64GB — 30~60분 소요)" || die "사용자 중단"
fi
BACKUP_T0=$(date +%s)

mkdir -p "$BACKUP_DIR" || die "백업 디렉토리 생성 실패: $BACKUP_DIR"
set_log_file "$BACKUP_DIR/backup.log"
info "백업 디렉토리: $BACKUP_DIR"

# ══════════════════════════════════════════════════════════════
# 2. PUE 부하 정지 (완료 후 반드시 원복 — trap 보장)
# ══════════════════════════════════════════════════════════════
PUE_STOPPED=0
PUE_TARGET=""
PUE_INTERVAL=""
PUE_GPU_REPLICAS=""
PUE_NPU_REPLICAS=""

restore_pue_load() {
  [ "$PUE_STOPPED" = "1" ] || return 0
  info "PUE 부하 원복 중..."
  [ -n "$PUE_TARGET" ] && kube -n "$NS" patch configmap pue-gpu-load-config --type merge \
      -p "{\"data\":{\"TARGET_GPU_UTIL\":\"$PUE_TARGET\"}}" >/dev/null 2>&1
  [ -n "$PUE_INTERVAL" ] && kube -n "$NS" set env deploy/npu-load-generator \
      "INTERVAL_SEC=$PUE_INTERVAL" >/dev/null 2>&1
  kube -n "$NS" scale deployment pue-gpu-load       --replicas="${PUE_GPU_REPLICAS:-1}" >/dev/null 2>&1
  kube -n "$NS" scale deployment npu-load-generator --replicas="${PUE_NPU_REPLICAS:-1}" >/dev/null 2>&1
  PUE_STOPPED=0
  info "PUE 부하 원복 완료 (GPU replicas=${PUE_GPU_REPLICAS:-1}, TARGET=$PUE_TARGET, INTERVAL=$PUE_INTERVAL)"
  info "  ※ 10/1 백업 후에는 정상 운영 상태입니다. 수렴까지 약 3분."
}
trap 'restore_pue_load' EXIT INT TERM

if [ "$SKIP_PUE_STOP" = "1" ]; then
  warn "--skip-pue-stop: PUE 부하를 정지하지 않습니다 (백업 중 데이터가 계속 변경됨)"
else
  phase_start "2. PUE 부하 정지 (백업 중 데이터 변경 최소화)"
  PUE_TARGET=$(kube -n "$NS" get cm pue-gpu-load-config -o jsonpath='{.data.TARGET_GPU_UTIL}' 2>/dev/null)
  PUE_INTERVAL=$(kube -n "$NS" get deploy npu-load-generator \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="INTERVAL_SEC")].value}' 2>/dev/null)
  PUE_GPU_REPLICAS=$(kube -n "$NS" get deploy pue-gpu-load -o jsonpath='{.spec.replicas}' 2>/dev/null)
  PUE_NPU_REPLICAS=$(kube -n "$NS" get deploy npu-load-generator -o jsonpath='{.spec.replicas}' 2>/dev/null)
  info "  기록: TARGET_GPU_UTIL=$PUE_TARGET  INTERVAL_SEC=$PUE_INTERVAL"
  info "  기록: pue-gpu-load=$PUE_GPU_REPLICAS  npu-load-generator=$PUE_NPU_REPLICAS"
  [ -n "$PUE_TARGET" ] || warn "TARGET_GPU_UTIL 기록 실패 — 원복 시 기본값 사용"

  kube -n "$NS" scale deployment pue-gpu-load npu-load-generator --replicas=0
  PUE_STOPPED=1
  info "  부하 정지 — GPU 하강 대기 (최대 2분)"
  _gpu_idle() { local v; v=$(gpu_util_sum); [ "$v" -ge 0 ] 2>/dev/null && [ "$v" -le 10 ]; }
  wait_until 120 "GPU 사용률 합계 <= 10%" _gpu_idle || warn "GPU 사용률이 남아 있습니다 (백업은 계속)"
  phase_end
fi

# ══════════════════════════════════════════════════════════════
# 3. VictoriaMetrics
# ══════════════════════════════════════════════════════════════
phase_start "3. VictoriaMetrics 백업"
VM_OUT="$BACKUP_DIR/victoria_metrics_${DATESTR}.tar.gz"
kube -n "$NS" exec "$VM_POD" -- tar czf - -C /storage . > "$VM_OUT" 2>"$BACKUP_DIR/.vm_stderr"
if [ -s "$VM_OUT" ]; then
  info "  완료: $(du -h "$VM_OUT" | awk '{print $1}')"
else
  error "VictoriaMetrics 백업이 비어 있습니다"; cat "$BACKUP_DIR/.vm_stderr" 2>/dev/null | head -5
fi
phase_end

# ══════════════════════════════════════════════════════════════
# 4. Prometheus — 전량. snapshot API 우선, 실패 시 라이브 tar
# ══════════════════════════════════════════════════════════════
PROM_OUT="$BACKUP_DIR/prometheus_${DATESTR}.tar.gz"
PROM_METHOD=""

if [ "$QUICK" = "1" ]; then
  step "4. Prometheus TSDB 백업 — 건너뜀 (--quick)"
  PROM_METHOD="제외 (--quick 모드)"
  warn "  Prometheus TSDB(64GB)를 백업하지 않았습니다."
  warn "  인프라 메트릭은 이 백업으로 복구할 수 없습니다."
else

phase_start "4. Prometheus TSDB 백업 (전량, 30~60분 예상)"

info "  [4-1] snapshot API 시도 (--web.enable-admin-api 필요)"
SNAP_RESP=$(kube -n "$MON_NS" exec "$PROM_POD" -c prometheus -- \
  wget -qO- --post-data='' "http://localhost:9090/api/v1/admin/tsdb/snapshot" 2>&1)
SNAP_NAME=$(echo "$SNAP_RESP" | python3 -c "
import json,sys
try: print(json.load(sys.stdin).get('data',{}).get('name',''))
except Exception: print('')
" 2>/dev/null)

if [ -n "$SNAP_NAME" ]; then
  info "  snapshot 생성됨: $SNAP_NAME — 이 스냅샷을 백업합니다"
  PROM_METHOD="snapshot API ($SNAP_NAME)"
  kube -n "$MON_NS" exec "$PROM_POD" -c prometheus -- \
    tar czf - -C "/prometheus/snapshots/$SNAP_NAME" . > "$PROM_OUT" 2>"$BACKUP_DIR/.prom_stderr"
  kube -n "$MON_NS" exec "$PROM_POD" -c prometheus -- \
    rm -rf "/prometheus/snapshots/$SNAP_NAME" >/dev/null 2>&1
else
  warn "  snapshot API 사용 불가 (admin API 비활성) — 라이브 tar 로 폴백합니다"
  warn "  2026-06-22 에도 동일했고, 라이브 tar 백업에서 복원에 성공한 전례가 있습니다"
  PROM_METHOD="라이브 TSDB tar (admin API 비활성)"
  info "  [4-2] 라이브 TSDB tar 스트리밍 시작 — 오래 걸립니다"
  kube -n "$MON_NS" exec "$PROM_POD" -c prometheus -- \
    tar czf - -C /prometheus . > "$PROM_OUT" 2>"$BACKUP_DIR/.prom_stderr"
fi

if [ -s "$PROM_OUT" ]; then
  info "  완료: $(du -h "$PROM_OUT" | awk '{print $1}')  (방식: $PROM_METHOD)"
else
  error "Prometheus 백업이 비어 있습니다"
fi
if grep -q "file changed as we read it" "$BACKUP_DIR/.prom_stderr" 2>/dev/null; then
  warn "  tar 경고: 'file changed as we read it' — 라이브 백업에서는 정상 범위"
  warn "  (WAL 재생으로 복구되며, 6/22 백업도 동일 경고 후 복원 성공)"
fi
phase_end

fi   # QUICK

# ══════════════════════════════════════════════════════════════
# 5. Grafana
# ══════════════════════════════════════════════════════════════
phase_start "5. Grafana 백업"
GDIR="$BACKUP_DIR/grafana"
mkdir -p "$GDIR"
for gns in "$MON_NS" "$NS"; do
  kube -n "$gns" get configmap -l grafana_dashboard=1  -o yaml > "$GDIR/dashboards-${gns}.yaml" 2>/dev/null
  kube -n "$gns" get configmap -l grafana_datasource=1 -o yaml > "$GDIR/datasources-${gns}.yaml" 2>/dev/null
done
kube -n "$MON_NS" get deployment monitoring-grafana -o yaml > "$GDIR/grafana-deployment.yaml" 2>/dev/null
kube -n "$MON_NS" get svc        monitoring-grafana -o yaml > "$GDIR/grafana-svc.yaml" 2>/dev/null
kube -n "$NS"     get deployment grafana            -o yaml > "$GDIR/grafana-fp-deployment.yaml" 2>/dev/null
if [ -n "$GRAF_POD" ]; then
  kube -n "$MON_NS" exec "$GRAF_POD" -c grafana -- tar czf - -C /var/lib/grafana . \
    > "$GDIR/grafana-data.tar.gz" 2>/dev/null
fi
( cd "$BACKUP_DIR" && tar czf "grafana_${DATESTR}.tar.gz" grafana/ && rm -rf grafana/ )
info "  완료: $(du -h "$BACKUP_DIR/grafana_${DATESTR}.tar.gz" 2>/dev/null | awk '{print $1}')"
phase_end

# ══════════════════════════════════════════════════════════════
# 6. 클러스터 설정 (10/2 복구에 직접 필요한 것들)
# ══════════════════════════════════════════════════════════════
phase_start "6. 클러스터 설정 백업"
CDIR="$BACKUP_DIR/cluster-config"
mkdir -p "$CDIR"

# RayCluster — nodeAffinity(node2/3/4 고정) 포함
kube -n "$NS" get raycluster failure-pred -o yaml > "$CDIR/raycluster.yaml" 2>/dev/null
# PUE 관련 전체
kube -n "$NS" get configmap pue-gpu-load-config pue-gpu-load-script -o yaml > "$CDIR/pue-configmaps.yaml" 2>/dev/null
kube -n "$NS" get deployment pue-gpu-load npu-load-generator pue-web pue-data-exporter -o yaml > "$CDIR/pue-deployments.yaml" 2>/dev/null
# Prometheus CR (retention 730d / retentionSize 400GB / 500Gi PVC)
kube -n "$MON_NS" get prometheus,alertmanager -o yaml > "$CDIR/monitoring-crs.yaml" 2>/dev/null
# Longhorn 볼륨 + PVC 정의
kube -n longhorn-system get volumes.longhorn.io -o yaml > "$CDIR/longhorn-volumes.yaml" 2>/dev/null
kube get pvc -A -o yaml > "$CDIR/pvcs.yaml" 2>/dev/null
kube get pv -o yaml > "$CDIR/pvs.yaml" 2>/dev/null
# 전체 워크로드 replicas / cronjob suspend (shutdown state.json 과 중복이나 독립 보존)
kube get deploy,sts,cronjob -A -o yaml > "$CDIR/workloads.yaml" 2>/dev/null
kube get nodes -o yaml > "$CDIR/nodes.yaml" 2>/dev/null

( cd "$BACKUP_DIR" && tar czf "cluster-config_${DATESTR}.tar.gz" cluster-config/ && rm -rf cluster-config/ )
info "  완료: $(du -h "$BACKUP_DIR/cluster-config_${DATESTR}.tar.gz" 2>/dev/null | awk '{print $1}')"
phase_end

# ══════════════════════════════════════════════════════════════
# 7. 무결성 검증
# ══════════════════════════════════════════════════════════════
phase_start "7. 무결성 검증"
VERIFY_FAIL=0
for f in "$BACKUP_DIR"/*.tar.gz; do
  [ -e "$f" ] || continue
  if tar tzf "$f" >/dev/null 2>&1; then
    info "  $(basename "$f"): OK ($(tar tzf "$f" 2>/dev/null | wc -l) entries, $(du -h "$f" | awk '{print $1}'))"
  else
    error "  $(basename "$f"): FAIL — tar 무결성 검증 실패"
    VERIFY_FAIL=$((VERIFY_FAIL+1))
  fi
done

# Prometheus 는 환원 불가 데이터이므로 내용물까지 확인
# (6/22 에 이 검증을 통과한 백업으로 실제 복원에 성공했습니다)
N_ULID=0; HAS_WAL="n/a"; HAS_CH="n/a"
if [ "$QUICK" = "1" ]; then
  info "  [Prometheus 내용 검증] 건너뜀 (--quick — 백업 대상 아님)"
else
  info "  [Prometheus 내용 검증]"
  PROM_LIST=$(tar tzf "$PROM_OUT" 2>/dev/null)
  N_ULID=$(echo "$PROM_LIST" | grep -cE '^\./01[0-9A-Z]{24}/$' || true)
  HAS_WAL=$(echo "$PROM_LIST" | grep -qE '^\./wal/' && echo yes || echo no)
  HAS_CH=$(echo "$PROM_LIST"  | grep -qE '^\./chunks_head' && echo yes || echo no)
  info "    ULID 블록: ${N_ULID}개   wal/: $HAS_WAL   chunks_head/: $HAS_CH"
  if [ "${N_ULID:-0}" -lt 1 ] || [ "$HAS_WAL" != "yes" ]; then
    error "    Prometheus 백업 내용이 불완전합니다 (블록 또는 WAL 누락)"
    VERIFY_FAIL=$((VERIFY_FAIL+1))
  else
    info "    내용 검증 OK"
  fi
fi

( cd "$BACKUP_DIR" && sha256sum ./*.tar.gz > checksums.sha256 2>/dev/null )
info "  체크섬 생성: $BACKUP_DIR/checksums.sha256"
phase_end

# ══════════════════════════════════════════════════════════════
# 8. MANIFEST
# ══════════════════════════════════════════════════════════════
phase_start "8. MANIFEST 작성"
PROM_FIRST="조회실패"
if [ -n "$PROM_POD" ]; then
PROM_FIRST=$(kube -n "$MON_NS" exec "$PROM_POD" -c prometheus -- \
  wget -qO- "http://localhost:9090/api/v1/query?query=prometheus_tsdb_lowest_timestamp_seconds" 2>/dev/null \
  | python3 -c "
import json,sys,datetime
try:
    r=json.load(sys.stdin)['data']['result']
    print(datetime.datetime.utcfromtimestamp(float(r[0]['value'][1])).strftime('%Y-%m-%d %H:%M:%SZ') if r else '조회실패')
except Exception: print('조회실패')
" 2>/dev/null)
fi

if [ "$QUICK" = "1" ]; then
  MODE_LINE="★ QUICK 백업 — Prometheus TSDB 제외"
  PROM_LINE="- prometheus_${DATESTR}.tar.gz       : ★ 없음 (--quick 모드로 제외)
                                       Prometheus 인프라 메트릭은 이 백업으로
                                       복구할 수 없습니다."
else
  MODE_LINE="전량 백업"
  PROM_LINE="- prometheus_${DATESTR}.tar.gz       : Prometheus TSDB 전량
                                       방식: $PROM_METHOD
                                       ULID 블록 ${N_ULID}개 / wal $HAS_WAL / chunks_head $HAS_CH"
fi

cat > "$BACKUP_DIR/MANIFEST.txt" <<EOF
백업 일자: $(date -u +%Y-%m-%dT%H:%M:%SZ)
백업 모드: $MODE_LINE
클러스터:  failure-prediction (액침냉각 탱크 5노드)
백업 위치: node1:$BACKUP_DIR

[목적]
칠러 분기 작업에 따른 액침탱크 셧다운 대비.
액침탱크 서버 전체를 정상 종료해야 하며, 셧다운 중 Longhorn 볼륨이
손상될 경우 이 백업이 복구 수단입니다.
$([ "$QUICK" = "1" ] && echo "
※ 이 백업은 칠러 배수 일정이 앞당겨질 가능성에 대비한 긴급 1차 백업입니다.
  Prometheus 전량 백업은 별도로 수행해야 합니다.")

[데이터 범위]
- Prometheus TSDB 최초 시점: ${PROM_FIRST}
- 백업 시점: $(date -u +%Y-%m-%dT%H:%M:%SZ)
- Prometheus retention: 730d / retentionSize 400GB
- ※ 이 백업 시점 이후 ~ 셧다운 사이의 데이터는 백업에 없습니다.

[포함]
- victoria_metrics_${DATESTR}.tar.gz : VM /storage 전체 (AI 예측 점수 + PUE 메트릭)
$PROM_LINE
- grafana_${DATESTR}.tar.gz          : 대시보드 ConfigMap + 데이터소스 + Deployment/Service + PVC
- cluster-config_${DATESTR}.tar.gz   : RayCluster(nodeAffinity 포함), PUE ConfigMap/Deployment,
                                       Prometheus/Alertmanager CR, Longhorn 볼륨, PVC/PV,
                                       전체 워크로드 replicas, 노드 정의
- checksums.sha256                   : 위 파일들의 SHA256
- backup.log                         : 이 백업의 실행 로그

[제외 결정 — MinIO / PostgreSQL / MLflow]
정상 종료 절차 + Longhorn 3-replica + 계획 작업이라 손상 확률이 낮다고 판단하여
백업 대상에서 제외했습니다. 이 세 가지는 Longhorn replica 에만 의존합니다.

[복원 방법]
- VictoriaMetrics:
    kubectl -n failure-prediction scale sts victoria-metrics --replicas=0
    (PVC 에 tar 풀기) → scale --replicas=1
- Prometheus:
    kubectl -n monitoring patch prometheus monitoring-kube-prometheus-prometheus \\
      --type merge -p '{"spec":{"replicas":0}}'
    PVC(/prometheus)에 kubectl cp 로 복사 후 추출 → replicas=1 → WAL 재생
    ※ 대용량 tar 는 stdin 스트리밍 금지 (apiserver 연결 리셋). kubectl cp 사용.
    ※ 컨테이너 /tmp 는 read-only.
    ※ 추출 후 빈 Pod 가 만든 stray wal 세그먼트(checkpoint 보다 낮은 번호)는 삭제.
- Grafana:
    ConfigMap apply + grafana-data.tar.gz 를 /var/lib/grafana 에 풀기
- 클러스터 설정:
    필요한 오브젝트만 선택적으로 kubectl apply

상세: docs_immersion/data-retention/backup-procedure.md
      docs_immersion/data-retention/phase2-setup.md

[이전 백업 — 삭제하지 마세요]
$(ls -1d "$BACKUP_ROOT"/cluster-snapshot-* 2>/dev/null | grep -v "$STAMP" | sed 's/^/  /')
EOF

info "MANIFEST 작성 완료"
phase_end

# ══════════════════════════════════════════════════════════════
BACKUP_ELAPSED=$(( $(date +%s) - BACKUP_T0 ))
if [ "$QUICK" = "1" ]; then
  banner "핵심 백업 완료 (--quick, Prometheus 제외)"
else
  banner "전량 백업 완료"
fi
_emit "  위치: $BACKUP_DIR"
_emit "  소요: $(( BACKUP_ELAPSED / 60 ))분 $(( BACKUP_ELAPSED % 60 ))초"
_emit ""
ls -lh "$BACKUP_DIR"/*.tar.gz 2>/dev/null | awk '{printf "    %-42s %s\n", $9, $5}' \
  | while IFS= read -r l; do _emit "$l"; done
_emit ""
_emit "  총 크기: $(du -sh "$BACKUP_DIR" 2>/dev/null | awk '{print $1}')"
_emit "  /home 여유: $(df -h /home | awk 'NR==2{print $4}')"
if [ "$VERIFY_FAIL" -eq 0 ]; then
  _emit "  무결성: 전부 OK ✓"
else
  _emit "  무결성: ⚠ 실패 ${VERIFY_FAIL}건 — 반드시 확인하세요"
fi
if [ "$QUICK" = "1" ]; then
  _emit ""
  _emit "  ★ Prometheus TSDB 는 백업되지 않았습니다."
  _emit "    시간 여유가 생기면 전량 백업을 실행하세요 (30~60분):"
  _emit "      ./scripts/backup/pre_shutdown_backup.sh"
fi
_emit "═══════════════════════════════════════════"

# trap 이 PUE 부하를 원복합니다.
exit $(( VERIFY_FAIL > 0 ? 1 : 0 ))
