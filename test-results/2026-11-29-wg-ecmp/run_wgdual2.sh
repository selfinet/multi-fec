#!/bin/bash
# run_wgdual2 — wgdual 수정본(d5652a4) 재검증: ① 경로 A 차단(run_wgdual 과 같음) ② .92 wgp1 삭제·재생성(ifindex 바뀜)
# (원문) run_wgdual — wgdual 0.1.0 기능 시험 (2026-11-29, 사용자 "진행해"): 감시·라우트 전환을 사람 대신 wgdual 이 한다.
#   .92·.93 에 wgdual(wgp1·wgp2, 같은 키), 관리 라우트 .92 10.90.0.0/24 · .93 10.88.1.0/24 (adopt = yes, proto 244 로 넘겨받음).
#   ECMP 하향 -P30 60 s 중 20 s 에 .92 에서 경로 A WG UDP 양방향 차단, 40 s 에 해제. 라우트는 손대지 않는다(wgdual 이 한다).
#   끝나면 wgdual 종료, lib.sh restore(10.90/10.88 → rq-wg nexthop), WGE 제거.
RUN=wd2; RAW=rawwd2
cd "$(dirname "$0")"; . ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/lib.sh
J="-o ConnectTimeout=30 $J -o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm-%C -o ControlPersist=600"
rsr() { local t; for t in 1 2 3 4 5 6; do rsh "$@" && return 0; echo "  (ssh 재시도 $t)"; sleep 4; done; echo "!! ssh 6회 실패"; return 1; }
BIN=~/wgdual-wt/wgdual/wgdual; MD5=$(md5sum $BIN | cut -c1-8)
WGE_DOWN='iptables -D OUTPUT -j WGE 2>/dev/null; iptables -D INPUT -j WGE 2>/dev/null; iptables -F WGE 2>/dev/null; iptables -X WGE 2>/dev/null; echo "$MFROLE WGE 줄 $(iptables -S | grep -c WGE)"'
WGP1_FIX='[ -e /sys/class/net/wgp1 ] || { ip link add wgp1 type wireguard && wg setconf wgp1 /root/rq/wgp1.saved && ip addr add 10.91.1.2 peer 10.91.1.1/32 dev wgp1 && ip link set mtu 1420 up dev wgp1; }; rm -f /root/rq/wgp1.saved; echo "$MFROLE wgp1 $(cat /sys/class/net/wgp1/operstate 2>/dev/null) $(wg show wgp1 endpoints | cut -f2) saved=$(ls /root/rq/wgp1.saved 2>/dev/null | wc -l)"'
WD_STOP='for p in $(pgrep -x wgdual.t); do kill $p; done; sleep 1; echo "$MFROLE wgdual $(pgrep -xc wgdual.t)"; rm -f /root/rq/wgd.key; echo "  $MFROLE route: $(ip route show proto 244 | wc -l) proto244"'
echo "== setup $(date +%T) wgdual $MD5"
for h in $C $S; do ok=0; for t in 1 2 3 4; do scp -q $J $BIN $h:/root/rq/wgdual.t 2>/dev/null && [ "$(rsh $h 'md5sum /root/rq/wgdual.t | cut -c1-8')" = "$MD5" ] && { ok=1; break; }; sleep 3; done; [ $ok = 1 ] || { echo "!! 업로드 실패 $h"; exit 1; }; done
KEY=$($BIN --genkey)
rsr $C "umask 077; echo $KEY > /root/rq/wgd.key; printf 'name = wd-c\nkey-file = /root/rq/wgd.key\nstatus-dir = /root/rq/wgd-st\nroute = 10.90.0.0/24\nadopt = yes\npath = A dev wgp1 local 10.91.1.2 peer 10.91.1.1 endpoint 172.31.10.1 egress enp4s0\npath = B dev wgp2 local 10.91.2.2 peer 10.91.2.1 endpoint 172.31.20.1 egress enp1s0\nexclude-dev = ue0\n' > /root/rq/wgd.conf; /root/rq/wgdual.t --config /root/rq/wgd.conf --check | tail -4"
rsr $S "umask 077; echo $KEY > /root/rq/wgd.key; printf 'name = wd-s\nkey-file = /root/rq/wgd.key\nstatus-dir = /root/rq/wgd-st\nroute = 10.88.1.0/24\nadopt = yes\npath = A dev wgp1 local 10.91.1.1 peer 10.91.1.2 endpoint 172.31.10.2 egress enp4s0\npath = B dev wgp2 local 10.91.2.1 peer 10.91.2.2 endpoint 172.31.20.2 egress enp1s0\nexclude-dev = hq0\n' > /root/rq/wgd.conf; /root/rq/wgdual.t --config /root/rq/wgd.conf --check | tail -4"
unset KEY
[ "${DRY:-0}" = 1 ] && { for h in $C $S; do rsr $h "rm -f /root/rq/wgd.key /root/rq/wgd.conf"; done; exit 0; }
for h in $C $S; do rsr $h "cd /root/rq; for f in *.pid; do kill \$(cat \$f) 2>/dev/null; done; pkill -x iperf3; sleep 1"; done
rsr $S "cd /root/rq; (setsid timeout 3600 ip netns exec hq iperf3 -s > iperf_hq_${RUN}.log 2>&1 < /dev/null &)"
rsr $C 'iptables -N WGE && iptables -I OUTPUT 1 -j WGE && iptables -I INPUT 1 -j WGE && echo "$MFROLE WGE 준비"'
trap 'rsr $C "$WGP1_FIX"; for h in $C $S; do rsr $h "$WD_STOP"; done; rsr $C "$WGE_DOWN"; restore' EXIT
rsr $C 'umask 077; wg showconf wgp1 > /root/rq/wgp1.saved && echo "$MFROLE wgp1 설정 저장 $(grep -c "^\[" /root/rq/wgp1.saved) 절, $(ip -br addr show wgp1 | cut -c1-60)"' 
setrps 0
for h in $C $S; do rsr $h "cd /root/rq; mkdir -p wgd-st; (setsid timeout 900 ./wgdual.t --config /root/rq/wgd.conf > wgd_${RUN}.log 2>&1 < /dev/null &)"; done
sleep 6
for h in $C $S; do rsh $h "echo \"  \$MFROLE \$(ip route show proto 244 | tr -s ' \n' ' ')\"; cat /root/rq/wgd-st/*.status | cut -c1-260"; done
rsr $C "ip netns exec ue ping -c 5 -i 0.3 -q 10.90.0.10 | tail -2 | paste -sd' '"
echo "== 단절 시험 (ECMP 하향 60 s, 20 s 에 A 차단, 40 s 해제 — 라우트는 wgdual 이 바꾼다) $(date +%T)"
rsh $C "cd /root/rq; (ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -t 60 -R -i 1 --forceflush --timestamps='%T ' > ${RUN}_cut.txt 2>&1 < /dev/null &); (ip netns exec ue ping -D -i 0.1 -c 650 -W 1 10.90.0.10 > ${RUN}_ping.txt 2>&1 < /dev/null &)"
T0=$(date +%s); at() { while [ $(( $(date +%s) - T0 )) -lt $1 ]; do sleep 0.2; done; }
at 20; rsr $C 'iptables -A WGE -p udp -d 172.31.10.1 --dport 51901 -j DROP; iptables -A WGE -p udp -s 172.31.10.1 --sport 51901 -j DROP; echo "$MFROLE $(date +%T.%3N) A 차단"'
at 30; for h in $C $S; do rsh $h "echo \"  \$MFROLE \$(date +%T) \$(ip route show proto 244 | tr -s ' \n' ' ')\""; done
at 40; rsr $C 'iptables -F WGE; echo "$MFROLE $(date +%T.%3N) A 차단 해제"'
at 50; for h in $C $S; do rsh $h "echo \"  \$MFROLE \$(date +%T) \$(ip route show proto 244 | tr -s ' \n' ' ')\""; done
at 68
rsr $C "cat /root/rq/${RUN}_cut.txt" > $RAW/cut.txt; rsr $C "cat /root/rq/${RUN}_ping.txt" > $RAW/ping.txt
grep -E 'SUM' $RAW/cut.txt | grep -v -E 'sender|receiver' | awk '{printf "%s %s%s  ", $1, $(NF-3), substr($(NF-2),1,1)} NR%6==0{print ""}'; echo
grep -E 'SUM.*(sender|receiver)' $RAW/cut.txt
echo "-- ping(0.1 s) loss: $(tail -2 $RAW/ping.txt | head -1)"

echo "== 재생성 시험 (ECMP 하향 60 s, 20 s 에 .92 wgp1 삭제, 30 s 에 같은 설정으로 재생성) $(date +%T)"
sleep 8
rsh $C "cd /root/rq; (ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -t 60 -R -i 1 --forceflush --timestamps='%T ' > ${RUN}_re.txt 2>&1 < /dev/null &); (ip netns exec ue ping -D -i 0.1 -c 650 -W 1 10.90.0.10 > ${RUN}_reping.txt 2>&1 < /dev/null &)"
T0=$(date +%s)
at 20; rsr $C 'echo "$MFROLE $(date +%T.%3N) wgp1 삭제 (ifindex $(cat /sys/class/net/wgp1/ifindex))"; ip link del wgp1; echo "  route: $(ip route show 10.90.0.0/24 | tr -s " \n" " ")"'
at 22; rsh $C "echo \"  \$MFROLE \$(date +%T) \$(ip route show 10.90.0.0/24 | tr -s ' \n' ' ')\""
at 30; rsr $C 'ip link add wgp1 type wireguard && wg setconf wgp1 /root/rq/wgp1.saved && ip addr add 10.91.1.2 peer 10.91.1.1/32 dev wgp1 && ip link set mtu 1420 up dev wgp1; echo "$MFROLE $(date +%T.%3N) wgp1 재생성 (ifindex $(cat /sys/class/net/wgp1/ifindex))"'
at 40; for h in $C $S; do rsh $h "echo \"  \$MFROLE \$(date +%T) \$(ip route show proto 244 | tr -s ' \n' ' ')\""; done
at 68
rsr $C "cat /root/rq/${RUN}_re.txt" > $RAW/re.txt; rsr $C "cat /root/rq/${RUN}_reping.txt" > $RAW/reping.txt
grep -E 'SUM' $RAW/re.txt | grep -v -E 'sender|receiver' | awk '{printf "%s %s%s  ", $1, $(NF-3), substr($(NF-2),1,1)} NR%6==0{print ""}'; echo
grep -E 'SUM.*(sender|receiver)' $RAW/re.txt
echo "-- ping(0.1 s) loss: $(tail -2 $RAW/reping.txt | head -1)"
for h in $C $S; do echo "-- $(role $h) wgdual log"; rsh $h "grep -vE '^\$' /root/rq/wgd_${RUN}.log | cut -c1-160"; done
stopall; rget
echo "done $(date +%T)"
