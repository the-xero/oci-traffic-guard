# Changelog

이 프로젝트의 주요 변경 사항을 기록합니다.
형식은 [Keep a Changelog](https://keepachangelog.com/ko/1.1.0/)를 따르며, 버전은 [Semantic Versioning](https://semver.org/lang/ko/)을 따릅니다.

## [1.2.0] - 2026-12-03

### 변경 (구조 개편)
- 운영 방식별로 디렉터리를 분리:
  - `common/check_traffic.sh`: 공용 핵심 점검·알림 스크립트 (기존 루트에서 이동).
  - `docker/`: `Dockerfile`, `docker-compose.yml`, `entrypoint.sh`, `.env.example` (Docker 방식 전용).
  - `native/`: `install.sh`, `.env.example` (Ubuntu/Debian 네이티브 방식 전용).
- 루트에 있던 구 `check_traffic.sh`, `install.sh`, `Dockerfile`, `docker-compose.yml`, `.env.example` 정리.
- `.gitignore` 와 `.dockerignore` 를 하위 폴더(`docker/.env`, `native/.env`)까지 안전하게 제외하도록 갱신.
- `native/install.sh` 가 기존 루트 `.env` 가 있으면 `native/.env` 로 자동 복사(하위 호환).

### 보안 강화
- **임의 명령 실행 차단**: `.env` 와 상태 파일(`state`)을 `source(.)` 하지 않고 화이트리스트 키만 읽는 안전한 키-값 파서(`load_kv_file`)로 교체.
- **토큰 프로세스 노출 방지**: `notify()` 가 `GOTIFY_TOKEN` 을 `curl` 명령줄 인자가 아닌 표준 입력(`-K -`)으로 전달해 `ps` 에 노출되지 않도록 수정. `--proto =http,https` 로 비HTTP 프로토콜 차단.
- **입력 검증 및 옵션 인젝션 방지**: `IFACE` 이름 정규식 검증, `GOTIFY_URL` 비HTTP 스킴(`file://` 등)·공백·제어문자 차단, `docker stop/start/inspect` 에 `--` 구분자 추가.
- **Docker 최소 권한 하드닝**: `docker/docker-compose.yml` 에 `read_only: true`, `cap_drop: [ALL]`, `no-new-privileges:true`, `tmpfs` 적용. 이미지 빌드 시 `/etc/vnstat.conf` 읽기 전용 호환 사전 설정.
- **상태·설정 파일 권한 보호**: 상태 디렉터리 `700`, `state`·`.env` 파일 `600` 및 임시 파일 원자적 교체 적용. `native/install.sh` 실행 시 루트 소유 경로 권장 검사 및 systemd 유닛에 `UMask=0077`, `NoNewPrivileges=yes` 추가.

### 수정
- `tx_via_proc()` 가 `/proc/<pid>/net/dev` 의 선행 공백 유무에 따라 컬럼이 밀리던 파싱 버그 수정.
- `PATH` 가 축소된 Debian `su` 환경에서도 실행되도록 `PATH` 명시 보강, `native/install.sh` 필수 패키지에 `ca-certificates` 추가.

## [1.1.0] - 2026-12-03

### 추가
- **Docker 운영 방식**: `Dockerfile`(debian:bookworm-slim, linux/amd64·arm64 공용), `docker-compose.yml`, `docker/entrypoint.sh` 추가.
  - docker 명령줄(`docker run`)과 `docker compose` 양쪽 모두 `.env` 로 환경 변수를 받음.
  - 컨테이너 내장 `vnstatd` 와 전용 볼륨 사용, 호스트 vnstat DB 읽기 전용 마운트 옵션(`VNSTAT_READONLY`) 지원.
  - 점검 주기(`CHECK_INTERVAL_SEC`), 시작 시 테스트 알림(`RUN_TEST_ON_START`), 타임존(`TZ`), 헬스체크 지원.
  - 멀티 플랫폼 빌드(buildx) 방법 문서화.
- 컨테이너별 송신량 조회 이중화: 네이티브는 `/proc/<pid>/net/dev`, Docker 는 Docker Engine API(`stats`)를 자동 선택(`SAMPLE_METHOD=auto|proc|api`).
- `HOST_NAME`(알림 제목 호스트명 직접 지정), `SELF_CONTAINER`(자기 자신 중지 방지) 설정 추가.
- `install.sh --uninstall` 옵션 추가.
- `.env.example` 에 Docker 전용 설정과 설명 추가, `.dockerignore` 추가.
- `README.md` 를 Docker/네이티브 두 운영 방식 기준으로 전면 개편.

### 변경
- `check_traffic.sh` 가 `.env` 파일이 없어도 환경 변수만으로 동작(Docker 지원). 모든 설정 기본값을 `${VAR:-기본값}` 형태로 변경.
- `docker run --env-file` 이 전달하는 따옴표(`"9"`)를 제거해 처리.
- `install.sh` 가 Ubuntu/Debian(apt)·systemd·vnstat 2.x 를 사전 검사하고, 최소 설치 Debian 용으로 `iproute2`, `util-linux` 도 설치.
- systemd 서비스에 `After=network-online.target vnstat.service` 순서 지정.
- `hostname` 명령이 없는 최소 Debian 에서는 `/etc/hostname` 으로 대체.

### 수정
- 보호 목록·중지 목록 비교가 부분 일치(`grep -w`)여서 `foo` 가 `foo-bar` 로 오인되던 문제를 정확 일치로 수정.
- 컨테이너 송신량 기록 파일이 비어 있을 때 증가분 계산이 어긋나던 문제 수정.
- `LIMIT_TIB`, `AUTO_MIN_MB`, `AUTO_MAX` 에 정수가 아닌 값이 들어오면 산술 오류로 오동작하던 문제를 시작 시 검증으로 차단.
- 점검 실행이 겹칠 때(`flock`) 상태 파일이 꼬이지 않도록 중복 실행 방지.
- 자동 탐지 시 \*arr 키워드 비교가 대소문자를 구분하던 문제 수정.

## [1.0.0] - 2026-11-23

### 추가
- 오라클 클라우드 월간 아웃바운드 트래픽(vnstat) 감시와 한도(`LIMIT_TIB`, 기본 9 TiB) 초과 시 Gotify 알림.
- 알림 제목 `[호스트네임] 제목` 형식.
- 한도 초과 시 `CONTAINERS` 중 실행 중인 컨테이너만 중지하고, 중지한 컨테이너·건너뛴 컨테이너를 알림에 표시.
- 업로드가 많은 컨테이너 자동 탐지 중지(`AUTO_DETECT`, `AUTO_MIN_MB`, `AUTO_MAX`, `PROTECTED`).
- \*arr 스택 감지 경고 및 선택적 중지(`ARR_NAMES`, `ARR_ACTION`), 기본 컨테이너 목록에 `slskd` 추가.
- 새 달 시작 시 잠금 해제 및 중지했던 컨테이너 자동 재시작.
- 네트워크 인터페이스 자동 감지, 후보가 여러 개일 때 선택 지원.
- `install.sh`: 패키지 설치, `.env` 생성(권한 600), 토큰 대화형 입력, systemd timer(5분) 등록, 테스트 알림.
- Gotify URL 자동 보정(`https://`, `/message`), 전송량 IEC 단위 변환, 수동/일일 사용량 요약 알림(`DAILY_REPORT_HOUR`).
- `.env.example`, `README.md`, `.gitattributes`(LF 고정) 추가.
