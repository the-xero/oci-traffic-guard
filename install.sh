#!/usr/bin/env bash
# 설치 스크립트: git clone 후 `sudo ./install.sh` 로 실행.
# 파일 설치, 권한 설정, 토큰 입력, systemd timer 등록, 최초 알림 테스트까지 수행한다.
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "관리자 권한으로 실행하세요: sudo $0"; exit 1; }

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SRC_DIR}/.env"

echo "[1/5] 필수 패키지 확인 (vnstat, jq, curl)"
missing=""
for p in vnstat jq curl; do command -v "$p" >/dev/null || missing="$missing $p"; done
if [ -n "$missing" ]; then
    apt-get update -qq && apt-get install -y -qq $missing
fi
command -v docker >/dev/null || echo "  경고: docker 가 없어 컨테이너 중지는 건너뜁니다."

echo "[2/5] 스크립트 실행 권한 설정 (저장소의 스크립트를 그대로 사용)"
chmod 755 "${SRC_DIR}/check_traffic.sh"
BIN="${SRC_DIR}/check_traffic.sh"

echo "[3/5] 설정(.env) 준비: ${ENV_FILE}"
[ -f "$ENV_FILE" ] || cp "${SRC_DIR}/.env.example" "$ENV_FILE"
chmod 600 "$ENV_FILE"

# .env 값 읽기/쓰기 헬퍼
get_env() { grep -E "^$1=" "$ENV_FILE" | head -n1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//' || true; }
set_env() {
    local esc; esc="$(printf '%s' "$2" | sed -e 's/[\/&|]/\\&/g')"
    if grep -qE "^$1=" "$ENV_FILE"; then sed -i "s|^$1=.*|$1=\"${esc}\"|" "$ENV_FILE"
    else echo "$1=\"$2\"" >> "$ENV_FILE"; fi
}
# 비어 있는 필수값은 직접 입력받는다. $1 키, $2 안내문, $3 비밀 입력 여부
require_value() {
    local val; val="$(get_env "$1")"
    [ "$1" = "GOTIFY_TOKEN" ] && val="${GOTIFY_TOKEN:-$val}"
    if [ -z "$val" ]; then
        [ -t 0 ] || { echo "$1 가 비어 있고 대화형 입력이 불가합니다. ${ENV_FILE} 에 설정하세요."; exit 1; }
        if [ "${3:-}" = "secret" ]; then read -r -s -p "$2: " val; echo; else read -r -p "$2: " val; fi
        [ -n "$val" ] || { echo "$1 값이 비어 있습니다."; exit 1; }
    fi
    set_env "$1" "$val"
}
require_value GOTIFY_URL "Gotify URL (예: https://gotify.example.com/message)"
require_value CONTAINERS "중지할 컨테이너 이름 (공백 구분)"
require_value GOTIFY_TOKEN "Gotify 토큰" secret
echo "[4/5] vnstat 인터페이스 등록 및 systemd timer 설정"
IFACE="$(ip -o route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
[ -n "$IFACE" ] || { echo "인터페이스 자동 감지 실패"; exit 1; }
echo "  감지된 인터페이스: $IFACE"
vnstat --add -i "$IFACE" >/dev/null 2>&1 || vnstat -u -i "$IFACE" >/dev/null 2>&1 || true
systemctl enable --now vnstat >/dev/null 2>&1 || true

cat > /etc/systemd/system/oci-traffic.service <<EOF
[Unit]
Description=OCI outbound traffic check

[Service]
Type=oneshot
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
if "$BIN" --test; then
    echo "완료: 테스트 알림을 전송했습니다. 로그: journalctl -u oci-traffic.service"
else
    echo "알림 테스트 실패: ${ENV_FILE} 의 토큰/URL 을 확인하세요."; exit 1
fi
