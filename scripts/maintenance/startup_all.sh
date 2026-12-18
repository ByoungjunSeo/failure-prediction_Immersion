#!/bin/bash
##
## 액침탱크 서버 전체 기동 + 종료 전 상태로 복원
##
## shutdown_all.sh 가 남긴 스냅샷을 근거로 원상복구합니다.
##
## ★ 실행 위치가 단계별로 다릅니다 (2026-09-30 확정)
##
##   Phase 1 (전원 인가)  → 10.100.250.103 (탱크 밖 관리 서버, BMC 망 접근 가능)
##   Phase 2~7 (클러스터) → node1 (부팅 후. kubectl 이 로컬에서 동작)
##
##   전원이 다 꺼진 상태에서는 node1 에서 아무것도 할 수 없으므로,
##   전원 인가만 탱크 밖에서 하고 나머지는 node1 에서 수행합니다.
##
##   권장 흐름:
##     [10.100.250.103] ~/verify_power_standalone.sh --power-on
##                      (또는 이 스크립트를 복사해 --power-on-only)
##     [node1 부팅 후]  ./startup_all.sh --skip-power-on
##
## Usage:
##   ./startup_all.sh [옵션]
##
## 옵션:
##   --skip-power-on        Phase 1(전원 인가) 건너뜀 → node1 에서 실행할 때
##   --power-on-only        Phase 1 만 수행하고 종료 → 탱크 밖에서 실행할 때
##   --dry-run              실제 변경 없이 순서만 출력
##   --yes                  확인 프롬프트 생략 (냉각 확인은 생략되지 않음)
##   --skip-cooling-check   냉각 확인 건너뛰기 (권장하지 않음)
##   --restore-load         종료 전 PUE 부하까지 자동 재개
##   --snapshot <dir>       사용할 스냅샷 디렉토리 (기본: 가장 최신)
##   -h|--help              도움말
##
## 자격증명 (Phase 1 에서만 필요): 노드마다 BMC 계정이 다릅니다.
##   기본 ~/.ipmi_creds 에서 IPMI_USER_<node> / IPMI_PASS_<node> 를 읽습니다.
##

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/_common.sh"

SKIP_COOLING=0
RESTORE_LOAD=0
SKIP_POWER_ON=0
POWER_ON_ONLY=0
SNAP_DIR=""
SNAP_ROOT="${SNAP_ROOT:-/home/backup}"

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)            DRY_RUN=1 ;;
    --yes|-y)             ASSUME_YES=1 ;;
    --skip-cooling-check) SKIP_COOLING=1 ;;
    --restore-load)       RESTORE_LOAD=1 ;;
    --skip-power-on)      SKIP_POWER_ON=1 ;;
    --power-on-only)      POWER_ON_ONLY=1 ;;
    --snapshot)           SNAP_DIR="${2:?--snapshot 에 디렉토리 필요}"; shift ;;
    -h|--help) sed -n '2,40p' "$0" | sed 's/^## \{0,1\}//'; exit 0 ;;
    *) die "알 수 없는 옵션: $1 (--help 참고)" ;;
  esac
  shift
done

if [ "$SKIP_POWER_ON" = "1" ] && [ "$POWER_ON_ONLY" = "1" ]; then
  die "--skip-power-on 과 --power-on-only 는 함께 쓸 수 없습니다"
fi

banner "액침탱크 서버 전체 기동"
info "시각(UTC): $(date -u)"
[ "$DRY_RUN" = "1" ] && info "*** DRY-RUN — 실제 변경 없음 ***"

load_nodes_conf

# ══════════════════════════════════════════════════════════════
# Phase 0. 냉각 확인 — 최우선 게이트
# ══════════════════════════════════════════════════════════════
phase_start "Phase 0. 냉각 시스템 확인"

if [ "$SKIP_COOLING" = "1" ]; then
  warn "--skip-cooling-check: 냉각 확인을 건너뜁니다. 부하 투입 전 반드시 직접 확인하세요."
else
  _emit "═══════════════════════════════════════"
  _emit "  ⚠️  냉각 시스템 확인 필수"
  _emit "═══════════════════════════════════════"
  _emit "  다음이 모두 가동 중인지 확인하세요:"
  _emit "    1. Chiller 가동"
  _emit "    2. CDU 가동"
  _emit "    3. 액침유 순환 (유량 > 0)"
  _emit "    4. 냉각수 순환 (유량 > 0)"
  _emit ""
  _emit "  냉각 미가동 상태로 부하를 주면"
  _emit "  node4(RTX 5080, TDP 360W)가 TEMP_LIMIT 83°C 에 도달해"
  _emit "  thermal throttle 로 진입합니다."
  _emit "═══════════════════════════════════════"
  # ASSUME_YES 로도 우회할 수 없도록 직접 read 합니다.
  if [ "$DRY_RUN" = "1" ]; then
    info "[DRY] 냉각 확인 프롬프트 (실제 실행 시 yes 입력 필요)"
  else
    echo -n "  냉각 시스템 가동을 확인하셨습니까? (yes/no): "
    read -r _cool
    [ "$_cool" = "yes" ] || die "냉각 미확인 — 기동을 중단합니다."
    info "냉각 확인됨"
  fi
fi
phase_end

# ══════════════════════════════════════════════════════════════
# Phase 1. 전원 인가 및 부팅 확인
#   이 Phase 만 BMC 망 접근이 필요합니다 → 탱크 밖(10.100.250.103)에서 실행.
#   node1 에서 실행할 때는 --skip-power-on 으로 건너뜁니다.
# ══════════════════════════════════════════════════════════════
if [ "$SKIP_POWER_ON" = "1" ]; then
  step "Phase 1. 전원 인가 — 건너뜀 (--skip-power-on)"
  info "전원은 이미 인가된 것으로 간주합니다 (탱크 밖에서 수행)."
  info "노드 도달성만 확인합니다."
  _ssh_up() { node_ssh_ok "$1"; }
  for n in "${TANK_NODES[@]}"; do
    if [ "$DRY_RUN" = "1" ]; then
      info "  [DRY] $n SSH 확인"
    elif node_ssh_ok "$n"; then
      info "  $n: SSH OK"
    else
      warn "  $n: SSH 실패 — 전원이 켜져 있고 부팅이 끝났는지 확인하세요"
    fi
  done
else

phase_start "Phase 1. 노드 전원 인가"

if require_ipmi; then
  IPMI_OK=1
else
  IPMI_OK=0
  warn "IPMI 사용 불가 — 전원은 수동으로 인가해야 합니다."
  confirm "5노드 전원을 수동으로 켰습니까?" || die "전원 인가 필요"
fi

power_on_node() {
  local n="$1"
  if [ "$IPMI_OK" != "1" ]; then return 0; fi
  local st
  st="$(ipmi_power_state "$n")"
  case "$st" in
    on)  info "[$n] 이미 POWER ON" ;;
    off) info "[$n] POWER ON 발행"
         if [ "$DRY_RUN" = "1" ]; then
           _emit "$(_ts) [DRY]   ipmitool -H ${NODE_BMC[$n]} chassis power on"
         else
           _ipmi "$n" chassis power on | while IFS= read -r l; do _emit "    $l"; done
         fi ;;
    *)   warn "[$n] 전원 상태 조회 실패 — BMC/자격증명 확인 필요" ;;
  esac
}

# control-plane 먼저
info "[1-1] $CP_NODE (control-plane) 전원 인가"
power_on_node "$CP_NODE"
_ssh_up() { node_ssh_ok "$1"; }
wait_until 600 "[$CP_NODE] SSH 접속 가능" _ssh_up "$CP_NODE" \
  || die "$CP_NODE 부팅 실패 — 콘솔/IPMI SOL 로 확인하세요"

info "[1-2] 워커 노드 전원 인가: $(worker_startup_order | tr '\n' ' ')"
while read -r n; do
  [ -n "$n" ] || continue
  power_on_node "$n"
done < <(worker_startup_order)

while read -r n; do
  [ -n "$n" ] || continue
  wait_until 600 "[$n] SSH 접속 가능" _ssh_up "$n" \
    || warn "[$n] 부팅 확인 실패 — 이후 단계에서 Ready 여부를 다시 확인합니다"
done < <(worker_startup_order)
phase_end

fi   # SKIP_POWER_ON

if [ "$POWER_ON_ONLY" = "1" ]; then
  banner "--power-on-only: Phase 1 만 수행하고 종료합니다"
  _emit "  전원 인가 완료. 이후 클러스터 복구는 node1 에서 실행하세요:"
  _emit ""
  _emit "    ssh node1"
  _emit "    cd /home/mlcommons/failure_prediction"
  _emit "    ./scripts/maintenance/startup_all.sh --skip-power-on"
  _emit ""
  _emit "  전원 상태 확인:  ~/verify_power_standalone.sh --expect-on"
  exit 0
fi

# 여기서부터 kubectl 사용 가능
detect_run_mode

# 스냅샷 선택
if [ -z "$SNAP_DIR" ]; then
  if [ "$RUN_MODE" = "local" ]; then
    SNAP_DIR=$(ls -1d "$SNAP_ROOT"/shutdown-state-* 2>/dev/null | sort | tail -1)
  else
    SNAP_DIR=$(ssh -o BatchMode=yes "$MASTER_HOST" \
      "ls -1d $SNAP_ROOT/shutdown-state-* 2>/dev/null | sort | tail -1")
  fi
fi
[ -n "$SNAP_DIR" ] || die "스냅샷 디렉토리를 찾을 수 없습니다 ($SNAP_ROOT/shutdown-state-*). --snapshot 으로 지정하세요."
info "사용 스냅샷: $SNAP_DIR"

# 스냅샷 JSON 을 로컬 임시파일로 확보
SNAP_JSON="$(mktemp)"
trap 'rm -f "$SNAP_JSON"' EXIT
if [ "$RUN_MODE" = "local" ]; then
  cp "$SNAP_DIR/state.json" "$SNAP_JSON" 2>/dev/null \
    || die "스냅샷 읽기 실패: $SNAP_DIR/state.json"
else
  ssh -o BatchMode=yes "$MASTER_HOST" "cat $SNAP_DIR/state.json" > "$SNAP_JSON" 2>/dev/null \
    || die "스냅샷 읽기 실패: $SNAP_DIR/state.json"
fi
python3 -m json.tool "$SNAP_JSON" >/dev/null 2>&1 || die "스냅샷 JSON 이 손상되었습니다"
info "스냅샷 로드 완료 ($(python3 -c "
import json;d=json.load(open('$SNAP_JSON'));print(d['created_utc'])"))"

# ══════════════════════════════════════════════════════════════
# Phase 2. 클러스터 복구
# ══════════════════════════════════════════════════════════════
phase_start "Phase 2. 클러스터 복구"

info "[2-1] 전 노드 Ready 대기 (최대 10분)"
_all_ready() { [ "$(nodes_not_ready)" = "0" ]; }
if ! wait_until 600 "전 노드 Ready" _all_ready; then
  warn "Ready 아닌 노드가 있습니다:"
  kube get nodes 2>/dev/null | while IFS= read -r l; do _emit "    $l"; done
  confirm "계속 진행합니까?" || die "사용자 중단"
fi

info "[2-2] cordon 해제 (drain 했던 노드)"
while read -r n; do
  [ -n "$n" ] || continue
  kube_w uncordon "$n" || warn "[$n] uncordon 실패"
done < <(worker_startup_order)
# 스냅샷에서 원래 unschedulable 이던 노드는 다시 cordon (원상복구)
python3 -c "
import json
d=json.load(open('$SNAP_JSON'))
for n in d['nodes']:
    if n['unschedulable']: print(n['name'])
" 2>/dev/null | while read -r n; do
  [ -n "$n" ] || continue
  warn "[$n] 종료 전에도 cordon 상태였음 → 다시 cordon"
  kube_w cordon "$n"
done
phase_end

# ══════════════════════════════════════════════════════════════
# Phase 3. 인프라 서비스 복구
# ══════════════════════════════════════════════════════════════
phase_start "Phase 3. 인프라 서비스 복구"

info "[3-1] Longhorn 볼륨/매니저 상태 확인 (최대 5분)"
_lh_ready() {
  local bad
  bad=$(kube -n longhorn-system get pods --no-headers 2>/dev/null \
        | grep -c -E 'longhorn-manager.*(0/|Error|CrashLoop)' || true)
  [ "$bad" = "0" ]
}
wait_until 300 "longhorn-manager 정상" _lh_ready || warn "Longhorn 상태를 확인하세요"

info "[3-2] 데이터 STS 기동 (스냅샷 replicas 적용)"
restore_sts() {
  local ns="$1" name="$2"
  local r
  r=$(python3 -c "
import json
d=json.load(open('$SNAP_JSON'))
print(next((s['replicas'] for s in d['statefulsets']
            if s['ns']=='$ns' and s['name']=='$name'), ''))
" 2>/dev/null)
  if [ -z "$r" ]; then warn "[$ns/$name] 스냅샷에 없음 — 건너뜀"; return 0; fi
  info "  $ns/$name → replicas=$r"
  kube_w -n "$ns" scale statefulset "$name" --replicas="$r"
}
for s in victoria-metrics minio postgresql; do restore_sts "$NS" "$s"; done
restore_sts "$LOG_NS" loki

info "[3-3] 모니터링 스택 기동 (CR replicas 복원)"
restore_mon_cr() {
  local kind="$1" name="$2"
  local r
  r=$(python3 -c "
import json
d=json.load(open('$SNAP_JSON'))
print(next((c['replicas'] for c in d['monitoring_crs']
            if c['kind'].lower()=='$kind' and c['name']=='$name'), 1))
" 2>/dev/null)
  info "  $kind/$name → replicas=$r"
  kube_w -n "$MON_NS" patch "$kind" "$name" --type merge -p "{\"spec\":{\"replicas\":$r}}"
}
restore_mon_cr prometheus   monitoring-kube-prometheus-prometheus
restore_mon_cr alertmanager monitoring-kube-prometheus-alertmanager

restore_deploy() {
  local ns="$1" name="$2"
  local r
  r=$(python3 -c "
import json
d=json.load(open('$SNAP_JSON'))
print(next((x['replicas'] for x in d['deployments']
            if x['ns']=='$ns' and x['name']=='$name'), ''))
" 2>/dev/null)
  if [ -z "$r" ]; then warn "[$ns/$name] 스냅샷에 없음 — 건너뜀"; return 0; fi
  info "  $ns/$name → replicas=$r"
  kube_w -n "$ns" scale deployment "$name" --replicas="$r"
}
for d in monitoring-grafana monitoring-kube-state-metrics; do restore_deploy "$MON_NS" "$d"; done

info "[3-4] Prometheus WAL replay / 데이터 무결성 확인 (최대 5분)"
_prom_up() {
  local p
  p=$(kube -n "$MON_NS" get pod -l app.kubernetes.io/name=prometheus --no-headers 2>/dev/null \
      | awk '$2 ~ /^2\/2|^1\/1/ {print $1}' | head -1)
  [ -n "$p" ]
}
wait_until 300 "Prometheus Pod Ready" _prom_up || warn "Prometheus 기동 확인 실패"
phase_end

# ══════════════════════════════════════════════════════════════
# Phase 4. 워크로드 복구
# ══════════════════════════════════════════════════════════════
phase_start "Phase 4. 워크로드 복구"

info "[4-1] Ray cluster 확인 (KubeRay 가 자동 재생성)"
_ray_ready() {
  local avail
  avail=$(kube -n "$NS" get raycluster failure-pred \
          -o jsonpath='{.status.availableWorkerReplicas}' 2>/dev/null)
  [ "${avail:-0}" -ge 3 ] 2>/dev/null
}
wait_until 600 "Ray gpu-workers 3대 Ready" _ray_ready \
  || warn "Ray worker 수가 기대(3)에 못 미칩니다 — Phase 7 에서 재확인"

info "[4-2] GPU worker 배치 확인 (nodeAffinity: node2/3/4)"
kube -n "$NS" get pod -l ray.io/group=gpu-workers -o wide --no-headers 2>/dev/null \
  | awk '{print "    "$1" -> "$7}' | while IFS= read -r l; do _emit "$l"; done

info "[4-3] 앱 Deployment 복원"
for d in npu-embed grafana mlflow vmalert inference-watchdog pue-data-exporter pue-web; do
  restore_deploy "$NS" "$d"
done

info "[4-4] CronJob suspend 상태 복원 (스냅샷 그대로)"
python3 -c "
import json
d=json.load(open('$SNAP_JSON'))
for c in d['cronjobs']:
    print('%s %s %s' % (c['ns'], c['name'], 'true' if c['suspend'] else 'false'))
" 2>/dev/null | while read -r cns cn csus; do
  [ -n "$cn" ] || continue
  info "  $cns/$cn → suspend=$csus"
  kube_w -n "$cns" patch cronjob "$cn" -p "{\"spec\":{\"suspend\":$csus}}"
done

info "[4-5] Ray Serve 앱 복구 대기 (serve-deployer CronJob, 1분 주기)"
_serve_ok() {
  local head sz
  head=$(kube -n "$NS" get pod -l ray.io/node-type=head --no-headers 2>/dev/null | awk '{print $1}' | head -1)
  [ -n "$head" ] || return 1
  sz=$(kube -n "$NS" exec "$head" -- \
        curl -s --max-time 25 http://localhost:8000/predict/node/all 2>/dev/null | wc -c)
  [ "${sz:-0}" -gt 10 ]
}
wait_until 600 "추론 엔드포인트 응답" _serve_ok \
  || warn "추론 응답 없음 — serve-deployer 로그를 확인하세요"
phase_end

# ══════════════════════════════════════════════════════════════
# Phase 5. 온도 안정화 확인
# ══════════════════════════════════════════════════════════════
phase_start "Phase 5. 온도 안정화 확인"

read_temps() {
  local prom
  prom=$(kube -n "$MON_NS" get pod -l app.kubernetes.io/name=prometheus -o name 2>/dev/null | head -1)
  [ -n "$prom" ] || return 1
  kube -n "$MON_NS" exec "${prom#pod/}" -c prometheus -- \
    wget -qO- "http://localhost:9090/api/v1/query?query=DCGM_FI_DEV_GPU_TEMP" 2>/dev/null \
  | python3 -c "
import json,sys
r=json.load(sys.stdin).get('data',{}).get('result',[])
for x in sorted(r,key=lambda a:a['metric'].get('Hostname','')):
    print('%s %.0f' % (x['metric'].get('Hostname','?'), float(x['value'][1])))
" 2>/dev/null
}

if [ "$DRY_RUN" = "1" ]; then
  info "[DRY] GPU 온도 조회 및 idle 판정"
else
  COOL_WARN=0
  while read -r hn tv; do
    [ -n "$hn" ] || continue
    # node4 는 RTX 5080 — idle 기준을 45°C 로 둡니다. 나머지는 40°C.
    local_limit=40
    [ "$hn" = "node4" ] && local_limit=45
    if [ "$tv" -le "$local_limit" ]; then
      info "  $hn: ${tv}°C (idle 정상, 기준 ≤${local_limit}°C)"
    else
      warn "  $hn: ${tv}°C — idle 기준 ${local_limit}°C 초과. 냉각이 덜 돌고 있을 수 있습니다."
      COOL_WARN=$((COOL_WARN+1))
    fi
  done < <(read_temps)
  if [ "$COOL_WARN" -gt 0 ]; then
    warn "idle 온도가 높은 노드 ${COOL_WARN}개 — 부하 투입을 보류합니다."
    RESTORE_LOAD=0
  fi
fi
phase_end

# ══════════════════════════════════════════════════════════════
# Phase 6. 부하 복구 (기본은 OFF 유지)
# ══════════════════════════════════════════════════════════════
phase_start "Phase 6. PUE 부하"

SNAP_TARGET=$(python3 -c "
import json;d=json.load(open('$SNAP_JSON'));print(d['pue_config'].get('TARGET_GPU_UTIL','?'))" 2>/dev/null)
SNAP_INTERVAL=$(python3 -c "
import json;d=json.load(open('$SNAP_JSON'));print(d['npu_loadgen_env'].get('INTERVAL_SEC','?'))" 2>/dev/null)
info "종료 전 부하 설정: TARGET_GPU_UTIL=$SNAP_TARGET  NPU INTERVAL_SEC=$SNAP_INTERVAL"

if [ "$RESTORE_LOAD" = "1" ]; then
  info "--restore-load: 종료 전 부하를 재개합니다"
  kube_w -n "$NS" patch configmap pue-gpu-load-config --type merge \
    -p "{\"data\":{\"TARGET_GPU_UTIL\":\"$SNAP_TARGET\"}}"
  kube_w -n "$NS" set env deploy/npu-load-generator "INTERVAL_SEC=$SNAP_INTERVAL"
  restore_deploy "$NS" pue-gpu-load
  restore_deploy "$NS" npu-load-generator
  info "부하 재개됨 — 수렴까지 약 3분 소요"
else
  info "부하는 OFF 로 둡니다 (기본 동작)."
  info "재개하려면:"
  info "    $REPO_DIR/scripts/pue/start_99.sh    # 종료 전과 동일한 99% 설정"
  info "  또는"
  info "    $0 --restore-load"
fi
phase_end

# ══════════════════════════════════════════════════════════════
# Phase 7. 최종 검증 리포트 — 스냅샷과 대조
# ══════════════════════════════════════════════════════════════
phase_start "Phase 7. 최종 검증"

_emit ""
_emit "═══════════════════════════════════════"
_emit "  기동 완료 — 종료 전 상태와 대조"
_emit "═══════════════════════════════════════"

_emit "  [노드]"
kube get nodes --no-headers 2>/dev/null \
  | awk '{printf "    %-6s %s\n", $1, $2}' | while IFS= read -r l; do _emit "$l"; done

if [ "$DRY_RUN" != "1" ]; then
  CUR_JSON="$(mktemp)"
  {
    echo "{\"deployments\": ["
    kube get deploy -A -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(',\n'.join('{\"ns\":\"%s\",\"name\":\"%s\",\"replicas\":%d}'
      % (i['metadata']['namespace'], i['metadata']['name'], i['spec'].get('replicas',0))
      for i in d['items']))"
    echo "], \"statefulsets\": ["
    kube get sts -A -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(',\n'.join('{\"ns\":\"%s\",\"name\":\"%s\",\"replicas\":%d}'
      % (i['metadata']['namespace'], i['metadata']['name'], i['spec'].get('replicas',0))
      for i in d['items']))"
    echo "], \"cronjobs\": ["
    kube get cronjob -A -o json 2>/dev/null | python3 -c "
import json,sys
d=json.load(sys.stdin)
print(',\n'.join('{\"ns\":\"%s\",\"name\":\"%s\",\"suspend\":%s}'
      % (i['metadata']['namespace'], i['metadata']['name'],
         'true' if i['spec'].get('suspend') else 'false')
      for i in d['items']))"
    echo "]}"
  } > "$CUR_JSON" 2>/dev/null

  _emit "  [스냅샷 대조 — 차이만 표시]"
  python3 - "$SNAP_JSON" "$CUR_JSON" <<'PYEOF' 2>&1 | while IFS= read -r l; do _emit "$l"; done
import json, sys
snap = json.load(open(sys.argv[1]))
cur  = json.load(open(sys.argv[2]))

def idx(rows, key):
    return {(r['ns'], r['name']): r[key] for r in rows}

diffs = 0
for kind, key in (('deployments', 'replicas'),
                  ('statefulsets', 'replicas'),
                  ('cronjobs', 'suspend')):
    a, b = idx(snap.get(kind, []), key), idx(cur.get(kind, []), key)
    for k in sorted(set(a) | set(b)):
        va, vb = a.get(k, '없음'), b.get(k, '없음')
        if va != vb:
            diffs += 1
            print('    ! %s %s/%s: 종료전=%s → 현재=%s' % (kind, k[0], k[1], va, vb))
if diffs == 0:
    print('    차이 없음 — 종료 전 상태와 완전 일치 ✓')
else:
    print('    차이 %d 건 (--restore-load 를 쓰지 않았다면 PUE 부하 2건은 정상)' % diffs)
PYEOF
  rm -f "$CUR_JSON"

  _emit "  [Longhorn]"
  _emit "    attached 볼륨: $(longhorn_attached_count) 개"
  kube -n longhorn-system get volumes.longhorn.io \
    -o custom-columns=NAME:.metadata.name,STATE:.status.state,ROBUST:.status.robustness \
    --no-headers 2>/dev/null | grep -v 'healthy' \
    | while IFS= read -r l; do _emit "    ! $l"; done

  _emit "  [GPU/NPU]"
  read_temps | while read -r hn tv; do _emit "    $hn: ${tv}°C"; done

  _emit "  [Prometheus 데이터 연속성]"
  PROM=$(kube -n "$MON_NS" get pod -l app.kubernetes.io/name=prometheus -o name 2>/dev/null | head -1)
  if [ -n "$PROM" ]; then
    kube -n "$MON_NS" exec "${PROM#pod/}" -c prometheus -- \
      wget -qO- "http://localhost:9090/api/v1/query?query=up" 2>/dev/null \
    | python3 -c "
import json,sys,datetime
try:
    d=json.load(sys.stdin); r=d.get('data',{}).get('result',[])
    print('    up 시리즈 %d 개, 최신 샘플 %s'
          % (len(r), datetime.datetime.utcfromtimestamp(r[0]['value'][0]).strftime('%Y-%m-%d %H:%M:%SZ') if r else '없음'))
except Exception as e:
    print('    조회 실패: %s' % e)
" 2>&1 | while IFS= read -r l; do _emit "$l"; done
  fi

  _emit "  [추론]"
  RH=$(kube -n "$NS" get pod -l ray.io/node-type=head --no-headers 2>/dev/null | awk '{print $1}' | head -1)
  if [ -n "$RH" ]; then
    T0=$(date +%s%N)
    SZ=$(kube -n "$NS" exec "$RH" -- curl -s --max-time 30 \
          http://localhost:8000/predict/node/all 2>/dev/null | wc -c)
    MS=$(( ( $(date +%s%N) - T0 ) / 1000000 ))
    _emit "    응답 ${SZ} bytes / ${MS} ms"
  fi
fi

_emit ""
_emit "  스냅샷: $SNAP_DIR"
_emit "  부하 상태: $([ "$RESTORE_LOAD" = 1 ] && echo '재개됨' || echo 'OFF (수동 재개 필요)')"
_emit "═══════════════════════════════════════"
phase_end
