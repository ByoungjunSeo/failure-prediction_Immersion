#!/bin/bash
##
## 액침탱크 5노드 전원 상태 확인 — 자립형(standalone)
##
## 이 파일 하나만 복사하면 동작합니다. 저장소도 _common.sh 도 nodes.conf 도
## 필요 없습니다. 워크스테이션처럼 저장소가 없는 호스트에서 쓰세요.
##
##   scp node1:/home/mlcommons/failure_prediction/scripts/maintenance/verify_power_standalone.sh ~/
##   scp node1:/root/.ipmi_creds ~/.ipmi_creds && chmod 600 ~/.ipmi_creds
##   ~/verify_power_standalone.sh
##
## Usage:
##   ./verify_power_standalone.sh [옵션]
##
## 옵션:
##   --expect-off        전부 off 가 아니면 exit 1
##   --expect-on         전부 on  이 아니면 exit 1
##   --power-on          ★ 전원 ON (node1 먼저 → 부팅 확인 → node2~5)
##                          'POWERON' 을 타이핑해야 실행됩니다
##   --creds <file>      자격증명 파일 경로 (기본: $IPMI_CREDS_FILE 또는 ~/.ipmi_creds)
##   --node <n>=<bmc>    BMC IP 를 인자로 덮어쓰기 (반복 가능)
##                       예: --node node2=10.100.231.131
##   -h|--help           도움말
##
## 자격증명 파일 형식 (노드마다 계정이 다릅니다):
##   IPMI_USER_node1=<user>
##   IPMI_PASS_node1=<password>
##   ... node5 까지
##
## 의존성: ipmitool 만 있으면 됩니다.
##   Rocky/RHEL: dnf install -y ipmitool
##   Ubuntu:     apt install -y ipmitool
##
## 기본 동작은 조회 전용입니다. 전원을 켜는 것은 --power-on 을 명시할 때만이며,
## 전원을 끄는 기능은 아예 없습니다 (종료는 shutdown_all.sh 담당).
##

set -uo pipefail

# ── 기본 BMC IP (2026-09-30 IPMI status 5/5 검증 완료) ────────
declare -A BMC=(
  [node1]=10.100.231.130
  [node2]=10.100.231.131
  [node3]=10.100.231.132
  [node4]=10.100.231.133
  [node5]=10.100.231.134
)
NODE_ORDER=(node1 node2 node3 node4 node5)

CREDS_FILE="${IPMI_CREDS_FILE:-$HOME/.ipmi_creds}"
EXPECT=""
POWER_ON=0
# 노드 IP (전원 ON 후 부팅 확인용)
declare -A NIP=(
  [node1]=10.100.230.130
  [node2]=10.100.230.131
  [node3]=10.100.230.132
  [node4]=10.100.230.133
  [node5]=10.100.230.134
)
CP_NODE=node1

while [ $# -gt 0 ]; do
  case "$1" in
    --expect-off) EXPECT="off" ;;
    --expect-on)  EXPECT="on"  ;;
    --power-on)   POWER_ON=1 ;;
    --creds)      CREDS_FILE="${2:?--creds 에 파일 경로 필요}"; shift ;;
    --node)
      _kv="${2:?--node 에 <노드>=<BMC IP> 필요}"; shift
      _n="${_kv%%=*}"; _v="${_kv#*=}"
      [ "$_n" != "$_kv" ] || { echo "형식 오류: --node <노드>=<BMC IP>" >&2; exit 2; }
      BMC[$_n]="$_v"
      # 기본 목록에 없던 노드면 추가
      case " ${NODE_ORDER[*]} " in *" $_n "*) ;; *) NODE_ORDER+=("$_n") ;; esac
      ;;
    -h|--help) sed -n '2,40p' "$0" | sed 's/^## \{0,1\}//'; exit 0 ;;
    *) echo "알 수 없는 옵션: $1 (--help 참고)" >&2; exit 2 ;;
  esac
  shift
done

# ── 의존성 ───────────────────────────────────────────────────
if ! command -v ipmitool >/dev/null 2>&1; then
  echo "[ERROR] ipmitool 이 설치되어 있지 않습니다." >&2
  echo "        Rocky/RHEL: dnf install -y ipmitool" >&2
  echo "        Ubuntu:     apt install -y ipmitool" >&2
  exit 2
fi

if [ ! -r "$CREDS_FILE" ]; then
  echo "[ERROR] 자격증명 파일을 읽을 수 없습니다: $CREDS_FILE" >&2
  echo "        --creds <file> 또는 IPMI_CREDS_FILE 로 경로를 지정하세요." >&2
  echo "        형식: IPMI_USER_node1=... / IPMI_PASS_node1=...  (node5 까지)" >&2
  exit 2
fi

# set -a: 파일에 export 가 없어도 전부 export 로 승격
set -a
# shellcheck disable=SC1090
. "$CREDS_FILE"
set +a

# ── 공통: 노드 하나의 ipmitool 실행 ──────────────────────────
# -E: IPMI_PASSWORD 환경변수에서 읽음 (ps aux 에 비밀번호 노출 방지)
ipmi_run() {
  local n="$1"; shift
  local bmc="${BMC[$n]:-}"
  local u_var="IPMI_USER_${n}" p_var="IPMI_PASS_${n}"
  local u="${!u_var:-}" p="${!p_var:-}"
  [ -n "$bmc" ] || { echo "BMC IP 미정의"; return 1; }
  [ -n "$u" ] && [ -n "$p" ] || { echo "자격증명 없음 (${u_var}/${p_var})"; return 1; }
  IPMI_PASSWORD="$p" timeout 20 ipmitool -I lanplus -H "$bmc" -U "$u" -E "$@" 2>&1
}

power_state() {
  local out
  out=$(ipmi_run "$1" chassis power status) || { echo "unknown"; return 0; }
  case "$out" in
    *"is on"*)  echo "on" ;;
    *"is off"*) echo "off" ;;
    *)          echo "unknown" ;;
  esac
}

# ── 전원 ON 모드 ─────────────────────────────────────────────
if [ "$POWER_ON" = "1" ]; then
  echo "═══════════════════════════════════════════"
  echo "  액침탱크 노드 전원 ON"
  echo "═══════════════════════════════════════════"
  echo "  시각(UTC): $(date -u)"
  echo
  echo "  ⚠ 냉각 시스템이 가동 중이고 순환이 안정화된 것을 먼저 확인하세요."
  echo "     (Chiller / CDU / 액침유 유량 / 냉각수 유량 / 안정화 대기)"
  echo "     냉각 없이 서버를 켜면 GPU 가 과열됩니다."
  echo
  echo -n "  계속하려면 POWERON 을 입력하세요: "
  read -r _ans
  [ "$_ans" = "POWERON" ] || { echo "  취소되었습니다 (입력: $_ans)"; exit 1; }
  echo

  # node1(control-plane) 먼저 켜고 부팅을 확인한 뒤 워커를 켭니다.
  boot_wait() {
    local n="$1" ip="${NIP[$n]:-}" t0 el
    [ -n "$ip" ] || { echo "    (IP 미정의 — 부팅 확인 생략)"; return 0; }
    t0=$(date +%s)
    while :; do
      if ping -c1 -W2 "$ip" >/dev/null 2>&1; then
        el=$(( $(date +%s) - t0 ))
        echo "    ping 응답 (${el}초)"
        # SSH 까지 열리면 부팅 완료로 봅니다 (키가 없으면 ping 으로 만족)
        if ssh -o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=no \
               "$ip" true >/dev/null 2>&1; then
          echo "    SSH 접속 가능 — 부팅 완료"
        else
          echo "    (SSH 미확인 — 이 호스트에 키가 없으면 정상. ping 으로 판정)"
        fi
        return 0
      fi
      el=$(( $(date +%s) - t0 ))
      if [ "$el" -ge 600 ]; then
        echo "    ⚠ 10분 내 부팅 확인 실패 — 콘솔/IPMI SOL 로 확인하세요"
        return 1
      fi
      sleep 10
    done
  }

  echo "  [1/2] $CP_NODE (control-plane) 전원 ON"
  st=$(power_state "$CP_NODE")
  if [ "$st" = "on" ]; then
    echo "    이미 POWER ON"
  else
    ipmi_run "$CP_NODE" chassis power on | sed 's/^/    /'
  fi
  boot_wait "$CP_NODE"

  echo
  echo "  [2/2] 워커 노드 전원 ON"
  for n in "${NODE_ORDER[@]}"; do
    [ "$n" = "$CP_NODE" ] && continue
    st=$(power_state "$n")
    if [ "$st" = "on" ]; then
      echo "    $n: 이미 POWER ON"
    else
      echo "    $n: POWER ON 발행"
      ipmi_run "$n" chassis power on | sed 's/^/      /'
    fi
  done
  echo
  for n in "${NODE_ORDER[@]}"; do
    [ "$n" = "$CP_NODE" ] && continue
    echo "    $n 부팅 확인:"
    boot_wait "$n"
  done

  echo
  echo "═══════════════════════════════════════════"
  echo "  전원 ON 완료 — 다음은 node1 에서 클러스터를 복구하세요"
  echo "═══════════════════════════════════════════"
  echo "    ssh node1"
  echo "    cd /home/mlcommons/failure_prediction"
  echo "    ./scripts/maintenance/startup_all.sh --skip-power-on"
  echo "═══════════════════════════════════════════"
  echo
  echo "  현재 전원 상태:"
fi

# ── 조회 ─────────────────────────────────────────────────────
echo "═══════════════════════════════════════════"
echo "  액침탱크 노드 전원 상태 (IPMI 조회)"
echo "═══════════════════════════════════════════"
echo "  시각(UTC): $(date -u)"
echo "  자격증명:  $CREDS_FILE"
echo

MISMATCH=0; UNKNOWN=0; NOCRED=0

for n in "${NODE_ORDER[@]}"; do
  bmc="${BMC[$n]:-}"
  u_var="IPMI_USER_${n}"; p_var="IPMI_PASS_${n}"
  u="${!u_var:-}";        p="${!p_var:-}"

  if [ -z "$bmc" ]; then
    st="no-bmc";  mark="BMC IP 미정의 (--node ${n}=<ip>)"
  elif [ -z "$u" ] || [ -z "$p" ]; then
    st="no-creds"; mark="자격증명 없음 (${u_var} / ${p_var})"; NOCRED=$((NOCRED+1))
  else
    out=$(ipmi_run "$n" chassis power status)
    case "$out" in
      *"is on"*)  st="on";      mark="POWER ON"  ;;
      *"is off"*) st="off";     mark="POWER OFF" ;;
      *)          st="unknown"; mark="UNKNOWN — ${out%%$'\n'*}"; UNKNOWN=$((UNKNOWN+1)) ;;
    esac
  fi

  printf "  %-6s %-16s %s\n" "$n" "${bmc:-?}" "$mark"
  if [ -n "$EXPECT" ] && [ "$st" != "$EXPECT" ]; then MISMATCH=$((MISMATCH+1)); fi
done

echo
[ "$NOCRED"  -gt 0 ] && echo "  [WARN] 자격증명 없는 노드 ${NOCRED}개 — $CREDS_FILE 확인"
if [ "$UNKNOWN" -gt 0 ]; then
  echo "  [WARN] BMC 조회 실패 ${UNKNOWN}개. 확인 순서:"
  echo "         1) 자격증명이 해당 노드용인지 (노드마다 계정이 다릅니다)"
  echo "         2) BMC IP 가 맞는지 (--node <노드>=<ip> 로 덮어쓰기 가능)"
  echo "         3) 이 호스트에서 BMC 망에 닿는지 (ping ${BMC[node1]:-10.100.231.130})"
fi

if [ -n "$EXPECT" ]; then
  echo
  if [ "$MISMATCH" -eq 0 ] && [ "$UNKNOWN" -eq 0 ] && [ "$NOCRED" -eq 0 ]; then
    echo "═══════════════════════════════════════════"
    echo "  전 노드 POWER $(echo "$EXPECT" | tr '[:lower:]' '[:upper:]') 확인 ✓"
    echo "═══════════════════════════════════════════"
    exit 0
  else
    echo "═══════════════════════════════════════════"
    echo "  기대 상태($EXPECT) 불일치 ${MISMATCH}개 / 조회실패 ${UNKNOWN}개 / 자격증명없음 ${NOCRED}개"
    echo "═══════════════════════════════════════════"
    exit 1
  fi
fi
exit 0
