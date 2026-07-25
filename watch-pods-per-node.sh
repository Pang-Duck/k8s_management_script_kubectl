#!/usr/bin/env bash
# ============================================================
#  watch-pods-per-node.sh
#  노드별 Pod 분포 실시간 모니터 (화면 깜박임 없이 동적 갱신)
#  사용법: ./watch-pods-per-node.sh [-n namespace] [-i 초] [-h]
# ============================================================

set -uo pipefail

NAMESPACE="--all-namespaces"
NS_LABEL="(전체)"
INTERVAL=3

while getopts "n:i:h" opt; do
  case $opt in
    n) NAMESPACE="-n $OPTARG"; NS_LABEL="($OPTARG)" ;;
    i) INTERVAL="$OPTARG" ;;
    h)
      echo "사용법: $0 [-n namespace] [-i 갱신주기(초)]"
      exit 0 ;;
    *) echo "옵션 오류. -h 로 도움말 확인"; exit 1 ;;
  esac
done

if ! command -v kubectl &>/dev/null; then
  echo "오류: kubectl 을 찾을 수 없습니다."; exit 1
fi

# ---------- 색상 ----------
R="\033[0m"; BOLD="\033[1m"; DIM="\033[2m"
RED="\033[31m"; GREEN="\033[32m"; YELLOW="\033[33m"; CYAN="\033[36m"; WHITE="\033[97m"

# ---------- 커서 제어 ----------
hide_cursor() { tput civis 2>/dev/null || true; }
show_cursor() { tput cnorm 2>/dev/null || true; }
move_home()   { tput cup 0 0 2>/dev/null || printf "\033[H"; }
erase_eod()   { tput ed   2>/dev/null || true; }   # 커서 이하 전체 지우기
erase_eol()   { tput el   2>/dev/null || printf "\033[K"; }  # 현재 줄 끝까지

# 종료 시 커서 복원
trap 'show_cursor; printf "\n"' EXIT INT TERM

# ---------- 막대 그래프 ----------
draw_bar() {
  local count=$1 max=$2 width=24 filled=0 bar="" ratio=0
  [[ $max -gt 0 ]] && filled=$(( count * width / max ))
  [[ $max -gt 0 ]] && ratio=$(( count * 100 / max ))
  for ((i=0; i<filled; i++));     do bar+="█"; done
  for ((i=filled; i<width; i++)); do bar+="░"; done
  if   [[ $ratio -ge 80 ]]; then printf "${RED}%s${R}"    "$bar"
  elif [[ $ratio -ge 50 ]]; then printf "${YELLOW}%s${R}" "$bar"
  else                            printf "${GREEN}%s${R}"  "$bar"
  fi
}

# ---------- 노드 상태 아이콘 ----------
node_icon() {
  case "$1" in
    True)  printf "${GREEN}● Ready   ${R}" ;;
    False) printf "${RED}● NotReady${R}" ;;
    *)     printf "${YELLOW}● Unknown ${R}" ;;
  esac
}

# ---------- 줄 출력: 내용 쓰고 줄 끝 잔상 지우기 ----------
pln() { printf "%b" "$1"; erase_eol; printf "\n"; }

# ── 최초 1회: 화면 초기화 + 커서 숨김 ──
clear
hide_cursor

# ── 메인 루프 ──
while true; do
  # 커서를 (0,0) 으로 이동 → 새로 그리기 (clear 없이 덮어쓰기)
  move_home

  NOW=$(date '+%Y-%m-%d %H:%M:%S')

  pln "${BOLD}${CYAN}╔══════════════════════════════════════════════════════════╗${R}"
  pln "${BOLD}${CYAN}║      Kubernetes 노드별 Pod 분포 모니터                   ║${R}"
  pln "${BOLD}${CYAN}╚══════════════════════════════════════════════════════════╝${R}"
  pln "  ${DIM}갱신: ${NOW}  |  네임스페이스: ${NS_LABEL}  |  주기: ${INTERVAL}s${R}"
  pln ""

  # ── 데이터 수집 ──
  if ! NODE_INFO=$(kubectl get nodes --no-headers \
      -o custom-columns="NAME:.metadata.name" 2>/dev/null); then
    pln "  ${RED}클러스터 연결 실패. 재시도 중...${R}"
    erase_eod
    sleep "$INTERVAL"; continue
  fi

  POD_LIST=$(kubectl get pods $NAMESPACE --no-headers \
    -o custom-columns="NODE:.spec.nodeName,PHASE:.status.phase" \
    2>/dev/null | grep -v "^<none>" || true)

  TOTAL=$(echo "$POD_LIST"   | grep -c "."        2>/dev/null || echo 0)
  RUNNING=$(echo "$POD_LIST" | awk '$2=="Running"' | wc -l | tr -d ' ')
  PENDING=$(echo "$POD_LIST" | awk '$2=="Pending"' | wc -l | tr -d ' ')
  FAILED=$(echo "$POD_LIST"  | awk '$2=="Failed"'  | wc -l | tr -d ' ')

  # ── 요약 ──
  pln "  ${BOLD}총 Pod: ${WHITE}${TOTAL}${R}     ${GREEN}Running: ${RUNNING}${R}     ${YELLOW}Pending: ${PENDING}${R}     ${RED}Failed: ${FAILED}${R}"
  pln ""

  # ── 노드별 최대 Pod 수 (막대 스케일) ──
  MAX_PODS=1
  while IFS= read -r NODE_NAME; do
    [[ -z "$NODE_NAME" ]] && continue
    C=$(echo "$POD_LIST" | awk -v n="$NODE_NAME" '$1==n' | wc -l | tr -d ' ')
    [[ $C -gt $MAX_PODS ]] && MAX_PODS=$C
  done <<< "$NODE_INFO"

  # ── 테이블 헤더 ──
  pln "  ${BOLD}$(printf "%-28s %-12s %-7s %-8s %-8s  %-26s" "노드" "상태" "전체" "Running" "기타" "분포")${R}"
  pln "  ${DIM}$(printf '%0.s─' {1..82})${R}"

  # ── 노드별 행 ──
  NODE_COUNT=0
  while IFS= read -r NODE_NAME; do
    [[ -z "$NODE_NAME" ]] && continue
    NODE_COUNT=$(( NODE_COUNT + 1 ))

    READY=$(kubectl get node "$NODE_NAME" --no-headers \
      -o jsonpath='{range .status.conditions[?(@.type=="Ready")]}{.status}{end}' 2>/dev/null || echo "")

    ICON=$(node_icon "$READY")

    ALL=$(echo "$POD_LIST" | awk -v n="$NODE_NAME" '$1==n'                  | wc -l | tr -d ' ')
    RUN=$(echo "$POD_LIST" | awk -v n="$NODE_NAME" '$1==n && $2=="Running"' | wc -l | tr -d ' ')
    OTH=$(( ALL - RUN ))

    BAR=$(draw_bar "$ALL" "$MAX_PODS")

    SHORT="${NODE_NAME:0:26}"
    [[ ${#NODE_NAME} -gt 26 ]] && SHORT="${NODE_NAME:0:24}.."

    # printf %b 로 이스케이프 시퀀스 해석
    LINE=$(printf "  %-28s %b  %-7s %-8s %-8s  " \
      "$SHORT" "$ICON" "$ALL" "$RUN" "$OTH")
    LINE+=$(printf "%b" "$BAR")
    pln "$LINE"
  done <<< "$NODE_INFO"

  pln "  ${DIM}$(printf '%0.s─' {1..82})${R}"
  pln ""

  # ── 네임스페이스별 Top 5 ──
  if [[ "$NAMESPACE" == "--all-namespaces" ]]; then
    pln "  ${BOLD}네임스페이스별 Pod 수 (상위 5)${R}"

    NS_COUNTS=$(kubectl get pods --all-namespaces --no-headers 2>/dev/null \
      | awk '{print $1}' | sort | uniq -c | sort -rn | head -5 || true)

    NS_MAX=$(echo "$NS_COUNTS" | awk 'NR==1{print $1}')
    [[ -z "$NS_MAX" || "$NS_MAX" -eq 0 ]] && NS_MAX=1

    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      CNT=$(echo "$line" | awk '{print $1}')
      NS=$(echo "$line"  | awk '{print $2}')
      BAR=$(draw_bar "$CNT" "$NS_MAX")
      pln "$(printf "    %-28s %3s개  %b" "$NS" "$CNT" "$BAR")"
    done <<< "$NS_COUNTS"
    pln ""
  fi

  pln "  ${DIM}노드 수: ${NODE_COUNT}개  |  [Ctrl+C] 종료${R}"

  # 이전 프레임 잔상(남은 줄) 지우기
  erase_eod

  sleep "$INTERVAL"
done
