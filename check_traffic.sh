#!/usr/bin/env bash
# OCI 아웃바운드 트래픽 감시 스크립트.
# 월간 송신(tx) 트래픽이 LIMIT_TIB 를 초과하면 다운로더 컨테이너를 중지하고 Gotify 로 알린다.
# 월이 바뀌면 잠금을 해제하고, 이 스크립트가 중지했던 컨테이너만 재시작한다.
# 사용법: check_traffic.sh [--test]   (--test: 알림 전송 테스트만 수행)
set -uo pipefail

# .env 는 이 스크립트가 있는 저장소 루트에서 읽는다 (심볼릭 링크 해석)
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ENV_FILE="${OCI_TRAFFIC_ENV:-${SCRIPT_DIR}/.env}"
STATE_DIR="/var/lib/oci-traffic"
STATE_FILE="${STATE_DIR}/state"
HOST="$(hostname)"

# 설정 로드 (.env 필수: CONTAINERS, GOTIFY_URL, GOTIFY_TOKEN)
IFACE=""
LIMIT_TIB="9"
CONTAINERS=""
GOTIFY_URL=""
# 선택 설정 (.env 에서 덮어씀)
PROTECTED=""                 # 자동 탐지 시 절대 중지하지 않을 컨테이너
AUTO_DETECT="true"           # 한도 초과 시 업로드 많은 컨테이너 자동 탐지
AUTO_MIN_MB="500"            # 점검 주기 동안 이 값(MB) 이상 송신한 컨테이너만 대상
AUTO_MAX="3"                 # 1회 점검당 자동 중지 최대 개수
ARR_NAMES="sonarr radarr lidarr readarr prowlarr bazarr whisparr"
ARR_ACTION="warn"            # warn: 경고만 / stop: *arr 컨테이너 중지
GOTIFY_TOKEN="${GOTIFY_TOKEN:-}"
# Gotify URL 정규화: 스킴(https://) 및 /message 엔드포인트 누락 시 자동 보정
normalize_gotify_url() {
    local url="${1:-}"
    url="${url#"${url%%[![:space:]]*}"}"
    url="${url%"${url##*[![:space:]]}"}"
    [ -z "$url" ] && return 0
    [[ "$url" =~ ^https?:// ]] || url="https://${url}"
    local base="${url%%\?*}"
    local query=""
    if [ "$base" != "$url" ]; then
        query="?${url#*\?}"
    fi
    while [[ "$base" == */ ]]; do
        base="${base%/}"
    done
    [[ "$base" == */message ]] || base="${base}/message"
    printf '%s\n' "${base}${query}"
}

# shellcheck disable=SC1090
if [ -f "$ENV_FILE" ]; then . "$ENV_FILE"; else echo "설정 파일이 없습니다: $ENV_FILE (install.sh 를 다시 실행하세요)"; exit 2; fi
GOTIFY_URL="$(normalize_gotify_url "$GOTIFY_URL")"
if [ -z "$GOTIFY_URL" ] || [ -z "$CONTAINERS" ]; then echo "$ENV_FILE 에 GOTIFY_URL, CONTAINERS 를 설정하세요."; exit 2; fi

log() { echo "[$(date '+%F %T')] $*"; }

# Gotify 전송: 제목은 항상 "[호스트네임] 제목"
# $1 제목, $2 본문, $3 우선순위
notify() {
    local title="[${HOST}] $1" message="$2" priority="${3:-5}"
    if [ -z "$GOTIFY_TOKEN" ]; then
        log "GOTIFY_TOKEN 이 설정되지 않아 알림을 보낼 수 없습니다."
        return 1
    fi
    local payload
    payload="$(jq -n --arg t "$title" --arg m "$message" --arg p "$priority" \
        '{title: $t, message: $m, priority: ($p | tonumber)}')"
    if ! curl -fsS --max-time 15 -X POST "$GOTIFY_URL" \
        -H "X-Gotify-Key: ${GOTIFY_TOKEN}" \
        -H "Content-Type: application/json" \
        --data "$payload" >/dev/null; then
        log "Gotify 전송 실패 (URL=${GOTIFY_URL}, URL/토큰 확인 필요)"
        return 1
    fi
}

if [ "${1:-}" = "--test" ]; then
    if [ -n "$IFACE" ]; then
        test_iface="$IFACE"
    else
        detected_iface="$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
        test_iface="${detected_iface:+${detected_iface} (자동 감지)}"
        test_iface="${test_iface:-자동 감지}"
    fi
    if [ "$AUTO_DETECT" = "true" ]; then
        auto_info="활성 (${AUTO_MIN_MB}MB 이상, 최대 ${AUTO_MAX}개)"
    else
        auto_info="비활성"
    fi
    if [ "$ARR_ACTION" = "stop" ]; then
        arr_info="stop (컨테이너 중지)"
    else
        arr_info="${ARR_ACTION} (경고만)"
    fi
    test_msg="알림 전송 테스트입니다.

[기본 설정]
- 호스트: ${HOST}
- 인터페이스: ${test_iface}
- 월간 송신 한도: ${LIMIT_TIB} TiB
- 중지 대상 컨테이너: ${CONTAINERS}
- 자동 탐지: ${auto_info}
- 보호 컨테이너: ${PROTECTED:-없음}
- *arr 감지 동작: ${arr_info}
- Gotify URL: ${GOTIFY_URL}"
    notify "트래픽 감시 테스트" "$test_msg" 5
    exit $?
fi

# 인터페이스 자동 감지: 기본 라우트의 dev
if [ -z "$IFACE" ]; then
    IFACE="$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
fi
[ -z "$IFACE" ] && { log "네트워크 인터페이스를 감지하지 못했습니다."; exit 2; }

mkdir -p "$STATE_DIR"
BLOCKED_MONTH=""; STOPPED=""
# shellcheck disable=SC1090
[ -f "$STATE_FILE" ] && . "$STATE_FILE"
save_state() { printf 'BLOCKED_MONTH="%s"\nSTOPPED="%s"\n' "$1" "$2" > "$STATE_FILE"; }

NOW_MONTH="$(date +%Y-%m)"

# 월이 바뀌었으면 잠금 해제 + 중지했던 컨테이너 재시작
if [ -n "$BLOCKED_MONTH" ] && [ "$BLOCKED_MONTH" != "$NOW_MONTH" ]; then
    started=""
    for c in $STOPPED; do
        docker start "$c" >/dev/null 2>&1 && started="$started $c"
    done
    save_state "" ""
    notify "트래픽 제한 해제" "새 달(${NOW_MONTH})이 시작되어 잠금을 해제했습니다. 재시작한 컨테이너:${started:- 없음}" 5
    BLOCKED_MONTH=""
fi


# 컨테이너별 누적 송신 바이트 샘플링: "이름 바이트" (호스트 네트워크 컨테이너는 제외)
# /proc/<pid>/net/dev 의 lo 를 뺀 TX 합계이므로 docker stats 보다 정확하다.
sample_container_tx() {
    local id name pid mode
    for id in $(docker ps -q 2>/dev/null); do
        mode="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$id" 2>/dev/null)"
        [ "$mode" = "host" ] && continue
        name="$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null)"; name="${name#/}"
        pid="$(docker inspect -f '{{.State.Pid}}' "$id" 2>/dev/null)"
        [ -r "/proc/${pid}/net/dev" ] || continue
        awk -v n="$name" -F'[: ]+' 'NR>2 && $2!="lo"{s+=$11} END{print n, s+0}' "/proc/${pid}/net/dev"
    done
}

TX_PREV_FILE="${STATE_DIR}/container_tx"
CUR_SAMPLE=""; DELTAS=""
if command -v docker >/dev/null 2>&1; then
    CUR_SAMPLE="$(sample_container_tx)"
    # 이전 샘플 대비 증가분 계산 (컨테이너 재시작으로 값이 줄면 현재값을 증가분으로 간주)
    if [ -f "$TX_PREV_FILE" ]; then
        DELTAS="$(awk 'NR==FNR{p[$1]=$2; next} {d=($2>=p[$1])?$2-p[$1]:$2; if(!($1 in p)) d=0; print $1, d}' "$TX_PREV_FILE" <(echo "$CUR_SAMPLE"))"
    fi
    echo "$CUR_SAMPLE" > "$TX_PREV_FILE"
fi

# 이번 달 송신 바이트 (vnstat 2.x JSON)
TX_BYTES="$(vnstat -i "$IFACE" --json m 2>/dev/null | jq -r --argjson y "$(date +%Y)" --argjson m "$((10#$(date +%m)))" \
    '[.interfaces[0].traffic.month[]? | select(.date.year==$y and .date.month==$m) | .tx] | add // 0')"
if ! [[ "$TX_BYTES" =~ ^[0-9]+$ ]]; then
    log "vnstat 데이터를 읽지 못했습니다 (iface=${IFACE}). 수집 시작 직후라면 정상일 수 있습니다."
    exit 0
fi
LIMIT_BYTES=$((LIMIT_TIB * 1099511627776))
log "iface=${IFACE} tx=${TX_BYTES} limit=${LIMIT_BYTES}"

[ "$TX_BYTES" -le "$LIMIT_BYTES" ] && exit 0

# ---- 한도 초과: 컨테이너 중지 ----
RUNNING="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
newly_stopped=""; not_found=""; auto_stopped=""; arr_found=""; arr_stopped=""
stop_container() { docker stop "$1" >/dev/null 2>&1; }

# 1) 지정 목록
for c in $CONTAINERS; do
    if grep -qx "$c" <<<"$RUNNING"; then
        stop_container "$c" && newly_stopped="$newly_stopped $c"
    else
        not_found="$not_found $c"
    fi
done

# 2) 자동 탐지: 증가분이 큰 순으로, 보호 목록/이미 처리한 컨테이너 제외
if [ "$AUTO_DETECT" = "true" ] && [ -n "$DELTAS" ]; then
    min_bytes=$((AUTO_MIN_MB * 1048576)); n=0
    while read -r name delta; do
        [ -z "$name" ] && continue
        [ "$n" -ge "$AUTO_MAX" ] && break
        [ "$delta" -lt "$min_bytes" ] && break
        grep -qwF -- "$name" <<<"$PROTECTED $newly_stopped" && continue
        # *arr 는 아래에서 별도 정책으로 처리
        for a in $ARR_NAMES; do [[ "$name" == *"$a"* ]] && continue 2; done
        if stop_container "$name"; then
            mb=$((delta / 1048576)); auto_stopped="$auto_stopped ${name}(${mb}MB)"
            newly_stopped="$newly_stopped $name"; n=$((n+1))
        fi
    done < <(sort -k2,2nr <<<"$DELTAS")
fi

# 3) *arr 스택 탐지 (이름 또는 이미지에 포함). 기본은 경고만, ARR_ACTION=stop 이면 중지
while read -r name image; do
    for a in $ARR_NAMES; do
        if [[ "${name,,}" == *"$a"* || "${image,,}" == *"$a"* ]]; then
            arr_found="$arr_found $name"
            if [ "$ARR_ACTION" = "stop" ] && grep -qwF -- "$name" <<<"$PROTECTED"; then :
            elif [ "$ARR_ACTION" = "stop" ] && stop_container "$name"; then
                arr_stopped="$arr_stopped $name"; newly_stopped="$newly_stopped $name"
            fi
            break
        fi
    done
done < <(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null)

ALL_STOPPED="$(echo "$STOPPED $newly_stopped" | xargs -n1 2>/dev/null | sort -u | xargs)"

# 알림: 최초 차단이거나 이번에 새로 중지한 컨테이너가 있을 때만
used_tib="$(awk -v b="$TX_BYTES" 'BEGIN{printf "%.2f", b/1099511627776}')"
if [ "$BLOCKED_MONTH" != "$NOW_MONTH" ] || [ -n "$newly_stopped" ]; then
    arr_msg=""
    if [ -n "$arr_found" ]; then
        if [ -n "$arr_stopped" ]; then arr_msg="
*arr 스택 감지 -> 컨테이너 중지:${arr_stopped}"
        else arr_msg="
*arr 스택 감지:${arr_found} -> 자동 다운로드 요청이 업로드를 유발할 수 있으니 점검하세요. (ARR_ACTION=stop 으로 자동 중지 가능)"
        fi
    fi
    notify "OCI 업로드 트래픽 ${LIMIT_TIB}TiB 도달" \
"이번 달 송신량 ${used_tib} TiB (한도 ${LIMIT_TIB} TiB, iface ${IFACE}) 초과.
중지한 컨테이너:${newly_stopped:- 없음}
자동 탐지로 중지(최근 송신량):${auto_stopped:- 없음}
실행 중이 아니거나 존재하지 않아 건너뜀:${not_found:- 없음}${arr_msg}" 8
fi
save_state "$NOW_MONTH" "$ALL_STOPPED"
exit 0