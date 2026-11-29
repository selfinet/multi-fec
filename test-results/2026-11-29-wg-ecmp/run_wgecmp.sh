#!/bin/bash
# run_wgecmp — 순수 WireGuard 2개(회선별) + ECMP(연결별 분산) 검증 (2026-11-29, 사용자 "B로 하는데 우선 1번부터 진행해 봐")
#   목적: multi-fec 없이 커널 WG 두 개를 라우팅으로 묶는 B안(wgdual)이 만들 가치가 있는지 — 처리량·회선 분산·한 회선 단절 시 거동.
#   시험망 기존 터널: wgp1(경로 A 172.31.10.x, egress 30 ms) · wgp2(경로 B 172.31.20.x, 54 ms). fib_multipath_hash_policy=1(L4) 양쪽 이미 설정.
#   ① A만 ② B만 ③ ECMP(A+B) — 각 -P30 상·하 30 s  ④ ECMP 하향 60 s 중 20 s 에 A 의 WG UDP 차단, 25 s 에 라우트에서 A 제거(감시 프로그램이 5 s 에 감지했다고 가정),
#      45 s 에 차단 해제, 50 s 에 ECMP 복귀. 1초 단위 처리량.
#   런타임만 바꾼다(라우트·iptables 체인 WGE). 끝나면 lib.sh restore 로 rq-wg 라우트 복귀 + WGE 제거.
RUN=we1; RAW=rawwe1
cd "$(dirname "$0")"; . ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/lib.sh
J="-o ConnectTimeout=30 $J -o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm-%C -o ControlPersist=600"
rsr() { local t; for t in 1 2 3 4 5 6; do rsh "$@" && return 0; echo "  (ssh 재시도 $t)"; sleep 4; done; echo "!! ssh 6회 실패"; return 1; }
WGE_DOWN='iptables -D OUTPUT -j WGE 2>/dev/null; iptables -D INPUT -j WGE 2>/dev/null; iptables -F WGE 2>/dev/null; iptables -X WGE 2>/dev/null; echo "$MFROLE WGE 줄 $(iptables -S | grep -c WGE)"'
nh() { rsr $C "ip route replace 10.90.0.0/24 $1"; rsr $S "ip route replace 10.88.1.0/24 $1"; }
WGB='for i in wgp1 wgp2; do printf "%s %s " $(cat /sys/class/net/$i/statistics/tx_bytes) $(cat /sys/class/net/$i/statistics/rx_bytes); done'
echo "== setup $(date +%T)"
for h in $C $S; do rsr $h "echo \"\$MFROLE mf=\$(pgrep -c mmulti-fec-dist)+\$(pgrep -c multi-fec-dist) iperf=\$(pgrep -xc iperf3) hash=\$(sysctl -n net.ipv4.fib_multipath_hash_policy) \$(wg show wgp1 latest-handshakes | cut -f2) \$(wg show wgp2 latest-handshakes | cut -f2) now=\$(date +%s)\""; done
[ "${DRY:-0}" = 1 ] && exit 0
for h in $C $S; do rsr $h "cd /root/rq; for f in *.pid; do kill \$(cat \$f) 2>/dev/null; done; pkill -x iperf3; sleep 1"; done
rsr $S "cd /root/rq; (setsid timeout 3600 ip netns exec hq iperf3 -s > iperf_hq_${RUN}.log 2>&1 < /dev/null &)"
rsr $C 'iptables -N WGE && iptables -I OUTPUT 1 -j WGE && iptables -I INPUT 1 -j WGE && echo "$MFROLE WGE 준비(비어 있음)"'
trap 'rsr $C "$WGE_DOWN"; restore' EXIT
setrps 0
var() { local v=$1 r=$2 b0 b1
  echo "== $v ($r) $(date +%T)"; nh "$r"; sleep 3
  rsr $C "ip netns exec ue ping -c 5 -i 0.3 -q 10.90.0.10 | tail -2 | paste -sd' '"
  b0=$(rsh $C "$WGB"); run ${v}_up 30 ""; run ${v}_dn 30 "-R"; b1=$(rsh $C "$WGB")
  echo "$b0 $b1" | awk '{printf "  .92 wgp1/wgp2 송신 MB %.0f / %.0f · 수신 MB %.0f / %.0f\n", ($5-$1)/1e6, ($7-$3)/1e6, ($6-$2)/1e6, ($8-$4)/1e6}'; }
var A "dev wgp1"
var B "dev wgp2"
var E "nexthop dev wgp1 nexthop dev wgp2"
echo "== 단절 시험 (ECMP 하향 60 s, 20 s 차단 → 25 s A 제거 → 45 s 해제 → 50 s ECMP) $(date +%T)"
nh "nexthop dev wgp1 nexthop dev wgp2"; sleep 3
rsh $C "cd /root/rq; (ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -t 60 -R -i 1 --forceflush --timestamps='%T ' > ${RUN}_cut.txt 2>&1 < /dev/null &)"
T0=$(date +%s); at() { while [ $(( $(date +%s) - T0 )) -lt $1 ]; do sleep 0.2; done; }
at 20; rsr $C 'iptables -A WGE -p udp -d 172.31.10.1 --dport 51901 -j DROP; iptables -A WGE -p udp -s 172.31.10.1 --sport 51901 -j DROP; echo "$MFROLE $(date +%T.%3N) A 차단"'
at 25; nh "dev wgp2"; echo "  $(date +%T) 라우트 A 제거"
at 45; rsr $C 'iptables -F WGE; echo "$MFROLE $(date +%T.%3N) A 차단 해제"'
at 50; nh "nexthop dev wgp1 nexthop dev wgp2"; echo "  $(date +%T) ECMP 복귀"
at 66; rsr $C "cat /root/rq/${RUN}_cut.txt" > $RAW/cut.txt
grep -E 'SUM' $RAW/cut.txt | grep -v -E 'sender|receiver' | awk '{print $1, $(NF-3), $(NF-2)}' | paste -sd' ' | fold -w 200
grep -E 'SUM.*(sender|receiver)' $RAW/cut.txt
stopall; rget
echo "done $(date +%T)"
