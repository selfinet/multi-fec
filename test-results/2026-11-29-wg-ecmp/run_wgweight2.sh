#!/bin/bash
# run_wgweight2 — ww1 + 경로 A 임의 손실 0.05 %(실회선의 흐름당 ~13 Mbps 제한 재현) — wgdual 0.3.0 경로 가중치(path ... weight N) 시험 (2026-11-30, 사용자 "가중치 2:1로 시험망에서 확인해 줘")
#   실회선 NF01 에서 본 것: 터널 B(ppp0)는 ~145 Mbps 에서 막히고 A 는 흐름 수에 비례(흐름당 ~13 Mbps) → ECMP 해시 분배에 따라 합계가 286~409 로 흔들림.
#   재현: 기존 기준선 netem(A 30 ms·B 54 ms 편도)에 rate 만 더한다 — A 300 Mbit · B 150 Mbit(양방향, 큐 limit 은 BDP+α 로 줄임).
#   .92·.93 에 시험용 WG wgdA·wgdB(51911·51912) + wgdual. 하향(hq → ue) ECMP -P30 -O10 -t20 을 가중치 1:1 / 2:1 번갈아 10회씩.
#   끝나면 netem 을 기준선 그대로 되돌리고(전후 비교), 만든 것 전부 삭제 + lib.sh restore.
RUN=ww2; RAW=rawww2
cd "$(dirname "$0")"; mkdir -p $RAW; . ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/lib.sh
J="-o ConnectTimeout=30 $J -o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm-%C -o ControlPersist=900"
rsr() { local t; for t in 1 2 3 4 5 6; do rsh "$@" && return 0; echo "  (ssh 재시도 $t)"; sleep 4; done; echo "!! ssh 6회 실패"; return 1; }
BIN=~/wgdual-wt/wgdual/wgdual; MD5=$(md5sum $BIN | cut -c1-8)
echo "== setup $(date +%T) wgdual $($BIN --version) $MD5"
for h in $C $S; do ok=0; for t in 1 2 3 4; do scp -q $J $BIN $h:/root/rq/wgdual.t 2>/dev/null && [ "$(rsr $h 'md5sum /root/rq/wgdual.t | cut -c1-8')" = "$MD5" ] && { ok=1; break; }; sleep 3; done; [ $ok = 1 ] || { echo "!! 업로드 실패 $h"; exit 1; }; done
for h in $C $S; do rsr $h 'echo "$MFROLE 기존 wgdA/B $(ip -br link show wgdA wgdB 2>/dev/null | wc -l) wgdual $(pgrep -xc wgdual.t) iperf $(pgrep -xc iperf3) mf $(pgrep -c mmulti-fec) hash_policy $(sysctl -n net.ipv4.fib_multipath_hash_policy)"
  { tc qdisc show dev enp4s0; tc qdisc show dev enp1s0; tc filter show dev enp4s0 | grep -E "match|flowid"; } > /root/rq/ww_tc_before.txt; wc -l < /root/rq/ww_tc_before.txt | xargs echo "  tc 스냅샷 줄"'; done
[ "${DRY:-0}" = 1 ] && exit 0

SHAPE_ON='tc qdisc change dev enp4s0 parent 1:1 handle 10: netem limit 2500 delay 30ms loss 0.05% rate 300mbit
  tc qdisc change dev enp1s0 root handle 8003: netem limit 2000 delay 54ms rate 150mbit
  echo "$MFROLE A: $(tc qdisc show dev enp4s0 parent 1:1 | cut -d" " -f6-) / B: $(tc qdisc show dev enp1s0 | head -1 | cut -d" " -f6-)"'
# 끄기: netem change 는 빠진 인자(rate·loss)를 이전 값으로 남긴다(ww1 에서 확인) → lib.sh NETEM_RESTORE 로 기준선을 다시 만들고 시험 전 스냅샷과 비교
SHAPE_OFF="$NETEM_RESTORE"'
  { tc qdisc show dev enp4s0; tc qdisc show dev enp1s0; tc filter show dev enp4s0 | grep -E "match|flowid"; } > /root/rq/ww_tc_after.txt
  diff -q /root/rq/ww_tc_before.txt /root/rq/ww_tc_after.txt >/dev/null && echo "$MFROLE 시험 전 스냅샷과 일치" || { echo "$MFROLE 스냅샷 불일치"; diff /root/rq/ww_tc_before.txt /root/rq/ww_tc_after.txt; }; true'
CLEAN='for p in $(pgrep -x wgdual.t); do kill $p; done; sleep 1
  ip route flush table 101 2>/dev/null; ip route flush table 102 2>/dev/null; for pr in 1000 1010; do ip rule del pref $pr 2>/dev/null; done
  ip link del wgdA 2>/dev/null; ip link del wgdB 2>/dev/null; rm -rf /root/rq/wgl
  echo "$MFROLE 정리: wgdual $(pgrep -xc wgdual.t) wgdA/B $(ip -br link show type wireguard | grep -c wgd) rule244 $(ip rule | grep -c "proto 244")"'
trap 'echo "== fin $(date +%T)"; for h in $C $S; do rsr $h "$CLEAN"; rsr $h "$SHAPE_OFF"; done; restore' EXIT

for h in $C $S; do rsr $h 'umask 077; mkdir -p /root/rq/wgl && cd /root/rq/wgl && wg genkey > a.key && wg genkey > b.key && echo "$(wg pubkey < a.key) $(wg pubkey < b.key)"' > /tmp/wgw_pub_$(role $h); done
read CA CB < /tmp/wgw_pub_client92; read SA SB < /tmp/wgw_pub_server93; rm -f /tmp/wgw_pub_*
PA=$(wg genpsk); PB=$(wg genpsk)
for h in $C $S; do printf '%s\n%s\n' "$PA" "$PB" | rsh $h 'umask 077; cd /root/rq/wgl; { read a; read b; echo "$a" > a.psk; echo "$b" > b.psk; }'; done; unset PA PB
rsr $S "cd /root/rq/wgl; ip link add wgdA type wireguard && wg set wgdA listen-port 51911 private-key a.key peer $CA preshared-key a.psk allowed-ips 10.92.1.2/32,10.88.1.0/24 && ip addr add 10.92.1.1 peer 10.92.1.2/32 dev wgdA && ip link set mtu 1300 up dev wgdA
  ip link add wgdB type wireguard && wg set wgdB listen-port 51912 private-key b.key peer $CB preshared-key b.psk allowed-ips 10.92.2.2/32,10.88.1.0/24 && ip addr add 10.92.2.1 peer 10.92.2.2/32 dev wgdB && ip link set mtu 1300 up dev wgdB"
rsr $C "cd /root/rq/wgl; ip link add wgdA type wireguard && wg set wgdA fwmark 0x51 private-key a.key peer $SA preshared-key a.psk endpoint 172.31.10.1:51911 allowed-ips 10.92.1.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.1.2 peer 10.92.1.1/32 dev wgdA && ip link set mtu 1300 up dev wgdA
  ip link add wgdB type wireguard && wg set wgdB fwmark 0x52 private-key b.key peer $SB preshared-key b.psk endpoint 172.31.10.1:51912 allowed-ips 10.92.2.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.2.2 peer 10.92.2.1/32 dev wgdB && ip link set mtu 1300 up dev wgdB"
KEY=$($BIN --genkey)
# conf <weightA> <weightB> : 양쪽 설정을 다시 쓰고 wgdual 재기동
conf() { local wa=$1 wb=$2
  rsr $C "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = ww-c\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.90.0.0/24\nadopt = yes\nline = L1 dev enp4s0 table 101 fwmark 0x51 gw 172.31.10.1 src 172.31.10.2\nline = L2 dev enp1s0 table 102 fwmark 0x52 gw 172.31.20.1 src 172.31.20.2\npath = A dev wgdA local 10.92.1.2 peer 10.92.1.1 line L1 endpoint 172.31.10.1 weight $wa\npath = B dev wgdB local 10.92.2.2 peer 10.92.2.1 line L2 endpoint 172.31.10.1 weight $wb\nexclude-dev = ue0\n' > /root/rq/wgl/c.conf"
  rsr $S "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = ww-s\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.88.1.0/24\nadopt = yes\npath = A dev wgdA local 10.92.1.1 peer 10.92.1.2 weight $wa\npath = B dev wgdB local 10.92.2.1 peer 10.92.2.2 weight $wb\nexclude-dev = hq0\n' > /root/rq/wgl/s.conf"
  for h in $C $S; do local f=c; [ $h = $S ] && f=s
    rsr $h "for p in \$(pgrep -x wgdual.t); do kill \$p; done; sleep 1; cd /root/rq/wgl; (setsid timeout 2400 /root/rq/wgdual.t --config /root/rq/wgl/$f.conf >> wd.log 2>&1 < /dev/null &)"; done
  sleep 6
  rsr $S 'echo "  $MFROLE managed: $(ip route show 10.88.1.0/24 | tr -s " \n" " ")"'
  rsr $C 'echo "  $MFROLE managed: $(ip route show 10.90.0.0/24 | tr -s " \n" " ")"'; }

for h in $C $S; do rsr $h "cd /root/rq; for f in *.pid; do kill \$(cat \$f) 2>/dev/null; done; pkill -x iperf3; sleep 1"; done
rsr $S "cd /root/rq; (setsid timeout 2400 ip netns exec hq iperf3 -s > iperf_hq_${RUN}.log 2>&1 < /dev/null &)"
setrps 0
echo "== check $(date +%T)"; conf 1 1
rsr $C "/root/rq/wgdual.t --config /root/rq/wgl/c.conf --check | sed -n '/checks:/,\$p'" | grep -E 'ERR|FAIL' && echo "!! check 오류"
echo "== shape $(date +%T)"; for h in $C $S; do rsr $h "$SHAPE_ON"; done
rsr $C "ip netns exec ue ping -c 5 -i 0.3 -q 10.90.0.10 | tail -2 | paste -sd' '"
TB='printf "%s %s" $(cat /sys/class/net/wgdA/statistics/tx_bytes) $(cat /sys/class/net/wgdB/statistics/tx_bytes)'
# one <name> : 하향 ECMP 1회, 합계와 터널별(서버 송신 바이트) 기록
one() { local n=$1 b0 b1 r
  b0=$(rsr $S "$TB"); r=$(rsh $C "timeout 75 ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -O 10 -t 20 -R --connect-timeout 5000 2>&1 | grep -E 'SUM.*receiver|error' | tail -1"); b1=$(rsr $S "$TB")
  echo "$b0 $b1" | awk -v n="$n" -v t="$(date +%T)" -v r="$(echo "$r" | grep -oE '[0-9.]+ [MG]bits/sec|error.*')" '{a=$3-$1; b=$4-$2; printf "RES %s %s %s | A %.0f%% B %.0f%% (A %d MB B %d MB)\n", n, t, r, 100*a/(a+b), 100*b/(a+b), a/1e6, b/1e6}'
  sleep 4; }
echo "== 단독 확인 (가중치 1:0 / 0:1 대신 경로 하나만 살린 ECMP 대신: 1:1 로 시작)"
for r in $(seq 1 10); do
  if [ $((r%2)) = 1 ]; then conf 1 1; one "r$r w11"; conf 2 1; one "r$r w21"
  else conf 2 1; one "r$r w21"; conf 1 1; one "r$r w11"; fi; done
for h in $C $S; do echo "-- $(role $h) wgdual log (요약)"; rsr $h "grep -cE 'DOWN' /root/rq/wgl/wd.log | xargs echo '  DOWN 수'; grep -E 'route .* ->' /root/rq/wgl/wd.log | tail -3 | cut -c1-150"; done
echo "done $(date +%T)"
