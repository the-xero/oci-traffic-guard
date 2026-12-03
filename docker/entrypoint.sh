#!/usr/bin/env bash
# Docker 컨테이너 진입점.
#   1) 감시 인터페이스 결정(자동 감지) 및 vnstat 준비 (내장 vnstatd 또는 호스트 DB 읽기 전용)
#   2) 필요 시 시작 테스트 알림 전송
#   3) CHECK_INTERVAL_SEC 마다 check_traffic.sh 를 반복 실행
# 이 컨테이너는 호스트의 트래픽을 보기 위해 network_mode: host 로 실행해야 한다.
set -uo pipefail

umask 077
APP_DIR="/app"
CHECK="${APP_DIR}/check_traffic.sh"

log() { echo "[$(date '+%F %T')] [entrypoint] $*"; }

# docker run --env-file 은 값의 따옴표를 그대로 전달하므로 제거한다.
unq() {
    local v="${1:-}"
    if [[ "$v" == \"*\" && ${#v} -ge 2 ]]; then
        v="${v#\"}"; v="${v%\"}"
    elif [[ "$v" == \'*\' && ${#v} -ge 2 ]]; then
        v="${v#\'}"; v="${v%\'}"
    fi
    printf '%s' "$v"
}

IFACE="$(unq "${IFACE:-}")"
INTERVAL="$(unq "${CHECK_INTERVAL_SEC:-300}")"
RUN_TEST="$(unq "${RUN_TEST_ON_START:-true}")"
READONLY="$(unq "${VNSTAT_READONLY:-false}")"

[[ "$INTERVAL" =~ ^[0-9]+$ ]] && [ "$INTERVAL" -ge 30 ] || { log "CHECK_INTERVAL_SEC 는 30 이상의 정수여야 합니다. (현재: '${INTERVAL}')"; exit 2; }

# 인터페이스 자동 감지 (network_mode: host 에서 호스트의 기본 라우트 인터페이스)
if [ -z "$IFACE" ]; then
    IFACE="$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
fi
[ -n "$IFACE" ] || { log "네트워크 인터페이스를 감지하지 못했습니다. network_mode: host 인지 확인하거나 IFACE 를 지정하세요."; exit 2; }
# 경로 순회 및 옵션 인젝션 방지
[[ "$IFACE" =~ ^[a-zA-Z0-9][a-zA-Z0-9._:@-]*$ ]] || { log "유효하지 않은 IFACE 이름입니다: '${IFACE}'"; exit 2; }
if [ ! -e "/sys/class/net/${IFACE}" ]; then
    log "인터페이스 '${IFACE}' 를 찾을 수 없습니다. network_mode: host 로 실행했는지 확인하세요."
    exit 2
fi
export IFACE
log "감시 인터페이스: ${IFACE}"

# 필수 설정 사전 검사 (자세한 검증은 check_traffic.sh 에서 수행)
for v in GOTIFY_URL GOTIFY_TOKEN CONTAINERS; do
    [ -n "$(unq "${!v:-}")" ] || { log "${v} 가 설정되지 않았습니다. docker/.env 를 확인하세요."; exit 2; }
done
[ -S "${DOCKER_SOCK:-/var/run/docker.sock}" ] || log "경고: Docker 소켓이 마운트되지 않아 컨테이너를 중지할 수 없습니다."

VNSTATD_PID=""
start_vnstatd() {
    vnstatd -n >/dev/null 2>&1 &
    VNSTATD_PID=$!
}

if [ "$READONLY" = "true" ]; then
    # 호스트의 vnstat DB(/var/lib/vnstat)를 읽기 전용으로 마운트해 기존 기록을 그대로 사용한다.
    log "VNSTAT_READONLY=true: 호스트 vnstat DB 를 사용합니다. (내장 vnstatd 미실행)"
    if ! vnstat -i "$IFACE" --json m >/dev/null 2>&1; then
        log "경고: 호스트 vnstat DB 에서 '${IFACE}' 데이터를 읽지 못했습니다. 마운트 경로와 호스트 vnstat 버전(2.x)을 확인하세요."
    fi
else
    # /etc/vnstat.conf 는 이미지 빌드 시 읽기 전용 호환 설정이 완료되어 있다.
    mkdir -p /var/lib/vnstat /run/vnstat
    vnstat --add -i "$IFACE" >/dev/null 2>&1 || true
    start_vnstatd
    log "내장 vnstatd 시작 (pid ${VNSTATD_PID})"
fi

cleanup() {
    log "종료 신호 수신. 정리합니다."
    [ -n "$VNSTATD_PID" ] && kill "$VNSTATD_PID" 2>/dev/null
    exit 0
}
trap cleanup TERM INT

# 컨테이너 시작 시 1회 테스트 알림 (재시작마다 알림이 싫으면 RUN_TEST_ON_START=false)
if [ "$RUN_TEST" = "true" ]; then
    "$CHECK" --test || log "시작 테스트 알림 전송 실패 (URL/토큰 확인 필요)"
fi

# 루프 실행은 수동 실행(--status 와 동일한 즉시 알림)으로 오인되지 않도록 표시한다.
export OCI_TRAFFIC_AUTO=1
while :; do
    # vnstatd 가 비정상 종료되면 재시작한다.
    if [ -n "$VNSTATD_PID" ] && ! kill -0 "$VNSTATD_PID" 2>/dev/null; then
        log "vnstatd 가 종료되어 재시작합니다."
        start_vnstatd
    fi
    "$CHECK" || log "check_traffic.sh 종료 코드 $?"
    touch /tmp/heartbeat
    # sleep 을 백그라운드로 두어 TERM 신호에 즉시 반응한다.
    sleep "$INTERVAL" &
    wait $!
done
