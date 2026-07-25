#!/bin/bash
# =============================================================================
# Redis Sentinel TCP 연결 상태 모니터링 스크립트
# - crictl로 Pod 자동 탐지 (여러 개 대응)
# - nsenter로 각 Pod 네트워크 네임스페이스 진입
# - Sentinel /dev/tcp로 Master IP 조회 (redis-cli 불필요)
#
# 사용: ./redis_sentinel_monitor.sh [interval_sec] [count]
# 예시: ./redis_sentinel_monitor.sh 5 60
# 권한: sudo 필요 (nsenter, crictl)
# =============================================================================

# ── 설정 ──────────────────────────────────────────────────────────────────────
POD_NAME_FILTER="testpod"           # crictl ps grep 키워드
SENTINEL_NODES=(
  "10.92.104.209:26379"
  "10.92.104.210:26379"
  "10.92.104.211:26379"
)
SENTINEL_MASTER_NAME="hhimaster"
REDIS_PORT=6379

INTERVAL="${1:-5}"
COUNT="${2:-0}"
LOG_DIR="${LOG_DIR:-/tmp/redis_monitor}"
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
LOG_FILE="${LOG_DIR}/sentinel_monitor_${TIMESTAMP}.log"

# ── 색상 ──────────────────────────────────────────────────────────────────────
RED='\033[0;31m'
YELLOW='\033[1;33m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# ── 임계값 ────────────────────────────────────────────────────────────────────
THRESHOLD_SYN_RETRANS_DIFF=100
THRESHOLD_RESET_DIFF=500
THRESHOLD_DROP_DIFF=10000
THRESHOLD_BACKLOG_DIFF=10
THRESHOLD_CLOSEWAIT=5            # CLOSE_WAIT 이 이 수치 이상이면 경고

# ── 전역 변수 ─────────────────────────────────────────────────────────────────
mkdir -p "$LOG_DIR"
REDIS_MASTER_IP=""
declare -A POD_PIDS              # { container_id → pid }

# =============================================================================
# crictl: pod 컨테이너 PID 목록 수집
# ===========1==================================================================
find_pod_pids() {
  POD_PIDS=()

  local container_ids
  # 2>>/dev/null 공백 없이 붙여서 작성 (공백 있으면 인자로 해석됨)
  container_ids=$(crictl ps 2>>/dev/null | grep "$POD_NAME_FILTER" | awk '{print $1}')

  if [[ -z "$container_ids" ]]; then
    return 1
  fi

  for cid in $container_ids; do
    local pid
    pid=$(crictl inspect "$cid" 2>>/dev/null \
      | grep '"pid"' \
      | grep -o '[0-9]\+' \
      | awk '$1 > 1' \
      | head -1)

    if [[ -n "$pid" ]] && (( pid > 1 )); then
      POD_PIDS["$cid"]="$pid"
    fi
  done

  (( ${#POD_PIDS[@]} > 0 ))
}

# =============================================================================
# nsenter: 특정 PID 네임스페이스에서 netstat 실행
# =============================================================================
netstat_in_ns() {
  local pid="$1"
  nsenter -t "$pid" -n netstat -tn 2>>/dev/null | grep ":${REDIS_PORT}"
}

# =============================================================================
# 모든 Pod Redis 연결 상태 수집 (합산)
# =============================================================================
collect_redis_conn() {
  TOTAL_ESTABLISHED=0
  TOTAL_CLOSEWAIT=0
  TOTAL_SYNWAIT=0
  POD_CONN_DETAIL=""

  for cid in "${!POD_PIDS[@]}"; do
    local pid="${POD_PIDS[$cid]}"
    local ns_out
    ns_out=$(netstat_in_ns "$pid")

    local estab cw sw
    estab=$(echo "$ns_out" | grep -c ESTABLISHED 2>>/dev/null | tr -d '[:space:]')
    cw=$(echo    "$ns_out" | grep -c CLOSE_WAIT  2>>/dev/null | tr -d '[:space:]')
    sw=$(echo    "$ns_out" | grep -c SYN_SENT    2>>/dev/null | tr -d '[:space:]')

    # 숫자가 아니면 0으로 보정
    [[ "$estab" =~ ^[0-9]+$ ]] || estab=0
    [[ "$cw"    =~ ^[0-9]+$ ]] || cw=0
    [[ "$sw"    =~ ^[0-9]+$ ]] || sw=0

    TOTAL_ESTABLISHED=$(( TOTAL_ESTABLISHED + estab ))
    TOTAL_CLOSEWAIT=$(( TOTAL_CLOSEWAIT + cw ))
    TOTAL_SYNWAIT=$(( TOTAL_SYNWAIT + sw ))

    POD_CONN_DETAIL+="${cid}(pid=${pid}):ESTAB=${estab}/CW=${cw} "
  done

  if (( ${#POD_PIDS[@]} == 0 )); then
    MASTER_CONN="Pod없음"
  elif (( TOTAL_ESTABLISHED > 0 )); then
    MASTER_CONN="OK(${TOTAL_ESTABLISHED})"
  else
    MASTER_CONN="FAIL"
  fi
}

# =============================================================================
# Sentinel → Master IP 조회 (bash /dev/tcp, redis-cli 불필요)
# =============================================================================
resolve_master() {
  for node in "${SENTINEL_NODES[@]}"; do
    local host="${node%%:*}"
    local port="${node##*:}"
    local name_len=${#SENTINEL_MASTER_NAME}

    local result
    result=$(
      timeout 2 bash -c "
        exec 3<>/dev/tcp/${host}/${port} 2>>/dev/null || exit 1
        printf '*3\r\n\$8\r\nsentinel\r\n\$23\r\nget-master-addr-by-name\r\n\$${name_len}\r\n${SENTINEL_MASTER_NAME}\r\n' >&3
        sleep 0.5
        cat <&3
        exec 3>&-
      " 2>>/dev/null
    )

    local master_ip
    master_ip=$(echo "$result" \
      | tr -d '\r' \
      | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
      | head -1)

    if [[ -n "$master_ip" ]]; then
      REDIS_MASTER_IP="$master_ip"
      return 0
    fi
  done

  REDIS_MASTER_IP=""
  return 1
}

# =============================================================================
# Sentinel 노드 TCP 연결 확인 (첫 번째 Pod nsenter 사용)
# =============================================================================
check_sentinels() {
  SENTINEL_STATUS=()

  local first_pid=""
  for cid in "${!POD_PIDS[@]}"; do
    first_pid="${POD_PIDS[$cid]}"
    break
  done

  for node in "${SENTINEL_NODES[@]}"; do
    local host="${node%%:*}"
    local port="${node##*:}"
    local status="SKIP"

    if [[ -n "$first_pid" ]]; then
      if nsenter -t "$first_pid" -n \
          bash -c "timeout 2 bash -c 'cat /dev/null > /dev/tcp/${host}/${port}'" 2>>/dev/null; then
        status="OK"
      else
        status="FAIL"
      fi
    fi
    # IP 마지막 두 옥텟만 표시 (가독성)
    local short_ip
    short_ip=$(echo "$host" | awk -F. '{print $3"."$4}')
    SENTINEL_STATUS+=("${short_ip}:${port}=${status}")
  done
}

# =============================================================================
# netstat -s 수집 (워커노드 호스트 네임스페이스)
# =============================================================================
collect_netstat() {
  local ns
  ns=$(netstat -s 2>>/dev/null)

  SYN_RETRANS=$(echo      "$ns" | grep -i 'TCPSynRetrans'                  | awk '{print $2}' | head -1 | tr -d '[:space:]')
  RESET_EMBRYONIC=$(echo  "$ns" | grep -i 'resets received for embryonic'  | awk '{print $1}' | head -1 | tr -d '[:space:]')
  OUT_DROP=$(echo          "$ns" | grep -i 'outgoing packets dropped'       | awk '{print $1}' | head -1 | tr -d '[:space:]')
  BACKLOG_DROP=$(echo      "$ns" | grep -i 'TCPBacklogDrop'                 | awk '{print $2}' | head -1 | tr -d '[:space:]')

  [[ "$SYN_RETRANS"     =~ ^[0-9]+$ ]] || SYN_RETRANS=0
  [[ "$RESET_EMBRYONIC" =~ ^[0-9]+$ ]] || RESET_EMBRYONIC=0
  [[ "$OUT_DROP"        =~ ^[0-9]+$ ]] || OUT_DROP=0
  [[ "$BACKLOG_DROP"    =~ ^[0-9]+$ ]] || BACKLOG_DROP=0
}

calc_diff() {
  local diff=$(( $1 - $2 ))
  echo $(( diff < 0 ? 0 : diff ))
}

# =============================================================================
# 경고 판단
# =============================================================================
check_alert() {
  local dsyn="$1" drst="$2" ddrop="$3" dbacklog="$4"
  ALERT=""

  [[ "$MASTER_CONN" == "FAIL" ]]               && ALERT+="[Redis연결FAIL] "
  [[ "$MASTER_CONN" == "Pod없음" ]]            && ALERT+="[Pod탐지실패] "
  [[ -z "$REDIS_MASTER_IP" ]]                  && ALERT+="[MasterIP조회실패] "
  (( TOTAL_CLOSEWAIT >= THRESHOLD_CLOSEWAIT )) && ALERT+="[CLOSE_WAIT=${TOTAL_CLOSEWAIT}] "

  for s in "${SENTINEL_STATUS[@]}"; do
    [[ "${s##*=}" == "FAIL" ]] && ALERT+="[Sentinel장애:${s%%=*}] "
  done

  (( dsyn     >= THRESHOLD_SYN_RETRANS_DIFF )) && ALERT+="[SynRetrans급증:+${dsyn}] "
  (( drst     >= THRESHOLD_RESET_DIFF ))        && ALERT+="[RST급증:+${drst}] "
  (( ddrop    >= THRESHOLD_DROP_DIFF ))          && ALERT+="[패킷드롭:+${ddrop}] "
  (( dbacklog >= THRESHOLD_BACKLOG_DIFF ))       && ALERT+="[BacklogDrop:+${dbacklog}] "
}

# =============================================================================
# 경고 시 상세 스냅샷 저장
# =============================================================================
save_alert_snapshot() {
  local ts="$1"
  local alert_file="${LOG_DIR}/alert_${ts// /_}.txt"
  {
    echo "===== ALERT SNAPSHOT ====="
    echo "시각      : $ts"
    echo "경고      : $ALERT"
    echo "Master IP : ${REDIS_MASTER_IP:-조회실패}"
    echo "Pod 수    : ${#POD_PIDS[@]}"
    echo ""
    echo "--- Pod별 Redis 연결 상세 ---"
    for cid in "${!POD_PIDS[@]}"; do
      local pid="${POD_PIDS[$cid]}"
      echo "  Container: $cid  PID: $pid"
      nsenter -t "$pid" -n netstat -tn 2>>/dev/null \
        | grep ":${REDIS_PORT}" | sed 's/^/    /'
    done
    echo ""
    echo "--- Sentinel 연결 상태 ---"
    for s in "${SENTINEL_STATUS[@]}"; do echo "  $s"; done
    echo ""
    echo "--- netstat -s (호스트) ---"
    netstat -s 2>>/dev/null
  } > "$alert_file"
  echo -e "${RED}  → 스냅샷 저장: ${alert_file}${RESET}"
}

# =============================================================================
# 출력 포맷
# =============================================================================
print_header() {
  echo -e "${BOLD}${CYAN}"
  echo "========================================================================"
  echo "  Redis Sentinel 모니터링  (Redis Pod 자동 탐지 / nsenter)"
  echo "  Master    : ${SENTINEL_MASTER_NAME}"
  echo "  Sentinels : ${SENTINEL_NODES[*]}"
  echo "  간격      : ${INTERVAL}초  |  로그: ${LOG_FILE}"
  echo "========================================================================"
  echo -e "${RESET}"
  printf "%-20s %-6s %-16s %-16s %-6s %-12s %-10s %-12s %s\n" \
    "시각" "Pod수" "MasterIP" "Redis연결(합산)" "CW" "SynRetrans" "+증가" "RST+증가" "경고"
  echo "----------------------------------------------------------------------------------------------------------------------"
}

print_line() {
  local ts="$1" pod_cnt="$2" master_ip="$3" master_conn="$4"
  local cw="$5" syn="$6" dsyn="$7" rst="$8" drst="$9" alert="${10}"

  local color="$GREEN"
  [[ -n "$alert" ]]             && color="$RED"
  (( dsyn > 10 || drst > 50 )) && [[ -z "$alert" ]] && color="$YELLOW"

  printf "${color}%-20s %-6s %-16s %-16s %-6s %-12s %-10s %-12s %s${RESET}\n" \
    "$ts" "$pod_cnt" "${master_ip:-조회실패}" "$master_conn" \
    "$cw" "$syn" "+${dsyn}" "+${drst}" "$alert"
}

# =============================================================================
# 메인
# =============================================================================
main() {
  echo -e "${BOLD}초기화 중...${RESET}"

  # Pod PID 탐지
  echo -n "[1/2] Redis 연결 Pod 탐지 중 (crictl)... "
  if find_pod_pids; then
    echo -e "${GREEN}${#POD_PIDS[@]}개 발견${RESET}"
    for cid in "${!POD_PIDS[@]}"; do
      echo "      container=${cid}  pid=${POD_PIDS[$cid]}"
    done
  else
    echo -e "${YELLOW}탐지 실패 → 실행 중 10회마다 재시도${RESET}"
  fi

  # Master IP 조회
  echo -n "[2/2] Sentinel Master IP 조회 중... "
  if resolve_master; then
    echo -e "${GREEN}${REDIS_MASTER_IP}${RESET}"
  else
    echo -e "${RED}실패${RESET}"
    if [[ -n "${REDIS_MASTER_IP_OVERRIDE:-}" ]]; then
      REDIS_MASTER_IP="$REDIS_MASTER_IP_OVERRIDE"
      echo -e "${YELLOW}      수동 지정 IP 사용: ${REDIS_MASTER_IP}${RESET}"
    else
      echo -e "${YELLOW}      수동 지정: REDIS_MASTER_IP_OVERRIDE=10.x.x.x ./redis_sentinel_monitor.sh${RESET}"
    fi
  fi
  echo ""

  print_header

  collect_netstat
  PREV_SYN=$SYN_RETRANS
  PREV_RESET=$RESET_EMBRYONIC
  PREV_DROP=$OUT_DROP
  PREV_BACKLOG=$BACKLOG_DROP

  log_line() { echo "$@" >> "$LOG_FILE"; }
  log_line "# Redis Sentinel Monitor | ${SENTINEL_MASTER_NAME} | 시작: $(date)"
  log_line "시각,Pod수,MasterIP,Redis연결,CLOSE_WAIT,SynRetrans,+증가,RST,+증가,Sentinel,경고"

  local loop=0
  while true; do
    sleep "$INTERVAL"
    (( loop++ ))

    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')

    # Pod PID 재탐지 (10회마다 or Pod 없을 때)
    if (( loop % 10 == 0 )) || (( ${#POD_PIDS[@]} == 0 )); then
      find_pod_pids
    fi

    # Master IP 재조회 (Failover 감지)
    resolve_master

    # Redis 연결 수집 (nsenter)
    collect_redis_conn

    # Sentinel TCP 확인 (nsenter)
    check_sentinels

    # 호스트 TCP 수치
    collect_netstat
    D_SYN=$(calc_diff     "$SYN_RETRANS"     "$PREV_SYN")
    D_RESET=$(calc_diff   "$RESET_EMBRYONIC" "$PREV_RESET")
    D_DROP=$(calc_diff    "$OUT_DROP"         "$PREV_DROP")
    D_BACKLOG=$(calc_diff "$BACKLOG_DROP"     "$PREV_BACKLOG")

    check_alert "$D_SYN" "$D_RESET" "$D_DROP" "$D_BACKLOG"

    SENTINEL_STR=$(IFS=','; echo "${SENTINEL_STATUS[*]}")

    print_line "$ts" "${#POD_PIDS[@]}" "$REDIS_MASTER_IP" "$MASTER_CONN" \
      "$TOTAL_CLOSEWAIT" "$SYN_RETRANS" "$D_SYN" \
      "$RESET_EMBRYONIC" "$D_RESET" "$ALERT"

    log_line "${ts},${#POD_PIDS[@]},${REDIS_MASTER_IP},${MASTER_CONN},${TOTAL_CLOSEWAIT},${SYN_RETRANS},${D_SYN},${RESET_EMBRYONIC},${D_RESET},${SENTINEL_STR},${ALERT}"

    [[ -n "$ALERT" ]] && save_alert_snapshot "$ts"

    PREV_SYN=$SYN_RETRANS
    PREV_RESET=$RESET_EMBRYONIC
    PREV_DROP=$OUT_DROP
    PREV_BACKLOG=$BACKLOG_DROP

    if (( COUNT > 0 && loop >= COUNT )); then
      echo ""
      echo -e "${CYAN}[완료] ${loop}회 측정 종료. 로그: ${LOG_FILE}${RESET}"
      break
    fi
  done
}

trap 'echo -e "\n${CYAN}[중단] 종료. 로그: ${LOG_FILE}${RESET}"; exit 0' INT TERM

main
