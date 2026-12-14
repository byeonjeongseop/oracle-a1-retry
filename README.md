# oracle-a1-retry

오라클 클라우드 Always Free A1 서버(ARM, 최대 4 OCPU / 24GB)는 인기 리전에서 늘 "Out of host capacity"가 나서 콘솔로는 잘 안 잡힙니다. 이 스크립트는 자리가 날 때까지 OCI CLI로 서버 만들기를 자동으로 반복합니다. macOS용이고, 리눅스에서도 알림과 잠자기 방지만 빼고 동작합니다.

| 파일 | 하는 일 |
| --- | --- |
| `launch-retry.sh` | 네트워크(VCN, 인터넷 게이트웨이, 공개 서브넷)를 없으면 만들고, 서버가 만들어질 때까지 반복 시도 |
| `resize-retry.sh` | 2 OCPU / 12GB로 먼저 잡힌 서버를 4 OCPU / 24GB로 키우는 걸 반복 시도 |

## 준비

1. **OCI CLI 설치**

   ```bash
   bash -c "$(curl -L https://raw.githubusercontent.com/oracle/oci-cli/master/scripts/install/install.sh)"
   ```

2. **API 키 설정**: `oci setup config`를 실행하고, 만들어진 공개 키(`~/.oci/oci_api_key_public.pem`)를 콘솔의 내 프로필 → 토큰 및 키 → API 키 추가에 붙여 넣습니다. 리전은 계정의 홈 리전으로 합니다. Always Free 서버는 홈 리전에서만 만들 수 있습니다.

   ```bash
   oci iam region list   # 동작 확인
   ```

3. **SSH 키**: 기본으로 `~/.ssh/id_ed25519.pub`를 서버에 넣습니다. 없으면 `ssh-keygen -t ed25519`로 만듭니다.

## 서버 만들기

```bash
chmod +x launch-retry.sh resize-retry.sh
./launch-retry.sh
```

- 90~120초 간격으로 시도합니다. 처음 2시간은 4/24만, 그 뒤에는 4/24와 2/12를 번갈아 시도합니다. 작은 크기가 훨씬 빨리 잡힙니다.
- 요청이 너무 많다는 응답(429)이 오면 간격을 최대 10분까지 늘립니다.
- 자리 부족이 아닌 오류(권한, 설정 등)가 나면 바로 멈춥니다.
- 도는 동안 Mac이 잠들지 않게 `caffeinate`를 겁니다. 덮개를 닫으면 멈추니 열어 두세요.
- 성공하면 알림이 뜨고 `~/.oci/a1-free/SUCCESS`가 생깁니다. 로그는 `~/.oci/a1-free/launch-retry.log`입니다.
- 터미널을 닫아도 돌게 하려면 `nohup ./launch-retry.sh >/dev/null 2>&1 &`로 실행하고 `tail -f ~/.oci/a1-free/launch-retry.log`로 봅니다.

## 서버 키우기 (2/12 → 4/24)

2/12로 먼저 잡혔다면 쓰면서 키울 수 있습니다.

```bash
nohup ./resize-retry.sh >/dev/null 2>&1 &
```

- 오라클이 자리를 먼저 확인하고 없으면 거절하기 때문에, 실패해도 기존 서버는 그대로 계속 돕니다.
- 크기 변경이 받아들여지면 서버가 한 번 재시작됩니다. 몇 분 끊기고, IP와 디스크는 그대로입니다.
- 혹시 서버가 꺼진 채로 발견되면 2/12로 되돌려 다시 켭니다.
- 미리 부트 볼륨 백업을 떠 두면 안전합니다.

## 설정

| 환경 변수 | 기본값 | 뜻 |
| --- | --- | --- |
| `A1_NAME` | `a1-free` | 서버·네트워크 이름, 작업 폴더 `~/.oci/<이름>` |
| `SSH_PUB_KEY` | `~/.ssh/id_ed25519.pub` | 서버에 넣을 SSH 공개 키 |

```bash
A1_NAME=my-server ./launch-retry.sh
```

크기, 디스크(기본 50GB), 시도 간격은 스크립트 맨 위 변수에서 바꿉니다. 이미지는 최신 Ubuntu 24.04 (aarch64)를 자동으로 고릅니다.

## 참고

- **유료(PAYG) 전환:** 무료 체험 계정보다 종량제 계정이 자리를 훨씬 잘 잡는다는 경험담이 많습니다. 무료 한도 안에서만 쓰면 요금은 나오지 않지만, 한도를 넘는 리소스는 바로 과금되니 예산 알림을 걸어 두세요. 전환할 때 카드에 약 100달러 임시 승인이 잡혔다가 취소되고, 체크카드는 거절될 수 있습니다.
- **Ubuntu 방화벽:** 오라클 Ubuntu 이미지는 서버 안 iptables가 22번 말고 다 막고 있습니다. 웹 서버를 띄우려면 VCN 보안 목록과 iptables 둘 다 열어야 합니다.
- 오라클 콘솔의 용량 리포트는 AVAILABLE이라고 나와도 실제로는 거절될 때가 있어서 이 스크립트는 참고하지 않습니다.
