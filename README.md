# oci-traffic-guard

Oracle Cloud 프리티어 인스턴스(Ubuntu/Debian)의 **월간 아웃바운드(송신) 트래픽**을 감시하다가 한도(기본 9 TiB)를 넘으면
업로드가 많은 컨테이너를 중지하고 [Gotify](https://gotify.net)로 알림을 보내는 도구입니다.
목표는 OCI 프리티어 월 10 TiB 송신 한도를 넘기지 않는 것입니다.

두 가지 방식으로 운영할 수 있으며, 역할별로 디렉터리가 분리되어 있습니다.

| | 방법 1. Docker (`docker/`) | 방법 2. 네이티브 (`native/`) |
|---|---|---|
| 실행 방식 | 컨테이너 1개 (내부 루프, 기본 300초) | systemd timer (5분) |
| vnstat | 컨테이너 내장 `vnstatd` (또는 호스트 DB 읽기 전용) | 호스트에 설치 (`native/install.sh` 가 설치) |
| 설치/실행 | `cd docker && docker compose up -d --build` 또는 `docker run` | `sudo ./native/install.sh` |
| 설정 파일 | `docker/.env` (`docker/.env.example` 복사) | `native/.env` (`install.sh` 가 자동 생성) |
| 대화형 입력 | 없음 (`docker/.env` 에 미리 작성) | 비어 있는 필수값·인터페이스 선택을 대화형 입력 |
| 지원 OS | Docker 가 설치된 Linux (amd64/arm64) | Ubuntu 20.04+, Debian 11+ (vnstat 2.x) |

> [!WARNING]
> 두 방식을 **동시에 실행하지 마세요.** 컨테이너 중지·알림이 중복되고 상태 파일이 서로 달라집니다.

## 프로젝트 구조

```text
oci-traffic-guard/
├── common/
│   └── check_traffic.sh        # 공용 핵심 점검/알림 스크립트
├── docker/
│   ├── Dockerfile              # Docker 이미지 빌드 파일 (amd64/arm64 공용)
│   ├── docker-compose.yml      # Docker Compose 설정 (읽기 전용 루트·최소 권한 적용)
│   ├── entrypoint.sh           # 컨테이너 진입점 및 주기 실행 루프
│   └── .env.example            # Docker 방식 설정 예시
├── native/
│   ├── install.sh              # Ubuntu/Debian 네이티브 설치 및 제거(--uninstall)
│   └── .env.example            # 네이티브 방식 설정 예시
├── .dockerignore
├── .gitignore
├── .gitattributes
├── README.md
└── CHANGELOG.md
```

## 동작 방식

1. 5분마다(Docker 는 `CHECK_INTERVAL_SEC`) `common/check_traffic.sh` 가 실행됩니다.
2. `vnstat --json` 으로 이번 달 송신량(tx)을 읽어 `LIMIT_TIB` 와 비교합니다.
3. 초과 시 `CONTAINERS` 중 **실행 중인 컨테이너만** 중지합니다. (기본: transmission, qbittorrent, jdownloader, slskd)
   - **자동 탐지**: 매 점검마다 컨테이너별 누적 송신량을 기록해 두고, 한도 초과 시 직전 점검 대비 증가분이
     `AUTO_MIN_MB` 이상인 컨테이너를 큰 순서로 최대 `AUTO_MAX` 개 추가 중지합니다.
     `PROTECTED` 목록, 이 도구 자신(`SELF_CONTAINER`), 호스트 네트워크 컨테이너는 제외됩니다.
     송신량은 네이티브에서 `/proc/<pid>/net/dev`, Docker 에서 Docker Engine API(`stats`)로 조회합니다(자동 선택).
   - **\*arr 스택**: 이름/이미지에 `ARR_NAMES` 키워드가 있는 컨테이너를 감지해 "점검하라"는 경고를 보냅니다.
     `ARR_ACTION=stop` 이면 해당 컨테이너도 중지합니다. (Sonarr/Radarr API 로 monitored 플래그를 대량 변경하는 방식은
     복구가 어려워 지원하지 않습니다. 컨테이너를 중지하면 자동 다운로드 요청도 멈춥니다.)
4. 최초 1회 `[호스트네임] OCI 업로드 트래픽 9TiB 도달` 알림을 보냅니다. 본문에 중지한 컨테이너와
   (없거나 실행 중이 아니라) 건너뛴 컨테이너 목록이 포함됩니다.
5. 수동 실행(터미널 직접 실행 또는 `--status`) 시 현재 사용량을 즉시 알림으로 보내며, 자동 실행 시에는
   `DAILY_REPORT_HOUR` 이후 하루 1회 일일 요약을 보냅니다.
6. 새 달이 시작되면 잠금을 해제하고, 이 도구가 중지했던 컨테이너를 자동으로 재시작한 뒤 해제 알림을 보냅니다.

알림 제목은 항상 `[호스트네임] 제목` 형식입니다.

> [!NOTE]
> 한도(`LIMIT_TIB`)는 프리티어 10 TiB 보다 낮게(기본 9) 두어 점검 주기 사이의 초과 송신 여유분을 확보합니다.
> 5분 동안 1 TiB 이상 송신될 수 있는 환경이라면 `LIMIT_TIB` 를 더 낮추세요.

---

## 방법 1. Docker (`docker/`)

### 사전 요구 사항

- Docker Engine 20.10+ 와 Docker Compose v2 (`docker compose`) — Compose 를 쓰는 경우
- 감시 대상 컨테이너가 같은 호스트의 Docker 에서 실행 중이어야 합니다.

> [!IMPORTANT]
> - 컨테이너는 호스트 트래픽을 보기 위해 **`network_mode: host`(`--network host`)** 로 실행합니다.
> - 컨테이너 중지/시작과 컨테이너별 송신량 조회를 위해 `/var/run/docker.sock` 을 마운트합니다.
> - 알림 제목에 호스트 이름이 나오도록 `uts: host`(`--uts host`)를 사용합니다. (`HOST_NAME` 으로 직접 지정해도 됩니다)

### 1-A. `docker-compose.yml` 사용

```bash
git clone https://git.siane.kr/siane/oci-traffic-guard.git
cd oci-traffic-guard/docker
cp .env.example .env
chmod 600 .env
nano .env                     # GOTIFY_URL, GOTIFY_TOKEN, CONTAINERS 입력

docker compose up -d --build  # 빌드 + 실행
docker compose logs -f        # 로그 확인
docker compose ps             # 상태(healthy) 확인
```

`docker/docker-compose.yml` 은 `docker/.env` 를 `env_file` 로 읽고, 상태(`oci-traffic-state`)와 vnstat DB(`vnstat-db`)를
named volume 으로 보존합니다. 또한 `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true` 로 컨테이너 권한을 최소화합니다.

### 1-B. `docker` 명령줄 사용

저장소 루트(`oci-traffic-guard/`)에서 빌드하고 실행합니다.

```bash
git clone https://git.siane.kr/siane/oci-traffic-guard.git
cd oci-traffic-guard
cp docker/.env.example docker/.env
chmod 600 docker/.env
nano docker/.env              # GOTIFY_URL, GOTIFY_TOKEN, CONTAINERS 입력

docker build -f docker/Dockerfile -t oci-traffic-guard .

docker run -d \
  --name oci-traffic-guard \
  --restart unless-stopped \
  --init \
  --network host \
  --uts host \
  --read-only \
  --cap-drop ALL \
  --security-opt no-new-privileges:true \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m \
  --tmpfs /run/vnstat:rw,noexec,nosuid,nodev,size=4m \
  --env-file docker/.env \
  -e TZ=Asia/Seoul \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v oci-traffic-state:/var/lib/oci-traffic \
  -v vnstat-db:/var/lib/vnstat \
  oci-traffic-guard
```

> `docker run --env-file` 은 값의 따옴표(`"9"`)를 그대로 전달하지만, 이 도구가 따옴표를 제거해 처리하므로
> `docker/.env.example` 형식을 그대로 사용할 수 있습니다.

### 멀티 플랫폼 빌드 (amd64 + arm64)

OCI 프리티어는 AMD64 와 ARM64(Ampere) 인스턴스가 모두 흔합니다. 인스턴스에서 직접 `docker build` 하면 해당 아키텍처로
빌드됩니다. 한 번에 두 아키텍처 이미지를 만들려면 buildx 를 사용합니다.

```bash
docker buildx create --use --name oci-builder           # 최초 1회
docker buildx build --platform linux/amd64,linux/arm64 -f docker/Dockerfile -t oci-traffic-guard:latest .
# 레지스트리에 올리려면 -t <레지스트리>/oci-traffic-guard:latest --push 를 추가합니다.
```

### 호스트의 vnstat DB 를 그대로 쓰고 싶다면

호스트에 이미 vnstat 2.x 가 누적 기록을 가지고 있다면 내장 vnstatd 대신 호스트 DB 를 읽기 전용으로 사용할 수 있습니다.

```ini
# docker/.env
VNSTAT_READONLY="true"
VNSTAT_DB_SOURCE="/var/lib/vnstat"
VNSTAT_DB_MODE="ro"
```

docker 명령줄에서는 `-v /var/lib/vnstat:/var/lib/vnstat:ro -e VNSTAT_READONLY=true` 로 대체합니다.
이 경우 호스트의 `vnstat` 서비스가 계속 실행 중이어야 하며, 호스트와 컨테이너의 vnstat 메이저 버전(2.x)이 같아야 합니다.

### Docker 운영 명령

```bash
docker exec oci-traffic-guard /app/check_traffic.sh --test     # 알림 테스트(기본 설정·현재 사용량)
docker exec -t oci-traffic-guard /app/check_traffic.sh --status # 현재 사용량 알림 즉시 발송
docker exec oci-traffic-guard vnstat -i <IFACE> -m             # 월간 통계
docker exec oci-traffic-guard cat /var/lib/oci-traffic/state   # 차단 상태 확인
git pull && docker compose -f docker/docker-compose.yml up -d --build   # 업데이트 (루트 기준)
```

### 제거 (Docker)

```bash
cd docker
docker compose down                 # 컨테이너 제거 (볼륨 유지)
docker compose down -v              # 볼륨(상태, vnstat DB)까지 삭제
# docker 명령줄: docker rm -f oci-traffic-guard && docker volume rm oci-traffic-state vnstat-db
```

---

## 방법 2. 네이티브 (`native/`, Ubuntu / Debian)

### 요구 사항

- Ubuntu 20.04 이상 또는 Debian 11 이상 (systemd, apt). **vnstat 2.x 필요** — Ubuntu 18.04 / Debian 10 의 vnstat 1.x 는 미지원
- `native/install.sh` 가 `vnstat`, `jq`, `curl`, `iproute2`, `util-linux`, `ca-certificates` 를 apt 로 설치합니다.
- docker (감시 대상 컨테이너가 Docker 에서 실행 중인 경우)

### 설치

root 권한으로 실행되는 스크립트이므로 일반 사용자 홈보다는 `/opt/oci-traffic-guard` 처럼 root 소유 경로에 클론해 설치하는 것을 권장합니다.

```bash
sudo git clone https://git.siane.kr/siane/oci-traffic-guard.git /opt/oci-traffic-guard
cd /opt/oci-traffic-guard
sudo ./native/install.sh
```

`native/install.sh` 가 수행하는 작업:

1. OS(Ubuntu/Debian)·systemd·vnstat 2.x 버전 확인 후 필수 패키지 설치
2. `common/check_traffic.sh` 에 실행 권한 부여 (`/usr/local/bin` 으로 복사하지 않음)
3. `native/.env` 생성 (`native/.env.example` 복사, 권한 600) 후
   `GOTIFY_URL`, `CONTAINERS`, `GOTIFY_TOKEN` 이 비어 있으면 직접 입력받음 (토큰은 화면에 표시되지 않음)
   - 기존 루트 `.env` 가 남아 있는 경우 자동으로 `native/.env` 로 복사해 이어받습니다.
4. 감시 인터페이스를 결정해 `native/.env` 의 `IFACE` 에 저장하고 vnstat 에 등록한 뒤 `oci-traffic.timer` 활성화
   - `native/.env` 에 `IFACE` 가 이미 있으면 그 값을 사용합니다.
   - 없으면 가상 인터페이스(docker0, br-*, veth*, tailscale* 등)를 뺀 후보를 보여주고 번호로 선택합니다.
     기본 라우트 인터페이스가 1번(Enter)이며, 후보가 1개이거나 비대화형이면 질문 없이 1번을 적용합니다.
   - 인터페이스를 바꾸려면 `native/.env` 의 `IFACE` 를 비우고 `sudo ./native/install.sh` 를 다시 실행하세요.
5. 테스트 알림 전송 (기본 설정 요약 포함)

> 비대화형 환경에서는 `sudo GOTIFY_TOKEN=xxxx ./native/install.sh` 처럼 토큰을 환경변수로 전달하거나, 미리 `native/.env` 를 작성해 두세요.

> [!IMPORTANT]
> 스크립트와 `native/.env` 는 저장소 폴더에서 직접 사용됩니다. 폴더를 옮기거나 삭제하면
> 옮긴 위치에서 `sudo ./native/install.sh` 를 다시 실행해야 합니다.

### 사용 및 확인

```bash
sudo ./common/check_traffic.sh --test     # 알림 전송 테스트 (기본 설정·현재 사용량 요약 발송)
sudo ./common/check_traffic.sh --status   # 현재 사용량 요약 알림 즉시 발송
sudo ./common/check_traffic.sh            # 수동 점검 1회 (터미널 실행 시 현재 사용량 알림 함께 발송)
systemctl list-timers oci-traffic.timer   # 타이머 상태
journalctl -u oci-traffic.service -n 50   # 실행 로그
vnstat -i <IFACE> -m                      # 월간 통계 확인
```

상태 파일은 `/var/lib/oci-traffic/state` 에 저장됩니다(차단된 월, 중지한 컨테이너).
수동으로 차단 상태를 초기화하려면 이 파일을 삭제하세요.

### 제거 (네이티브)

```bash
sudo ./native/install.sh --uninstall  # timer/service 제거 (native/.env 와 상태는 유지)
sudo rm -rf /var/lib/oci-traffic      # 상태까지 삭제하려면
```

---

## 설정 변수 안내

네이티브는 `native/.env`, Docker 는 `docker/.env` 에 작성합니다.

### 공통

| 변수 | 설명 | 기본값 |
|------|------|--------|
| `IFACE` | 감시 인터페이스. 비우면 기본 라우트 인터페이스 자동 감지 | (자동) |
| `LIMIT_TIB` | 월간 송신 한도(TiB, 1 이상의 정수) | `9` |
| `CONTAINERS` | 한도 초과 시 중지할 컨테이너 이름(공백 구분) | `transmission qbittorrent jdownloader slskd` |
| `GOTIFY_URL` | Gotify 서버 주소 (`https://`, `/message` 생략 시 자동 보정) | (필수) |
| `GOTIFY_TOKEN` | Gotify 앱 토큰 | (필수) |
| `HOST_NAME` | 알림 제목의 `[호스트네임]`. 비우면 hostname | (자동) |
| `AUTO_DETECT` | 업로드 많은 컨테이너 자동 탐지 | `true` |
| `AUTO_MIN_MB` | 점검 주기당 이 값(MB) 이상 송신 시 자동 중지 대상 | `500` |
| `AUTO_MAX` | 1회 점검당 자동 중지 최대 개수 | `3` |
| `PROTECTED` | 자동 중지에서 제외할 컨테이너 | `tailscale` |
| `ARR_NAMES` | \*arr 탐지 키워드 | sonarr radarr lidarr readarr prowlarr bazarr whisparr |
| `ARR_ACTION` | `warn`(경고) / `stop`(중지) | `warn` |
| `DAILY_REPORT_HOUR` | 일일 사용량 요약 알림 시각 (`0`-`23`, 비우면 끔) | `09` |

### Docker 전용 (`docker/.env`)

| 변수 | 설명 | 기본값 |
|------|------|--------|
| `CHECK_INTERVAL_SEC` | 점검 주기(초, 30 이상) | `300` |
| `RUN_TEST_ON_START` | 컨테이너 시작 시 1회 테스트 알림 | `true` |
| `SELF_CONTAINER` | 이 도구의 컨테이너 이름 (항상 중지 대상에서 제외) | `oci-traffic-guard` |
| `TZ` | 컨테이너 타임존 (`docker-compose.yml` 기본 `Asia/Seoul`) | `Asia/Seoul` |
| `VNSTAT_READONLY` | `true` 면 내장 vnstatd 를 켜지 않고 호스트 vnstat DB 사용 | `false` |
| `VNSTAT_DB_SOURCE` | compose 에서 `/var/lib/vnstat` 에 마운트할 원본 (볼륨 이름 또는 호스트 경로) | `vnstat-db` 볼륨 |
| `VNSTAT_DB_MODE` | compose vnstat 마운트 모드 (`rw`/`ro`) | `rw` |

`.env` 를 수정하면 네이티브는 다음 실행(최대 5분)부터 적용되고, Docker 는 컨테이너를 재생성(`cd docker && docker compose up -d`)해야 합니다.

---

## 보안 안내

이 도구는 다음과 같은 보안 조치를 기본 적용하고 있습니다.

- **명령 인젝션 차단**: `.env` 와 상태 파일을 셸 `source(.)` 로 실행하지 않고 허용된 키만 읽는 안전한 키-값 파서로 읽습니다.
- **토큰 노출 방지**: Gotify 토큰(`GOTIFY_TOKEN`)을 `curl` 명령줄 인자가 아닌 표준 입력(`-K -`)으로 전달해 `ps` 목록에 노출되지 않으며, `http`/`https` 프로토콜만 허용합니다.
- **입력 검증 및 권한 제한**: `IFACE`, `LIMIT_TIB`, `AUTO_MIN_MB`, `AUTO_MAX` 형식을 시작 시 검증하고, `.env` 와 상태 파일(`/var/lib/oci-traffic`)은 소유자 전용 권한(`600`/`700`)으로 관리합니다.
- **컨테이너 최소 권한**: `docker-compose.yml` 에 `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true` 가 적용되어 있습니다.

> [!CAUTION]
> 컨테이너 제어(`docker stop`/`start`)와 송신량 API 조회를 위해 `/var/run/docker.sock` 을 마운트합니다.
> Docker 소켓은 사실상 호스트 root 권한과 동일하므로 반드시 이 저장소에서 직접 빌드한 이미지만 사용하고,
> 필요 시 `tecnativa/docker-socket-proxy` 등을 통해 접근 API(`CONTAINERS=1`, `POST=1`)를 제한하는 구성을 권장합니다.

---

## 문제 해결

| 증상 | 확인 |
|------|------|
| 알림이 오지 않음 / `404` 오류 | `GOTIFY_URL`(예: `https://도메인/message`), `GOTIFY_TOKEN` 확인 후 `--test` 재실행 |
| `vnstat 데이터를 읽지 못했습니다` | 설치/시작 직후에는 데이터가 쌓이기까지 몇 분 걸림. `vnstat --iflist`, `IFACE` 확인 |
| 인터페이스가 다름 | `.env` 의 `IFACE` 에 직접 지정 (네이티브는 `sudo vnstat --add -i <IFACE>`) |
| Docker: `인터페이스를 찾을 수 없습니다` | `network_mode: host`(`--network host`) 로 실행했는지 확인 |
| Docker: 컨테이너가 중지되지 않음 | `/var/run/docker.sock` 마운트 확인, 컨테이너 이름이 `CONTAINERS` 와 정확히 일치하는지 확인 |
| Docker: 알림 제목에 컨테이너 ID | `uts: host`(`--uts host`) 적용 또는 `HOST_NAME` 지정 |
| Docker: 자동 탐지가 동작하지 않음 | 첫 점검에는 비교할 이전 기록이 없어 다음 점검부터 동작. `docker logs` 확인 |
| 컨테이너가 재부팅 후 다시 시작됨 | `restart: always` 인 컨테이너는 호스트/도커 재시작 시 되살아납니다. 5분 내 다시 중지되지만, `unless-stopped` 로 바꾸는 것을 권장 |
| 네이티브: 폴더 이동 후 동작 안 함 | 새 위치에서 `sudo ./native/install.sh` 재실행 |
| `LIMIT_TIB 는 ... 정수여야 합니다` | `.env` 의 숫자 설정(`LIMIT_TIB`, `AUTO_MIN_MB`, `AUTO_MAX`)에 정수만 입력 |
