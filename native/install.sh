#!/usr/bin/env bash
# 네이티브(Ubuntu/Debian) 설치 스크립트: git clone 후 `sudo ./native/install.sh` (또는 `cd native && sudo ./install.sh`) 로 실행.
# 파일 점검, 권한 설정, 토큰 입력, systemd timer 등록, 최초 알림 테스트까지 수행한다.
set -euo pipefail

for _p in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
    case ":${PATH:-}:" in *":${_p}:"*) ;; *) PATH="${PATH:+${PATH}:}${_p}" ;; esac
done
export PATH
unset _p

[ "$(id -u)" -eq 0 ] || { echo "관리자 권한으로 실행하세요: sudo $0"; exit 1; }

NATIVE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${NATIVE_DIR}/.." && pwd)"
BIN="${ROOT_DIR}/common/check_traffic.sh"
ENV_FILE="${NATIVE_DIR}/.env"
LEGACY_ENV="${ROOT_DIR}/.env"

# ---- 제거 모드: sudo ./native/install.sh --uninstall ----
if [ "${1:-}" = "--uninstall" ]; then
    systemctl disable --now oci-traffic.timer >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/oci-traffic.service /etc/systemd/system/oci-traffic.timer
    systemctl daemon-reload >/dev/null 2>&1 || true
    echo "timer/service 를 제거했습니다. (native/.env 와 상태 폴더 /var/lib/oci-traffic 는 유지됩니다)"
    echo "상태까지 삭제하려면: sudo rm -rf /var/lib/oci-traffic"
    exit 0
fi

[ -f "$BIN" ] || { echo "핵심 스크립트를 찾을 수 없습니다: ${BIN}"; exit 1; }

# root 로 실행되는 스크립트·설치 폴더의 소유자가 root(uid 0) 가 아니면 경고한다.
root_owner="$(stat -c '%u' "$ROOT_DIR" 2>/dev/null || echo 0)"
bin_owner="$(stat -c '%u' "$BIN" 2>/dev/null || echo 0)"
if [ "$root_owner" != "0" ] || [ "$bin_owner" != "0" ]; then
    echo "경고: ${ROOT_DIR} 또는 ${BIN} 의 소유자가 root 가 아닙니다. (root 권한 systemd 로 실행되므로 /opt/oci-traffic-guard 처럼 root 소유 경로를 권장합니다)"
fi

echo "[1/5] 환경 확인 및 필수 패키지 설치 (vnstat, jq, curl, iproute2, ca-certificates)"
# Ubuntu/Debian 계열(apt)만 지원한다.
if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
fi
case " ${ID:-} ${ID_LIKE:-} " in
    *" ubuntu "*|*" debian "*) ;;
    *) echo "지원하지 않는 OS 입니다 (${PRETTY_NAME:-unknown}). Ubuntu/Debian 에서 실행하거나 Docker 방식을 사용하세요."; exit 1 ;;
esac
command -v apt-get >/dev/null || { echo "apt-get 을 찾을 수 없습니다."; exit 1; }
command -v systemctl >/dev/null && [ -d /run/systemd/system ] || { echo "systemd 환경이 아닙니다. Docker 방식을 사용하세요."; exit 1; }

# 명령 -> 패키지 매핑 (최소 설치 Debian 에는 ip/curl/jq/ca-certificates 가 없을 수 있다)
missing=""
for pair in vnstat:vnstat jq:jq curl:curl ip:iproute2 flock:util-linux; do
    command -v "${pair%%:*}" >/dev/null || missing="$missing ${pair##*:}"
done
dpkg -s ca-certificates >/dev/null 2>&1 || missing="$missing ca-certificates"
if [ -n "$missing" ]; then
    echo "  설치할 패키지:${missing}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq $missing
fi
# vnstat 2.x 필요 (JSON 출력). Ubuntu 18.04/Debian 10 의 1.x 는 지원하지 않는다.
vn_major="$(vnstat --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n1 | cut -d. -f1)"
[ "${vn_major:-0}" -ge 2 ] || { echo "vnstat 2.x 이상이 필요합니다. (현재: $(vnstat --version 2>&1 | head -n1)) 배포판을 업그레이드하거나 Docker 방식을 사용하세요."; exit 1; }
command -v docker >/dev/null || echo "  경고: docker 가 없어 컨테이너 중지는 건너뜁니다."

echo "[2/5] 스크립트 실행 권한 설정 (${BIN})"
chmod 755 "$BIN"

echo "[3/5] 설정(.env) 준비: ${ENV_FILE}"
if [ ! -f "$ENV_FILE" ]; then
    if [ -f "$LEGACY_ENV" ]; then
        echo "  기존 루트 .env 를 ${ENV_FILE} 로 복사합니다."
        (umask 077 && cp "$LEGACY_ENV" "$ENV_FILE")
    else
        (umask 077 && cp "${NATIVE_DIR}/.env.example" "$ENV_FILE")
    fi
fi
chmod 600 "$ENV_FILE"

# .env 값 읽기/쓰기 헬퍼 (sed 치환 취약점 없이 awk 로 안전하게 치환 + 권한 600 유지)
get_env() {
    local line val
    line="$(grep -E "^$1=" "$ENV_FILE" 2>/dev/null | head -n1 || true)"
    [ -n "$line" ] || return 0
    val="${line#*=}"
    val="${val%$'\r'}"
    if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then
        val="${val#\"}"; val="${val%\"}"
    elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then
        val="${val#\'}"; val="${val%\'}"
    fi
    printf '%s\n' "$val"
}
set_env() {
    local key="$1" val="$2" tmp
    if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
        echo "${key} 값에 줄바꿈 문자를 사용할 수 없습니다."; exit 1
    fi
    tmp="${ENV_FILE}.tmp.$$"
    (
        umask 077
        awk -v k="$key" -v v="$val" '
            BEGIN { replaced = 0 }
            index($0, k "=") == 1 { print k "=\"" v "\""; replaced = 1; next }
            { print }
            END { if (!replaced) print k "=\"" v "\"" }
        ' "$ENV_FILE" > "$tmp"
    ) && chmod 600 "$tmp" && mv -f "$tmp" "$ENV_FILE"
}

# Gotify URL 정규화: 비HTTP 스킴/공백/제어문자 차단 및 https://, /message 자동 보정
normalize_gotify_url() {
    local url="${1:-}"
    url="${url#"${url%%[![:space:]]*}"}"
    url="${url%"${url##*[![:space:]]}"}"
    [ -z "$url" ] && return 0
    if [[ "$url" =~ [[:space:][:cntrl:]] ]]; then
        return 1
    fi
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

# 비어 있는 필수값은 직접 입력받는다. $1 키, $2 안내문, $3 비밀 입력 여부
require_value() {
    local val; val="$(get_env "$1")"
    if [ "$1" = "GOTIFY_TOKEN" ]; then
        val="${GOTIFY_TOKEN:-$val}"
    elif [ "$1" = "GOTIFY_URL" ]; then
        val="${GOTIFY_URL:-$val}"
        # 예시 URL 이 그대로 남아 있으면 미설정으로 간주해 다시 입력받는다.
        case "$val" in
            *example.com*|*example.org*|*example.net*) val="" ;;
        esac
    fi
    if [ -z "$val" ]; then
        [ -t 0 ] || { echo "$1 가 비어 있고 대화형 입력이 불가합니다. ${ENV_FILE} 에 설정하세요."; exit 1; }
        if [ "${3:-}" = "secret" ]; then read -r -s -p "$2: " val; echo; else read -r -p "$2: " val; fi
        [ -n "$val" ] || { echo "$1 값이 비어 있습니다."; exit 1; }
    fi
    if [ "$1" = "GOTIFY_URL" ]; then
        if ! val="$(normalize_gotify_url "$val")" || [ -z "$val" ]; then
            echo "유효하지 않은 GOTIFY_URL 입니다. (http:// 또는 https:// 주소만 허용됩니다)"
            exit 1
        fi
    fi
    set_env "$1" "$val"
}
require_value GOTIFY_URL "Gotify 서버 주소 (예: https://noti.example.com)"
require_value CONTAINERS "중지할 컨테이너 이름 (공백 구분)"
require_value GOTIFY_TOKEN "Gotify 토큰" secret

echo "[4/5] vnstat 인터페이스 등록 및 systemd timer 설정"
# 감시 인터페이스 결정: native/.env 의 IFACE > 자동 감지(후보가 여러 개면 선택)
DEFAULT_IF="$(ip -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
IFACE="$(get_env IFACE)"
if [ -z "$IFACE" ]; then
    # 후보: 가상 인터페이스(docker0, br-*, veth*, tailscale*, lo 등)를 제외한 실제 인터페이스 + 기본 라우트 인터페이스
    CANDS=("$DEFAULT_IF")
    for n in $(ip -o link show up | awk -F': ' '{print $2}' | cut -d@ -f1); do
        [ -e "/sys/devices/virtual/net/$n" ] && continue
        [ "$n" = "$DEFAULT_IF" ] && continue
        CANDS+=("$n")
    done
    # 빈 요소 제거
    CANDS=($(printf '%s\n' "${CANDS[@]}" | awk 'NF'))
    [ "${#CANDS[@]}" -gt 0 ] || { echo "사용 가능한 인터페이스를 찾지 못했습니다. ${ENV_FILE} 의 IFACE 에 직접 지정하세요."; exit 1; }
    if [ "${#CANDS[@]}" -eq 1 ] || [ ! -t 0 ]; then
        IFACE="${CANDS[0]}"
    else
        echo "  감시할 네트워크 인터페이스 후보 (송신 누적 / IPv4):"
        for idx in "${!CANDS[@]}"; do
            n="${CANDS[$idx]}"
            tx="$(cat "/sys/class/net/$n/statistics/tx_bytes" 2>/dev/null || echo 0)"
            ipv4="$(ip -4 -o addr show dev "$n" | awk '{print $4}' | head -n1)"
            mark=""; [ "$n" = "$DEFAULT_IF" ] && mark=" (기본 라우트)"
            printf '   %d) %s%s  tx=%s  ip=%s\n' "$((idx+1))" "$n" "$mark" "$(numfmt --to=iec "$tx" 2>/dev/null || echo "$tx")" "${ipv4:--}"
        done
        while :; do
            read -r -p "  번호 선택 [1]: " sel; sel="${sel:-1}"
            if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le "${#CANDS[@]}" ]; then
                IFACE="${CANDS[$((sel-1))]}"; break
            fi
            echo "  1-${#CANDS[@]} 사이의 번호를 입력하세요."
        done
    fi
    set_env IFACE "$IFACE"
fi
[[ "$IFACE" =~ ^[a-zA-Z0-9][a-zA-Z0-9._:@-]*$ ]] || { echo "유효하지 않은 IFACE 이름입니다: '${IFACE}'"; exit 1; }
echo "  감시 인터페이스: $IFACE (${ENV_FILE} 에 저장됨)"
vnstat --add -i "$IFACE" >/dev/null 2>&1 || vnstat -u -i "$IFACE" >/dev/null 2>&1 || true
systemctl enable --now vnstat >/dev/null 2>&1 || true

cat > /etc/systemd/system/oci-traffic.service <<EOF
[Unit]
Description=OCI outbound traffic check
After=network-online.target vnstat.service
Wants=vnstat.service

[Service]
Type=oneshot
WorkingDirectory=${ROOT_DIR}
Environment=OCI_TRAFFIC_ENV=${ENV_FILE}
UMask=0077
NoNewPrivileges=yes
ExecStart=${BIN}
EOF
cat > /etc/systemd/system/oci-traffic.timer <<'EOF'
[Unit]
Description=Run OCI traffic check every 5 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=5min

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now oci-traffic.timer

echo "[5/5] 알림 테스트"
if OCI_TRAFFIC_ENV="$ENV_FILE" "$BIN" --test; then
    echo "완료: 테스트 알림을 전송했습니다. 로그: journalctl -u oci-traffic.service"
else
    echo "알림 테스트 실패: ${ENV_FILE} 의 토큰/URL 을 확인하세요."; exit 1
fi
