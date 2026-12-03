# OCI 아웃바운드 트래픽 감시 Docker 이미지 (linux/amd64, linux/arm64 공용)
# 저장소 루트를 빌드 컨텍스트로 실행합니다:
#   docker build -f docker/Dockerfile -t oci-traffic-guard .
#   docker buildx build --platform linux/amd64,linux/arm64 -f docker/Dockerfile -t oci-traffic-guard .
FROM docker:cli AS dockercli

FROM debian:bookworm-slim

# vnstat(2.x): 월간 송신량 수집, jq/curl: JSON 처리·Gotify 전송, iproute2: 인터페이스 자동 감지,
# util-linux: flock, tzdata: TZ 적용, procps: 헬스체크/프로세스 확인
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        vnstat jq curl ca-certificates iproute2 util-linux tzdata procps \
    && rm -rf /var/lib/apt/lists/* \
    && if [ -f /etc/vnstat.conf ]; then \
        sed -i -E \
            -e 's/^;?[[:space:]]*(DaemonUser|DaemonGroup)[[:space:]].*/\1 ""/' \
            -e 's/^;?[[:space:]]*UseLogging[[:space:]].*/UseLogging 0/' \
            -e 's/^;?[[:space:]]*PidFile[[:space:]].*/PidFile "\/run\/vnstat\/vnstat.pid"/' \
            /etc/vnstat.conf; \
    fi

# 컨테이너 중지/시작을 위한 Docker CLI (멀티 아키텍처 이미지에서 복사)
COPY --from=dockercli /usr/local/bin/docker /usr/local/bin/docker

WORKDIR /app
COPY common/check_traffic.sh /app/check_traffic.sh
COPY docker/entrypoint.sh /app/entrypoint.sh
RUN chmod 755 /app/check_traffic.sh /app/entrypoint.sh \
    && mkdir -p /var/lib/oci-traffic /var/lib/vnstat /run/vnstat \
    && chmod 700 /var/lib/oci-traffic

ENV TZ=Asia/Seoul \
    OCI_TRAFFIC_STATE_DIR=/var/lib/oci-traffic

VOLUME ["/var/lib/oci-traffic", "/var/lib/vnstat"]

# 점검 루프가 15분 이상 멈추면 비정상으로 판단한다.
HEALTHCHECK --interval=60s --timeout=5s --start-period=60s --retries=3 \
    CMD [ -f /tmp/heartbeat ] && [ $(( $(date +%s) - $(stat -c %Y /tmp/heartbeat) )) -lt 900 ] || exit 1

ENTRYPOINT ["/app/entrypoint.sh"]
