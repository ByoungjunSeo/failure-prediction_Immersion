#!/bin/bash
##
## 액침탱크 서버 전체 정상 종료 + 전원 OFF
##
## SDT 절차 1번("액침되어 있는 서버 정상 종료 및 전원 OFF 확인")을 담당합니다.
## 2~8번(냉각 정지, PDU OFF, 밸브 CLOSE 등)은 시설 담당이 수행합니다.
##
## Usage:
##   ./shutdown_all.sh [옵션]
##
## 옵션:
##   --dry-run        실제 종료 없이 순서/대상만 출력 (사전 테스트용)
##   --snapshot-only  Phase A(상태 스냅샷)만 수행하고 종료 (사전 테스트용, 무해)
##   --yes            각 Phase 확인 프롬프트 생략
##   --force          정상 종료 실패 시 IPMI 강제 전원 차단까지 자동 수행
##   -h|--help        도움말
##
## 필요 환경변수 (IPMI 사용 시):
##   export IPMI_USER=admin
##   export IPMI_PASS=<password>
##

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/_common.sh"

FORCE=0
SNAPSHOT_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)       DRY_RUN=1 ;;
    --snapshot-only) SNAPSHOT_ONLY=1 ;;
    --yes|-y)        ASSUME_YES=1 ;;
    --force)         FORCE=1 ;;
    -h|--help) sed -n '2,32p' "$0" | sed 's/^## \{0,1\}//'; exit 0 ;;
    *) die "알 수 없는 옵션: $1 (--help 참고)" ;;
  esac
  shift
done

# ── 종료 대상: 우리가 직접 scale 을 건드리는 워크로드 ─────────
# DaemonSet(longhorn, calico, gpu-operator, node-exporter 등)은 건드리지
# 않습니다. drain 단계에서 --ignore-daemonsets 로 처리됩니다.
PUE_DEPLOYS="pue-gpu-load npu-load-generator"
APP_DEPLOYS="pue-web pue-data-exporter inference-watchdog vmalert mlflow grafana npu-embed"
APP_STS="minio postgresql victoria-metrics"
MON_DEPLOYS="monitoring-grafana monitoring-kube-state-metrics"
LOG_STS="loki"

SNAP_ROOT="${SNAP_ROOT:-/home/backup}"
STAMP="$(date -u +%Y%m%d-%H%M)"
SNAP_DIR="$SNAP_ROOT/shutdown-state-$STAMP"

banner "액침탱크 서버 전체 종료"
info "시각(UTC): $(date -u)"
[ "$DRY_RUN" = "1" ] && info "*** DRY-RUN — 실제 변경 없음 ***"
[ "$FORCE"   = "1" ] && warn "--force: 정상 종료 실패 시 IPMI 강제 차단을 자동 수행합니다"

detect_run_mode
load_nodes_conf

if [ "$RUN_MODE" = "local" ] && [ "$(hostname)" = "$CP_NODE" ]; then
  info "$CP_NODE 에서 실행 중 — 자기 자신은 마지막에 종료합니다."
fi

# ══════════════════════════════════════════════════════════════
# Phase A. 상태 스냅샷 — 복원의 유일한 근거. 실패 시 즉시 중단.
# ══════════════════════════════════════════════════════════════
phase_start "Phase A. 현재 상태 스냅샷 저장"

if [ "$DRY_RUN" = "1" ]; then
  info "스냅샷 저장 위치(예정): $SNAP_DIR"
else
  mkdir -p "$SNAP_DIR" || die "스냅샷 디렉토리 생성 실패: $SNAP_DIR"
  set_log_file "$SNAP_DIR/shutdown.log"
  info "스냅샷 디렉토리: $SNAP_DIR"
fi

snapshot_state() {
  local out="$SNAP_DIR/state.json"

  # 원본 오브젝트 YAML — 최악의 경우 수동 복원 근거
  kube -n "$NS" get raycluster failure-pred -o yaml > "$SNAP_DIR/raycluster.yaml" 2>/dev/null || \
    warn "RayCluster YAML 저장 실패"
  kube -n "$NS" get configmap pue-gpu-load-config -o yaml > "$SNAP_DIR/pue-gpu-load-config.yaml" 2>/dev/null || \
    warn "PUE ConfigMap YAML 저장 실패"
  kube -n "$MON_NS" get prometheus,alertmanager -o yaml > "$SNAP_DIR/monitoring-crs.yaml" 2>/dev/null || \
    warn "monitoring CR YAML 저장 실패"
  kube -n longhorn-system get volumes.longhorn.io -o yaml > "$SNAP_DIR/longhorn-volumes.yaml" 2>/dev/null || \
    warn "Longhorn 볼륨 YAML 저장 실패"

  # 구조화 스냅샷
  {
    echo "{"
    echo "  \"created_utc\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
    echo "  \"stamp\": \"$STAMP\","
    echo "  \"purpose\": \"2026-10-02 chiller work — immersion tank shutdown\","

    echo "  \"nodes\": ["
    kube get nodes -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
rows=[]
for n in d['items']:
    st={c['type']:c['status'] for c in n['status'].get('conditions',[])}
    rows.append('    {\"name\": \"%s\", \"ready\": \"%s\", \"unschedulable\": %s}'
                % (n['metadata']['name'], st.get('Ready','?'),
                   'true' if n['spec'].get('unschedulable') else 'false'))
print(',\n'.join(rows))
" 2>/dev/null
    echo "  ],"

    echo "  \"deployments\": ["
    kube get deploy -A -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
rows=['    {\"ns\": \"%s\", \"name\": \"%s\", \"replicas\": %d}'
      % (i['metadata']['namespace'], i['metadata']['name'], i['spec'].get('replicas',0))
      for i in d['items']]
print(',\n'.join(rows))
" 2>/dev/null
    echo "  ],"

    echo "  \"statefulsets\": ["
    kube get sts -A -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
rows=['    {\"ns\": \"%s\", \"name\": \"%s\", \"replicas\": %d}'
      % (i['metadata']['namespace'], i['metadata']['name'], i['spec'].get('replicas',0))
      for i in d['items']]
print(',\n'.join(rows))
" 2>/dev/null
    echo "  ],"

    echo "  \"cronjobs\": ["
    kube get cronjob -A -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
rows=['    {\"ns\": \"%s\", \"name\": \"%s\", \"suspend\": %s}'
      % (i['metadata']['namespace'], i['metadata']['name'],
         'true' if i['spec'].get('suspend') else 'false')
      for i in d['items']]
print(',\n'.join(rows))
" 2>/dev/null
    echo "  ],"

    echo "  \"monitoring_crs\": ["
    kube -n "$MON_NS" get prometheus,alertmanager -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
rows=['    {\"kind\": \"%s\", \"name\": \"%s\", \"replicas\": %d}'
      % (i['kind'], i['metadata']['name'], i['spec'].get('replicas',1))
      for i in d.get('items',[])]
print(',\n'.join(rows))
" 2>/dev/null
    echo "  ],"

    echo "  \"raycluster\": "
    kube -n "$NS" get raycluster failure-pred -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
g=[{'group': w['groupName'], 'replicas': w.get('replicas'),
    'min': w.get('minReplicas'), 'max': w.get('maxReplicas')}
   for w in d['spec'].get('workerGroupSpecs',[])]
print(json.dumps({'name': d['metadata']['name'], 'workerGroups': g}, indent=4))
" 2>/dev/null || echo "null"
    echo "  ,"

    echo "  \"pue_config\": "
    kube -n "$NS" get configmap pue-gpu-load-config -o jsonpath='{.data}' 2>/dev/null || echo "{}"
    echo "  ,"

    echo "  \"npu_loadgen_env\": "
    kube -n "$NS" get deploy npu-load-generator -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
env={e['name']: e.get('value','') for e in d['spec']['template']['spec']['containers'][0].get('env',[])}
print(json.dumps(env, indent=4))
" 2>/dev/null || echo "{}"

    echo "}"
  } > "$out" 2>/dev/null

  python3 -m json.tool "$out" >/dev/null 2>&1 || return 1
  return 0
}

if [ "$DRY_RUN" = "1" ]; then
  info "[DRY] 스냅샷 수집: nodes / deployments / statefulsets / cronjobs /"
  info "      monitoring CRs / raycluster / pue_config / npu_loadgen_env"
  info "[DRY] 원본 YAML: raycluster, pue ConfigMap, monitoring CR, longhorn volumes"
else
  if snapshot_state; then
    info "스냅샷 저장 완료: $SNAP_DIR/state.json"
    python3 -c "
import json
d=json.load(open('$SNAP_DIR/state.json'))
print('  nodes=%d  deployments=%d  statefulsets=%d  cronjobs=%d'
      % (len(d['nodes']), len(d['deployments']), len(d['statefulsets']), len(d['cronjobs'])))
print('  suspend=true 인 CronJob: %s'
      % ([c['name'] for c in d['cronjobs'] if c['suspend']] or '없음'))
print('  TARGET_GPU_UTIL=%s  NPU INTERVAL_SEC=%s'
      % (d['pue_config'].get('TARGET_GPU_UTIL','?'),
         d['npu_loadgen_env'].get('INTERVAL_SEC','?')))
" 2>&1 | while IFS= read -r l; do _emit "$l"; done
  else
    die "스냅샷 저장 실패 — 복원 근거가 없으므로 중단합니다. ($SNAP_DIR)"
  fi
fi
phase_end

if [ "$SNAPSHOT_ONLY" = "1" ]; then
  banner "--snapshot-only: Phase A 만 수행하고 종료합니다"
  info "스냅샷: $SNAP_DIR"
  info "이 스냅샷을 startup_all.sh --snapshot $SNAP_DIR 로 검증할 수 있습니다."
  info "클러스터 상태는 변경되지 않았습니다."
  exit 0
fi

confirm "Phase B(워크로드 정지)로 진행합니까?" || die "사용자 중단"

# ══════════════════════════════════════════════════════════════
# Phase B. 워크로드 정지 — 부하부터
# ══════════════════════════════════════════════════════════════
phase_start "Phase B. 워크로드 정지"

info "[B-1] PUE 부하 정지 (GPU/NPU)"
for d in $PUE_DEPLOYS; do
  kube_w -n "$NS" scale deployment "$d" --replicas=0
done

info "[B-2] GPU 사용률 하강 확인 (최대 2분)"
_gpu_idle() { local v; v=$(gpu_util_sum); [ "$v" -ge 0 ] 2>/dev/null && [ "$v" -le 10 ]; }
if ! wait_until 120 "GPU 사용률 합계 <= 10%" _gpu_idle; then
  warn "GPU 사용률이 충분히 떨어지지 않았습니다 (현재 합계: $(gpu_util_sum)%)"
  confirm "그래도 계속 진행합니까?" || die "사용자 중단"
fi

info "[B-3] CronJob 일시중지"
kube get cronjob -A --no-headers -o custom-columns=NS:.metadata.namespace,N:.metadata.name 2>/dev/null \
| while read -r cns cn; do
    [ -n "$cn" ] || continue
    kube_w -n "$cns" patch cronjob "$cn" -p '{"spec":{"suspend":true}}'
  done

info "[B-4] Ray Serve 앱 정지"
# head 파드명은 반드시 실행 시점에 조회합니다. 파드가 재시작되면 이름이 바뀌므로
# 하드코딩하면 당일에 실패합니다.
RAY_HEAD=$(kube -n "$NS" get pod -l ray.io/node-type=head \
             -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
if [ -n "$RAY_HEAD" ]; then
  info "  Ray head (실행 시점 조회): $RAY_HEAD"
  kube_w -n "$NS" exec "$RAY_HEAD" -- bash -c 'serve shutdown -y 2>/dev/null || true'
  info "  Serve shutdown 발행"
else
  # 전체 중단하지 않습니다 — Ray pod 은 어차피 Phase D drain 에서 evict 됩니다.
  warn "Ray head pod 조회 실패 — Serve 정지를 건너뜁니다 (drain 에서 evict 예정)"
fi

info "[B-5] 추론/앱 Deployment 정지"
for d in $APP_DEPLOYS; do
  kube_w -n "$NS" scale deployment "$d" --replicas=0
done

# RayCluster CR 은 삭제하지 않습니다.
#  - 삭제하면 재생성 시 nodeAffinity/리소스 스펙 복원 리스크가 큽니다.
#  - Ray pod 은 Phase D drain 에서 evict 되고, 기동 시 KubeRay 가 재생성합니다.
#  - Serve 앱은 serve-deployer CronJob(1분 주기)이 자동 재배포합니다.
info "[B-6] RayCluster CR 은 보존 (drain 에서 pod evict → 기동 시 자동 재생성)"
phase_end

confirm "Phase C(데이터 안전 확보)로 진행합니까?" || die "사용자 중단"

# ══════════════════════════════════════════════════════════════
# Phase C. 데이터 안전 확보 — 가장 중요
# ══════════════════════════════════════════════════════════════
phase_start "Phase C. 데이터 안전 확보"

# [설계 근거 — 2026-09-30 실측]
# 처음에는 "flush 유도 30초 대기 후 정지" 였으나, 이는 내구성에 도움이 되지
# 않습니다. Prometheus 는 평상시 WAL 에 계속 쓰고 있고, 실제 head 블록 flush 는
# SIGTERM 을 받은 뒤 graceful shutdown 중에 일어납니다. 따라서 정지 '전' 대기는
# 무의미하고, 정지 '후' 파드가 실제로 사라질 때까지 기다리는 것이 핵심입니다.
#
#   Prometheus STS terminationGracePeriodSeconds = 600 (10분)
#   VictoriaMetrics STS                          = 30
#   WAL 218.6M / chunks_head 66.0M
#
# 10분은 상한일 뿐 보통 훨씬 빨리 끝납니다. 과하게 기다리는 건 무해하지만
# 모자라면 head 블록이 유실되므로, 상한 + 여유로 잡습니다.
PROM_GRACE=$(kube -n "$MON_NS" get sts prometheus-monitoring-kube-prometheus-prometheus \
  -o jsonpath='{.spec.template.spec.terminationGracePeriodSeconds}' 2>/dev/null)
PROM_GRACE="${PROM_GRACE:-600}"
info "[C-1] Prometheus terminationGracePeriod = ${PROM_GRACE}s — 정지 후 완전 종료까지 대기합니다"

info "[C-2] 모니터링 스택 정지"
# Prometheus / Alertmanager 는 operator 가 STS 를 reconcile 하므로 CR 을 patch.
kube_w -n "$MON_NS" patch prometheus monitoring-kube-prometheus-prometheus \
  --type merge -p '{"spec":{"replicas":0}}'
kube_w -n "$MON_NS" patch alertmanager monitoring-kube-prometheus-alertmanager \
  --type merge -p '{"spec":{"replicas":0}}'
for d in $MON_DEPLOYS; do
  kube_w -n "$MON_NS" scale deployment "$d" --replicas=0
done
info "[C-3] 데이터 STS 정지 (VM/MinIO/PostgreSQL/Loki)"
for s in $APP_STS; do
  kube_w -n "$NS" scale statefulset "$s" --replicas=0
done
for s in $LOG_STS; do
  kube_w -n "$LOG_NS" scale statefulset "$s" --replicas=0
done

# ── 실제 flush 완료 지점: 파드가 완전히 사라질 때까지 대기 ──
info "[C-4] 데이터 파드 완전 종료 대기 (flush 완료 확인)"
_pod_gone() {
  local ns="$1" sel="$2" c
  c=$(kube -n "$ns" get pod -l "$sel" --no-headers 2>/dev/null | wc -l)
  [ "${c:-1}" = "0" ]
}
wait_until $((PROM_GRACE + 60)) "Prometheus 파드 종료(head 블록 flush 완료)" \
  _pod_gone "$MON_NS" "app.kubernetes.io/name=prometheus" \
  || warn "Prometheus 파드가 남아 있습니다 — head 블록이 flush 되지 않았을 수 있습니다"
wait_until 180 "VictoriaMetrics 파드 종료" \
  _pod_gone "$NS" "app=victoria-metrics" \
  || warn "VictoriaMetrics 파드가 남아 있습니다"
wait_until 180 "PostgreSQL 파드 종료" \
  _pod_gone "$NS" "app=postgresql" \
  || warn "PostgreSQL 파드가 남아 있습니다"

info "[C-5] Longhorn 볼륨 detach 대기 (최대 5분)"
_lh_detached() { [ "$(longhorn_attached_count)" = "0" ]; }
if ! wait_until 300 "Longhorn 볼륨 전부 detached" _lh_detached; then
  warn "attach 상태로 남은 볼륨이 있습니다:"
  kube -n longhorn-system get volumes.longhorn.io \
    -o custom-columns=NAME:.metadata.name,STATE:.status.state,NODE:.status.currentNodeID \
    --no-headers 2>/dev/null | grep -v detached | while IFS= read -r l; do _emit "    $l"; done
  warn "이 상태로 노드를 내리면 기동 시 replica rebuild 가 발생할 수 있습니다."
  confirm "강제로 계속 진행합니까?" || die "사용자 중단 — 남은 볼륨을 먼저 처리하세요"
fi
phase_end

confirm "Phase D(노드 drain)로 진행합니까?" || die "사용자 중단"

# ══════════════════════════════════════════════════════════════
# Phase D. 노드 drain
# ══════════════════════════════════════════════════════════════
phase_start "Phase D. 노드 drain"
info "순서: $(worker_shutdown_order | tr '\n' ' ')  ($CP_NODE 은 drain 하지 않음)"

while read -r n; do
  [ -n "$n" ] || continue
  info "[drain] $n"
  kube_w drain "$n" --ignore-daemonsets --delete-emptydir-data --force --timeout=300s \
    || warn "[$n] drain 이 완전히 끝나지 않았습니다 (계속 진행)"
done < <(worker_shutdown_order)
phase_end

confirm "Phase E(OS 정상 종료)로 진행합니까? 되돌릴 수 없습니다." || die "사용자 중단"

# ══════════════════════════════════════════════════════════════
# Phase E. OS 정상 종료 (워커 → control-plane)
# ══════════════════════════════════════════════════════════════
phase_start "Phase E. OS 정상 종료"

declare -A SHUTDOWN_RESULT

_node_down() { ! node_pings "$1"; }

while read -r n; do
  [ -n "$n" ] || continue
  info "[shutdown] $n — 'shutdown -h now' 발행"
  if [ "$DRY_RUN" = "1" ]; then
    _emit "$(_ts) [DRY]   ssh $n shutdown -h now"
    SHUTDOWN_RESULT[$n]="dry-run"
    continue
  fi
  # SIGTERM 후 링크가 끊기므로 ssh 종료코드는 신뢰하지 않습니다.
  ssh -o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=no \
      "$n" "nohup shutdown -h now >/dev/null 2>&1 &" >/dev/null 2>&1 || true

  if wait_until 180 "[$n] 네트워크 응답 소실(전원 내려감)" _node_down "$n"; then
    SHUTDOWN_RESULT[$n]="graceful"
  else
    SHUTDOWN_RESULT[$n]="timeout"
    warn "[$n] 3분 내 종료되지 않았습니다"
  fi
done < <(worker_shutdown_order)
phase_end

# ══════════════════════════════════════════════════════════════
# Phase F. 강제 종료 (정상 종료 실패분만)
# ══════════════════════════════════════════════════════════════
STUCK=()
for n in "${!SHUTDOWN_RESULT[@]}"; do
  [ "${SHUTDOWN_RESULT[$n]}" = "timeout" ] && STUCK+=("$n")
done

if [ ${#STUCK[@]} -eq 0 ]; then
  # 당일에 "F가 왜 안 보이지?" 하고 헷갈리지 않도록 스킵 사유를 명시합니다.
  step "Phase F. 강제 종료 — 스킵됨"
  if [ "$DRY_RUN" = "1" ]; then
    info "사유: dry-run 에서는 실제 종료를 하지 않으므로 실패 노드가 없습니다."
    info "      (실행 시) 정상 종료에 실패한 노드가 있을 때만 동작하며,"
    info "      IPMI chassis power off 는 --force 또는 대화형 승인이 필요합니다."
  else
    info "사유: 전 노드가 정상 종료되어 강제 차단이 필요 없습니다."
  fi
fi

if [ ${#STUCK[@]} -gt 0 ]; then
  phase_start "Phase F. 강제 종료 대상: ${STUCK[*]}"
  if [ "$FORCE" != "1" ]; then
    warn "정상 종료되지 않은 노드가 있습니다: ${STUCK[*]}"
    warn "IPMI 강제 전원 차단은 --force 없이는 자동 실행하지 않습니다."
    if ! confirm "지금 IPMI 강제 차단을 수행합니까?"; then
      warn "강제 차단을 건너뜁니다 — 해당 노드는 수동 처리가 필요합니다."
      STUCK=()
    fi
  fi
  if [ ${#STUCK[@]} -gt 0 ]; then
    if require_ipmi; then
      for n in "${STUCK[@]}"; do
        warn "[$n] IPMI chassis power off"
        if [ "$DRY_RUN" = "1" ]; then
          _emit "$(_ts) [DRY]   ipmitool -H ${NODE_BMC[$n]} chassis power off"
        else
          _ipmi "$n" chassis power off | while IFS= read -r l; do _emit "    $l"; done
          sleep 10
          SHUTDOWN_RESULT[$n]="forced"
        fi
      done
    else
      error "IPMI 사용 불가 — ${STUCK[*]} 는 물리적으로 처리해야 합니다."
    fi
  fi
  phase_end
fi

# ══════════════════════════════════════════════════════════════
# Phase G. 최종 확인 — control-plane 종료 전에 먼저 출력
# ══════════════════════════════════════════════════════════════
phase_start "Phase G. 전원 상태 확인"

declare -A POWER
IPMI_OK=0
if ipmi_available; then
  IPMI_OK=1
  info "IPMI 로 전원 상태 조회"
else
  warn "IPMI 미사용 (ipmitool 미설치 또는 $IPMI_CREDS_FILE 미설정)"
  warn "→ 전원 상태를 ping 기반으로 '추정'합니다. 확정 확인은 IPMI 가 필요합니다."
fi

for n in "${TANK_NODES[@]}"; do
  [ "$n" = "$CP_NODE" ] && continue
  if [ "$DRY_RUN" = "1" ]; then
    POWER[$n]="DRY-RUN"
  elif [ "$IPMI_OK" = "1" ]; then
    case "$(ipmi_power_state "$n")" in
      off)      POWER[$n]="POWER OFF ✓" ;;
      on)       POWER[$n]="POWER ON ✗ (아직 켜져 있음)" ;;
      no-creds) POWER[$n]="자격증명 없음 ? (IPMI_USER_${n}/IPMI_PASS_${n})" ;;
      *)        POWER[$n]="UNKNOWN ? (BMC 조회 실패)" ;;
    esac
  else
    if node_pings "$n"; then POWER[$n]="응답 있음 ✗ (미종료)"; else POWER[$n]="무응답 (OFF 추정)"; fi
  fi
done
phase_end

# ══════════════════════════════════════════════════════════════
# control-plane 종료 — 되돌릴 수 없는 마지막 단계
# ══════════════════════════════════════════════════════════════
banner "$CP_NODE (control-plane) 종료"
info "$CP_NODE 을 마지막으로 종료합니다."
if [ "$RUN_MODE" = "local" ] && [ "$(hostname)" = "$CP_NODE" ]; then
  SELF_SHUTDOWN=1
  info "이 스크립트가 $CP_NODE 에서 실행 중입니다 — 자기 자신을 종료합니다."
  info "종료와 함께 이 세션은 끊깁니다."
else
  SELF_SHUTDOWN=0
  info "원격($RUN_MODE) 에서 $CP_NODE 을 종료합니다."
fi
info "$CP_NODE 의 전원 OFF 확인은 탱크 밖에서 verify_power.sh 로 수행하세요."

# 되돌릴 수 없는 단계이므로 --yes 로도 건너뛸 수 없게 별도 확인을 둡니다.
# y/n 오타로 실행되는 사고를 막기 위해 'SHUTDOWN' 을 그대로 타이핑하게 합니다.
CP_ISSUED=0
if [ "$DRY_RUN" = "1" ]; then
  info "[DRY] 최종 확인 프롬프트 — 실제 실행 시 'SHUTDOWN' 타이핑 필요 (--yes 로도 생략 불가)"
  _emit "$(_ts) [DRY]   shutdown -h +2   (local 모드 시 로컬 실행 / remote 모드 시 ssh)"
  CP_ISSUED=1
else
  _emit ""
  _emit "  ⚠ 이 단계는 되돌릴 수 없습니다. 계속하려면 SHUTDOWN 을 입력하세요."
  echo -n "  확인 (SHUTDOWN 입력): "
  read -r _cp_ans
  [ -n "$MAINT_LOG" ] && echo "  CP 종료 확인 → $_cp_ans" >> "$MAINT_LOG"
  if [ "$_cp_ans" = "SHUTDOWN" ]; then
    # +2분: 아래 최종 리포트 출력 + 로그 flush + 오조작 취소에 쓸 여유
    if [ "$SELF_SHUTDOWN" = "1" ]; then
      # 자기 자신에게 SSH 하지 않습니다 (키 설정에 따라 실패할 수 있음)
      nohup shutdown -h +2 >/dev/null 2>&1 &
    else
      ssh -o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=no \
          "$CP_NODE" "nohup shutdown -h +2 >/dev/null 2>&1 &" >/dev/null 2>&1 \
        || warn "$CP_NODE 종료 명령 전송 실패 — 수동 확인 필요"
    fi
    CP_ISSUED=1
    _emit ""
    _emit "  ┌──────────────────────────────────────────────┐"
    _emit "  │  $CP_NODE 종료 예약됨 — 2분 후 실행               │"
    _emit "  │                                              │"
    _emit "  │  취소하려면 지금 바로:                        │"
    _emit "  │      shutdown -c                             │"
    if [ "$SELF_SHUTDOWN" != "1" ]; then
    _emit "  │      (원격이면: ssh $CP_NODE shutdown -c)        │"
    fi
    _emit "  └──────────────────────────────────────────────┘"
    _emit ""
  else
    warn "'SHUTDOWN' 이 입력되지 않았습니다 ($_cp_ans) — $CP_NODE 종료를 건너뜁니다."
    warn "수동 종료: shutdown -h now"
  fi
fi

# ══════════════════════════════════════════════════════════════
# 최종 리포트
# ══════════════════════════════════════════════════════════════
_emit ""
_emit "═══════════════════════════════════════"
_emit "  액침탱크 서버 전원 OFF 완료"
_emit "═══════════════════════════════════════"
for n in "${TANK_NODES[@]}"; do
  if [ "$n" = "$CP_NODE" ]; then
    if [ "$DRY_RUN" = "1" ]; then
      _emit "  $n: DRY-RUN (control-plane, 마지막 종료)"
    elif [ "$CP_ISSUED" = "1" ]; then
      _emit "  $n: 종료 예약됨 — 전원 OFF는 탱크 밖에서 확인 필요"
    else
      _emit "  $n: 미종료 ✗ (수동 처리 필요)"
    fi
  else
    _emit "  $n: ${POWER[$n]:-?}   (종료: ${SHUTDOWN_RESULT[$n]:-?})"
  fi
done
_emit ""
_emit "  상태 스냅샷: $SNAP_DIR/"
_emit "  로그:        $SNAP_DIR/shutdown.log"
_emit ""
_emit "  ★ $CP_NODE 전원 OFF 확인은 탱크 밖 호스트(워크스테이션)에서 하세요."
_emit "    $CP_NODE 이 꺼지면 여기서는 더 이상 확인할 수 없습니다."
_emit ""
_emit "    워크스테이션에 자립형 스크립트와 자격증명이 복사되어 있는지 확인:"
_emit "      scp node1:$MAINT_DIR/verify_power_standalone.sh ~/"
_emit "      scp node1:$IPMI_CREDS_FILE ~/.ipmi_creds && chmod 600 ~/.ipmi_creds"
_emit ""
_emit "    확인 명령 (5노드 전부 off 면 exit 0):"
_emit "      ~/verify_power_standalone.sh --expect-off"
if [ "$IPMI_OK" != "1" ]; then
  _emit ""
  _emit "  ⚠ 이 호스트에서는 IPMI 를 쓰지 못했습니다 (위 전원 상태는 ping 추정)."
  _emit "    워크스테이션에서 반드시 --expect-off 로 확정 확인하세요."
fi
_emit ""
_emit "  → 5노드 전부 OFF 확인 후, SDT 절차 2번(냉각 시스템 정지)부터 진행 가능합니다."
_emit "═══════════════════════════════════════"
