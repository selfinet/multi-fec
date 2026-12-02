#!/bin/bash
# run_wgfail — wgdual 0.3.0 이중화(물리 단절·원격 단절)와 한 회선 열화(손실·RTT) 시험 (2026-11-30, 사용자 "시험망에 ECMP의 물리적 interface이 down되었을 때 … loss, RTT가 올라가는 경우 확인")
#   대역 제한·손실 없이 기준선 netem(A 30 ms·B 54 ms 편도)만. B 열화는 .91 br-loss netem(m91_bridge.sh), A 열화는 .92·.93 enp4s0 1:1 netem.
#   단절: F1 .92 enp1s0(B) down · F2 .92 enp4s0(A) down · F3 .91 enp2s0 down(B 원격 단절, .92 carrier 유지) — 각 하향 -P30 70 s 중 20 s 에 끊고 40 s 에 복구, 0.1 s ping.
#   실회선 NF01 에서 본 것: 터널 B(ppp0)는 ~145 Mbps 에서 막히고 A 는 흐름 수에 비례(흐름당 ~13 Mbps) → ECMP 해시 분배에 따라 합계가 286~409 로 흔들림.
#   재현: 기존 기준선 netem(A 30 ms·B 54 ms 편도)에 rate 만 더한다 — A 300 Mbit · B 150 Mbit(양방향, 큐 limit 은 BDP+α 로 줄임).
#   .92·.93 에 시험용 WG wgdA·wgdB(51911·51912) + wgdual. 하향(hq → ue) ECMP -P30 -O10 -t20 을 가중치 1:1 / 2:1 번갈아 10회씩.
#   끝나면 netem 을 기준선 그대로 되돌리고(전후 비교), 만든 것 전부 삭제 + lib.sh restore.
RUN=wf1; RAW=rawwf1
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
CLEAN='ip link set enp1s0 up 2>/dev/null; ip link set enp4s0 up 2>/dev/null; iptables -D OUTPUT -j WFC 2>/dev/null; iptables -F WFC 2>/dev/null; iptables -X WFC 2>/dev/null
  for p in $(pgrep -x wgdual.t); do kill $p; done; sleep 1
  ip route flush table 101 2>/dev/null; ip route flush table 102 2>/dev/null; for pr in 1000 1010; do ip rule del pref $pr 2>/dev/null; done
  ip link del wgdA 2>/dev/null; ip link del wgdB 2>/dev/null; rm -rf /root/rq/wgl
  echo "$MFROLE 정리: wgdual $(pgrep -xc wgdual.t) wgdA/B $(ip -br link show type wireguard | grep -c wgd) rule244 $(ip rule | grep -c "proto 244")"'
trap 'echo "== fin $(date +%T)"; ssh $J root@192.168.2.91 "ip link set enp2s0 up"; ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/m91_bridge.sh delay 0 0 | tail -3; for h in $C $S; do rsr $h "$CLEAN"; rsr $h "$SHAPE_OFF"; done; restore' EXIT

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
rsr $C "ip netns exec ue ping -c 5 -i 0.3 -q 10.90.0.10 | tail -2 | paste -sd' '"
TB='printf "%s %s" $(cat /sys/class/net/wgdA/statistics/tx_bytes) $(cat /sys/class/net/wgdB/statistics/tx_bytes)'
M91=~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/m91_bridge.sh
msh() { ssh $J root@192.168.2.91 "$@"; }
TB='printf "%s %s" $(cat /sys/class/net/wgdA/statistics/tx_bytes) $(cat /sys/class/net/wgdB/statistics/tx_bytes)'
conf 1 1
echo "== .91 br-loss $($M91 status | tr -s ' \n' ' ' | cut -c1-200)"
$M91 delay 0 0 | tail -1
# fail <name> <down 명령 호스트> <down> <up> [dir]
fail() { local n=$1 h=$2 dn=$3 up=$4 dir=${5:--R} T0 b0 b1
  echo "== $n $(date +%T)"; rsr $C "rm -f /root/rq/${RUN}_$n.*"
  rsr $C "iptables -N WFC 2>/dev/null; iptables -F WFC; iptables -D OUTPUT -j WFC 2>/dev/null; iptables -I OUTPUT 1 -j WFC; for nic in enp4s0 enp1s0; do for pt in 51911 51912; do iptables -A WFC -o \$nic -p udp -d 172.31.10.1 --dport \$pt -j RETURN; done; done"
  b0=$(rsr $S "$TB")
  rsh $C "cd /root/rq; (ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -t 70 $dir -i 1 --forceflush --timestamps='%T ' > ${RUN}_$n.ip 2>&1 < /dev/null &); (ip netns exec ue ping -D -i 0.1 -c 700 -W 1 10.90.0.10 > ${RUN}_$n.ping 2>&1 < /dev/null &)"
  T0=$(date +%s); at() { while [ $(( $(date +%s) - T0 )) -lt $1 ]; do sleep 0.2; done; }
  at 20; eval "$dn"; echo "  $(date +%T.%3N) down: $dn" | cut -c1-120
  at 26; rsh $C "echo \"  C managed: \$(ip route show 10.90.0.0/24 | tr -s ' \n\t' ' ')\""; rsh $S "echo \"  S managed: \$(ip route show 10.88.1.0/24 | tr -s ' \n\t' ' ')\""
  rsh $C 'echo "  단절 중 C→S 터널 UDP 카운터(nic/port:pkts): $(iptables -L WFC -v -x -n | awk "NR>2 {printf \"%s/%s:%s \", \$7, \$11, \$1}")"; iptables -Z WFC'
  at 40; eval "$up"; echo "  $(date +%T.%3N) up: $up" | cut -c1-120
  at 55; rsh $C "echo \"  C managed: \$(ip route show 10.90.0.0/24 | tr -s ' \n\t' ' ')\""
  at 74; b1=$(rsr $S "$TB")
  rsr $C "cat /root/rq/${RUN}_$n.ip" > $RAW/$n.ip; rsr $C "cat /root/rq/${RUN}_$n.ping" > $RAW/$n.ping
  rsr $C 'iptables -D OUTPUT -j WFC; iptables -F WFC; iptables -X WFC' 
  echo "  초별 합계(Mbps): $(grep SUM $RAW/$n.ip | grep -v -E 'sender|receiver' | awk '{v=$(NF-3); if($(NF-2) ~ /^G/) v*=1000; printf "%d ", v}')"
  echo "  $(grep -E 'SUM.*receiver' $RAW/$n.ip | tr -s ' ' | cut -c1-90)"
  echo "  ping: $(tail -2 $RAW/$n.ping | head -1) · 빠진 구간(s): $(grep -oE 'icmp_seq=[0-9]+' $RAW/$n.ping | cut -d= -f2 | awk 'NR==1{p=$1-1} {if($1!=p+1) printf "%.1f~%.1f ", (p+1)/10, ($1-1)/10; p=$1}')"
  echo "$b0 $b1" | awk '{a=$3-$1; b=$4-$2; printf "  서버 송신 A %d MB · B %d MB\n", a/1e6, b/1e6}'
  for hh in $C $S; do rsh $hh "grep -E 'DOWN|UP|line|route' /root/rq/wgl/wd.log | awk -v t=\"\$(date -d '-90 sec' '+%F %T')\" 'substr(\$0,2,19) >= t' | sed 's/^/    '\$MFROLE' /' | cut -c1-150"; done
  sleep 5; }
fail F1_Bphys_dn $C 'rsr $C "ip link set enp1s0 down"' 'rsr $C "ip link set enp1s0 up"'
fail F1_Bphys_up $C 'rsr $C "ip link set enp1s0 down"' 'rsr $C "ip link set enp1s0 up"' ""
fail F2_Aphys_dn $C 'rsr $C "ip link set enp4s0 down"' 'rsr $C "ip link set enp4s0 up"'
fail F3_Bremote_dn $C 'msh "ip link set enp2s0 down"' 'msh "ip link set enp2s0 up"'

# deg <name> <설명> <적용 명령> : 하향 -P30 30 s(-O 5) 합계·터널 몫·ping·wgdual 상태 변화
deg() { local n=$1 note=$2 cmd=$3 b0 b1 r p
  eval "$cmd" >/dev/null; sleep 3
  b0=$(rsr $S "$TB"); rsh $C "(ip netns exec ue ping -i 0.2 -c 170 -W 1 -q 10.90.0.10 > /root/rq/${RUN}_$n.ping 2>&1 < /dev/null &)"
  r=$(rsh $C "timeout 70 ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -O 5 -t 30 -R 2>&1 | grep -E 'SUM.*(sender|receiver)' | tr -s ' '"); b1=$(rsr $S "$TB"); sleep 2
  p=$(rsh $C "tail -2 /root/rq/${RUN}_$n.ping | tr '\n' ' '")
  echo "$b0 $b1" | awk -v n="$n" -v note="$note" -v r="$(echo "$r" | awk '/receiver/{print $(NF-2), $(NF-1)}')" -v rt="$(echo "$r" | awk '/sender/{print $(NF-1)}')" -v p="$(echo "$p" | grep -oE '[0-9.]+% packet loss|= [0-9./]+' | tr '\n' ' ')" '{a=$3-$1; b=$4-$2; printf "DEG %-8s %-22s %s 재전송 %s | A %.0f%% B %.0f%% | ping %s\n", n, note, r, rt, 100*a/(a+b), 100*b/(a+b), p}'
  for hh in $C $S; do rsh $hh "grep -cE 'DOWN' /root/rq/wgl/wd.log" ; done | paste -sd/ | sed 's/^/    누적 DOWN 로그 C\/S: /'
  sleep 3; }
A_NET() { for hh in $C $S; do rsr $hh "tc qdisc change dev enp4s0 parent 1:1 handle 10: netem limit 20000 delay $1 loss $2"; done; }
echo "== 열화 (B = .91 br-loss, A = enp4s0 1:1) $(date +%T)"
deg D0   "기준"              '$M91 delay 0 0'
deg BL1  "B 손실 1 %"         '$M91 delay 0 1'
deg BL3  "B 손실 3 %"         '$M91 delay 0 3'
deg BL10 "B 손실 10 %"        '$M91 delay 0 10'
deg BL30 "B 손실 30 %"        '$M91 delay 0 30'
deg BR100 "B RTT +100 ms"     '$M91 delay 50 0'
deg BR200 "B RTT +200 ms"     '$M91 delay 100 0'
deg BR400 "B RTT +400 ms"     '$M91 delay 200 0'
deg D0b  "기준(복귀)"          '$M91 delay 0 0'
deg AL3  "A 손실 3 %"         'A_NET 30ms 3%'
deg AR200 "A RTT +200 ms"     'A_NET 130ms 0%'
A_NET 30ms 0%; $M91 delay 0 0 | tail -1
for h in $C $S; do echo "-- $(role $h) wgdual log"; rsr $h "grep -E 'DOWN|UP|line L|ifindex' /root/rq/wgl/wd.log | cut -c1-150 | tail -40"; done
echo "done $(date +%T)"
