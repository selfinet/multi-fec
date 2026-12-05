# 본사(서버) 쪽 설치

지사 두 장비(이중화, `../ha/`)가 터널 A·B 를 붙이는 본사 서버를 구성한다. 서버는 회선이 하나라 회선 규칙(fwmark)이 없고, 받기만 한다.

| | 지사 | 본사 서버 |
|---|---|---|
| 터널 A | `NF01-NFHQ-A` 10.7.1.2 | `NFHQ-NF01-A` 10.7.1.1, UDP 51921 |
| 터널 B | `NF01-NFHQ-B` 10.7.2.2 | `NFHQ-NF01-B` 10.7.2.1, UDP 51922 |
| wgdual 설정 | `nf01-nfhq.conf` (line·endpoint 있음) | `nfhq-nf01.conf` (path 만) |

- 지사 두 장비가 같은 키를 쓰므로 피어는 터널마다 하나다. `Endpoint` 를 적지 않는다 — 지사가 먼저 붙고, 절체하면 주소가 따라온다.
- 서버 wgdual 은 두 터널이 모두 죽어 보여도 경로를 지우지 않는다. 지사가 절체해 다시 붙는 즉시 하향이 흐른다.

## 설치

1. 상위 폴더에서 `make` → `wgdual` 을 이 폴더로 복사 (지사와 같은 버전).
2. `install-server.sh` 맨 위 값을 채운다 — `BRANCH_ROUTES`(지사 쪽 대역), `EXCLUDE_DEVS`(건드리면 안 되는 다른 WireGuard 인터페이스),
   `FORWARD`(서버가 내부망으로 중계하면 yes), `BRANCH_PUB_A`/`BRANCH_PUB_B`(지사에서 `wg pubkey < /etc/wgdual/a.key`).
3. `sudo ./install-server.sh` — 파일만 설치하고 **터널은 올리지 않는다.** 서버 개인키가 없으면 새로 만들고 공개키를 출력한다.
   `DESTDIR=/tmp/x ./install-server.sh` 로 시스템을 건드리지 않고 생성 결과만 볼 수 있다.
4. 지사의 `a.psk` · `b.psk` · `probe.key` 를 서버 `/etc/wgdual/` 로 옮긴다(600). `probe.key` 가 다르면 탐침이 전부 버려져 두 경로가 죽은 것으로 보인다.
5. 방화벽에서 UDP 51921 · 51922 를 연다. 지사 회선 B 가 유동 주소면 출발 주소로 제한하지 않는다.
6. `sudo ./check-server.sh` (읽기만).

## 전환

지사 설정을 바꾸는 순간 터널이 이 서버로 넘어온다. 지사는 대기(BACKUP) 장비부터 바꾼다.

지사에서 바꿀 곳(두 장비 같은 내용): 터널 A·B 설정의 `Endpoint` · 서버 공개키(`PublicKey` 와 `PostUp` 의 `peer`) · `AllowedIPs`(본사 대역),
wgdual 설정의 `path` 줄 `endpoint` 와 `route`(본사 대역).

1. 서버: `systemctl enable --now wg-quick@NFHQ-NF01-A wg-quick@NFHQ-NF01-B wgdual`
2. 지사 대기 장비: 설정 변경(꺼져 있어 영향 없음) → 서비스를 그 장비로 넘김 → 서버에서 `check-server.sh`
3. 지사 나머지 장비: 같은 설정 → 필요하면 되돌림
4. 이전 서버가 있으면 터널을 내린다 — 같은 키로 두 서버가 동시에 받으면 안 된다.

서버가 내부망으로 중계하면 `ip_forward` 외에, 내부망 장비들이 지사 대역으로 가는 길을 이 서버로 잡아야 한다.
