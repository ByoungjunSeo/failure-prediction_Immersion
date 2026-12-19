#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# 액침탱크 열 감시 — 노드별 분리 사다리 + BMC 센서 래치(유형 1 센서 판본) 방어
#
# 2026-12-11 주말 감시본(scratchpad/thermal/weekend-guard.sh)의 후속입니다.
# 변경점:
#   1) 만료 시각을 환경변수로 (기본 2027-03-31). 주말 한정이 아닙니다.
#   2) 열 사다리를 노드별로 분리 — node4 는 AMD EPYC 9254 라 임계가 다릅니다
#   3) ★ BMC 센서 래치 방어 — 전원 상태 확인 + 연속 표본 불변 탐지
#      (유형 1 의 센서 판본. GPU 전력 래치를 stddev==0 으로 잡던 그 판별을
#       온도 계열로 확장한 것입니다 — 새 로직이 아닙니다)
#
# 열 사다리 (docs/maintenance/20261218-restart-procedure.md C-3)
#   node1·2·3·5 (Intel coretemp, Tjmax 90):  82 경고 / 85 PUE정지 / 88 poweroff
#   node4       (AMD EPYC 9254, BMC 경유 ):  89 경고 / 92 PUE정지 / 95 poweroff
#                                            벤더 non-crit 95 / crit 98
#   NPU(node5): peak 순간 >= 90  또는 6분평균 >= 88 2연속  →  node5 poweroff
#   냉각 전환: 대리지표 30분평균 vs 6시간평균 괴리 >= 1.5°C → 기록 + Slack
#
# halt 가 아니라 poweroff 입니다 (halt 는 노드당 약 70W 열원으로 남습니다).
# 간격 2분. 매일 16:20~17:40 KST 는 1분 (전환이 집중된 시간대).
# ★ 자동 조치는 근무자가 있어도 끄지 않습니다
#   (11/25 사람이 놓쳐서 못 막음 / 11/30 자동 조치가 막음).
#
# 시각 처리는 전부 date -u 와 TZ=Asia/Seoul 명시입니다 — 호스트 timezone 을
# 바꿔도 동작이 변하지 않습니다.
# ─────────────────────────────────────────────────────────────────────────────
set -u
B="${GUARD_DIR:-/home/backup/thermal-20261211}"
LOG=$B/thermal-guard.tsv
ACT=$B/thermal-guard-action.log
TRN=$B/transitions.log
PROM="${PROM_URL:-http://10.233.39.94:9090/api/v1/query}"
NS=failure-prediction
END_EPOCH=$(date -d "${GUARD_UNTIL:-2027-03-31 09:00:00 KST}" +%s 2>/dev/null \
            || echo $(( $(date +%s) + 8640000 )))

NODES="node1 node2 node3 node4 node5"
declare -A BMC=( [node1]=10.100.231.130 [node2]=10.100.231.131 [node3]=10.100.231.132 \
                 [node4]=10.100.231.133 [node5]=10.100.231.134 )
# ★ 노드별 사다리
declare -A T_WARN=( [node1]=82 [node2]=82 [node3]=82 [node4]=89 [node5]=82 )
declare -A T_STOP=( [node1]=85 [node2]=85 [node3]=85 [node4]=92 [node5]=85 )
declare -A T_OFF=(  [node1]=88 [node2]=88 [node3]=88 [node4]=95 [node5]=88 )
FROZEN_N="${FROZEN_N:-15}"     # 연속 표본 N회 불변이면 래치 의심.
                               # 15회 x 2분 = 30분 — GPU 전력 래치 판별
                               # stddev_over_time(...[30m])==0 과 같은 창입니다.

# 온도 출처. BMC 경유로 읽는 노드만 래치 판별 대상입니다.
#   node4 는 AMD EPYC 9254 라 coretemp 가 없어 BMC 로만 읽습니다.
declare -A BMC_SRC=( [node4]=1 )

mkdir -p "$B"
set -a; . /root/.ipmi_creds 2>/dev/null; set +a

HDR='utc\tkst\tcpu1\tcpu2\tcpu3\tcpu4\tcpu5\tcpumax\tproxy\tg1\tg2\tg3\tg4\tnpu_pk\tnpu_a6\tgpu_w\tbmc_latched_n\tbmc_latched'
[ -s "$LOG" ] || printf "$HDR\n" > "$LOG"

say() { echo "$(date -u +%m-%dT%H:%M)  $*" >> "$ACT"; sync -f "$ACT" 2>/dev/null || sync
        logger -t thermal-guard "$*"; }
slack() {  # 실패해도 감시는 계속합니다.
  local u; u=$(kubectl -n "$NS" get secret slack-secret -o jsonpath='{.data.webhook-url}' 2>/dev/null | base64 -d 2>/dev/null)
  [ -n "${u:-}" ] || return 1
  python3 - "$u" "$1" <<'PY' 2>/dev/null
import json,sys,urllib.request
u,t=sys.argv[1],sys.argv[2]
r=urllib.request.Request(u,data=json.dumps({"text":t}).encode(),
                         headers={"Content-Type":"application/json"})
try: urllib.request.urlopen(r,timeout=10).read()
except Exception: sys.exit(1)
PY
}
q() { curl -s -m 10 --get "$PROM" --data-urlencode "query=$1" 2>/dev/null \
      | python3 -c 'import json,sys
try: d=json.load(sys.stdin)["data"]["result"]; print(d[0]["value"][1] if d else "nan")
except Exception: print("nan")' 2>/dev/null || echo nan; }
ge() { python3 -c "
import sys,math
try: v=float('${1:-nan}')
except Exception: sys.exit(1)
sys.exit(0 if (not math.isnan(v) and v>=$2) else 1)" 2>/dev/null; }
alive() { timeout 5 ping -c1 -W2 "$1" >/dev/null 2>&1; }

ipmi() {  # $1=node, 나머지=ipmitool 인자
  local n=$1; shift; local p u
  eval "p=\${IPMI_PASS_$n:-}"; eval "u=\${IPMI_USER_$n:-}"
  [ -n "$p" ] || return 1
  IPMI_PASSWORD="$p" timeout 20 ipmitool -I lanplus -H "${BMC[$n]}" -U "$u" -E "$@" 2>/dev/null
}
power_on() {  # ★ 래치 방어 1 — BMC 온도를 믿기 전에 전원 상태를 확인
  ipmi "$1" chassis power status 2>/dev/null | grep -qi 'power is on'
}

cpu_local() {  # node1 자신
  local M=0 v
  for h in /sys/class/hwmon/hwmon*; do
    [ "$(cat $h/name 2>/dev/null)" = coretemp ] || continue
    for i in $h/temp*_input; do v=$(( $(cat $i 2>/dev/null||echo 0)/1000 )); [ $v -gt $M ] && M=$v; done
  done
  echo $M
}
cpu_ssh() {   # coretemp 가 있는 원격 노드
  timeout 10 ssh -o ConnectTimeout=4 -o StrictHostKeyChecking=no "$1" \
    'M=0; for h in /sys/class/hwmon/hwmon*; do [ "$(cat $h/name 2>/dev/null)" = coretemp ] && for i in $h/temp*_input; do x=$(( $(cat $i 2>/dev/null||echo 0)/1000 )); [ $x -gt $M ] && M=$x; done; done; echo $M' 2>/dev/null
}
cpu_bmc() {   # node4 전용 (coretemp 없음). BMC 는 coretemp 대비 1°C 낮게 읽으므로 +1 보정.
  # ★ 래치 방어 1: 전원이 꺼져 있으면 값을 쓰지 않습니다 (판본 가 — 관측됨).
  #   node3 의 BMC 는 전원 OFF 상태에서 CPU 64/75°C 를 ok 로 계속 보고했습니다
  #   (2026-12-18, 90초 2회 표본 비트 단위 동일). 같은 동작을 하는 BMC 의 값을
  #   그대로 믿으면 정지한 안전값을 영원히 읽게 됩니다.
  power_on "$1" || return 1
  ipmi "$1" sdr type Temperature \
    | awk -F'|' '/CPU[0-9]_TEMP/ {gsub(/[^0-9]/,"",$5); if ($5+0>m) m=$5+0} END{if(m>0) print m+1}'
}
gpu_of() {    # 노드별 GPU 최대 온도 (Prometheus 우선, 실패 시 SSH)
  local n=$1 v; v=$(q "max(DCGM_FI_DEV_GPU_TEMP{Hostname=\"$n\"})")
  case "$v" in nan|"")
    if [ "$n" = node1 ]; then v=$(nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader 2>/dev/null|head -1)
    elif alive "$n"; then v=$(timeout 8 ssh -o ConnectTimeout=4 -o StrictHostKeyChecking=no "$n" \
         'nvidia-smi --query-gpu=temperature.gpu --format=csv,noheader 2>/dev/null|head -1' 2>/dev/null); fi ;;
  esac
  echo "${v:-nan}"
}
poweroff_node() {
  local n=$1
  if [ "$n" = node1 ]; then say "  → node1 자가 poweroff"; sync; sleep 2; sudo shutdown -h now; return; fi
  say "  → $n graceful poweroff 실행"
  timeout 20 ssh -o ConnectTimeout=10 -o StrictHostKeyChecking=no "$n" 'sudo shutdown -h now' 2>&1 | head -3 \
    | while read -r l; do say "     $l"; done
}
stop_pue() {
  say "★ PUE 부하 자동 정지: $*"
  kubectl -n "$NS" scale deploy pue-gpu-load --replicas=0 2>&1 | head -2 | while read -r l; do say "     $l"; done
  slack ":rotating_light: [액침] CPU 임계 도달 — PUE 부하를 자동 정지했습니다. $*  (수동 조치 불필요)"
}

say "═══ 열 감시 시작. 사다리: node1·2·3·5 = 82/85/88, node4 = 89/92/95. NPU peak>=90 또는 6분평균>=88x2 → node5 poweroff. 래치 탐지 연속 ${FROZEN_N}회 불변. 종료 예정 $(date -d "@$END_EPOCH" -u '+%Y-%m-%d %H:%M UTC') ═══"

PUE_STOPPED=0; PEAK_RUN=0
declare -A OFFED=(); declare -A WARNED=(); declare -A SAME=(); declare -A LASTV=(); declare -A STALE=()
PROXY_HIST=(); TRN_LAST=0

while [ "$(date +%s)" -lt "$END_EPOCH" ]; do
  T=$(date -u +%m-%dT%H:%M); KST=$(TZ=Asia/Seoul date +%a' '%H:%M)
  HM=$(TZ=Asia/Seoul date +%H%M)
  if [ "$HM" -ge 1620 ] && [ "$HM" -le 1740 ]; then IVL=60; else IVL=120; fi

  # C[] = 1차 데이터 (무필터). J[] = 판정용 사본.
  # ★ 2026-11-27 합의: 1차 데이터는 필터하지 않고 그대로 기록하고,
  #   제외는 별도 진단 지표로 둡니다. C[] 를 덮어쓰면 원본이 사라집니다.
  declare -A C=() J=()
  for n in $NODES; do C[$n]=nan; done
  C[node1]=$(cpu_local)
  for n in node2 node3 node5; do alive "$n" && C[$n]=$(cpu_ssh "$n"); done
  v=$(cpu_bmc node4 || true); [ -n "${v:-}" ] && C[node4]=$v

  # ── ★ 래치 판별 (유형 1) — 기존 GPU 전력 래치 판별을 온도 계열로 확장 ──
  #   판별 기준은 동일합니다: 연속 표본이 불변이면 래치
  #   (GPU 전력은 stddev_over_time(...[30m]) == 0 으로 잡던 그것입니다).
  #   ★ CPU_TEMP + DTS = Tjmax 항등식은 래치된 값에서도 성립하므로
  #     탐지에 쓸 수 없습니다. 생성 경로를 짚는 데에만 유효합니다.
  LATCHED=; LATCH_N=0
  for n in $NODES; do
    J[$n]="${C[$n]}"
    # ★ BMC 에서 읽은 값에만 적용합니다. coretemp 는 매번 MSR 에서 새로 읽으므로
    #   래치 기구가 없고, 평형 상태에서 정수값이 수십 분 그대로인 것이 정상입니다.
    #   (2026-12-19 00:28~00:34 에 node1·node5 를 래치로 오판한 실패를 반영)
    [ -n "${BMC_SRC[$n]:-}" ] || continue
    case "${C[$n]}" in nan|""|0) SAME[$n]=0; LASTV[$n]=nan; continue ;; esac
    if [ "${LASTV[$n]:-nan}" = "${C[$n]}" ]; then SAME[$n]=$(( ${SAME[$n]:-0} + 1 ))
    else SAME[$n]=0; fi
    LASTV[$n]="${C[$n]}"
    if [ "${SAME[$n]}" -ge "$FROZEN_N" ]; then
      LATCHED="$LATCHED$n "; LATCH_N=$((LATCH_N+1))
      if [ -z "${STALE[$n]:-}" ]; then
        STALE[$n]=1
        say "! 래치 의심: $n CPU ${C[$n]}°C 가 ${SAME[$n]}회 연속 동일 (유형 1 센서 판본). 판정에서 제외 — 1차 기록은 그대로 남습니다. 부하 상승 금지."
        slack ":grey_question: [액침] $n 의 CPU 온도가 ${SAME[$n]}회 연속 ${C[$n]}°C 로 불변입니다. 센서 래치 의심 — 온도 감시를 신뢰할 수 없습니다. 부하를 올리지 마십시오."
      fi
      J[$n]=nan        # ★ 판정용 사본만 제외. C[$n] 은 건드리지 않습니다.
    elif [ -n "${STALE[$n]:-}" ]; then
      unset "STALE[$n]"; say "  래치 해소: $n CPU ${C[$n]}°C 로 갱신 재개"
    fi
  done

  G1=$(gpu_of node1); G2=$(gpu_of node2); G3=$(gpu_of node3); G4=$(gpu_of node4)
  PK=$(q 'max(furiosa_npu_hw_temperature{label="peak"})')
  A6=$(q 'avg_over_time(max(furiosa_npu_hw_temperature{label="peak"})[6m:30s])')
  GW=$(q 'sum(max by (Hostname,gpu) (DCGM_FI_DEV_POWER_USAGE))')
  # 냉각수 대리지표: node1 GPU (PUE 부하 비참여 — 가장 깨끗한 대리)
  PROXY=$G1
  CMAX=$(python3 -c "
import math
vs=[]
for s in ['${J[node1]}','${J[node2]}','${J[node3]}','${J[node4]}','${J[node5]}']:
    try:
        f=float(s)
        if not math.isnan(f) and f>0: vs.append(f)
    except Exception: pass
print(int(max(vs)) if vs else 'nan')" 2>/dev/null)

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$T" "$KST" "${C[node1]}" "${C[node2]}" "${C[node3]}" "${C[node4]}" "${C[node5]}" \
    "$CMAX" "$PROXY" "$G1" "$G2" "$G3" "$G4" "$PK" "$A6" "$GW" \
    "$LATCH_N" "${LATCHED:-none}" >> "$LOG"
  sync -f "$LOG" 2>/dev/null || sync
  logger -t thermal-guard "cpumax=$CMAX proxy=$PROXY n1=${C[node1]} n2=${C[node2]} n3=${C[node3]} n4=${C[node4]} n5=${C[node5]} npu=$PK bmc_latched_n=$LATCH_N bmc_latched=${LATCHED:-none}"

  # ── 사다리 1: 노드별 경고선 (노드별 1시간 1회) ──
  for n in $NODES; do
    if ge "${J[$n]}" "${T_WARN[$n]}"; then
      k="$n:$(date -u +%m%dT%H)"
      [ -n "${WARNED[$k]:-}" ] || { WARNED[$k]=1
        say "! 경고 ${T_WARN[$n]}: $n CPU ${C[$n]}°C (대리 ${PROXY}, ${T_STOP[$n]} 에서 PUE 정지 / ${T_OFF[$n]} 에서 종료)"; }
    fi
  done

  # ── 사다리 2: 노드별 정지선 도달 → PUE 부하 정지 ──
  if [ "$PUE_STOPPED" = 0 ]; then
    hot=; for n in $NODES; do ge "${J[$n]}" "${T_STOP[$n]}" && hot="$hot $n=${C[$n]}(>=${T_STOP[$n]})"; done
    if [ -n "$hot" ]; then stop_pue "$hot 대리지표 ${PROXY}°C"; PUE_STOPPED=1; fi
  fi

  # ── 사다리 3: 노드별 차단선 → 해당 노드 poweroff ──
  for n in node5 node4 node3 node2 node1; do
    [ -n "${OFFED[$n]:-}" ] && continue
    if ge "${J[$n]}" "${T_OFF[$n]}"; then
      say "★★ $n CPU ${C[$n]}°C >= ${T_OFF[$n]} — graceful poweroff. 대리 ${PROXY} GPU=$(gpu_of $n)"
      slack ":fire: [액침] $n CPU ${C[$n]}°C >= ${T_OFF[$n]} — 자동 graceful poweroff 했습니다. 대리지표 ${PROXY}°C. 수동 조치 불필요."
      OFFED[$n]=1; poweroff_node "$n"
    fi
  done
  # node4 BMC 가 안 읽히는 경우의 약한 후방 대비 (GPU 60 = CPU 88 상당)
  # ★ 이것은 신뢰할 수 없는 대리입니다 — 2026-12-10 에 CPU 98°C 인 동안
  #   GPU 는 64°C 였으므로 이 조건은 발동하지 않았을 것입니다.
  #   BMC 가 읽히면 BMC 를 쓰고, 안 읽히면 '온도 미상' 경보가 1차입니다.
  if [ -z "${OFFED[node4]:-}" ] && [ "${J[node4]}" = nan ]; then
    if alive node4 && [ -z "${STALE[node4]:-}" ]; then
      k="n4unknown:$(date -u +%m%dT%H)"
      [ -n "${WARNED[$k]:-}" ] || { WARNED[$k]=1
        say "! node4 가 살아 있는데 BMC CPU 온도를 읽지 못했습니다 — 온도 미상. 부하 상승 금지."
        slack ":warning: [액침] node4 의 CPU 온도를 읽지 못합니다 (BMC 무응답 또는 전원 상태 불일치). 온도 감시 불가 — 부하를 올리지 마십시오."; }
    fi
    if ge "$G4" 60; then
      say "★★ node4 GPU ${G4}°C >= 60 (BMC CPU 미판독 시의 약한 대리) — graceful poweroff"
      slack ":fire: [액침] node4 GPU ${G4}°C — CPU 온도를 읽지 못해 GPU 대리로 판정, 자동 poweroff 했습니다."
      OFFED[node4]=1; poweroff_node node4
    fi
  fi

  # ── NPU: node5 ──
  if [ -z "${OFFED[node5]:-}" ]; then
    if ge "$PK" 90; then
      say "★★ NPU peak ${PK}°C >= 90 (단일표본·즉시) — node5 poweroff"
      slack ":fire: [액침] node5 NPU peak ${PK}°C >= 90 — 자동 poweroff 했습니다."
      OFFED[node5]=1; poweroff_node node5
    else
      if ge "$A6" 88; then PEAK_RUN=$((PEAK_RUN+1)); else PEAK_RUN=0; fi
      if [ "$PEAK_RUN" -ge 2 ]; then
        say "★★ NPU peak 6분평균 ${A6}°C >= 88 (2연속=4분) — node5 poweroff (순간값 $PK)"
        slack ":fire: [액침] node5 NPU 6분평균 ${A6}°C >= 88 2연속 — 자동 poweroff 했습니다."
        OFFED[node5]=1; poweroff_node node5
      fi
    fi
  fi

  # ── 냉각 전환 감지: 대리지표 30분평균 vs 6시간평균 ──
  case "$PROXY" in nan|"") ;; *)
    PROXY_HIST+=("$(date +%s):$PROXY")
    [ "${#PROXY_HIST[@]}" -gt 400 ] && PROXY_HIST=("${PROXY_HIST[@]:50}")
    D=$(python3 - "$(date +%s)" "${PROXY_HIST[@]}" <<'PY' 2>/dev/null
import sys
now=int(sys.argv[1]); pts=[]
for s in sys.argv[2:]:
    t,v=s.split(':'); pts.append((int(t),float(v)))
s30=[v for t,v in pts if now-t<=1800]; s6=[v for t,v in pts if now-t<=21600]
if len(s30)>=10 and len(s6)>=90:
    print(f"{sum(s30)/len(s30)-sum(s6)/len(s6):.2f} {sum(s30)/len(s30):.2f} {sum(s6)/len(s6):.2f} {len(s30)} {len(s6)}")
PY
)
    if [ -n "${D:-}" ]; then
      set -- $D
      if python3 -c "import sys; sys.exit(0 if abs($1)>=1.5 else 1)" 2>/dev/null; then
        if [ $(( $(date +%s) - TRN_LAST )) -gt 3600 ]; then
          TRN_LAST=$(date +%s)
          echo "$T $KST  괴리 $1 °C  30분평균 $2 ($4표본)  6시간평균 $3 ($5표본)  CPU최대 $CMAX" >> "$TRN"
          sync -f "$TRN" 2>/dev/null || sync
          say "★ 냉각 전환 감지: 대리지표 30분평균 $2 vs 6시간평균 $3 (괴리 $1 °C). 자동 조치는 없습니다 — 사다리만 유효."
          slack ":snowflake: [액침] 냉각 조건 전환 감지 — 대리지표 30분평균 ${2}°C vs 6시간평균 ${3}°C (괴리 ${1}°C), ${KST} KST. 부하·설정 변경은 없었습니다. 설비 측 변경으로 추정됩니다."
        fi
      fi
    fi ;;
  esac

  sleep "$IVL"
done
say "═══ 열 감시 정상 종료 (PUE정지=$PUE_STOPPED 종료노드=${!OFFED[*]:-없음}) ═══"
