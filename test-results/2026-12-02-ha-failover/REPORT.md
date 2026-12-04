# 장비 이중화 절체 시험 — keepalived + wgdual 0.3.2 (시험망, 2026-12-02 14:06~14:13 KST)

하네스 `run_ha.sh`(sv2) + `ha_branch.sh`(.92 에서 도는 시간표), 스크립트 `wgdual/ha/chk-wgdual.sh`·`notify-wgdual.sh`. 원자료 `rawha/`(2차, 유효) · `rawha_try1/`(1차, 무효).
지사 두 장비 = `.92` 안의 netns `hM`(우선순위 110)·`hB`(100), PC = `hpc`, 본사 = `.93`. 회선 A = enp4s0 위 macvlan(왕복 30 ms), B = enp1s0 위 macvlan(왕복 110 ms).
keepalived 2.2.8: `state BACKUP` · `nopreempt` · `advert_int 1` · unicast · `vrrp_script` interval 2 / fall 3 / rise 2(weight 없음 → FAULT). 스크립트 GRACE 12 s · HOLD 30 s · STALE 5 s.
MASTER 만 WG wgdA·wgdB(두 장비가 같은 키·같은 터널 주소)와 wgdual 을 띄운다. 부하 없음 — `hpc → 10.90.0.10` ping 0.1 s 1400개.

## 결과 (2차)

| 사건 | 시각 | 절체 | ping 끊김 |
|---|---|---|---|
| E1 MASTER(hM) 회선 A 만 down 10 s | 14:10:38.72 | **없음** (wgdual 이 0.65 s 에 A 제외, 복구 3.1 s 뒤 재합류) | **0.7 s** (7개) |
| E2 MASTER(hM) 장비 장애 (프로세스 kill -9 + 인터페이스 전부 down) | 14:11:03.77 | hB MASTER **3.12 s** 뒤(14:11:06.89), 터널·wgdual 기동 0.1 s | **3.1 s** (31개) |
| hM 재기동 | 14:11:23.85 | hM 은 BACKUP 으로 남음(nopreempt), 터널 안 띄움 | 0 |
| E3 MASTER(hB) 두 회선 모두 down | 14:11:39.10 | hB FAULT **5.63 s** 뒤(14:11:44.73) → hM MASTER 0.57 s 뒤(14:11:45.30) | **6.3 s** (62개) |
| hB 두 회선 복구 | 14:12:04.21 | hB 는 HOLD 30 s 동안 FAULT 유지 → 14:12:16.72 BACKUP. hM 계속 MASTER | 0 |

전체 1400개 중 100개 손실(7.1 %) = 위 세 구간 합. 끝 상태 hM MASTER(VIP 보유, 터널 A·B alive) · hB BACKUP.

- E3 에서 FAULT 뒤 0.57 s 만에 넘어간 것은 keepalived 가 FAULT 로 갈 때 우선순위 0 광고를 보내기 때문(장비 장애는 광고가 끊긴 뒤 3.6 s 대기).
- 본사 쪽은 두 터널이 모두 죽어 보이면 라우트를 그대로 둔다(fail open) — 그래서 새 장비가 같은 키로 붙는 즉시 하향이 흐른다. 본사 wgdual 의 UP 판정은 그 뒤 6~24 s(시험이 60 s 안에 절단을 반복해 대기 시간이 2배씩 늘었다).

## 1차 실행에서 드러난 결함 2건 (고친 뒤 2차)
1. **notify 잠금 누수(스크립트 결함).** `notify-wgdual.sh` 가 `flock` 으로 잡은 fd 9 를 `SVC_UP` 이 띄운 wgdual 이 물려받아, 다음 notify(FAULT·BACKUP)가 잠금에서 영영 멈췄다
   → 터널이 안 내려가고 두 장비가 같은 키로 동시에 붙어 본사 endpoint 가 왔다 갔다(끊김 14번, 손실 17.5 %). `9>&-` 로 닫아 넘기게 고쳤다.
   운영은 `systemctl start` 라 물려받지 않지만 스크립트는 고친 것을 쓴다.
2. **main 테이블에 default 가 없으면 `rp_filter=2` 가 터널 응답을 버린다(시험 구성 문제, 운영 의존성).** 시험 netns 에 default 가 없어서 회선 A 가 내려가자
   본사 주소(172.31.10.1)로 가는 경로가 main 에서 사라졌고, 회선 B 로 들어온 응답이 버려져 두 터널이 같이 죽었다. netns 에 default 를 하나 넣어 해결.
   운영 장비도 main 에 본사 공인 IP 로 가는 경로(default)가 하나는 있어야 한다 — NF01M 은 enp3s0(DHCP)·keepalived `virtual_routes`(MASTER 일 때만) 둘이 있다.

## 한계
- 각 1회. PPPoE 없음(회선 B 도 이더넷) — 세션 1개 제한에 따른 B 회선 지연은 이 시험에 없다.
- VRRP 를 LAN 쪽 veth 에 걸었다(운영은 회선 A 와 같은 enp1s0 구간). 운영에서는 enp1s0 링크가 내려가면 keepalived 가 바로 FAULT 다.
- 서비스 기동은 스크립트로 직접 했다(운영은 systemd 유닛). keepalived 2.2.8(운영 NF01M 은 2.2.4).
- 두 장비가 netns 라 "장비 장애"는 프로세스 kill + 인터페이스 down 으로 흉내.

## 원복
2회 모두 하네스가 정리 — .92 netns(hM·hB·hpc·hsw) 0 · macvlan 0 · keepalived 0, .93 wgdual 0 · wgdA/B 0 · 10.88.2.0/24 0,
양쪽 라우트·주소·인터페이스 목록이 시험 전 스냅샷과 일치. 남긴 것: 양쪽 `/root/rq/wgdual.t`, `.92` `/root/rq/ha_out/`, 스냅샷 파일 `/root/rq/ha_*_{before,after}.txt`.
