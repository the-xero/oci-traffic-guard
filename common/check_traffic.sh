#!/usr/bin/env bash
# OCI 아웃바운드 트래픽 감시 스크립트.
# 월간 송신(tx) 트래픽이 LIMIT_TIB 를 초과하면 다운로더 컨테이너를 중지하고 Gotify 로 알린다.
# 월이 바뀌면 잠금을 해제하고, 이 스크립트가 중지했던 컨테이너만 재시작한다.
# 사용법: check_traffic.sh [--test|--status]
#   --test: 설정·현재 사용량 요약 알림 전송 테스트
#   --status: 현재 사용량 요약 알림 즉시 전송
# 실행 환경: 네이티브(Ubuntu/Debian, systemd timer) 또는 Docker 컨테이너(docker/entrypoint.sh 루프)
#   - 네이티브: native/.env (또는 루트 .env) 를 안전한 KV 파서로 읽는다.
#   - Docker : .env 파일 없이 컨테이너 환경변수(--env-file/env_file)를 그대로 사용한다.
set -uo pipefail

for _p in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
    case ":${PATH:-}:" in *":${_p}:"*) ;; *) PATH="${PATH:+${PATH}:}${_p}" ;; esac
done
export PATH
unset _p

# .env 는 native/.env 를 우선 탐색하고, 없으면 하위 호환을 위해 저장소 루트 .env 를 확인한다.
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
if [ -n "${OCI_TRAFFIC_ENV:-}" ]; then
    ENV_FILE="$OCI_TRAFFIC_ENV"
elif [ -f "${ROOT_DIR}/native/.env" ]; then
    ENV_FILE="${ROOT_DIR}/native/.env"
else
    ENV_FILE="${ROOT_DIR}/.env"
fi
STATE_DIR="${OCI_TRAFFIC_STATE_DIR:-/var/lib/oci-traffic}"
STATE_FILE="${STATE_DIR}/state"
DOCKER_SOCK="${DOCKER_SOCK:-/var/run/docker.sock}"

# 설정 기본값: 이미 환경변수로 주입된 값(Docker)을 덮어쓰지 않도록 ${VAR:-기본값} 형태로 둔다.
# (.env 필수: CONTAINERS, GOTIFY_URL, GOTIFY_TOKEN)
IFACE="${IFACE:-}"
LIMIT_TIB="${LIMIT_TIB:-9}"
CONTAINERS="${CONTAINERS:-}"
GOTIFY_URL="${GOTIFY_URL:-}"
GOTIFY_TOKEN="${GOTIFY_TOKEN:-}"
# 선택 설정 (.env 에서 덮어씀)
PROTECTED="${PROTECTED:-}"                 # 자동 탐지 시 절대 중지하지 않을 컨테이너
AUTO_DETECT="${AUTO_DETECT:-true}"         # 한도 초과 시 업로드 많은 컨테이너 자동 탐지
AUTO_MIN_MB="${AUTO_MIN_MB:-500}"          # 점검 주기 동안 이 값(MB) 이상 송신한 컨테이너만 대상
AUTO_MAX="${AUTO_MAX:-3}"                  # 1회 점검당 자동 중지 최대 개수
ARR_NAMES="${ARR_NAMES:-sonarr radarr lidarr readarr prowlarr bazarr whisparr}"
ARR_ACTION="${ARR_ACTION:-warn}"           # warn: 경고만 / stop: *arr 컨테이너 중지
DAILY_REPORT_HOUR="${DAILY_REPORT_HOUR-09}" # 자동 실행 시 일일 요약 알림 시각 (0-23, 비우면 끔)
HOST_NAME="${HOST_NAME:-}"                 # 알림 제목의 호스트명 (비우면 hostname)
SELF_CONTAINER="${SELF_CONTAINER:-oci-traffic-guard}"  # Docker 로 실행 중인 이 도구 자신 (항상 보호)
SAMPLE_METHOD="${SAMPLE_METHOD:-auto}"     # 컨테이너 송신량 수집: auto / proc / api

# 쉘 변수 값 양끝의 따옴표 1쌍을 제거한다. (docker run --env-file 은 따옴표를 그대로 전달함)
strip_quotes() {
    local v="${1:-}"
    if [[ "$v" == \"*\" && ${#v} -ge 2 ]]; then
        v="${v#\"}"; v="${v%\"}"
    elif [[ "$v" == \'*\' && ${#v} -ge 2 ]]; then
        v="${v#\'}"; v="${v%\'}"
    fi
    printf '%s' "$v"
}

# 목록(공백 구분)에 이름이 정확히 포함되는지 확인한다. (부분 일치 방지)
# $1 찾을 이름, $2 목록
in_list() {
    local item
    for item in $2; do [ "$item" = "$1" ] && return 0; done
    return 1
}

# source(.) 대신 사용하는 안전한 KEY=VALUE 파서: 셸 명령 확장·임의 실행을 차단한다.
# $1 파일 경로, $2 모드(env|state)
load_kv_file() {
    local file="$1" mode="$2" allowed line key val
    [ -r "$file" ] || return 0
    if [ "$mode" = "env" ]; then
        allowed="IFACE LIMIT_TIB CONTAINERS GOTIFY_URL GOTIFY_TOKEN PROTECTED AUTO_DETECT AUTO_MIN_MB AUTO_MAX ARR_NAMES ARR_ACTION DAILY_REPORT_HOUR HOST_NAME SELF_CONTAINER SAMPLE_METHOD"
    else
        allowed="BLOCKED_MONTH STOPPED LAST_REPORT_DATE"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -z "$line" ] && continue
        [[ "$line" == \#* ]] && continue
        if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2]}"
            in_list "$key" "$allowed" || continue
            val="${val#"${val%%[![:space:]]*}"}"
            val="${val%"${val##*[![:space:]]}"}"
            val="$(strip_quotes "$val")"
            printf -v "$key" '%s' "$val"
        fi
    done < "$file"
}

# Gotify URL 정규화: 비HTTP 스킴/공백/제어문자를 거부하고 https:// 및 /message 를 보정한다.
normalize_gotify_url() {
    local url="${1:-}"
    url="${url#"${url%%[![:space:]]*}"}"
    url="${url%"${url##*[![:space:]]}"}"
    [ -z "$url" ] && return 0
    # 공백이나 제어문자 포함 시 거부
    if [[ "$url" =~ [[:space:][:cntrl:]] ]]; then
        return 1
    fi
    # 명시된 스킴이 http/https 가 아니면 거부 (file:// 등 차단)
    if [[ "$url" =~ ^[a-zA-Z][a-zA-Z0-9+.-]*:// ]] && [[ ! "$url" =~ ^https?:// ]]; then
        return 1
    fi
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
    local final="${base}${query}"
    [[ "$final" =~ ^https?://[^[:space:]]+$ ]] || return 1
    printf '%s\n' "$final"
}

# 인터페이스 이름 유효성 검증 (경로 순회 및 '-' 옵션 인젝션 차단)
validate_iface() {
    local iface="${1:-}"
    [[ "$iface" =~ ^[a-zA-Z0-9][a-zA-Z0-9._:@-]*$ ]]
}

if [ -f "$ENV_FILE" ]; then
    load_kv_file "$ENV_FILE" env
elif [ -z "${GOTIFY_URL:-}" ]; then
    echo "설정이 없습니다: ${ENV_FILE} 파일도 없고 GOTIFY_URL 환경변수도 없습니다. (네이티브: native/install.sh 실행 / Docker: --env-file 지정)"
    exit 2
fi
for _v in IFACE LIMIT_TIB CONTAINERS GOTIFY_URL GOTIFY_TOKEN PROTECTED AUTO_DETECT AUTO_MIN_MB AUTO_MAX \
          ARR_NAMES ARR_ACTION DAILY_REPORT_HOUR HOST_NAME SELF_CONTAINER SAMPLE_METHOD; do
    printf -v "$_v" '%s' "$(strip_quotes "${!_v}")"
done
unset _v

if [ -n "$GOTIFY_URL" ]; then
    if ! GOTIFY_URL="$(normalize_gotify_url "$GOTIFY_URL")"; then
        echo "유효하지 않은 GOTIFY_URL 입니다. (http:// 또는 https:// 주소만 허용됩니다)"
        exit 2
    fi
fi
if [ -z "$GOTIFY_URL" ] || [ -z "$CONTAINERS" ]; then echo "GOTIFY_URL, CONTAINERS 를 .env(또는 환경변수)에 설정하세요."; exit 2; fi
if [ -n "$IFACE" ] && ! validate_iface "$IFACE"; then
    echo "유효하지 않은 IFACE 이름입니다: '${IFACE}'"
    exit 2
fi

# 숫자 설정 검증: 비정상 값이면 산술 연산 오류로 오동작하므로 시작 시 거부한다.
for _v in LIMIT_TIB AUTO_MIN_MB AUTO_MAX; do
    [[ "${!_v}" =~ ^[0-9]+$ ]] || { echo "${_v} 는 0 이상의 정수여야 합니다. (현재: '${!_v}')"; exit 2; }
done
unset _v
[ "$LIMIT_TIB" -gt 0 ] || { echo "LIMIT_TIB 는 1 이상이어야 합니다."; exit 2; }

# 알림 제목용 호스트명: HOST_NAME > hostname > /etc/hostname (최소 Debian 에는 hostname 명령이 없을 수 있음)
HOST="${HOST_NAME:-$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null || echo unknown)}"

log() { echo "[$(date '+%F %T')] $*"; }

# 바이트를 읽기 쉬운 IEC 단위(MiB/GiB/TiB)로 변환한다.
format_bytes() {
    awk -v b="${1:-0}" 'BEGIN{
        if (b < 1073741824) printf "%.2f MiB", b/1048576;
        else if (b < 1099511627776) printf "%.2f GiB", b/1073741824;
        else printf "%.2f TiB", b/1099511627776;
    }'
}

# 한도 대비 사용률(%)을 소수점 첫째 자리까지 계산한다.
calc_pct() {
    awk -v t="${1:-0}" -v l="${2:-0}" 'BEGIN{
        if (l <= 0) printf "0.0";
        else printf "%.1f", (t*100)/l;
    }'
}

# 기본 라우트 네트워크 인터페이스를 탐지한다.
detect_iface() {
    ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
}

# 이 도구가 중복 실행되지 않도록 잠근다. (systemd timer 지연·수동 실행과 겹침 방지)
acquire_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    chmod 700 "$STATE_DIR" 2>/dev/null || true
    exec 9>"${STATE_DIR}/lock"
    flock -n 9 || { log "이미 다른 점검이 실행 중이라 건너뜁니다."; exit 0; }
}

# state 파일을 안전한 권한(600)과 원자적 교체로 저장한다.
sanitize_state_val() {
    local v="${1:-}"
    v="${v//$'\r'/}"
    v="${v//$'\n'/}"
    v="${v//\"/}"
    printf '%s' "$v"
}
save_state() {
    local bm st lr tmp
    bm="$(sanitize_state_val "${1:-}")"
    st="$(sanitize_state_val "${2:-}")"
    lr="$(sanitize_state_val "${3:-}")"
    tmp="${STATE_FILE}.tmp.$$"
    (
        umask 077
        printf 'BLOCKED_MONTH="%s"\nSTOPPED="%s"\nLAST_REPORT_DATE="%s"\n' "$bm" "$st" "$lr" > "$tmp"
    ) && chmod 600 "$tmp" 2>/dev/null && mv -f "$tmp" "$STATE_FILE"
}

# vnstat 2.x JSON 에서 이번 달 누적 송신 바이트를 조회한다.
get_monthly_tx_bytes() {
    local iface="${1:-}" val
    [ -n "$iface" ] || return 0
    validate_iface "$iface" || return 0
    val="$(vnstat -i "$iface" --json m 2>/dev/null | jq -r --argjson y "$(date +%Y)" --argjson m "$((10#$(date +%m)))" \
        '[.interfaces[0].traffic.month[]? | select(.date.year==$y and .date.month==$m) | .tx] | add // 0' 2>/dev/null || true)"
    if [[ "$val" =~ ^[0-9]+$ ]]; then
        printf '%s\n' "$val"
    fi
}

# 현재 사용량 요약 블록 문자열을 생성한다.
build_usage_summary() {
    local now_month="$1" iface="$2" tx_bytes="$3" limit_bytes="$4" blocked_month="$5" stopped="$6"
    local limit_fmt status_text tx_fmt pct rem_bytes rem_fmt over_bytes over_fmt
    limit_fmt="$(format_bytes "$limit_bytes")"
    if [ "$blocked_month" = "$now_month" ]; then
        status_text="한도 초과 (차단 중)"
    else
        status_text="정상 감시 중"
    fi
    if [[ "$tx_bytes" =~ ^[0-9]+$ ]]; then
        tx_fmt="$(format_bytes "$tx_bytes")"
        pct="$(calc_pct "$tx_bytes" "$limit_bytes")"
        if [ "$tx_bytes" -gt "$limit_bytes" ]; then
            over_bytes=$((tx_bytes - limit_bytes))
            over_fmt="$(format_bytes "$over_bytes")"
            rem_fmt="0.00 MiB (초과 ${over_fmt})"
            status_text="한도 초과 (차단 중)"
        else
            rem_bytes=$((limit_bytes - tx_bytes))
            rem_fmt="$(format_bytes "$rem_bytes")"
        fi
        printf '%s\n' \
            "- 기준 월: ${now_month}" \
            "- 인터페이스: ${iface:-미감지}" \
            "- 이번 달 송신량: ${tx_fmt} / ${limit_fmt} (${pct}%)" \
            "- 잔여량: ${rem_fmt}" \
            "- 상태: ${status_text}"
    else
        printf '%s\n' \
            "- 기준 월: ${now_month}" \
            "- 인터페이스: ${iface:-미감지}" \
            "- 이번 달 송신량: 수집 중 (vnstat 데이터 없음)" \
            "- 월간 송신 한도: ${limit_fmt}" \
            "- 상태: ${status_text}"
    fi
    if [ -n "$stopped" ]; then
        printf '%s\n' "- 중지된 컨테이너: ${stopped}"
    fi
}

# Gotify 전송: 제목은 항상 "[호스트네임] 제목"
# 보안: X-Gotify-Key 헤더를 stdin(-K -)으로 전달해 프로세스 목록(ps)에 토큰이 노출되지 않게 한다.
# $1 제목, $2 본문, $3 우선순위
notify() {
    local title="[${HOST}] $1" message="$2" priority="${3:-5}"
    if [ -z "$GOTIFY_TOKEN" ]; then
        log "GOTIFY_TOKEN 이 설정되지 않아 알림을 보낼 수 없습니다."
        return 1
    fi
    if [[ "$GOTIFY_TOKEN" == *$'\n'* || "$GOTIFY_TOKEN" == *$'\r'* ]]; then
        log "GOTIFY_TOKEN 에 유효하지 않은 줄바꿈 문자가 포함되어 있습니다."
        return 1
    fi
    local payload esc_token
    payload="$(jq -n --arg t "$title" --arg m "$message" --arg p "$priority" \
        '{title: $t, message: $m, priority: ($p | tonumber)}')"
    esc_token="${GOTIFY_TOKEN//\\/\\\\}"
    esc_token="${esc_token//\"/\\\"}"
    if ! printf 'header = "X-Gotify-Key: %s"\n' "$esc_token" | \
        curl -fsS --max-time 15 --proto =http,https -X POST "$GOTIFY_URL" \
            -K - \
            -H "Content-Type: application/json" \
            --data "$payload" >/dev/null; then
        log "Gotify 전송 실패 (URL=${GOTIFY_URL}, URL/토큰 확인 필요)"
        return 1
    fi
}

if [ "${1:-}" = "--test" ]; then
    NOW_MONTH="$(date +%Y-%m)"
    LIMIT_BYTES=$((LIMIT_TIB * 1099511627776))
    BLOCKED_MONTH=""; STOPPED=""; LAST_REPORT_DATE=""
    load_kv_file "$STATE_FILE" state
    if [ -n "$IFACE" ]; then
        test_iface="$IFACE"
        query_iface="$IFACE"
    else
        detected_iface="$(detect_iface)"
        if [ -n "$detected_iface" ] && ! validate_iface "$detected_iface"; then
            detected_iface=""
        fi
        query_iface="$detected_iface"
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
    if [[ "$DAILY_REPORT_HOUR" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$DAILY_REPORT_HOUR))" -ge 0 ] && [ "$((10#$DAILY_REPORT_HOUR))" -le 23 ]; then
        daily_info="매일 ${DAILY_REPORT_HOUR}시 이후 1회"
    elif [ -n "$DAILY_REPORT_HOUR" ]; then
        daily_info="비활성 (잘못된 값: ${DAILY_REPORT_HOUR})"
    else
        daily_info="비활성"
    fi
    test_tx_bytes="$(get_monthly_tx_bytes "$query_iface")"
    usage_summary="$(build_usage_summary "$NOW_MONTH" "$test_iface" "$test_tx_bytes" "$LIMIT_BYTES" "$BLOCKED_MONTH" "$STOPPED")"
    test_msg="알림 전송 테스트입니다.

[기본 설정]
- 호스트: ${HOST}
- 인터페이스: ${test_iface}
- 월간 송신 한도: $(format_bytes "$LIMIT_BYTES")
- 중지 대상 컨테이너: ${CONTAINERS}
- 자동 탐지: ${auto_info}
- 보호 컨테이너: ${PROTECTED:-없음}
- *arr 감지 동작: ${arr_info}
- 일일 요약 알림: ${daily_info}
- Gotify URL: ${GOTIFY_URL}

[현재 사용량]
${usage_summary}"
    notify "트래픽 감시 테스트" "$test_msg" 5
    exit $?
fi

FORCE_REPORT="false"
[ "${1:-}" = "--status" ] && FORCE_REPORT="true"
IS_MANUAL="false"
# 터미널 직접 실행(systemd 실행 제외) 또는 --status 지정 시 수동 실행으로 간주
if [ "$FORCE_REPORT" = "true" ] || { [ -t 1 ] && [ -z "${INVOCATION_ID:-}" ] && [ -z "${OCI_TRAFFIC_AUTO:-}" ]; }; then
    IS_MANUAL="true"
fi

# 인터페이스 자동 감지: 기본 라우트의 dev
if [ -z "$IFACE" ]; then
    IFACE="$(detect_iface)"
fi
[ -z "$IFACE" ] && { log "네트워크 인터페이스를 감지하지 못했습니다."; exit 2; }
validate_iface "$IFACE" || { log "감지된 인터페이스 이름이 유효하지 않습니다: '${IFACE}'"; exit 2; }

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR" 2>/dev/null || true
acquire_lock
BLOCKED_MONTH=""; STOPPED=""; LAST_REPORT_DATE=""
load_kv_file "$STATE_FILE" state

NOW_MONTH="$(date +%Y-%m)"

# 월이 바뀌었으면 잠금 해제 + 중지했던 컨테이너 재시작
if [ -n "$BLOCKED_MONTH" ] && [ "$BLOCKED_MONTH" != "$NOW_MONTH" ]; then
    started=""
    for c in $STOPPED; do
        docker start -- "$c" >/dev/null 2>&1 && started="$started $c"
    done
    BLOCKED_MONTH=""
    STOPPED=""
    save_state "" "" "$LAST_REPORT_DATE"
    notify "트래픽 제한 해제" "새 달(${NOW_MONTH})이 시작되어 잠금을 해제했습니다. 재시작한 컨테이너:${started:- 없음}" 5
fi


# 컨테이너 누적 송신 바이트 조회 (방식 1): /proc/<pid>/net/dev 의 lo 를 뺀 TX 합계.
# 선행 공백 유무에 관계없이 인터페이스 이름과 TX 바이트(10번째 필드)를 정확히 파싱한다.
tx_via_proc() {
    local pid="$1"
    [ -r "/proc/${pid}/net/dev" ] || return 1
    awk 'NR>2 { sub(/^[ \t]+/, ""); split($0, a, /[: \t]+/); if (a[1] != "lo") s += a[10] } END { print s+0 }' "/proc/${pid}/net/dev"
}

# 컨테이너 누적 송신 바이트 조회 (방식 2): Docker Engine API stats (일반 Docker 컨테이너 내부에서 사용)
tx_via_api() {
    local id="$1" val
    [ -S "$DOCKER_SOCK" ] || return 1
    val="$(curl -fsS --max-time 10 --unix-socket "$DOCKER_SOCK" \
        "http://localhost/containers/${id}/stats?stream=false&one-shot=true" 2>/dev/null \
        | jq -r '[.networks[]?.tx_bytes] | add // 0' 2>/dev/null)"
    [[ "$val" =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$val"
}

# 방식 선택: auto 는 Docker 컨테이너 내부(/.dockerenv)이면 api, 아니면 proc 을 우선 사용한다.
# (컨테이너 안에서 pid: host 없이 /proc/<호스트 pid> 를 읽으면 엉뚱한 프로세스를 가리키므로 api 사용)
prefer_proc_sampling() {
    case "$SAMPLE_METHOD" in
        proc) return 0 ;;
        api) return 1 ;;
    esac
    [ -f /.dockerenv ] && [ -z "${OCI_PID_HOST:-}" ] && return 1
    return 0
}

# 컨테이너별 누적 송신 바이트 샘플링: "이름 바이트" (호스트 네트워크 컨테이너는 제외)
sample_container_tx() {
    local id name pid mode bytes
    for id in $(docker ps -q 2>/dev/null); do
        mode="$(docker inspect -f '{{.HostConfig.NetworkMode}}' -- "$id" 2>/dev/null)"
        [ "$mode" = "host" ] && continue
        name="$(docker inspect -f '{{.Name}}' -- "$id" 2>/dev/null)"; name="${name#/}"
        pid="$(docker inspect -f '{{.State.Pid}}' -- "$id" 2>/dev/null)"
        bytes=""
        if prefer_proc_sampling; then
            bytes="$(tx_via_proc "$pid")" || bytes="$(tx_via_api "$id")" || bytes=""
        else
            bytes="$(tx_via_api "$id")" || bytes=""
        fi
        [[ "$bytes" =~ ^[0-9]+$ ]] || continue
        printf '%s %s\n' "$name" "$bytes"
    done
}

TX_PREV_FILE="${STATE_DIR}/container_tx"
CUR_SAMPLE=""; DELTAS=""
if command -v docker >/dev/null 2>&1; then
    CUR_SAMPLE="$(sample_container_tx)"
    # 이전 샘플 대비 증가분 계산 (컨테이너 재시작으로 값이 줄면 현재값을 증가분으로 간주)
    if [ -s "$TX_PREV_FILE" ]; then
        DELTAS="$(awk 'NR==FNR{p[$1]=$2; next} {d=($2>=p[$1])?$2-p[$1]:$2; if(!($1 in p)) d=0; print $1, d}' "$TX_PREV_FILE" <(echo "$CUR_SAMPLE"))"
    fi
    (umask 077 && printf '%s\n' "$CUR_SAMPLE" > "$TX_PREV_FILE")
fi

# 이번 달 송신 바이트 (vnstat 2.x JSON)
TX_BYTES="$(get_monthly_tx_bytes "$IFACE")"
if [ -z "$TX_BYTES" ]; then
    log "vnstat 데이터를 읽지 못했습니다 (iface=${IFACE}). 수집 시작 직후라면 정상일 수 있습니다."
    exit 0
fi
LIMIT_BYTES=$((LIMIT_TIB * 1099511627776))
TX_FMT="$(format_bytes "$TX_BYTES")"
LIMIT_FMT="$(format_bytes "$LIMIT_BYTES")"
USAGE_PCT="$(calc_pct "$TX_BYTES" "$LIMIT_BYTES")"
log "iface=${IFACE} tx=${TX_FMT} limit=${LIMIT_FMT} (${USAGE_PCT}%)"

SENT_ALERT="false"
if [ "$TX_BYTES" -gt "$LIMIT_BYTES" ]; then
    # ---- 한도 초과: 컨테이너 중지 ----
    RUNNING="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
    newly_stopped=""; not_found=""; auto_stopped=""; arr_found=""; arr_stopped=""
    stop_container() { docker stop -- "$1" >/dev/null 2>&1; }

    # 1) 지정 목록
    for c in $CONTAINERS; do
        # 이 도구 자신은 목록에 실수로 있어도 중지하지 않는다.
        [ "$c" = "$SELF_CONTAINER" ] && continue
        if grep -qxF -- "$c" <<<"$RUNNING"; then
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
            [[ "$delta" =~ ^[0-9]+$ ]] || continue
            [ "$n" -ge "$AUTO_MAX" ] && break
            [ "$delta" -lt "$min_bytes" ] && break
            in_list "$name" "$PROTECTED $SELF_CONTAINER $newly_stopped" && continue
            # *arr 는 아래에서 별도 정책으로 처리
            for a in $ARR_NAMES; do [[ "${name,,}" == *"$a"* ]] && continue 2; done
            if stop_container "$name"; then
                delta_fmt="$(format_bytes "$delta")"
                auto_stopped="$auto_stopped ${name}(${delta_fmt})"
                newly_stopped="$newly_stopped $name"; n=$((n+1))
            fi
        done < <(sort -k2,2nr <<<"$DELTAS")
    fi

    # 3) *arr 스택 탐지 (이름 또는 이미지에 포함). 기본은 경고만, ARR_ACTION=stop 이면 중지
    while read -r name image; do
        for a in $ARR_NAMES; do
            if [[ "${name,,}" == *"$a"* || "${image,,}" == *"$a"* ]]; then
                arr_found="$arr_found $name"
                if [ "$ARR_ACTION" = "stop" ] && in_list "$name" "$PROTECTED $SELF_CONTAINER"; then :
                elif [ "$ARR_ACTION" = "stop" ] && stop_container "$name"; then
                    arr_stopped="$arr_stopped $name"; newly_stopped="$newly_stopped $name"
                fi
                break
            fi
        done
    done < <(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null)

    ALL_STOPPED="$(echo "$STOPPED $newly_stopped" | xargs -n1 2>/dev/null | sort -u | xargs)"

    # 알림: 최초 차단이거나 이번에 새로 중지한 컨테이너가 있을 때만
    if [ "$BLOCKED_MONTH" != "$NOW_MONTH" ] || [ -n "$newly_stopped" ]; then
        arr_msg=""
        if [ -n "$arr_found" ]; then
            if [ -n "$arr_stopped" ]; then arr_msg="
*arr 스택 감지 -> 컨테이너 중지:${arr_stopped}"
            else arr_msg="
*arr 스택 감지:${arr_found} -> 자동 다운로드 요청이 업로드를 유발할 수 있으니 점검하세요. (ARR_ACTION=stop 으로 자동 중지 가능)"
            fi
        fi
        if notify "OCI 업로드 트래픽 ${LIMIT_TIB}TiB 도달" \
"이번 달 송신량 ${TX_FMT} / 한도 ${LIMIT_FMT} (${USAGE_PCT}%, iface ${IFACE}) 초과.
중지한 컨테이너:${newly_stopped:- 없음}
자동 탐지로 중지(최근 송신량):${auto_stopped:- 없음}
실행 중이 아니거나 존재하지 않아 건너뜀:${not_found:- 없음}${arr_msg}" 8; then
            SENT_ALERT="true"
        fi
    fi
    BLOCKED_MONTH="$NOW_MONTH"
    STOPPED="$ALL_STOPPED"
    save_state "$BLOCKED_MONTH" "$STOPPED" "$LAST_REPORT_DATE"
fi

# ---- 현재 사용량 요약 알림 (수동 실행은 즉시, 자동 실행은 DAILY_REPORT_HOUR 이후 1일 1회) ----
NOW_DATE="$(date +%Y-%m-%d)"
NOW_HOUR="$((10#$(date +%H)))"
usage_summary="$(build_usage_summary "$NOW_MONTH" "$IFACE" "$TX_BYTES" "$LIMIT_BYTES" "$BLOCKED_MONTH" "$STOPPED")"

if [ "$IS_MANUAL" = "true" ]; then
    if [ "$SENT_ALERT" = "false" ]; then
        notify "트래픽 사용량 현황" "[현재 사용량]"$'\n'"${usage_summary}" 5
    fi
elif [[ "$DAILY_REPORT_HOUR" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$DAILY_REPORT_HOUR))" -ge 0 ] && [ "$((10#$DAILY_REPORT_HOUR))" -le 23 ]; then
    if [ "$LAST_REPORT_DATE" != "$NOW_DATE" ] && [ "$NOW_HOUR" -ge "$((10#$DAILY_REPORT_HOUR))" ]; then
        if [ "$SENT_ALERT" = "true" ]; then
            LAST_REPORT_DATE="$NOW_DATE"
            save_state "$BLOCKED_MONTH" "$STOPPED" "$LAST_REPORT_DATE"
        elif notify "일일 트래픽 사용량 요약" "[현재 사용량]"$'\n'"${usage_summary}" 3; then
            LAST_REPORT_DATE="$NOW_DATE"
            save_state "$BLOCKED_MONTH" "$STOPPED" "$LAST_REPORT_DATE"
        fi
    fi
fi
exit 0
