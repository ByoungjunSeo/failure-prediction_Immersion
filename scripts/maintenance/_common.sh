#!/bin/bash
##
## Maintenance — Common Functions
##
## Sourced by shutdown_all.sh / startup_all.sh / verify_power.sh / backup_now.sh.
## Do NOT execute directly.
##
## 설계 노트
##  - 이 스크립트들은 node1(control-plane) 에서 실행하는 것을 기본으로 합니다.
##    kubectl 이 직접 동작하면 local 모드, 아니면 ssh_master 경유 remote 모드로
##    자동 전환됩니다.
##  - node1 은 자기 자신을 마지막에 종료하므로, node1 의 최종 전원 OFF 확인은
##    탱크 밖(관리 워크스테이션 등)에서 verify_power.sh 로 수행해야 합니다.
##    shutdown_all.sh 가 종료 직전에 그 명령을 출력합니다.
##  - IPMI 자격증명은 절대 파일에 넣지 않습니다. 환경변수로만 받습니다.
##

set -uo pipefail

MAINT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$MAINT_DIR/../.." && pwd)"

NS="failure-prediction"
MON_NS="monitoring"
LOG_NS="logging"
MASTER_HOST="${PUE_MASTER_HOST:-newcluster-master}"
NODES_CONF="${NODES_CONF:-$MAINT_DIR/nodes.conf}"

DRY_RUN="${DRY_RUN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"

# 로그 파일 (set_log_file 로 지정되면 tee)
MAINT_LOG=""

# ── Logging ──────────────────────────────────────────────────
_ts() { date -u "+%H:%M:%S"; }
_emit() {
  local line="$1"
  echo "$line"
  [ -n "$MAINT_LOG" ] && echo "$line" >> "$MAINT_LOG"
  return 0
}
info()  { _emit "$(_ts) [INFO]  $*"; }
warn()  { _emit "$(_ts) [WARN]  $*"; }
error() { _emit "$(_ts) [ERROR] $*"; }
step()  { _emit ""; _emit "$(_ts) ── $* ──"; }
banner() {
  _emit "═══════════════════════════════════════════"
  _emit "  $*"
  _emit "═══════════════════════════════════════════"
}

set_log_file() {
  MAINT_LOG="$1"
  : > "$MAINT_LOG" 2>/dev/null || { MAINT_LOG=""; warn "로그 파일 생성 실패: $1"; }
}

die() { error "$*"; exit 1; }

# ── Phase 타이머 ─────────────────────────────────────────────
_PHASE_T0=0
phase_start() { _PHASE_T0=$(date +%s); step "$*"; }
phase_end() {
  local el=$(( $(date +%s) - _PHASE_T0 ))
  info "(소요 ${el}초)"
}

# ── dry-run 래퍼 ─────────────────────────────────────────────
# 실제 변경을 일으키는 명령은 모두 이 함수를 통과시킵니다.
run() {
  if [ "$DRY_RUN" = "1" ]; then
    _emit "$(_ts) [DRY]   $*"
    return 0
  fi
  "$@"
}

# 문자열로 된 셸 명령용 (파이프/리다이렉션 포함 시)
run_sh() {
  if [ "$DRY_RUN" = "1" ]; then
    _emit "$(_ts) [DRY]   sh -c: $*"
    return 0
  fi
  bash -c "$*"
}

# ── 확인 프롬프트 ────────────────────────────────────────────
confirm() {
  local prompt="$1"
  if [ "$ASSUME_YES" = "1" ] || [ "$DRY_RUN" = "1" ]; then
    info "$prompt → 자동 승인 ($([ "$DRY_RUN" = 1 ] && echo dry-run || echo --yes))"
    return 0
  fi
  local ans
  echo -n "  $prompt (yes/no): "
  read -r ans
  [ -n "$MAINT_LOG" ] && echo "  $prompt → $ans" >> "$MAINT_LOG"
  [ "$ans" = "yes" ]
}

# ── 실행 모드 판별 (local: node1 에서 직접 / remote: ssh 경유) ──
RUN_MODE=""
detect_run_mode() {
  if kubectl get --raw /version >/dev/null 2>&1; then
    RUN_MODE="local"
  elif ssh -o ConnectTimeout=10 -o BatchMode=yes "$MASTER_HOST" \
        "kubectl get --raw /version" >/dev/null 2>&1; then
    RUN_MODE="remote"
  else
    die "kubectl 접근 불가 (local 및 $MASTER_HOST 모두 실패)"
  fi
  info "실행 모드: $RUN_MODE  (host=$(hostname))"
}

# kubectl 래퍼 — 조회용(항상 실행됨, dry-run 에서도 조회는 해야 함)
kube() {
  if [ "$RUN_MODE" = "remote" ]; then
    ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no "$MASTER_HOST" "kubectl $*"
  else
    kubectl "$@"
  fi
}

# kubectl 래퍼 — 변경용(dry-run 이면 출력만)
kube_w() {
  if [ "$DRY_RUN" = "1" ]; then
    _emit "$(_ts) [DRY]   kubectl $*"
    return 0
  fi
  kube "$@"
}

# ── 노드 인벤토리 ────────────────────────────────────────────
# TANK_NODES:  탱크 내 노드 (선언 순서)
# NODE_IP / NODE_BMC: 연관배열
declare -A NODE_IP
declare -A NODE_BMC
TANK_NODES=()

load_nodes_conf() {
  [ -r "$NODES_CONF" ] || die "노드 설정 파일을 읽을 수 없습니다: $NODES_CONF"
  local n ip bmc tank
  while read -r n ip bmc tank; do
    case "$n" in ''|\#*) continue ;; esac
    NODE_IP[$n]="$ip"
    NODE_BMC[$n]="$bmc"
    if [ "$tank" = "yes" ]; then TANK_NODES+=("$n"); fi
  done < "$NODES_CONF"

  [ ${#TANK_NODES[@]} -gt 0 ] || die "$NODES_CONF 에 액침탱크 노드가 없습니다"
  info "액침탱크 대상 노드 ${#TANK_NODES[@]}개: ${TANK_NODES[*]}"
}

# control-plane 노드 (마지막에 종료 / 가장 먼저 기동)
CP_NODE="${CP_NODE:-node1}"

# 워커 종료 순서 = 탱크 노드 중 control-plane 제외, 역순(node5 -> node2)
worker_shutdown_order() {
  local out=() n
  for n in "${TANK_NODES[@]}"; do
    [ "$n" = "$CP_NODE" ] || out+=("$n")
  done
  # 역순 출력
  local i
  for (( i=${#out[@]}-1; i>=0; i-- )); do echo "${out[$i]}"; done
}

# 워커 기동 순서 = 종료 순서의 역(node2 -> node5)
worker_startup_order() {
  local n
  for n in "${TANK_NODES[@]}"; do
    [ "$n" = "$CP_NODE" ] || echo "$n"
  done
}

# ── IPMI ─────────────────────────────────────────────────────
#
# 노드마다 BMC 계정/비밀번호가 다릅니다 (2026-09-30 확인).
# 따라서 자격증명은 노드별로 조회합니다:
#     IPMI_USER_<노드명> / IPMI_PASS_<노드명>
#
# 비밀번호는 `-P <pass>` 로 넘기지 않습니다. 그러면 ipmitool 이 도는 동안
# `ps aux` 에 평문으로 보입니다. 대신 `-E` 를 씁니다 — 이 플래그는
# IPMI_PASSWORD 환경변수에서 읽으므로 커맨드라인에 노출되지 않습니다.

IPMI_CREDS_FILE="${IPMI_CREDS_FILE:-$HOME/.ipmi_creds}"

# 자격증명 파일 로드. 이미 변수가 있으면 건너뜁니다.
load_ipmi_creds() {
  if [ -n "${IPMI_USER_node1:-}" ]; then return 0; fi   # 이미 로드됨
  if [ ! -r "$IPMI_CREDS_FILE" ]; then
    error "IPMI 자격증명 파일을 읽을 수 없습니다: $IPMI_CREDS_FILE"
    error "  형식 (노드별):"
    error "    IPMI_USER_node1=<user>"
    error "    IPMI_PASS_node1=<password>"
    error "    ... node5 까지"
    error "  다른 경로를 쓰려면: export IPMI_CREDS_FILE=/path/to/creds"
    return 1
  fi
  # set -a: 이 파일의 대입을 전부 export 로 승격 (파일에 export 가 없어도 동작)
  set -a
  # shellcheck disable=SC1090
  . "$IPMI_CREDS_FILE"
  set +a
  return 0
}

# 해당 노드의 자격증명을 IPMI_NODE_USER / IPMI_NODE_PASS 로 꺼냅니다.
ipmi_creds_for() {
  local node="$1"
  local u_var="IPMI_USER_${node}"
  local p_var="IPMI_PASS_${node}"
  IPMI_NODE_USER="${!u_var:-}"
  IPMI_NODE_PASS="${!p_var:-}"
  [ -n "$IPMI_NODE_USER" ] && [ -n "$IPMI_NODE_PASS" ]
}

# ipmitool 이 있고, 자격증명 파일이 읽히면 true.
# (노드별 가용 여부는 _ipmi 호출 시점에 개별 판정)
ipmi_available() {
  command -v ipmitool >/dev/null 2>&1 || return 1
  load_ipmi_creds >/dev/null 2>&1 || return 1
  local n
  for n in "${TANK_NODES[@]:-}"; do
    ipmi_creds_for "$n" && return 0
  done
  return 1
}

require_ipmi() {
  command -v ipmitool >/dev/null 2>&1 || {
    error "ipmitool 이 설치되어 있지 않습니다."
    error "  설치: dnf install -y ipmitool"
    return 1
  }
  load_ipmi_creds || return 1

  # 노드별 누락분을 개별 보고. 일부만 있어도 계속 진행합니다.
  local n missing=0 have=0
  for n in "${TANK_NODES[@]:-}"; do
    if ipmi_creds_for "$n"; then
      have=$((have+1))
    else
      warn "[$n] IPMI 자격증명 없음 — IPMI_USER_${n} / IPMI_PASS_${n} 를 $IPMI_CREDS_FILE 에 추가하세요"
      missing=$((missing+1))
    fi
  done
  if [ "$have" -eq 0 ]; then
    error "어느 노드에도 자격증명이 없습니다 ($IPMI_CREDS_FILE)"
    return 1
  fi
  [ "$missing" -gt 0 ] && warn "자격증명 보유 ${have}개 / 누락 ${missing}개 — 보유분만 처리합니다"
  return 0
}

# _ipmi <node> <ipmitool 인자...>
_ipmi() {
  local node="$1"; shift
  local bmc="${NODE_BMC[$node]:-}"
  [ -n "$bmc" ] || { error "[$node] BMC IP 미정의 ($NODES_CONF 확인)"; return 1; }
  load_ipmi_creds >/dev/null 2>&1 || return 1
  if ! ipmi_creds_for "$node"; then
    warn "[$node] IPMI 자격증명 없음 (IPMI_USER_${node} / IPMI_PASS_${node})"
    return 1
  fi
  IPMI_PASSWORD="$IPMI_NODE_PASS" \
    timeout 20 ipmitool -I lanplus -H "$bmc" -U "$IPMI_NODE_USER" -E "$@" 2>&1
}

# 전원 상태: "on" | "off" | "no-creds" | "unknown"
ipmi_power_state() {
  local node="$1" out rc
  if ! ipmi_creds_for "$node"; then echo "no-creds"; return 0; fi
  out=$(_ipmi "$node" chassis power status); rc=$?
  if [ $rc -ne 0 ]; then echo "unknown"; return 0; fi
  case "$out" in
    *"is on"*)  echo "on"  ;;
    *"is off"*) echo "off" ;;
    *)          echo "unknown" ;;
  esac
}

# ── 노드 도달성 ──────────────────────────────────────────────
node_pings() { ping -c 1 -W 2 "${NODE_IP[$1]}" >/dev/null 2>&1; }
node_ssh_ok() {
  ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=no \
      "$1" true >/dev/null 2>&1
}

# ── 조건 대기 ────────────────────────────────────────────────
# wait_until <타임아웃초> <설명> <명령...>
wait_until() {
  local timeout="$1" desc="$2"; shift 2
  if [ "$DRY_RUN" = "1" ]; then
    _emit "$(_ts) [DRY]   대기: $desc (최대 ${timeout}s)"
    return 0
  fi
  local t0 el
  t0=$(date +%s)
  while :; do
    if "$@"; then
      el=$(( $(date +%s) - t0 ))
      info "$desc — 충족 (${el}초)"
      return 0
    fi
    el=$(( $(date +%s) - t0 ))
    if [ "$el" -ge "$timeout" ]; then
      warn "$desc — 타임아웃 (${timeout}초 초과)"
      return 1
    fi
    sleep 5
  done
}

# ── 클러스터 조회 헬퍼 ───────────────────────────────────────
nodes_not_ready() {
  kube get nodes --no-headers 2>/dev/null | grep -vc ' Ready ' || true
}

gpu_util_sum() {
  local prom
  prom=$(kube -n "$MON_NS" get pod -l app.kubernetes.io/name=prometheus \
           -o name 2>/dev/null | head -1)
  [ -n "$prom" ] || { echo "-1"; return 0; }
  kube -n "$MON_NS" exec "${prom#pod/}" -c prometheus -- \
    wget -qO- "http://localhost:9090/api/v1/query?query=sum(DCGM_FI_DEV_GPU_UTIL)" \
    2>/dev/null | python3 -c "
import json,sys
try:
    r=json.load(sys.stdin).get('data',{}).get('result',[])
    print(int(float(r[0]['value'][1])) if r else -1)
except Exception:
    print(-1)
" 2>/dev/null || echo "-1"
}

# attach 상태인 Longhorn 볼륨 수
longhorn_attached_count() {
  kube -n longhorn-system get volumes.longhorn.io \
    -o jsonpath='{range .items[*]}{.status.state}{"\n"}{end}' 2>/dev/null \
    | grep -c '^attached$' || true
}
