# 순수 WireGuard 2개 + ECMP, wgdual 0.1.0 기능 시험 (2026-11-29, J1900 .92↔.93)

배경: NF01M(J1900) 터널(mt.2 + WG)이 회선 합(약 1.1 Gbps)의 12~15 %(TCP 143~179 Mbps)에 그쳤고 병목은 패킷당 커널 처리(CPU).
같은 J1900 에서 순수 WG 만은 597~755 Mbps → 데이터를 커널 WG 에만 두고 라우팅으로 두 회선을 묶는 안(B안)을 검증.
시험망 기존 터널 wgp1(경로 A, egress 30 ms)·wgp2(경로 B, 54 ms), `fib_multipath_hash_policy=1`(L4), 손실 없음.

## 1. 처리량 (`run_wgecmp.sh`, -P30 30 s)

| 구성 | 상향 | 하향 | 재전송 상/하 | 터널 분산(.92 송신/수신 MB) |
|---|---|---|---|---|
| A만 (wgp1) | 482 | 425 | 17,801 / 8,847 | — |
| B만 (wgp2) | 328 | 762 | 17,796 / 4,981 | — |
| **ECMP (A+B)** | **1,170** | **1,160** | 6,509 / 18,771 | 2,318/2,473 · 2,753/2,009 |
| (비교) mt.2 workers 3 + WG | 269~303 | 270~295 | | |

ECMP 중 client 4코어 유휴 17~26 % (WG 암호화가 코어에 나뉨).

## 2. 단절 — 사람이 5 s 뒤 라우트에서 A 제거 (`run_wgecmp.sh` ④)
차단 직후 약 600~700 Mbps(A 연결 정지) → 제거 1~2 s 뒤 약 800 Mbps(B) → ECMP 복귀 1 s 안에 1.2 Gbps. 60 s 평균 1.01 Gbps, 30 연결 모두 완료.

## 3. wgdual 0.1.0 이 감지·전환 (`run_wgdual.sh`)
양쪽 wgdual(interval 100 ms, down 600 ms, up 3000 ms, adopt = yes). 20 s 에 A 의 WG UDP 차단, 40 s 해제. 라우트 수작업 없음.

| 사건 | 시각 | |
|---|---|---|
| A 차단 | 20:17:58.514 | |
| client A DOWN → 라우트 B | 20:17:59.194 | **0.68 s** |
| server A DOWN → 라우트 B | 20:17:59.066 | **0.55 s** |
| A 해제 | 20:18:18.138 | |
| 양쪽 A UP → ECMP | 20:18:21.27~.30 | 3.1 s (up-ms) |

1초 처리량: 정상 140~158 MB/s → 차단 직후 1 s 25.8 MB/s → B 만 약 90 MB/s → 복귀 145~155 MB/s.
60 s 평균 **1.04 Gbps**, 30 연결 모두 완료, ping(0.1 s) 650 중 8 손실(연속 7 = 약 0.7 s).

원복: wgdual 종료, proto 244 라우트 0, 10.90/10.88 → rq-wg 복귀, WGE 0줄.

## 4. 수정본 재검증 (`run_wgdual2.sh`, 독립 리뷰 반영본 d5652a4, 21:23~21:26)
① 경로 A 차단: server DOWN 0.52 s · client 0.56 s, 60 s 평균 1.06 Gbps, 30 연결 완료, ping 650 중 7 손실.
② .92 `wgp1` 삭제·재생성(ifindex 10 → 74): 커널이 ECMP 라우트 전체를 지움 → client 0.18 s 에 `ifindex 10 -> 0` 감지·라우트를 B 로 재생성,
재생성 뒤 새 ifindex 로 소켓 재오픈(주소 붙기 전 1회 실패 후 재시도) → 3 s 뒤 ECMP 복귀. 60 s 평균 1.09 Gbps, 30 연결 완료.

## 5. 0.2.0 회선 관리(line) — 같은 서버 주소로 두 터널 (`run_wgline.sh`, 22:42~22:44)
시험용 WG wgdA·wgdB 를 새로 만들어(기존 wgp1·wgp2 무변경) 두 터널 모두 172.31.10.1 로. .92 `line L1 enp4s0 table 101 fwmark 0x51 gw 172.31.10.1 src 172.31.10.2`,
`line L2 enp1s0 table 102 fwmark 0x52 gw 172.31.20.1 src 172.31.20.2`.
- wgdual 이 rule 1000/1010(proto 244), 테이블마다 default + blackhole(metric 4294967295) 설치. `route get 172.31.10.1 mark 0x52` → enp1s0 src 172.31.20.2,
  server 가 본 B endpoint 172.31.20.2. 19 s 회선별 터널 UDP: enp4s0 A 5,560,896 · B 0 / enp1s0 A 0 · B 6,903,148.
- .92 enp1s0 10 s link down: line L2 down 0.15 s(테이블 102 은 blackhole 만), 양쪽 B DOWN 0.61~0.65 s. **단절 중 enp4s0 로 나간 B UDP 0**(새지 않음).
  up 뒤 링크 재협상 2.9 s 후 테이블 102 default 복구, +3.1 s ECMP 복귀.
- 60 s 평균 864 Mbps, 30 연결 완료, ping 0.77 % 손실. **복귀 직후 약 10 s 동안 58~80 MB/s 로 낮음**(A·차단 시험은 1 s 안에 회복) — 실제 NIC 링크 재협상 직후의 불안정 또는 B 재합류 재정렬로 추정, up-ms 를 늘려 재확인 필요.
- 정리 뒤 남은 것 없음(wgdual·wgdA/B·rule·table 101/102·WGL), enp1s0 up·주소 그대로.
