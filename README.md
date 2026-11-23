# oci-limit

Oracle Cloud(우분투) 인스턴스의 **월간 아웃바운드(송신) 트래픽**을 감시하다가 한도(기본 9 TiB)를 넘으면
지정한 다운로더 컨테이너를 중지하고 Gotify 로 알림을 보내는 스크립트입니다.

## 동작 방식

1. systemd timer 가 5분마다 `check_traffic.sh` 를 실행합니다.
2. `vnstat --json` 으로 이번 달 송신량(tx)을 읽어 `LIMIT_TIB` 와 비교합니다.
3. 초과 시 `CONTAINERS` 중 **실행 중인 컨테이너만** 중지합니다. (기본: transmission, qbittorrent, jdownloader, slskd)
   - **자동 탐지**: 매 점검마다 컨테이너별 누적 송신량(`/proc/<pid>/net/dev`)을 기록해 두고, 한도 초과 시
     직전 점검 대비 증가분이 `AUTO_MIN_MB` 이상인 컨테이너를 큰 순서로 최대 `AUTO_MAX` 개 추가 중지합니다.
     `PROTECTED` 목록과 호스트 네트워크 컨테이너는 제외됩니다.
   - **\*arr 스택**: 이름/이미지에 `ARR_NAMES` 키워드가 있는 컨테이너를 감지해 "점검하라"는 경고를 보냅니다.
     `ARR_ACTION=stop` 이면 해당 컨테이너도 중지합니다. (Sonarr/Radarr API 로 monitored 플래그를 대량 변경하는 방식은
     복구가 어려워 지원하지 않습니다. 컨테이너를 중지하면 자동 다운로드 요청도 멈춥니다.)
4. 최초 1회 `[호스트네임] OCI 업로드 트래픽 9TiB 도달` 알림을 보냅니다. 본문에 중지한 컨테이너와
   (없거나 실행 중이 아니라) 건너뛴 컨테이너 목록이 포함됩니다.
5. 수동 실행(터미널 직접 실행 또는 `--status`) 시 현재 사용량(MiB/GiB/TiB 자동 변환, 사용률 %)을 즉시 알림으로 보내며, systemd 자동 실행 시에는 `DAILY_REPORT_HOUR` 이후 하루 1회 일일 요약을 보냅니다.
6. 새 달이 시작되면 잠금을 해제하고, 이 스크립트가 중지했던 컨테이너를 자동으로 재시작한 뒤 해제 알림을 보냅니다.

알림 제목은 항상 `[호스트네임] 제목` 형식입니다.

## 요구 사항

- Ubuntu (systemd), vnstat 2.x, jq, curl (없으면 `install.sh` 가 apt 로 설치)
- docker (컨테이너 중지용)
- Gotify 서버와 애플리케이션 토큰

## 설치

```bash
git clone https://git.siane.kr/siane/oci-traffic-guard.git
cd oci-traffic-guard
sudo ./install.sh
```

`install.sh` 가 수행하는 작업:

1. vnstat, jq, curl 설치 확인
2. 저장소의 `check_traffic.sh` 에 실행 권한 부여 (`/usr/local/bin` 으로 복사하지 않음)
3. 저장소 루트에 `.env` 생성 (`.env.example` 복사, 권한 600) 후
   `GOTIFY_URL`, `CONTAINERS`, `GOTIFY_TOKEN` 이 비어 있으면 직접 입력받음 (토큰은 화면에 표시되지 않음)
4. 감시 인터페이스를 결정해 `.env` 의 `IFACE` 에 저장하고 vnstat 에 등록한 뒤 `oci-traffic.timer` 활성화
   - `.env` 에 `IFACE` 가 이미 있으면 그 값을 사용합니다.
   - 없으면 가상 인터페이스(docker0, br-*, veth*, tailscale* 등)를 뺀 후보를 보여주고 번호로 선택합니다.
     기본 라우트 인터페이스가 1번(Enter)이며, 후보가 1개이거나 비대화형이면 질문 없이 1번을 적용합니다.
   - 인터페이스를 바꾸려면 `.env` 의 `IFACE` 를 비우고 `sudo ./install.sh` 를 다시 실행하세요.
5. 테스트 알림 전송 (기본 설정 요약 포함)

> 비대화형 환경에서는 `sudo GOTIFY_TOKEN=xxxx ./install.sh` 처럼 토큰을 환경변수로 전달하거나,
> 미리 `.env` 를 작성해 두세요.

> [!IMPORTANT]
> 스크립트와 `.env` 는 저장소 폴더에서 직접 사용됩니다. 폴더를 옮기거나 삭제하면
> 옮긴 위치에서 `sudo ./install.sh` 를 다시 실행해야 합니다.

## 설정 (`.env`)

| 변수 | 설명 | 기본값 |
|------|------|--------|
| `IFACE` | 감시 인터페이스. 비우면 자동 감지 | (자동) |
| `LIMIT_TIB` | 월간 송신 한도(TiB, 정수) | `9` |
| `CONTAINERS` | 중지할 컨테이너 이름(공백 구분) | `transmission qbittorrent jdownloader slskd` |
| `GOTIFY_URL` | Gotify 서버 주소 (`https://`, `/message` 생략 시 자동 보정) | (입력) |
| `GOTIFY_TOKEN` | Gotify 앱 토큰 | (입력) |
| `AUTO_DETECT` | 업로드 많은 컨테이너 자동 탐지 | `true` |
| `AUTO_MIN_MB` | 점검 주기당 이 값(MB) 이상 송신 시 대상 | `500` |
| `AUTO_MAX` | 1회 점검당 자동 중지 최대 개수 | `3` |
| `PROTECTED` | 자동 중지에서 제외할 컨테이너 | `tailscale` |
| `ARR_NAMES` | *arr 탐지 키워드 | sonarr radarr lidarr readarr prowlarr bazarr whisparr |
| `ARR_ACTION` | `warn`(경고) / `stop`(중지) | `warn` |
| `DAILY_REPORT_HOUR` | 일일 사용량 요약 알림 시각 (`0`-`23`, 비우면 끔) | `09` |

> [!NOTE]
> 한도(`LIMIT_TIB`)는 오라클 프리티어 10 TiB 보다 낮게(기본 9) 두어 점검 주기 사이의 초과 송신 여유분을 확보합니다.
> 중지한 컨테이너(자동 탐지·*arr 포함)는 다음 달 1일에 자동 재시작됩니다.

`CONTAINERS`, `GOTIFY_URL` 이 비어 있으면 스크립트는 오류로 종료합니다.
`.env` 를 수정한 뒤에는 다음 실행(최대 5분)부터 바로 적용되며 재설치는 필요 없습니다.

## 사용 및 확인

```bash
sudo ./check_traffic.sh --test            # 알림 전송 테스트 (기본 설정·현재 사용량 요약 발송)
sudo ./check_traffic.sh --status          # 현재 사용량 요약 알림 즉시 발송
sudo ./check_traffic.sh                   # 수동 점검 1회 (터미널 실행 시 현재 사용량 알림 함께 발송)
systemctl list-timers oci-traffic.timer   # 타이머 상태
journalctl -u oci-traffic.service -n 50   # 실행 로그
vnstat -i <IFACE> -m                      # 월간 통계 확인
```

상태 파일은 `/var/lib/oci-traffic/state` 에 저장됩니다(차단된 월, 중지한 컨테이너).
수동으로 차단 상태를 초기화하려면 이 파일을 삭제하세요.

## 문제 해결

| 증상 | 확인 |
|------|------|
| 알림이 오지 않음 / `404` 오류 | `GOTIFY_URL`(예: `https://도메인/message`), `GOTIFY_TOKEN` 확인 후 `--test` 재실행 |
| `vnstat 데이터를 읽지 못했습니다` | 설치 직후에는 데이터가 쌓이기까지 몇 분 걸림. `vnstat --iflist` 로 인터페이스 확인 |
| 인터페이스가 다름 | `.env` 의 `IFACE` 에 직접 지정 후 `sudo vnstat --add -i <IFACE>` |
| 폴더 이동 후 동작 안 함 | 새 위치에서 `sudo ./install.sh` 재실행 |

## 제거

```bash
sudo systemctl disable --now oci-traffic.timer
sudo rm /etc/systemd/system/oci-traffic.{service,timer}
sudo systemctl daemon-reload
sudo rm -rf /var/lib/oci-traffic
```
