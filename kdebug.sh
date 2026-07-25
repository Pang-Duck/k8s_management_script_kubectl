#!/usr/bin/env bash
#
# kdebug.sh - kubectl debug 래퍼 스크립트
#
# 트러블슈팅 대상 파드에 디버그 컨테이너를 붙이거나(ephemeral),
# 대상 파드를 복제해서 디버그 컨테이너를 추가하거나(copy),
# 노드 자체에 디버그 파드를 띄우는(node) 세 가지 모드를 지원합니다.
#
# 사용법: ./kdebug.sh [옵션]
#
set -euo pipefail

# ------------------------------------------------------------------
# 기본값
# ------------------------------------------------------------------
MODE="ephemeral"                # ephemeral | copy | node
NAMESPACE=""
POD=""
TARGET_CONTAINER=""             # --target 로 프로세스 네임스페이스 공유할 컨테이너
NODE_NAME=""
DEBUG_IMAGE="nicolaka/netshoot:latest"
DEBUG_NAME=""                   # 디버그 컨테이너 이름 (미지정시 자동 생성)
COPY_TO=""                      # copy 모드에서 새로 생성될 파드 이름
SET_IMAGE=()                    # copy 모드에서 --set-image=container=image 배열
COMMAND=""                      # 디버그 컨테이너에서 실행할 커맨드
CONTEXT=""
SHARE_PROCESS=false             # ephemeral 모드에서 --target 지정 여부
KEEP_LABELS=false               # copy 모드에서 원본 라벨(서비스 셀렉터) 유지 여부
DRY_RUN=false
ATTACH=true                     # 생성 후 자동으로 attach/exec 할지 여부
PULL_SECRET=""                  # node 모드에서 default SA에 물릴 imagePullSecret 이름

# 이미지 프리셋 (짧은 이름 -> 실제 이미지)
declare -A IMAGE_PRESETS=(
  [netshoot]="nicolaka/netshoot:latest"
  [busybox]="busybox:1.36"
  [ubuntu]="ubuntu:22.04"
  [alpine]="alpine:3.20"
)

# ------------------------------------------------------------------
# 도움말
# ------------------------------------------------------------------
usage() {
  cat <<'EOF'
kdebug.sh - kubectl debug 래퍼 스크립트

필수:
  -p, --pod <name>            대상 파드 이름 (node 모드에서는 불필요)

모드:
  -m, --mode <mode>           ephemeral(기본) | copy | node

공통 옵션:
  -n, --namespace <ns>        네임스페이스 (미지정시 현재 컨텍스트의 기본 네임스페이스)
  -i, --image <image>         디버그 컨테이너 이미지 (기본: nicolaka/netshoot:latest)
  -I, --image-preset <name>   프리셋 이미지 사용: netshoot|busybox|ubuntu|alpine
      --name <name>           디버그 컨테이너 이름 (미지정시 자동 생성)
      --command <cmd>         디버그 컨테이너에서 실행할 커맨드 (기본: bash, 없으면 sh)
      --context <ctx>         kubectl context 지정
      --dry-run               실제로 실행하지 않고 kubectl 명령만 출력
      --no-attach             생성만 하고 자동으로 attach 하지 않음
      --pull-secret <name>    (node 모드 전용) 지정한 imagePullSecret을 대상
                               네임스페이스의 default ServiceAccount에 부착.
                               ephemeral/copy 모드는 대상 파드의
                               imagePullSecrets를 자동으로 상속하므로 불필요.

사설 인증서 / private registry(특히 airgap) 관련 주의사항:
  - -i/--image에 레지스트리 전체 경로(예: registry.internal:5000/nicolaka/netshoot:tag)를
    넣는 것만으로는 부족할 수 있습니다.
  - 각 노드의 containerd가 레지스트리의 self-signed CA를 신뢰하도록
    /etc/containerd/certs.d/<registry-host>/hosts.toml (또는 docker인 경우
    /etc/docker/certs.d/<registry-host>/ca.crt) 가 노드에 이미 설정되어
    있어야 합니다. 이는 이 스크립트가 해결할 수 없는 노드 레벨 설정입니다.
  - 인증이 필요한 레지스트리라면 ephemeral/copy 모드는 대상 파드의
    imagePullSecrets를 자동 상속하지만, node 모드는 별도 파드가 생성되므로
    --pull-secret 으로 명시해야 합니다.

ephemeral 모드 전용:
  -c, --target-container <c>  프로세스 네임스페이스를 공유할 대상 컨테이너
                               (지정시 --target 옵션으로 전달, 대상 파드의
                               네트워크/프로세스 네임스페이스를 그대로 봄)

copy 모드 전용:
      --copy-to <name>        복제될 파드 이름 (미지정시 <pod>-debug)
      --set-image <c=img>     복제된 파드의 특정 컨테이너 이미지 교체
                               (여러 번 지정 가능, 예: --set-image app=busybox)
      --keep-labels           원본 라벨 유지 (기본은 라벨 제거 -> 서비스 트래픽 미유입)

node 모드 전용:
      --node <name>           디버그할 노드 이름 (필수)

예시:
  # 실행중인 파드에 netshoot ephemeral 컨테이너를 붙여서 붙어있는 컨테이너와
  # 네트워크 네임스페이스를 공유하며 접속 (가장 흔한 케이스)
  ./kdebug.sh -n myns -p myapp-7f8b9 -c app

  # 파드를 복제해서 컨테이너 이미지를 busybox로 바꿔서 디버깅 (crashloop 파드 등)
  ./kdebug.sh -m copy -n myns -p myapp-7f8b9 --set-image app=busybox --command sh

  # 노드 자체에 디버그 파드 (호스트 네임스페이스 접근)
  ./kdebug.sh -m node --node worker-3

  # busybox 프리셋으로 dry-run 해서 실제 kubectl 명령만 확인
  ./kdebug.sh -n myns -p myapp-7f8b9 -I busybox --dry-run
EOF
}

# ------------------------------------------------------------------
# 인자 파싱
# ------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -m|--mode) MODE="$2"; shift 2 ;;
    -n|--namespace) NAMESPACE="$2"; shift 2 ;;
    -p|--pod) POD="$2"; shift 2 ;;
    -c|--target-container) TARGET_CONTAINER="$2"; shift 2 ;;
    -i|--image) DEBUG_IMAGE="$2"; shift 2 ;;
    -I|--image-preset)
      PRESET="${IMAGE_PRESETS[$2]:-}"
      if [[ -z "$PRESET" ]]; then
        echo "알 수 없는 프리셋: $2 (사용 가능: ${!IMAGE_PRESETS[*]})" >&2
        exit 1
      fi
      DEBUG_IMAGE="$PRESET"
      shift 2 ;;
    --name) DEBUG_NAME="$2"; shift 2 ;;
    --node) NODE_NAME="$2"; shift 2 ;;
    --copy-to) COPY_TO="$2"; shift 2 ;;
    --set-image) SET_IMAGE+=("$2"); shift 2 ;;
    --keep-labels) KEEP_LABELS=true; shift ;;
    --command) COMMAND="$2"; shift 2 ;;
    --context) CONTEXT="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --no-attach) ATTACH=false; shift ;;
    --pull-secret) PULL_SECRET="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "알 수 없는 옵션: $1" >&2; usage; exit 1 ;;
  esac
done

# ------------------------------------------------------------------
# 사전 체크
# ------------------------------------------------------------------
command -v kubectl >/dev/null 2>&1 || { echo "kubectl 이 설치되어 있지 않습니다." >&2; exit 1; }

KCTX=()
[[ -n "$CONTEXT" ]] && KCTX+=(--context "$CONTEXT")

NS=()
if [[ -n "$NAMESPACE" ]]; then
  NS=(-n "$NAMESPACE")
fi

if [[ "$MODE" != "node" && -z "$POD" ]]; then
  echo "-p/--pod 옵션이 필요합니다 (node 모드가 아닌 경우)." >&2
  exit 1
fi

if [[ "$MODE" == "node" && -z "$NODE_NAME" ]]; then
  echo "node 모드에서는 --node 옵션이 필요합니다." >&2
  exit 1
fi

if [[ -z "$DEBUG_NAME" ]]; then
  DEBUG_NAME="debug-$(date +%s)"
fi

if [[ -n "$PULL_SECRET" && "$MODE" != "node" ]]; then
  echo "참고: --pull-secret은 node 모드에서만 사용됩니다. ephemeral/copy 모드는" >&2
  echo "      대상 파드의 imagePullSecrets를 자동으로 상속합니다." >&2
fi

run() {
  echo "+ $*" >&2
  if [[ "$DRY_RUN" == false ]]; then
    "$@"
  fi
}

# ------------------------------------------------------------------
# 모드별 kubectl debug 명령 구성
# ------------------------------------------------------------------
case "$MODE" in
  ephemeral)
    ARGS=(kubectl "${KCTX[@]}" "${NS[@]}" debug "$POD"
          --image="$DEBUG_IMAGE"
          --container="$DEBUG_NAME")
    [[ -n "$TARGET_CONTAINER" ]] && ARGS+=(--target="$TARGET_CONTAINER")
    if [[ -n "$COMMAND" ]]; then
      ARGS+=(-it -- "$COMMAND")
    else
      ARGS+=(-it -- bash)
    fi
    ;;

  copy)
    NEW_POD="${COPY_TO:-${POD}-debug}"
    ARGS=(kubectl "${KCTX[@]}" "${NS[@]}" debug "$POD"
          --image="$DEBUG_IMAGE"
          --copy-to="$NEW_POD"
          --container="$DEBUG_NAME")
    if [[ "$KEEP_LABELS" == false ]]; then
      # 라벨을 비워서 원본 서비스의 셀렉터에 걸리지 않게 함
      ARGS+=(--set-image="$DEBUG_NAME"="$DEBUG_IMAGE")
    fi
    for si in "${SET_IMAGE[@]:-}"; do
      [[ -n "$si" ]] && ARGS+=(--set-image="$si")
    done
    if [[ -n "$COMMAND" ]]; then
      ARGS+=(-- "$COMMAND")
    fi
    ;;

  node)
    if [[ -n "$PULL_SECRET" ]]; then
      SA_NS_ARGS=("${NS[@]}")
      echo "-> default ServiceAccount${NAMESPACE:+ (ns: $NAMESPACE)}에 imagePullSecret '$PULL_SECRET' 부착 확인 중..."
      EXISTING=$(kubectl "${KCTX[@]}" "${SA_NS_ARGS[@]}" get serviceaccount default \
                   -o jsonpath='{.imagePullSecrets[*].name}' 2>/dev/null || true)
      if [[ " $EXISTING " != *" $PULL_SECRET "* ]]; then
        # 기존 imagePullSecrets를 보존한 채 새 secret을 추가 (merge patch가
        # 배열을 통째로 덮어쓰는 것을 방지하기 위해 전체 목록을 재구성)
        NAMES_JSON="{\"name\":\"${PULL_SECRET}\"}"
        for n in $EXISTING; do
          NAMES_JSON="{\"name\":\"${n}\"},${NAMES_JSON}"
        done
        run kubectl "${KCTX[@]}" "${SA_NS_ARGS[@]}" patch serviceaccount default \
              --type=merge \
              -p "{\"imagePullSecrets\":[${NAMES_JSON}]}"
      else
        echo "   이미 부착되어 있음, 건너뜀."
      fi
    fi
    ARGS=(kubectl "${KCTX[@]}" debug "node/$NODE_NAME"
          --image="$DEBUG_IMAGE"
          -it)
    [[ -n "$COMMAND" ]] && ARGS+=(-- "$COMMAND")
    ;;

  *)
    echo "알 수 없는 모드: $MODE (ephemeral|copy|node 중 하나여야 합니다)" >&2
    exit 1
    ;;
esac

# ------------------------------------------------------------------
# 실행
# ------------------------------------------------------------------
echo "===================================================="
echo " mode      : $MODE"
[[ -n "$NAMESPACE" ]] && echo " namespace : $NAMESPACE"
[[ -n "$POD" ]] && echo " pod       : $POD"
[[ -n "$NODE_NAME" ]] && echo " node      : $NODE_NAME"
echo " image     : $DEBUG_IMAGE"
echo " container : $DEBUG_NAME"
echo "===================================================="

run "${ARGS[@]}"

if [[ "$MODE" == "copy" && "$DRY_RUN" == false && "$ATTACH" == true ]]; then
  NEW_POD="${COPY_TO:-${POD}-debug}"
  echo "-> ${NEW_POD} 파드가 준비될 때까지 대기 중..."
  kubectl "${KCTX[@]}" "${NS[@]}" wait --for=condition=Ready "pod/${NEW_POD}" --timeout=60s || true
  echo "-> 접속: kubectl ${KCTX[*]} ${NS[*]} exec -it ${NEW_POD} -c ${DEBUG_NAME} -- ${COMMAND:-bash}"
  kubectl "${KCTX[@]}" "${NS[@]}" exec -it "$NEW_POD" -c "$DEBUG_NAME" -- "${COMMAND:-bash}"
fi