# 장비 이중화 절체 시험 — 실장비 NF01M · NF01B (2026-12-04 09:25~14:16 KST)

keepalived 2.2.4 + wgdual 0.3.2. 두 장비 `state BACKUP` · `nopreempt` · `advert_int 1` · unicast, `vrrp_script` interval 2 / fall 3 / rise 2,
`ha.conf` GRACE 20 · HOLD 60 · STALE 5. 스크립트 `wgdual/ha/`. 시험망 결과는 `../2026-12-02-ha-failover/`.
회선 A = enp1s0(공유 방화벽 경유), 회선 B = PPPoE(enp2s0, 세션 1개). 관리 접속은 별도 포트(enp3s0)라 시험과 무관.
측정: 본사(sv2) → 지사 시험 주소 ping 0.2초 간격. 서비스 트래픽 없음(시험 대역만 터널을 탄다).
**NF01B 의 enp2s0 에 링크가 없어 NF01B 쪽 회선 B(실제 PPPoE 접속)는 검증되지 않았다.**

## 결과

| 시험 | 방법 | 절체 | ping 끊김 |
|---|---|---|---|
| 2-1 회선 A 만 장애 | NF01M 에서 터널 A 의 UDP 를 nft 로 30초 차단 | 없음 — 0.63~0.65초에 A 제외, 해제 3.2초 뒤 재합류 | 0.6초 (3개), 2회 |
| 2-2 두 회선 모두 장애 | 터널 A·B UDP 차단 | NF01M FAULT 6.1초 뒤 → NF01B MASTER 0.6초 뒤 | 6.4~6.9초 (32~34개), 2회 |
| 2-3 수동 복귀 | NF01B `systemctl restart keepalived` | NF01M MASTER 0.6초 뒤 | 0.4~0.8초 (2~4개), 3회 |
| 2-4 장비 장애 모사 | 터널 차단 + keepalived SIGKILL + VIP 삭제(PPPoE 는 유지) | NF01B MASTER 3.1초 뒤 | 3.2초 (16개) |
| keepalived 만 종료 | NF01M keepalived SIGKILL (on-exit.sh 적용 뒤) | 0.06초 뒤 서비스 정리 → NF01B MASTER 3.0초 뒤 → NF01M 5초 뒤 BACKUP 재기동 | 3.2초 (16개) |

## 시험 중 발견해 고친 것

1. **한 번 내려간 장비가 다시 못 올라옴 (2-3 1차 실패, 끊김 27.6초).** wgdual 은 정지 때 회선 규칙(fwmark)·blackhole 을 남긴다.
   PPPoE 가 내려가 ppp0 의 default 만 사라진 채 다시 뜨면 `--check` 가 `path B: endpoint … leaves via ?, not ppp0` 오류로 기동을 거부했다
   (ppp0 자체가 없으면 경고로만 넘어간다). 감시 스크립트가 20초 뒤 실패로 판정해 상대가 되찾았다.
   → `SVC_DOWN` 끝에 규칙·테이블 정리를 넣어 우회. `--check` 가 "default 를 곧 넣을 예정"이면 통과시키는 근본 수정은 0.3.3 후보.
2. **PPPoE 세션 1개 · ISP 가 동시 접속 시도를 차단.** `pppoe-gate.sh` 추가 — 내려가는 장비가 pppd 종료를 확인하고 직결 링크에 표시 주소를 붙인다.
   MASTER 가 된 장비는 터널 A·wgdual 을 먼저 올리고 10초 뒤 상대 표시가 보일 때만 PPPoE 를 건다(종료와 시작 사이 10.5초).
   wgdual 은 ppp0 없이 먼저 떠도 ppp0 가 생기면 회선 B 를 붙였다(PPPoE 접속 0.3초 + UP 판정 3초).
   급사(2-4)에서는 표시가 없어 44초 뒤 "PPPoE 안 올림" 을 기록하고 걸지 않았다 → 사람이 확인하고 수동 기동. `holdoff` 5 → 60.
3. **keepalived 만 죽으면 두 장비가 동시에 서비스.** `on-exit.sh`(ExecStopPost) + `Restart=on-failure` · `RestartSec=5` 추가.
   상태 파일을 STOP 으로 고쳐 두지 않으면 다시 뜬 keepalived 의 감시가 옛 "MASTER" 를 보고 곧바로 FAULT + HOLD 60초에 걸린다(2-4 복구 때 실제 발생).

## 남은 것

- 터널 B 의 첫 핸드셰이크가 회선 규칙이 깔리기 전에 main 테이블의 default(관리 회선)로 나간다. wgdual 이 곧 규칙을 넣어 경로에서 빠지므로 서비스 영향은 없다.
- 내려간 장비의 `pppoe-isp` 유닛이 failed 로 보인다(pppd 가 SIGTERM 에 종료 코드 5). 기능 영향 없음, `SuccessExitStatus=5` 로 정리 가능.
- 수동 복귀 전에 받을 장비가 BACKUP 인지 확인할 것 — FAULT(HOLD) 중에 넘기면 MASTER 공백이 생긴다(2-4 복구에서 4.6초).
- 두 장비가 같은 회선(같은 방화벽·같은 모뎀·같은 본사)을 쓰므로 상류 장애는 절체로 살아나지 않고, 두 장비가 약 80초마다 MASTER 를 주고받는다.

## 후속 (2026-12-04 오후 ~ 12-05)

- NF01M 보안 패치·재부팅(커널 5.15.0-204): NF01B 로 넘김 → 업그레이드 → 재부팅(관리 접속 35초 뒤 복귀, BACKUP 으로 뜸) → 되돌림. 넘길 때마다 끊김 0.8초.
- 재부팅에서 본 것: MASTER 일 때만 생기는 enp1s0 default 에 기대던 유닛은 BACKUP 에서 기동하지 못한다. 관리 회선이 DHCP 주소를 받기 전에 뜨는 oneshot 유닛은 실패한다(재시도 설정으로 해결).
- `pppoe-isp` failed 표시는 `SuccessExitStatus=5` 드롭인으로 정리(`ha/pppoe-isp-exit5.conf`).
- 시험 주소용 dummy 인터페이스 이름을 `wgdtest` → `wgdual` 로 바꿨다(위 본문의 표기는 시험 당시 이름).
- 12-04 15:00 부터 20시간: 절체 0회, 본사 → 지사 ping(1초) 손실 — ECMP 0.075 %, 터널 A 단독 0.57 %, 터널 B 단독 0.09 %. 회선 A 가 분당 26~39개씩 빠진 구간에도 ECMP 는 분당 5개 이하.
- 본사 쪽 설치 스크립트 `wgdual/server/` 추가(실서버 적용 전, 임시 폴더 설치로만 확인).
