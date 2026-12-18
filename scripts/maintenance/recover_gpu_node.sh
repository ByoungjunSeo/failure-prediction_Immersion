#!/usr/bin/env bash
#
# recover_gpu_node.sh — XID 79 로 PCIe 버스에서 탈락한 GPU 노드 복구
#
# ──────────────────────────────────────────────────────────────────────
# 무엇을 하는가
#   `lspci` 가 rev ff 를 보고하는(= GPU 가 버스에서 사라진) 노드를
#   워크로드 대피 → IPMI 전원 차단 → 커패시터 방전 → 재투입 순서로 복구합니다.
#
# 왜 reboot 으로는 안 되는가
#   XID 79 + XID 154("Node Reboot Required")는 OS 재부팅으로 복구되지 않습니다.
#   PCIe 링크를 다시 트레이닝시키려면 카드 전원을 **물리적으로** 내렸다가
#   커패시터가 방전될 때까지 기다려야 합니다. node1 에서 3회 검증된 절차입니다.
#   (2026-10-15 node1 사례 — 일반 reboot 2회 실패 후 IPMI 전원 차단으로 복구)
#
# 실행 위치
#   운영 워크스테이션 10.100.250.103 에서 실행합니다. **대상 노드 위에서
#   실행하면 안 됩니다** (자기 전원을 내리게 됨). 스크립트가 막습니다.
#   node1 에서 실행하는 것도 막습니다 — node1 은 control-plane 이자
#   이 스크립트가 쓰는 kubectl 의 API 서버입니다.
#
# 필요한 것
#   kubectl (대상 클러스터 context), ssh (각 노드 무암호), ipmitool,
#   ~/.ipmi_creds (노드별 IPMI_USER_nodeN / IPMI_PASS_nodeN)
#
# 사용법
#   ./recover_gpu_node.sh node2 --dry-run      ← 반드시 먼저
#   ./recover_gpu_node.sh node2 --execute
#
#   --dry-run     아무것도 바꾸지 않고 전 단계를 출력만. 상태 점검은 실제로 함
#   --execute     실제 실행. --dry-run 과 둘 중 하나는 **반드시** 지정해야 함
#   --skip-drain  drain 을 건너뜀 (이미 비워둔 경우에만)
#   --yes         확인 프롬프트 자동 승인 (무인 실행용. 권하지 않음)
#
# 중단 조건 — 재시도하지 않습니다
#   전원 재투입 후에도 lspci 가 rev ff 이면 스크립트는 **즉시 멈추고 보고**합니다.
#   전원 사이클을 반복해도 살아나지 않는 카드는 하드웨어 교체 대상이고,
#   반복 전원 차단은 상태를 더 나쁘게 만들 수 있습니다.
#
# 2026-11-19 작성. 최초 대상: node2 (2026-10-30 03:24 XID 79, 20일 탈락)
# ──────────────────────────────────────────────────────────────────────

set -uo pipefail

# ── 인벤토리 (scripts/maintenance/nodes.conf 와 동일, standalone 용 내장) ──
declare -A NODE_IP=(
  [node1]=10.100.230.130 [node2]=10.100.230.131 [node3]=10.100.230.132
  [node4]=10.100.230.133 [node5]=10.100.230.134
)
declare -A NODE_BMC=(
  [node1]=10.100.231.130 [node2]=10.100.231.131 [node3]=10.100.231.132
  [node4]=10.100.231.133 [node5]=10.100.231.134
)

NS="failure-prediction"
RAY_CLUSTER="failure-pred"
GPU_GROUP="gpu-workers"
CP_NODE="node1"                 # control-plane / etcd / Ray head
DISCHARGE_SECONDS=90            # 커패시터 방전. 검증된 최소치는 60s, 여유를 둠
BOOT_TIMEOUT=600
DRAIN_TIMEOUT=300

DRY_RUN=""
SKIP_DRAIN=0
ASSUME_YES=0
EVICTED=0                       # Longhorn 철수를 걸었는가 (원복 필요 여부)
AUTOMATION_PAUSED=0             # serve-deployer/self-pred-push/watchdog 를 멈췄는가
REVERT_FILE=""                  # 크래시 대비 원복 스크립트 경로
PUE_REPLICAS=1                  # 복구 전 pue-gpu-load replicas (watchdog 이 0 으로 내렸을 수도)
TARGET=""
LOG=""

# ── 출력 ──────────────────────────────────────────────────────────────
_ts() { date -u "+%H:%M:%S"; }
_emit() { echo "$*"; [ -n "$LOG" ] && echo "$*" >> "$LOG"; }
info()  { _emit "$(_ts) [INFO]  $*"; }
warn()  { _emit "$(_ts) [WARN]  $*"; }
error() { _emit "$(_ts) [ERROR] $*"; }
step()  { _emit ""; _emit "$(_ts) ── $* ──"; }
die()   { error "$*"; _emit ""; error "중단합니다."; exit 1; }

# dry-run 이면 출력만, 아니면 실행
run() {
  if [ "$DRY_RUN" = "1" ]; then _emit "$(_ts) [DRY]   $*"; return 0; fi
  "$@"
}
run_sh() {
  if [ "$DRY_RUN" = "1" ]; then _emit "$(_ts) [DRY]   sh -c: $*"; return 0; fi
  bash -c "$*"
}

confirm() {
  if [ "$ASSUME_YES" = "1" ] || [ "$DRY_RUN" = "1" ]; then
    info "$1 → 자동 승인 ($([ "$DRY_RUN" = 1 ] && echo dry-run || echo --yes))"
    return 0
  fi
  local ans; echo -n "  $1 (yes/no): "; read -r ans
  [ -n "$LOG" ] && echo "  $1 → $ans" >> "$LOG"
  [ "$ans" = "yes" ]
}

usage() { sed -n '3,45p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# ── 인자 ──────────────────────────────────────────────────────────────
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)    DRY_RUN=1 ;;
    --execute)    DRY_RUN=0 ;;
    --skip-drain) SKIP_DRAIN=1 ;;
    --yes)        ASSUME_YES=1 ;;
    -h|--help)    usage 0 ;;
    -*)           echo "알 수 없는 옵션: $1"; usage 1 ;;
    *)            [ -n "$TARGET" ] && { echo "노드는 하나만"; usage 1; }; TARGET="$1" ;;
  esac
  shift
done

[ -n "$TARGET" ] || { echo "대상 노드를 지정하십시오."; usage 1; }
[ -n "${NODE_IP[$TARGET]:-}" ] || die "알 수 없는 노드: $TARGET (node1~node5)"

# --dry-run / --execute 중 하나는 반드시. 실수로 전원을 내리는 것을 막습니다.
if [ -z "$DRY_RUN" ]; then
  die "--dry-run 또는 --execute 를 명시하십시오. 먼저 --dry-run 으로 전 단계를 확인할 것."
fi

LOG="/tmp/recover_gpu_${TARGET}_$(date -u +%Y%m%d-%H%M%S).log"
(umask 077; : > "$LOG")   # 로그는 소유자만 읽게. /tmp 는 모두가 들여다봅니다.

_emit "══════════════════════════════════════════════════════════════"
_emit "  GPU 노드 복구 — $TARGET $([ "$DRY_RUN" = 1 ] && echo '(DRY-RUN — 아무것도 바꾸지 않습니다)')"
_emit "  $(date -u '+%Y-%m-%d %H:%M:%S') UTC / 로그: $LOG"
_emit "══════════════════════════════════════════════════════════════"

# ══════════════════════════════════════════════════════════════════════
# 0. 사전 점검 — 여기서 걸리면 아무것도 건드리지 않고 멈춥니다
# ══════════════════════════════════════════════════════════════════════
step "0. 사전 점검"

ME="$(hostname -s 2>/dev/null || hostname)"
if [ "$ME" = "$TARGET" ]; then
  die "대상 노드 위에서 실행하고 있습니다 ($ME). 자기 전원을 내리게 됩니다. 10.100.250.103 에서 실행하십시오."
fi
if [ "$ME" = "$CP_NODE" ] || [ "$ME" = "newcluster-master" ]; then
  warn "control-plane($CP_NODE) 위에서 실행 중입니다. 권장 실행 위치는 10.100.250.103 입니다."
  confirm "그래도 계속합니까?" || die "사용자 중단"
fi
info "실행 호스트: $ME"

for t in kubectl ssh ipmitool; do
  command -v "$t" >/dev/null 2>&1 || die "$t 가 없습니다."
done
info "도구 확인: kubectl / ssh / ipmitool"

kubectl get nodes >/dev/null 2>&1 || die "kubectl 이 클러스터에 접근하지 못합니다. context 를 확인하십시오."
kubectl get node "$TARGET" >/dev/null 2>&1 || die "클러스터에 $TARGET 노드가 없습니다."
info "kubectl 접근 정상, $TARGET 노드 존재"

# IPMI 자격증명 — 노드마다 다릅니다
CREDS="${IPMI_CREDS_FILE:-$HOME/.ipmi_creds}"
[ -r "$CREDS" ] || die "IPMI 자격증명 파일이 없습니다: $CREDS"
# shellcheck disable=SC1090
. "$CREDS"
U_VAR="IPMI_USER_${TARGET}"; P_VAR="IPMI_PASS_${TARGET}"
IPMI_U="${!U_VAR:-}"; IPMI_P="${!P_VAR:-}"
[ -n "$IPMI_U" ] && [ -n "$IPMI_P" ] \
  || die "$CREDS 에 ${U_VAR} / ${P_VAR} 가 없습니다. node1 자격증명으로는 다른 노드에 접속할 수 없습니다."
info "IPMI 자격증명 확인 ($TARGET 전용)"

BMC="${NODE_BMC[$TARGET]}"
# -E 로 비밀번호를 환경변수로 넘깁니다. 인자로 주면 ps aux 에 노출됩니다.
ipmi() { IPMI_PASSWORD="$IPMI_P" timeout 20 ipmitool -I lanplus -H "$BMC" -U "$IPMI_U" -E "$@" 2>&1; }

# dry-run 을 아는 IPMI 실행기.
#
# ★ 2026-11-19: 처음에는 run_sh "IPMI_PASSWORD='$IPMI_P' ipmitool ..." 로 썼는데,
#   그러면 (1) dry-run 출력과 로그 파일에 비밀번호가 평문으로 찍히고
#   (2) 실제 실행 시에도 bash -c 인자로 들어가 ps aux 에 노출됩니다.
#   -E 를 쓴 의미가 사라집니다. 비밀번호는 **절대** 명령 문자열에 넣지 않습니다.
ipmi_do() {
  if [ "$DRY_RUN" = "1" ]; then
    _emit "$(_ts) [DRY]   ipmitool -I lanplus -H $BMC -U $IPMI_U -E $* (비밀번호는 환경변수)"
    return 0
  fi
  ipmi "$@"
}

PWR="$(ipmi chassis power status || true)"
case "$PWR" in
  *"is on"*)  info "IPMI 응답 정상 — 현재 전원 ON ($BMC)" ;;
  *"is off"*) warn "IPMI 응답 정상 — 현재 전원 OFF ($BMC)" ;;
  *)          die "IPMI 가 응답하지 않습니다 ($BMC): $PWR" ;;
esac

# ── GPU 가 실제로 죽었는지 확인. 멀쩡한 노드를 내리지 않기 위함 ──
# lspci 는 클래스를 먼저, 벤더를 나중에 찍습니다:
#   98:00.0 VGA compatible controller [0300]: NVIDIA Corporation GB206 ... (rev ff)
# 따라서 "NVIDIA.*VGA" 로는 잡히지 않습니다. 클래스 → 벤더 순서로 매칭합니다.
GPU_PCI="$(ssh -o ConnectTimeout=8 -o BatchMode=yes -o StrictHostKeyChecking=no \
            "$TARGET" 'lspci -nn | grep -iE "(VGA compatible controller|3D controller).*NVIDIA"' 2>/dev/null || true)"
[ -n "$GPU_PCI" ] || die "$TARGET 에서 NVIDIA GPU 를 찾지 못했습니다 (ssh 실패이거나 GPU 미탑재)."
_emit "    $GPU_PCI"

if ! echo "$GPU_PCI" | grep -q "(rev ff)"; then
  error "$TARGET 의 GPU 는 rev ff 가 아닙니다 — 버스에서 탈락한 상태가 아닙니다."
  error "이 스크립트는 XID 79 로 탈락한 GPU 전용입니다. 다른 증상이면 원인을 먼저 규명하십시오."
  die "대상이 아닙니다"
fi
warn "GPU 가 rev ff — 버스에서 탈락 확인. 복구 대상이 맞습니다."

GPU_SLOT="$(echo "$GPU_PCI" | awk '{print $1}' | head -1)"
info "대상 슬롯: $GPU_SLOT"

# ══════════════════════════════════════════════════════════════════════
# 분기 — node1(control-plane) 과 worker 는 절차가 다릅니다
# ══════════════════════════════════════════════════════════════════════
if [ "$TARGET" = "$CP_NODE" ]; then
  step "※ $TARGET 은 control-plane 입니다 — worker 와 절차가 다릅니다"
  _emit ""
  _emit "  $TARGET 은 다음을 겸하고 있습니다:"
  _emit "    - Kubernetes control-plane / etcd"
  _emit "    - Ray head (GCS, Serve Controller, FastAPI Router :8000)"
  _emit "    - 로컬 레지스트리 10.100.230.130:5000"
  _emit ""
  _emit "  따라서:"
  _emit "    - **추론 중단을 피할 수 없습니다.** Ray head 가 내려가면 Serve 전체가 멈춥니다."
  _emit "    - drain 하지 않습니다. control-plane 을 drain 하면 kubectl 자체를 잃습니다."
  _emit "    - IPMI 강제 차단 대신 **graceful shutdown** 을 씁니다 (etcd 정합성)."
  _emit "    - 이 스크립트를 $TARGET 에서 실행하면 안 됩니다 (이미 위에서 차단)."
  _emit ""
  warn "예상 추론 중단: 전원 차단 ~ Serve 재기동까지 약 15~25분"
  confirm "$TARGET 복구를 계속합니까? (추론 중단 발생)" || die "사용자 중단"

  step "1. etcd 상태 확인 (단일 control-plane 이면 쿼럼 개념 없음)"
  run_sh "kubectl get nodes -l node-role.kubernetes.io/control-plane -o wide" || true

  step "2. graceful shutdown"
  confirm "$TARGET 을 graceful shutdown 합니다. 진행?" || die "사용자 중단"
  run ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no "$TARGET" "sudo shutdown -h now" || true
  info "shutdown 명령 전송. 전원이 꺼질 때까지 대기합니다."

else
  # ════════════════════════════════════════════════════════════════════
  # worker 경로 (node2~node4) — 추론 중단 0분
  # ════════════════════════════════════════════════════════════════════
  step "1. 현재 상태 기록 (복구 후 대조용)"
  run_sh "kubectl get node $TARGET -o wide" || true
  run_sh "kubectl -n $NS get pods -o wide --field-selector spec.nodeName=$TARGET" || true
  _emit ""
  info "Ray gpu-workers 현재 구성:"
  run_sh "kubectl -n $NS get raycluster $RAY_CLUSTER -o jsonpath='{range .spec.workerGroupSpecs[*]}{.groupName}{\" replicas=\"}{.replicas}{\"\n\"}{end}'" || true

  # ──────────────────────────────────────────────────────────────────
  step "1b. 원복 파일 생성 + 자동화 정지"
  _emit ""
  _emit "  ★ 2026-11-23 사전 점검으로 발견 — 이 단계가 없으면 G 가 시스템을 망가뜨립니다."
  _emit ""
  _emit "  (1) serve-deployer CronJob 이 **매분** 돕니다."
  _emit "      /health 가 5초 안에 안 오면 serve.shutdown() 후 전체 재배포합니다."
  _emit "      복구 중에는 Serve 가 흔들리므로 거의 확실히 발화합니다. 그러면:"
  _emit "        - 앙상블 앱이 통째로 내려갔다 올라옴 (추론 중단. '2/3 운영' 이 아니라 0)"
  _emit "        - 재배포 시 num_replicas=3 + max_replicas_per_node=1 인데 GPU worker 가"
  _emit "          2대뿐이라 replica 1개가 영구 Pending"
  _emit ""
  _emit "  (2) inference-watchdog 이 30초마다 /predict/node/all 을 재니다."
  _emit "      5.0s 를 3회 연속 넘기면 pue-gpu-load 를 0 으로 내립니다."
  _emit "      ★ 자동 복구하지 않습니다 (watchdog.py: 'no auto-restart')."
  _emit "      실측(2026-11-23) 정상시 응답 1.74~4.11s — 임계 5.0s 에 이미 근접."
  _emit "      GPU worker 2대 구간에서는 넘길 가능성이 높습니다."
  _emit "      → 복구가 끝나도 PUE 측정이 멈춘 채로 남습니다. 이 시스템의 존재 목적입니다."
  _emit ""
  _emit "  (3) self-pred-push 도 매분 돕니다. 복구 구간의 models_used 저하가"
  _emit "      failure_pred_* 메트릭에 섞여 제외율 통계를 오염시킵니다."
  _emit ""

  REVERT_FILE="/tmp/recover_gpu_${TARGET}_REVERT_$(date -u +%Y%m%d-%H%M%S).sh"
  PUE_REPLICAS="$( [ "$DRY_RUN" = 1 ] && echo 1 \
                   || kubectl -n "$NS" get deploy pue-gpu-load -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 1 )"

  # ★ 원복 명령을 **무엇을 바꾸기 전에** 파일로 먼저 떨어뜨립니다.
  #   스크립트가 중간에 죽어도(Ctrl+C, SSH 끊김, 터미널 종료) 이 파일만 실행하면
  #   전부 되돌아갑니다. Longhorn 철수를 안 되돌리면 노드가 스토리지에서
  #   영구 제외되므로, 이 파일이 없으면 안 됩니다.
  if [ "$DRY_RUN" != "1" ]; then
    (umask 077; cat > "$REVERT_FILE" <<REVERT_EOF
#!/bin/bash
# $TARGET 복구 작업 원복 — $(date -u '+%Y-%m-%d %H:%M:%S') UTC 생성
# 스크립트가 중간에 죽었으면 이 파일을 실행하십시오:  bash $REVERT_FILE
set -x
kubectl -n longhorn-system patch nodes.longhorn.io $TARGET --type=merge -p '{"spec":{"allowScheduling":true,"evictionRequested":false}}'
kubectl uncordon $TARGET
kubectl -n $NS patch raycluster $RAY_CLUSTER --type=json -p '[
  {"op":"replace","path":"/spec/workerGroupSpecs/0/replicas","value":3},
  {"op":"replace","path":"/spec/workerGroupSpecs/0/minReplicas","value":3},
  {"op":"replace","path":"/spec/workerGroupSpecs/0/maxReplicas","value":3},
  {"op":"replace","path":"/spec/workerGroupSpecs/0/template/spec/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution/nodeSelectorTerms/0/matchExpressions/0/values","value":["node2","node3","node4"]}
]'
kubectl -n $NS patch cronjob serve-deployer  --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n $NS patch cronjob self-pred-push  --type=merge -p '{"spec":{"suspend":false}}'
kubectl -n $NS scale deploy inference-watchdog --replicas=1
kubectl -n $NS scale deploy pue-gpu-load --replicas=$PUE_REPLICAS
echo "원복 완료. 아래가 전부 정상인지 확인하십시오:"
kubectl -n longhorn-system get nodes.longhorn.io $TARGET -o custom-columns=NODE:.metadata.name,SCHED:.spec.allowScheduling,EVICT:.spec.evictionRequested
kubectl get node $TARGET
kubectl -n $NS get cronjob serve-deployer self-pred-push
kubectl -n $NS get deploy inference-watchdog pue-gpu-load
REVERT_EOF
    )
    chmod +x "$REVERT_FILE"
  fi

  _emit ""
  _emit "  ★★★ 원복 파일: $REVERT_FILE"
  _emit "      스크립트가 중간에 죽으면 →  bash $REVERT_FILE"
  _emit "      (Longhorn 철수를 안 되돌리면 $TARGET 이 스토리지에서 영구 제외됩니다)"
  _emit ""

  confirm "serve-deployer / self-pred-push 를 suspend 하고 inference-watchdog 을 정지합니까?" \
    || die "사용자 중단"

  run_sh "kubectl -n $NS patch cronjob serve-deployer --type=merge -p '{\"spec\":{\"suspend\":true}}'" \
    || die "serve-deployer suspend 실패 — 이대로 진행하면 복구 중 Serve 가 통째로 재배포됩니다."
  run_sh "kubectl -n $NS patch cronjob self-pred-push --type=merge -p '{\"spec\":{\"suspend\":true}}'" \
    || warn "self-pred-push suspend 실패 — 메트릭이 오염될 뿐, 진행은 가능합니다."
  run_sh "kubectl -n $NS scale deploy inference-watchdog --replicas=0" \
    || die "watchdog 정지 실패 — 이대로 진행하면 PUE 부하가 꺼진 채 남습니다."
  AUTOMATION_PAUSED=1
  info "자동화 정지 완료. 복구 중 pue-gpu-load 기준값: replicas=$PUE_REPLICAS"

  # ──────────────────────────────────────────────────────────────────
  step "2. Ray gpu-workers 를 대상 노드에서 떼어냅니다"
  _emit ""
  _emit "  왜 필요한가:"
  _emit "    gpu-workers 는 nodeAffinity 로 node2/3/4 에 고정돼 있고 replicas=3 입니다."
  _emit "    $TARGET 을 drain 해도 affinity 때문에 다른 노드로 못 가고 Pending 에 빠집니다."
  _emit "    affinity 에서 $TARGET 을 빼고 replicas 를 2 로 낮춥니다."
  _emit ""
  _emit "  ※ Serve 는 ChronosPredictor/MOIRAIPredictor/AnomalyTransformerPredictor 가"
  _emit "     num_replicas=3 + max_replicas_per_node=1 이므로, GPU worker 가 2대인 동안"
  _emit "     각 모델의 replica 1개가 Pending 이 됩니다 (2/3 로 운영). 추론은 계속됩니다 —"
  _emit "     앙상블이 _no_score 로 제외·재정규화하므로 점수는 계속 산출됩니다."
  _emit "     이 구간이 20~30분입니다 (drain + 전원 + 기동 + 검증)."
  _emit ""
  _emit "  ※ 2/3 구간에는 응답시간이 길어져 chronos 제외율이 올라갑니다."
  _emit "     watchdog 을 1b 에서 멈춰 두었으므로 pue-gpu-load 는 꺼지지 않습니다."
  _emit ""

  REMAIN="$(printf '%s\n' node2 node3 node4 | grep -v "^${TARGET}$" | paste -sd, -)"
  info "복구 중 gpu-workers 배치 대상: $REMAIN (replicas=2)"

  confirm "gpu-workers affinity 에서 $TARGET 을 빼고 replicas 를 2 로 낮춥니까?" \
    || die "사용자 중단"

  REMAIN_JSON="$(printf '%s\n' node2 node3 node4 | grep -v "^${TARGET}$" \
                 | awk '{printf "\"%s\",",$0}' | sed 's/,$//')"
  run_sh "kubectl -n $NS patch raycluster $RAY_CLUSTER --type=json -p '[
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/replicas\",\"value\":2},
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/minReplicas\",\"value\":2},
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/maxReplicas\",\"value\":2},
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/template/spec/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution/nodeSelectorTerms/0/matchExpressions/0/values\",\"value\":[$REMAIN_JSON]}
  ]'" || warn "RayCluster patch 실패 — workerGroupSpecs 인덱스가 0 이 아닐 수 있습니다. 수동 확인 필요."

  info "Ray operator 가 $TARGET 의 worker 를 회수할 때까지 대기"
  if [ "$DRY_RUN" != "1" ]; then
    for _ in $(seq 1 30); do
      n=$(kubectl -n "$NS" get pods -l ray.io/group="$GPU_GROUP" \
            --field-selector "spec.nodeName=$TARGET" --no-headers 2>/dev/null | wc -l)
      [ "$n" = "0" ] && break
      sleep 10
    done
    info "$TARGET 의 gpu-worker 잔여: $(kubectl -n "$NS" get pods -l ray.io/group="$GPU_GROUP" --field-selector "spec.nodeName=$TARGET" --no-headers 2>/dev/null | wc -l)"
  fi

  # ──────────────────────────────────────────────────────────────────
  step "3. Longhorn 선행 처리 (PDB 해제)"
  _emit ""
  _emit "  ★★ 2026-11-19 리허설로 밝혀진 사실 — 처음 설계가 틀렸습니다 ★★"
  _emit ""
  _emit "  당초 설계: '이 노드에 attached 된 볼륨의 워크로드를 내리면"
  _emit "             detach 되고 PDB 가 풀린다'"
  _emit "  실측 결과: **틀렸습니다.** mlflow 를 내려 pvc-mlflow 가 detached 된 뒤에도"
  _emit "             PDB 는 170초간 disruptionsAllowed=0 을 유지했습니다."
  _emit ""
  _emit "  진짜 원인: instance-manager PDB 는 그 노드에 **replica(데이터 복제본)** 가"
  _emit "             하나라도 running 이면 유지됩니다. attach 여부와 무관합니다."
  _emit "             node2 의 경우 다른 노드에 attach 된 볼륨 3개가 node2 에"
  _emit "             replica 를 두고 있었습니다:"
  _emit "               pvc-victoria-metrics (node5 attach, 12.50GB)"
  _emit "               pvc-minio            (node3 attach,  9.75GB)"
  _emit "               grafana-data         (node3 attach,  1.25GB)"
  _emit "               pvc-mlflow           (node2 attach,  1.11GB)  ← 이것도 포함"
  _emit "               ────────────────────────────────────────────"
  _emit "               합계 24.61GB  (2026-11-23 실측)"
  _emit ""
  _emit "  ※ 2026-11-19 에는 pvc-mlflow 를 빼고 3개 23.5GB 로 보고했습니다."
  _emit "     attach 가 아니라 replica 기준이므로 4개 24.61GB 가 맞습니다."
  _emit ""
  _emit "  실측 증거 (eviction dry-run):"
  _emit "    Error from server (TooManyRequests): Cannot evict pod as it would"
  _emit "    violate the pod's disruption budget."
  _emit ""
  _emit "  ※ node-drain-policy=block-if-contains-last-replica 인데도 막힙니다."
  _emit "     node2 가 last replica 를 들고 있지 않아도 PDB 는 그대로입니다."
  _emit "     '설정이 그렇게 돼 있다'와 '실제로 통과한다'는 별개입니다."
  _emit ""
  _emit "  올바른 절차: Longhorn 에게 이 노드에서 replica 를 **철수**시킨다"
  _emit "    → allowScheduling=false + evictionRequested=true"
  _emit "    → Longhorn 이 replica 를 다른 노드에 재구축"
  _emit "    → instance-manager 가 비면 Longhorn 이 PDB 를 제거"
  _emit "    → 그때 drain 이 통과"
  _emit ""
  _emit "  2026-10-15 에 --force 로 넘긴 것이 이 때문입니다. 그때 bare Pod 이던"
  _emit "  registry 가 삭제되어 사고가 났습니다. --force 를 쓰지 않습니다."
  _emit ""

  info "$TARGET 에 attached 된 Longhorn 볼륨 조회"
  VOLS="$(kubectl -n longhorn-system get volumes.longhorn.io \
          -o jsonpath="{range .items[?(@.status.currentNodeID=='$TARGET')]}{.metadata.name}{'\n'}{end}" \
          2>/dev/null || true)"

  SCALED_DOWN=""
  if [ -z "$VOLS" ]; then
    info "attached 볼륨 없음 — 이 단계는 건너뜁니다."
  else
    for v in $VOLS; do
      CLAIM="$(kubectl get pv "$v" -o jsonpath='{.spec.claimRef.namespace}/{.spec.claimRef.name}' 2>/dev/null || true)"
      warn "볼륨 $v → PVC $CLAIM (node=$TARGET)"
      CNS="${CLAIM%%/*}"; CNAME="${CLAIM##*/}"
      [ -n "$CNS" ] && [ -n "$CNAME" ] || { warn "  PVC 를 찾지 못했습니다. 수동 확인 필요."; continue; }

      # 이 PVC 를 쓰는 파드의 소유 워크로드를 찾는다
      OWNER="$(kubectl -n "$CNS" get pods -o json 2>/dev/null | python3 -c "
import json,sys
cn=sys.argv[1]
d=json.load(sys.stdin)
for p in d['items']:
    for vol in p['spec'].get('volumes',[]):
        pvc=vol.get('persistentVolumeClaim')
        if pvc and pvc.get('claimName')==cn:
            o=(p['metadata'].get('ownerReferences') or [{}])[0]
            k=o.get('kind',''); n=o.get('name','')
            if k=='ReplicaSet':
                print('deployment/'+n.rsplit('-',1)[0]); sys.exit()
            if k: print(k.lower()+'/'+n); sys.exit()
" "$CNAME" 2>/dev/null || true)"

      if [ -z "$OWNER" ]; then
        warn "  PVC $CNAME 를 쓰는 워크로드를 찾지 못했습니다. 수동 처리 필요."
        continue
      fi
      info "  소유 워크로드: $CNS/$OWNER"
      confirm "  $OWNER 를 replicas=0 으로 내려 볼륨을 분리합니까?" || die "사용자 중단"
      run_sh "kubectl -n $CNS scale $OWNER --replicas=0"
      SCALED_DOWN="$SCALED_DOWN $CNS|$OWNER"
    done

    info "볼륨이 detach 될 때까지 대기 (최대 180s)"
    if [ "$DRY_RUN" != "1" ]; then
      for _ in $(seq 1 18); do
        left="$(kubectl -n longhorn-system get volumes.longhorn.io \
                -o jsonpath="{range .items[?(@.status.currentNodeID=='$TARGET')]}{.metadata.name}{'\n'}{end}" 2>/dev/null | grep -c . || true)"
        [ "$left" = "0" ] && { info "전 볼륨 detach 완료"; break; }
        sleep 10
      done
    fi
  fi

  # ── 3b. replica 철수 — 여기가 실제 PDB 차단 해제 단계입니다 ──
  info "$TARGET 에 replica 를 둔 볼륨 조회 (attach 위치와 무관)"
  REPS="$(kubectl -n longhorn-system get replicas.longhorn.io \
          -o jsonpath="{range .items[?(@.spec.nodeID=='$TARGET')]}{.spec.volumeName}{' '}{.status.currentState}{'\n'}{end}" \
          2>/dev/null || true)"
  if [ -n "$REPS" ]; then
    _emit "$REPS" | while read -r vn vs; do
      [ -n "$vn" ] || continue
      sz="$(kubectl -n longhorn-system get volumes.longhorn.io "$vn" -o jsonpath='{.status.actualSize}' 2>/dev/null || echo '?')"
      cl="$(kubectl get pv "$vn" -o jsonpath='{.spec.claimRef.name}' 2>/dev/null || true)"
      warn "  replica: $vn (${cl:-?}) state=$vs actualSize=${sz}"
    done
  fi

  EVICTED=0
  if [ -z "$REPS" ]; then
    info "replica 없음 — PDB 차단 요인이 없습니다."
  else
    _emit ""
    _emit "  Longhorn 에게 $TARGET 에서 replica 를 철수시킵니다. 다른 노드로"
    _emit "  재구축되는 동안 네트워크로 데이터가 복사되므로 **시간이 걸립니다**"
    _emit "  (node2 기준 합계 24.61GB)"
    _emit ""
    _emit "  ★ 2026-11-23 실측 근거:"
    _emit "      노드간 실효 대역    112.1 MB/s  (node3→node1, 1GB raw TCP. NIC 는 1Gb/s)"
    _emit "      이론 하한           24.61GB / 112MB/s = 220초 ≈ 3.7분"
    _emit "      node1 수신 가능 여부  검증됨 — grafana-data 4번째 replica 를 node1 에"
    _emit "                            실제로 배치, 878MB 기록, 6초 미만에 RW 도달"
    _emit "      node1 은 현재 replica 0 개 / 여유 2.6TB → 4개 전부 수용 가능"
    _emit "    → 예상 4~10분. Longhorn 오버헤드를 감안해도 25분을 넘길 근거는 없습니다."
    _emit "      (넘어간다면 스케줄링이 막힌 것이므로 로그를 보십시오)"
    _emit "  이 시간은 drain 전에 추가로 필요한 것이며, 추론은 계속됩니다."
    _emit ""
    confirm "$TARGET 의 Longhorn replica 를 철수시킵니까? (allowScheduling=false, evictionRequested=true)" \
      || die "사용자 중단"
    run_sh "kubectl -n longhorn-system patch nodes.longhorn.io $TARGET --type=merge -p '{\"spec\":{\"allowScheduling\":false,\"evictionRequested\":true}}'"
    EVICTED=1
    info "철수 요청됨. replica 가 전부 빠질 때까지 대기 (최대 45분)"
    if [ "$DRY_RUN" != "1" ]; then
      for i in $(seq 1 90); do
        n="$(kubectl -n longhorn-system get replicas.longhorn.io \
              -o jsonpath="{range .items[?(@.spec.nodeID=='$TARGET')]}x{'\n'}{end}" 2>/dev/null | grep -c . || true)"
        [ "$n" = "0" ] && { info "replica 철수 완료 ($((i*30))s)"; break; }
        [ $((i % 4)) -eq 0 ] && info "  잔여 replica=$n (${i}0초 경과 … )"
        sleep 30
      done
      n="$(kubectl -n longhorn-system get replicas.longhorn.io \
            -o jsonpath="{range .items[?(@.spec.nodeID=='$TARGET')]}x{'\n'}{end}" 2>/dev/null | grep -c . || true)"
      [ "$n" = "0" ] || die "replica 가 남아 있습니다 (잔여 $n). 다른 노드에 공간이 없을 수 있습니다. longhorn-manager 로그를 확인하십시오."
    fi
  fi

  # ── 3c. 차단이 실제로 풀렸는지 '실측' — 설정만 보고 넘어가지 않습니다 ──
  info "eviction dry-run 으로 PDB 차단 해제를 실측합니다"
  if [ "$DRY_RUN" = "1" ]; then
    _emit "$(_ts) [DRY]   instance-manager eviction dry-run → 'Cannot evict' 가 사라져야 통과"
  else
    IMP="$(kubectl -n longhorn-system get pods -l longhorn.io/component=instance-manager \
           --field-selector "spec.nodeName=$TARGET" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [ -z "$IMP" ]; then
      info "$TARGET 에 instance-manager 파드가 없습니다 — 차단 요인 없음."
    else
      printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"longhorn-system"},"deleteOptions":{"dryRun":["All"]}}' \
        "$IMP" > /tmp/.evict_probe.json
      OUT="$(timeout 30 kubectl create --raw \
             "/api/v1/namespaces/longhorn-system/pods/$IMP/eviction" \
             -f /tmp/.evict_probe.json 2>&1 || true)"
      rm -f /tmp/.evict_probe.json
      if echo "$OUT" | grep -q "disruption budget"; then
        error "PDB 가 여전히 eviction 을 막습니다: $OUT"
        die "drain 을 시도하지 마십시오. --force 를 쓰면 2026-10-15 사고가 재발합니다."
      fi
      info "eviction 차단 해제 확인 — drain 으로 진행 가능"
    fi
  fi

  # ──────────────────────────────────────────────────────────────────
  step "4. cordon + drain"
  if [ "$SKIP_DRAIN" = "1" ]; then
    warn "--skip-drain 지정 — drain 을 건너뜁니다."
  else
    run_sh "kubectl cordon $TARGET"
    _emit ""
    _emit "  --force 를 쓰지 않습니다. bare Pod 이 있으면 drain 이 거부되는데,"
    _emit "  그것이 정상 동작입니다. 거부되면 멈추고 원인을 보십시오."
    _emit "  (registry 는 2026-10-25 에 DaemonSet 으로 전환했으므로"
    _emit "   --ignore-daemonsets 로 건너뜁니다. 더 이상 삭제되지 않습니다.)"
    _emit ""
    if ! run_sh "kubectl drain $TARGET --ignore-daemonsets --delete-emptydir-data --timeout=${DRAIN_TIMEOUT}s"; then
      error "drain 실패. 남은 파드를 확인하십시오:"
      run_sh "kubectl get pods -A -o wide --field-selector spec.nodeName=$TARGET" || true
      die "drain 이 끝나지 않았습니다. --force 로 넘기지 마십시오 (2026-10-15 사고 재발)."
    fi
    info "drain 완료"
  fi

  # ──────────────────────────────────────────────────────────────────
  step "5. IPMI 전원 차단 → 커패시터 방전 → 재투입"
  _emit ""
  _emit "  reboot 이 아니라 **전원 차단**입니다. XID 79 는 PCIe 링크를 다시"
  _emit "  트레이닝시켜야 복구되고, 그러려면 카드 전원이 실제로 끊겨야 합니다."
  _emit "  방전 대기 ${DISCHARGE_SECONDS}초 — 검증된 최소치는 60초입니다."
  _emit ""
  confirm "$TARGET 의 전원을 내립니다 (BMC $BMC). 진행?" || die "사용자 중단"

  ipmi_do chassis power off
  info "전원 OFF 명령 전송"

  if [ "$DRY_RUN" != "1" ]; then
    for _ in $(seq 1 24); do
      s="$(ipmi chassis power status || true)"
      case "$s" in *"is off"*) info "전원 OFF 확인"; break ;; esac
      sleep 5
    done
    info "커패시터 방전 대기 ${DISCHARGE_SECONDS}초 …"
    sleep "$DISCHARGE_SECONDS"
  else
    _emit "$(_ts) [DRY]   전원 OFF 확인 대기 → 방전 ${DISCHARGE_SECONDS}초 대기"
  fi

  confirm "전원을 다시 올립니다. 진행?" || die "사용자 중단 (노드가 OFF 상태로 남습니다!)"
  ipmi_do chassis power on
  info "전원 ON 명령 전송"
fi

# ══════════════════════════════════════════════════════════════════════
# 6. 기동 대기
# ══════════════════════════════════════════════════════════════════════
step "6. 기동 대기 (최대 ${BOOT_TIMEOUT}s)"
if [ "$DRY_RUN" != "1" ]; then
  t0=$(date +%s); ok=0
  while [ $(( $(date +%s) - t0 )) -lt "$BOOT_TIMEOUT" ]; do
    if ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=no "$TARGET" true 2>/dev/null; then
      ok=1; break
    fi
    sleep 10
  done
  [ "$ok" = "1" ] || die "$TARGET 이 ${BOOT_TIMEOUT}s 안에 올라오지 않았습니다. 콘솔을 확인하십시오."
  info "ssh 응답 확인 ($(( $(date +%s) - t0 ))s 소요)"
else
  _emit "$(_ts) [DRY]   ssh 응답 대기"
fi

# ══════════════════════════════════════════════════════════════════════
# 7. ★ GPU 복구 판정 — 실패 시 재시도하지 않고 멈춥니다
# ══════════════════════════════════════════════════════════════════════
step "7. GPU 복구 판정"
if [ "$DRY_RUN" = "1" ]; then
  _emit "$(_ts) [DRY]   lspci rev 확인 → rev ff 면 즉시 중단, rev a1 이면 계속"
else
  sleep 20   # 드라이버 로드 여유
  NEW_PCI="$(ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no "$TARGET" \
             "lspci -nn -s $GPU_SLOT" 2>/dev/null || true)"
  _emit "    $NEW_PCI"

  if echo "$NEW_PCI" | grep -q "(rev ff)"; then
    error "═══════════════════════════════════════════════════════════"
    error " 복구 실패 — 전원 사이클 후에도 GPU 가 rev ff 입니다."
    error "═══════════════════════════════════════════════════════════"
    error ""
    error " 재시도하지 않습니다. 전원 차단을 반복해도 살아나지 않는 카드는"
    error " 하드웨어 문제이고, 반복 차단은 상태를 더 나쁘게 만들 수 있습니다."
    error ""
    error " 다음 단계:"
    error "   1. 카드 재장착 / 슬롯 교체 (node1·node2 모두 98:00.0 에서 발생)"
    error "   2. 카드 교체"
    error "   3. $TARGET 은 cordon 상태로 남아 있습니다. GPU 없이 쓰려면:"
    error "        kubectl uncordon $TARGET"
    error "   4. gpu-workers 는 replicas=2 로 남아 있습니다 (아래 복원 명령 참조)"
    error ""
    _emit " [복원] gpu-workers 를 원복하려면:"
    _emit "   kubectl -n $NS patch raycluster $RAY_CLUSTER --type=json -p '[
     {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/replicas\",\"value\":3},
     {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/minReplicas\",\"value\":3},
     {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/maxReplicas\",\"value\":3},
     {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/template/spec/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution/nodeSelectorTerms/0/matchExpressions/0/values\",\"value\":[\"node2\",\"node3\",\"node4\"]}]'"
    for e in $SCALED_DOWN; do
      _emit "   kubectl -n ${e%%|*} scale ${e##*|} --replicas=1"
    done
    if [ "${EVICTED:-0}" = "1" ]; then
      _emit "   # ★ Longhorn 철수 원복을 반드시 할 것 — 안 하면 이 노드가 스토리지에서 영구 제외됩니다"
      _emit "   kubectl -n longhorn-system patch nodes.longhorn.io $TARGET --type=merge \\"
      _emit "     -p '{\"spec\":{\"allowScheduling\":true,\"evictionRequested\":false}}'"
    fi
    if [ "${AUTOMATION_PAUSED:-0}" = "1" ]; then
      _emit "   # ★ 자동화 원복 — 안 하면 Serve 자동 복구와 PUE 보호가 꺼진 채로 남습니다"
      _emit "   kubectl -n $NS patch cronjob serve-deployer --type=merge -p '{\"spec\":{\"suspend\":false}}'"
      _emit "   kubectl -n $NS patch cronjob self-pred-push --type=merge -p '{\"spec\":{\"suspend\":false}}'"
      _emit "   kubectl -n $NS scale deploy inference-watchdog --replicas=1"
      _emit "   kubectl -n $NS scale deploy pue-gpu-load --replicas=$PUE_REPLICAS"
    fi
    [ -n "$REVERT_FILE" ] && _emit "   # 또는 한 번에:  bash $REVERT_FILE"
    die "하드웨어 교체 검토 단계입니다."
  fi

  info "GPU 가 버스에 복귀했습니다: $NEW_PCI"

  SMI="$(ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no "$TARGET" \
         'nvidia-smi --query-gpu=name,pci.bus_id,temperature.gpu,power.draw --format=csv,noheader' 2>&1 || true)"
  _emit "    nvidia-smi: $SMI"
  echo "$SMI" | grep -qi "error\|No devices" \
    && die "lspci 는 복구됐지만 nvidia-smi 가 실패합니다. 드라이버를 확인하십시오." \
    || info "nvidia-smi 정상"
fi

# ══════════════════════════════════════════════════════════════════════
# 8. 복귀 — cordon 해제, Ray 원복, 볼륨 워크로드 복구
# ══════════════════════════════════════════════════════════════════════
step "8. 클러스터 복귀"

run_sh "kubectl uncordon $TARGET" || true

# Longhorn 철수 원복 — 이걸 빠뜨리면 이 노드에 replica 가 다시 배치되지 않습니다.
if [ "${EVICTED:-0}" = "1" ]; then
  info "Longhorn 스케줄링 원복 (allowScheduling=true, evictionRequested=false)"
  run_sh "kubectl -n longhorn-system patch nodes.longhorn.io $TARGET --type=merge -p '{\"spec\":{\"allowScheduling\":true,\"evictionRequested\":false}}'" \
    || warn "Longhorn 원복 실패 — 수동으로 되돌리십시오. 방치하면 이 노드가 스토리지에서 영구 제외됩니다."
fi

if [ "$TARGET" != "$CP_NODE" ]; then
  info "gpu-workers 를 replicas=3 / affinity node2,node3,node4 로 원복"
  confirm "원복합니까?" || warn "원복을 건너뜁니다. 수동으로 되돌리십시오."
  run_sh "kubectl -n $NS patch raycluster $RAY_CLUSTER --type=json -p '[
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/replicas\",\"value\":3},
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/minReplicas\",\"value\":3},
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/maxReplicas\",\"value\":3},
    {\"op\":\"replace\",\"path\":\"/spec/workerGroupSpecs/0/template/spec/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution/nodeSelectorTerms/0/matchExpressions/0/values\",\"value\":[\"node2\",\"node3\",\"node4\"]}
  ]'" || warn "원복 patch 실패 — 수동 확인 필요"

  for e in $SCALED_DOWN; do
    CNS="${e%%|*}"; OW="${e##*|}"
    info "워크로드 복구: $CNS/$OW → replicas=1"
    run_sh "kubectl -n $CNS scale $OW --replicas=1" || warn "  복구 실패 — 수동 확인"
  done
fi

# ── 자동화 원복 ──────────────────────────────────────────────────────
# ★ Serve replica 가 3/3 으로 올라온 **뒤에** watchdog 을 켭니다.
#   2/3 상태에서 켜면 응답이 5s 를 넘겨 watchdog 이 pue-gpu-load 를 꺼버립니다.
if [ "${AUTOMATION_PAUSED:-0}" = "1" ]; then
  info "Serve replica 가 3/3 으로 복귀할 때까지 대기 (watchdog 재가동 전 선행조건)"
  if [ "$DRY_RUN" != "1" ]; then
    for _ in $(seq 1 60); do
      PEND=$(kubectl -n "$NS" get pods -l ray.io/group="$GPU_GROUP" --no-headers 2>/dev/null \
             | grep -cv "Running" || true)
      NGPU=$(kubectl -n "$NS" get pods -l ray.io/group="$GPU_GROUP" --no-headers 2>/dev/null | wc -l)
      [ "$NGPU" = "3" ] && [ "$PEND" = "0" ] && break
      sleep 10
    done
    info "gpu-worker: $(kubectl -n "$NS" get pods -l ray.io/group="$GPU_GROUP" --no-headers 2>/dev/null | wc -l) 대"
    _emit ""
    _emit "    응답시간 확인 (watchdog 임계 5.0s 미만이어야 켜도 안전):"
    for _ in 1 2 3; do
      T="$( { /usr/bin/time -f %e curl -s -o /dev/null -m 30 \
              "http://$(kubectl -n "$NS" get svc failure-pred-api -o jsonpath='{.spec.clusterIP}' 2>/dev/null):8000/predict/node/all" ; } 2>&1 | tail -1 )"
      _emit "      ${T}s"
    done
  fi

  _emit ""
  warn "위 응답시간이 5.0s 를 넘으면 watchdog 을 켜지 말고 먼저 원인을 보십시오."
  warn "켜면 pue-gpu-load 가 꺼지고, watchdog 은 자동 복구하지 않습니다."
  confirm "serve-deployer / self-pred-push / inference-watchdog 를 재가동합니까?" \
    || warn "자동화가 멈춘 채로 남습니다. 반드시 수동 원복하십시오:  bash $REVERT_FILE"

  run_sh "kubectl -n $NS patch cronjob serve-deployer --type=merge -p '{\"spec\":{\"suspend\":false}}'" \
    || warn "serve-deployer 재가동 실패 — 수동 확인"
  run_sh "kubectl -n $NS patch cronjob self-pred-push --type=merge -p '{\"spec\":{\"suspend\":false}}'" \
    || warn "self-pred-push 재가동 실패 — 수동 확인"
  run_sh "kubectl -n $NS scale deploy pue-gpu-load --replicas=$PUE_REPLICAS" \
    || warn "pue-gpu-load 복구 실패 — 수동 확인"
  run_sh "kubectl -n $NS scale deploy inference-watchdog --replicas=1" \
    || warn "watchdog 재가동 실패 — 수동 확인"
fi

# ══════════════════════════════════════════════════════════════════════
# 9. 검증
# ══════════════════════════════════════════════════════════════════════
step "9. 검증"
_emit ""
_emit "  아래는 사람이 눈으로 확인해야 합니다. 스크립트는 판정하지 않습니다."
_emit ""
run_sh "kubectl get node $TARGET -o wide" || true
run_sh "kubectl -n $NS get pods -o wide --field-selector spec.nodeName=$TARGET" || true

_emit ""
_emit "  [확인 1] DCGM 래치가 풀렸는가 — 복구 후 30분 뒤에 확인하십시오."
_emit "    PromQL:  pue:gpu_latched:count          → 0 이어야 정상"
_emit "    PromQL:  stddev_over_time(DCGM_FI_DEV_POWER_USAGE{Hostname=\"$TARGET\"}[30m])"
_emit "             → 0 이 아니어야 정상 (0 이면 아직 래치)"
_emit "    ※ 기록 규칙은 자가 치유입니다 — 래치가 풀리면 자동 재편입됩니다."
_emit ""
_emit "  [확인 2] 전력 집계가 정상으로 돌아왔는가"
_emit "    PromQL:  pue:gpu_power_watts:raw        → 전 노드 무필터 합계"
_emit "    PromQL:  pue:gpu_latched:count          → 0 이면 유령값 없음"
_emit "    raw 합계가 복구 전보다 $TARGET 의 유령값(126.9W)만큼 줄고,"
_emit "    latched:count 가 0 이면 정상입니다."
_emit "    ★ pue:gpu_power_watts:valid 는 판정에 쓰지 마십시오."
_emit "      unless on(Hostname, gpu) 조인이 계열 분할 때 정상 GPU 까지 제외합니다"
_emit "      (2026-11-16 실측: raw 572.61W → valid 286.07W, 49.96%)."
_emit "      정상 복구를 실패로 오판하게 됩니다. (failure-types.md 유형 8)"
_emit ""
_emit "  [확인 3] Serve replica 가 3/3 으로 돌아왔는가"
_emit "    curl -s http://failure-pred-head-svc:8000/predict/node/all | python3 -m json.tool"
_emit "    → models_used 가 복구 전 수준 이상인지"
_emit ""
_emit "  [확인 4] XID 가 다시 뜨지 않는가 — 24시간 관찰"
_emit "    ssh $TARGET 'sudo dmesg -T | grep -i xid'"
_emit ""

_emit "══════════════════════════════════════════════════════════════"
if [ "$DRY_RUN" = "1" ]; then
  _emit "  DRY-RUN 종료 — 아무것도 바꾸지 않았습니다."
  _emit "  실제 실행: $0 $TARGET --execute"
else
  _emit "  복구 절차 종료 — $TARGET"
fi
_emit "  로그: $LOG"
_emit "══════════════════════════════════════════════════════════════"
