#!/bin/bash
# ─────────────────────────────────────────────────────────────────────────────
# 시험환경 증적 수집 — 보고서 4장(시험환경 표 / Pre-Requisite) 근거
#
# 명령과 출력을 같이 남깁니다. 출력은 가공하지 않습니다 (요약·정렬·필터 금지).
# 시리얼 번호는 장비 식별 근거이므로 그대로 둡니다.
# 비밀번호·토큰이 섞여 나오는 명령은 넣지 않습니다.
#
# 사용법:
#   collect_evidence.sh node1            # 호스트 + BMC
#   collect_evidence.sh node2            # 호스트(가능하면) + BMC
#   collect_evidence.sh minipc           # CDU Mini PC (클러스터 외부)
#   collect_evidence.sh all              # node1~5 + minipc
#   OUT=/path collect_evidence.sh node1  # 산출물 경로 변경
#
# ★ 재가동 시: 각 노드 기동 직후 같은 명령으로 다시 돌리면 "전원 차단 중" 으로
#   비어 있던 호스트 항목이 채워집니다 (재가동 절차서 C-2 참조).
#
# ★ 수집 자체가 부하를 만들지 않습니다. dmidecode·smartctl 외에 무거운 명령은
#   넣지 않았습니다. nvidia-smi -q 는 조회만 합니다.
# ─────────────────────────────────────────────────────────────────────────────
set -u

OUT="${OUT:-/home/archive/20261219-evidence}"
MINIPC_HOST="${MINIPC_HOST:-10.100.230.220}"
MINIPC_USER="${MINIPC_USER:-tta}"
SSH_OPTS=(-o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=no)

declare -A BMC=( [node1]=10.100.231.130 [node2]=10.100.231.131 [node3]=10.100.231.132 \
                 [node4]=10.100.231.133 [node5]=10.100.231.134 )
declare -A ACCEL=( [node1]=gpu [node2]=gpu [node3]=gpu [node4]=gpu [node5]=npu )

mkdir -p "$OUT"
set -a; . /root/.ipmi_creds 2>/dev/null; set +a

F=""            # 현재 출력 파일

# ── 출력 형식 ────────────────────────────────────────────────────────────────
sec() {   # $1 = 구획 제목
  { echo
    echo "################################################################"
    echo "##  $1"
    echo "################################################################"
    echo
  } >> "$F"
}
item() {  # $1 = 항목명, $2 = 표시할 명령, 표준입력 = 출력
  { echo "================================================================"
    echo "[$1]  \$ $2"
    echo "----------------------------------------------------------------"
    cat
    echo
  } >> "$F"
}
note() { echo "$*" >> "$F"; echo >> "$F"; }

# 로컬 실행 (node1)
L() { local name=$1 cmd=$2; eval "$cmd" 2>&1 | item "$name" "$cmd"; }
# 원격 실행 (node2~5, minipc)
R() { local tgt=$1 name=$2 cmd=$3
      ssh "${SSH_OPTS[@]}" "$tgt" "$cmd" 2>&1 | item "$name" "$cmd"; }
# BMC 실행 — 비밀번호는 IPMI_PASSWORD 환경변수로만 전달하고 명령 문자열에 넣지 않는다
BMCRUN() {
  local n=$1 name=$2; shift 2
  local u p; eval "u=\${IPMI_USER_$n:-}"; eval "p=\${IPMI_PASS_$n:-}"
  local shown="ipmitool -I lanplus -H ${BMC[$n]} -U <user> -E $*"
  if [ -z "$p" ]; then
    echo "자격증명 없음 (IPMI_USER_$n / IPMI_PASS_$n) — 미수집" | item "$name" "$shown"
    return
  fi
  IPMI_PASSWORD="$p" timeout 40 ipmitool -I lanplus -H "${BMC[$n]}" -U "$u" -E "$@" 2>&1 \
    | item "$name" "$shown"
}

header() {  # $1 = 대상, $2 = 분류
  : > "$F"
  { echo "================================================================"
    echo " 시험환경 증적 — $1"
    echo "================================================================"
    echo " 분류          : $2"
    echo " 수집 시각     : $(date -u '+%Y-%m-%d %H:%M:%S UTC')  /  $(TZ=Asia/Seoul date '+%Y-%m-%d %H:%M:%S KST')"
    echo " 수집 수행 호스트: $(hostname) ($(hostname -I 2>/dev/null | awk '{print $1}'))"
    echo " 수집자        : sbj8388@tta.or.kr"
    echo " 수집 스크립트 : scripts/maintenance/collect_evidence.sh"
    echo " 용도          : 보고서 4장 시험환경 표 / Pre-Requisite 근거"
    echo "================================================================"
    echo
    echo " 표기 규칙"
    echo "  - 명령 출력은 가공하지 않습니다 (요약·정렬·필터 없음)"
    echo "  - 시리얼 번호는 장비 식별 근거이므로 그대로 둡니다"
    echo "  - BMC 명령의 <user> 는 표시용 치환입니다. 비밀번호는 IPMI_PASSWORD"
    echo "    환경변수 + ipmitool -E 로만 전달하며 명령 문자열에 넣지 않습니다"
    echo "  - 원격 호스트 항목은 SSH 로 실행했습니다 (명령은 해당 호스트 기준)"
    echo
  } >> "$F"
}

# ── 호스트 항목 ──────────────────────────────────────────────────────────────
host_items() {   # $1 = 노드명, $2 = exec 방식(local|ssh 대상)
  local n=$1 via=$2
  local X
  if [ "$via" = local ]; then X() { L "$1" "$2"; }; else X() { R "$via" "$1" "$2"; }; fi

  sec "식별"
  X "식별 · hostnamectl"  "hostnamectl"
  X "식별 · timedatectl"  "timedatectl"
  X "식별 · 현재 UTC"     "date -u"

  sec "OS"
  X "OS · os-release" "cat /etc/os-release"
  X "OS · uname"      "uname -a"

  sec "CPU"
  X "CPU · lscpu"       "lscpu"
  X "CPU · model name"  "grep 'model name' /proc/cpuinfo | head -1"
  X "CPU · nproc"       "nproc"

  sec "메모리"
  X "메모리 · free"      "free -h"
  X "메모리 · dmidecode" "sudo -n dmidecode -t memory"

  sec "디스크"
  X "디스크 · lsblk"  "lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL,ROTA"
  X "디스크 · df /"   "df -h /"
  local disks
  if [ "$via" = local ]; then
    disks=$(lsblk -dno NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}')
  else
    disks=$(ssh "${SSH_OPTS[@]}" "$via" "lsblk -dno NAME,TYPE 2>/dev/null | awk '\$2==\"disk\"{print \$1}'" 2>/dev/null)
  fi
  local d
  for d in $disks; do
    X "디스크 · smartctl -i /dev/$d" "sudo -n smartctl -i /dev/$d"
  done

  case "${ACCEL[$n]:-}" in
    gpu)
      sec "GPU"
      X "GPU · 요약"        "nvidia-smi --query-gpu=index,name,memory.total,driver_version,vbios_version,serial,uuid --format=csv"
      X "GPU · 상세(-q)"    "nvidia-smi -q"
      ;;
    npu)
      sec "NPU"
      X "NPU · furiosa-smi info"   "furiosa-smi info"
      X "NPU · furiosa-smi status" "furiosa-smi status"
      ;;
  esac

  sec "네트워크"
  X "네트워크 · ip -br addr" "ip -br addr"
  X "네트워크 · ip -br link" "ip -br link"

  sec "Kubernetes · 컨테이너 런타임"
  X "런타임 · kubelet"     "kubelet --version"
  X "런타임 · containerd"  "containerd --version"
  X "런타임 · crictl"      "crictl version"
  # kubectl 은 node1 의 kubeconfig 로 조회한다 (대상 노드에 kubeconfig 가 없을 수 있음)
  kubectl get node "$n" -o yaml 2>&1 | item "K8s · node 객체 (node1 에서 조회)" "kubectl get node $n -o yaml"
}

# ── BMC 항목 ────────────────────────────────────────────────────────────────
bmc_items() {
  local n=$1
  sec "BMC (호스트 전원과 무관하게 응답)"
  BMCRUN "$n" "BMC · mc info"    mc info
  BMCRUN "$n" "BMC · FRU"        fru
  BMCRUN "$n" "BMC · 전원 상태"  chassis power status
  BMCRUN "$n" "BMC · sdr elist"  sdr elist
  BMCRUN "$n" "BMC · SEL 시각"   sel time get
}

# ── 노드 1건 ────────────────────────────────────────────────────────────────
collect_node() {
  local n=$1
  F="$OUT/$n-evidence.txt"
  echo "  수집: $n → $F"

  local reachable=no via=""
  if [ "$n" = node1 ]; then
    reachable=yes; via=local
  elif timeout 8 ssh "${SSH_OPTS[@]}" "$n" true 2>/dev/null; then
    reachable=yes; via="$n"
  fi

  header "$n" "액침탱크 내부 · Kubernetes 클러스터 노드"

  if [ "$reachable" = yes ]; then
    note "호스트 항목: 수집 완료 (접근 방식: $via)"
    host_items "$n" "$via"
  else
    note "★ 호스트 항목: **전원 차단 중 — 재가동 시 수집**
    이 노드는 2026-12-11 이후 전원이 차단되어 있어 OS 레벨 조회가 불가능합니다.
    재가동 시 기동 직후 아래 명령으로 같은 파일을 다시 생성하면 채워집니다:
        ./scripts/maintenance/collect_evidence.sh $n
    (재가동 절차서 20261218-restart-procedure.md 의 C-2 각 단계 참조)

    미수집 항목: 식별 / OS / CPU / 메모리 / 디스크 / ${ACCEL[$n]^^} / 네트워크 /
                 Kubernetes·컨테이너 런타임"
    # 전원이 꺼져 있어도 kubectl 의 node 객체는 남아 있으므로 수집한다 (마지막 보고값)
    sec "Kubernetes · node 객체 (전원 차단 중에도 조회 가능)"
    kubectl get node "$n" -o yaml 2>&1 | item "K8s · node 객체 (node1 에서 조회)" "kubectl get node $n -o yaml"
  fi

  bmc_items "$n"

  { echo "================================================================"
    echo " 수집 종료: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "================================================================"
  } >> "$F"
}

# ── CDU Mini PC ─────────────────────────────────────────────────────────────
collect_minipc() {
  local T="$MINIPC_USER@$MINIPC_HOST"
  F="$OUT/minipc-evidence.txt"
  echo "  수집: minipc ($MINIPC_HOST) → $F"

  if ! timeout 10 ssh "${SSH_OPTS[@]}" "$T" true 2>/dev/null; then
    header "CDU Mini PC ($MINIPC_HOST)" "클러스터 외부 장비 · CDU 내부 설치"
    note "★ 접속 실패 — 키 인증이 되지 않았습니다. 수집하지 못했습니다."
    return 1
  fi

  header "CDU Mini PC ($MINIPC_HOST, 계정 $MINIPC_USER)" "★ 클러스터 외부 장비 · CDU 내부 설치"
  note "보고서 4장 No.8 에 해당합니다. GPU/NPU 는 **해당 없음**입니다.
    ★ 이 장비는 CDU 운전과 관련될 수 있어 **조회만** 수행했습니다.
      서비스 재시작·설정 변경·패키지 설치를 일체 하지 않았습니다.
    ★ sudo 가 비밀번호를 요구하는 항목은 그대로 '미수집' 으로 남깁니다
      (비밀번호를 받으러 멈추지 않습니다)."

  sec "식별"
  R "$T" "식별 · hostnamectl" "hostnamectl"
  R "$T" "식별 · timedatectl" "timedatectl"
  R "$T" "식별 · 현재 UTC"    "date -u"

  sec "OS"
  R "$T" "OS · os-release" "cat /etc/os-release"
  R "$T" "OS · uname"      "uname -a"

  sec "CPU"
  R "$T" "CPU · lscpu"      "lscpu"
  R "$T" "CPU · nproc"      "nproc"
  R "$T" "CPU · model name" "grep 'model name' /proc/cpuinfo | head -1"

  sec "메모리"
  R "$T" "메모리 · free"      "free -h"
  R "$T" "메모리 · dmidecode" "sudo -n dmidecode -t memory"

  sec "디스크"
  R "$T" "디스크 · lsblk" "lsblk -o NAME,SIZE,TYPE,MODEL,SERIAL,ROTA"
  R "$T" "디스크 · df /"  "df -h /"
  local disks d
  disks=$(ssh "${SSH_OPTS[@]}" "$T" "lsblk -dno NAME,TYPE 2>/dev/null | awk '\$2==\"disk\"{print \$1}'" 2>/dev/null)
  for d in $disks; do
    R "$T" "디스크 · smartctl -i /dev/$d" "sudo -n smartctl -i /dev/$d"
  done

  sec "GPU / NPU"
  note "해당 없음 (가속기 미탑재)."

  sec "네트워크"
  R "$T" "네트워크 · ip -br addr" "ip -br addr"
  R "$T" "네트워크 · ip -br link" "ip -br link"

  sec "런타임"
  R "$T" "런타임 · docker version"      "docker version"
  R "$T" "런타임 · containerd --version" "containerd --version"
  R "$T" "런타임 · kubelet --version"    "kubelet --version"

  sec "Kubernetes"
  R "$T" "K8s · get nodes -o wide" "kubectl get nodes -o wide"
  R "$T" "K8s · get pods -A -o wide" "kubectl get pods -A -o wide"

  sec "용도 — 돌고 있는 것"
  R "$T" "용도 · docker ps -a" "docker ps -a"
  R "$T" "용도 · running 서비스" "systemctl list-units --type=service --state=running --no-pager"
  R "$T" "용도 · crontab" "crontab -l"
  R "$T" "용도 · /etc/cron.d" "ls -1 /etc/cron.d/"

  { echo "================================================================"
    echo " 수집 종료: $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
    echo "================================================================"
  } >> "$F"
}

# ── 진입점 ──────────────────────────────────────────────────────────────────
case "${1:-}" in
  node1|node2|node3|node4|node5) collect_node "$1" ;;
  minipc) collect_minipc ;;
  all)
    for n in node1 node2 node3 node4 node5; do collect_node "$n"; done
    collect_minipc
    ;;
  *)
    sed -n '2,20p' "$0"
    exit 1
    ;;
esac

echo "산출물: $OUT"
