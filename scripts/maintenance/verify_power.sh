#!/bin/bash
##
## 액침탱크 5노드 전원 상태 확인 (IPMI)
##
## 클러스터에 의존하지 않습니다. BMC 망에 닿는 아무 호스트에서나 실행 가능.
## node1 이 꺼진 뒤 "전원 OFF 확인"을 마무리하는 용도이므로,
## 관리 워크스테이션에서 실행하는 것을 전제로 합니다.
##
## Usage:
##   ./verify_power.sh              # 상태 출력
##   ./verify_power.sh --expect-off # 전부 off 가 아니면 exit 1
##   ./verify_power.sh --expect-on  # 전부 on  이 아니면 exit 1
##
## 자격증명: 노드마다 BMC 계정이 다릅니다. 기본 ~/.ipmi_creds 에서 읽습니다.
##   IPMI_USER_node1=<user>
##   IPMI_PASS_node1=<password>
##   ... node5 까지
## 다른 경로를 쓰려면: export IPMI_CREDS_FILE=/path/to/creds
##
## 전원 조작은 하지 않습니다. 조회 전용.
##

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/_common.sh"

EXPECT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --expect-off) EXPECT="off" ;;
    --expect-on)  EXPECT="on"  ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^## \{0,1\}//'; exit 0 ;;
    *) die "알 수 없는 옵션: $1" ;;
  esac
  shift
done

load_nodes_conf
require_ipmi || exit 2

banner "액침탱크 노드 전원 상태 (IPMI 조회)"
info "시각(UTC): $(date -u)"
echo

MISMATCH=0
UNKNOWN=0
NOCRED=0
for n in "${TANK_NODES[@]}"; do
  st="$(ipmi_power_state "$n")"
  case "$st" in
    on)       mark="POWER ON" ;;
    off)      mark="POWER OFF" ;;
    no-creds) mark="자격증명 없음 (IPMI_USER_${n} / IPMI_PASS_${n})"; NOCRED=$((NOCRED+1)) ;;
    *)        mark="UNKNOWN (BMC 조회 실패)"; UNKNOWN=$((UNKNOWN+1)) ;;
  esac
  printf "  %-6s %-16s %s\n" "$n" "${NODE_BMC[$n]}" "$mark"
  if [ -n "$EXPECT" ] && [ "$st" != "$EXPECT" ]; then MISMATCH=$((MISMATCH+1)); fi
done

echo
if [ "$NOCRED" -gt 0 ]; then
  warn "$NOCRED 개 노드의 자격증명이 없습니다 — $IPMI_CREDS_FILE 에 추가하세요."
fi
if [ "$UNKNOWN" -gt 0 ]; then
  warn "$UNKNOWN 개 노드의 BMC 조회에 실패했습니다. 확인 순서:"
  warn "  1) 자격증명이 해당 노드용인지 (노드마다 계정이 다릅니다)"
  warn "  2) nodes.conf 의 BMC IP 가 맞는지"
  warn "     → 해당 노드에서 'ipmitool lan print 1' 로 실제 BMC IP 확인 가능"
  warn "  3) BMC 망 도달성 (ping ${NODE_BMC[${TANK_NODES[0]}]})"
fi

if [ -n "$EXPECT" ]; then
  if [ "$MISMATCH" -eq 0 ] && [ "$UNKNOWN" -eq 0 ]; then
    banner "전 노드 POWER ${EXPECT^^} 확인 ✓"
    exit 0
  else
    banner "기대 상태(${EXPECT}) 불일치: ${MISMATCH}개 / 조회실패 ${UNKNOWN}개"
    exit 1
  fi
fi
exit 0
