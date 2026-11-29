#!/bin/bash
# run_wgline — wgdual 0.2.0 회선 관리(line) 시험 (2026-11-29, 사용자 "wgdual 시험을 먼저하자")
#   NF01M 과 같은 조건: 두 터널이 같은 서버 주소(172.31.10.1)로 가고, fwmark + 회선 테이블만으로 회선이 나뉜다.
#   .92·.93 에 시험용 WG wgdA·wgdB 를 새로 만든다(새 키·PSK, 포트 51911·51912). 기존 wgp1·wgp2·rq-wg* 는 건드리지 않는다.
#   .92 wgdual: line L1 enp4s0 table 101 fwmark 0x51 (gw 172.31.10.1 src 172.31.10.2) · L2 enp1s0 table 102 fwmark 0x52 (gw 172.31.20.1 src 172.31.20.2)
#   ① --check ② 기동 후 rule·테이블·회선별 송신 확인 ③ ECMP 하향 60 s 중 20 s 에 .92 enp1s0 link down, 30 s 에 up —
#      터널 B 의 UDP 가 enp4s0 로 새지 않는지(카운터), 테이블 102 복구, ECMP 복귀. 끝나면 만든 것 전부 삭제 + lib.sh restore.
RUN=wl1; RAW=rawwl1
cd "$(dirname "$0")"; . ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/lib.sh
J="-o ConnectTimeout=30 $J -o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm-%C -o ControlPersist=900"
rsr() { local t; for t in 1 2 3 4 5 6; do rsh "$@" && return 0; echo "  (ssh 재시도 $t)"; sleep 4; done; echo "!! ssh 6회 실패"; return 1; }
BIN=~/wgdual-wt/wgdual/wgdual; MD5=$(md5sum $BIN | cut -c1-8)
echo "== setup $(date +%T) wgdual $MD5"
for h in $C $S; do ok=0; for t in 1 2 3 4; do scp -q $J $BIN $h:/root/rq/wgdual.t 2>/dev/null && [ "$(rsh $h 'md5sum /root/rq/wgdual.t | cut -c1-8')" = "$MD5" ] && { ok=1; break; }; sleep 3; done; [ $ok = 1 ] || { echo "!! 업로드 실패 $h"; exit 1; }; done
for h in $C $S; do rsr $h "ip -br link show wgdA wgdB 2>/dev/null | wc -l | xargs echo \"\$MFROLE 기존 wgdA/B:\"; ip rule | grep -cE 'fwmark 0x5[12]|lookup 10[12]' | xargs echo \"  rule 0x51/0x52·table 101/102:\"; ip route show table 101 2>/dev/null | wc -l | xargs echo '  table101:'; ip route show table 102 2>/dev/null | wc -l | xargs echo '  table102:'"; done
[ "${DRY:-0}" = 1 ] && exit 0

CLEAN='ip link set enp1s0 up 2>/dev/null; for p in $(pgrep -x wgdual.t); do kill $p; done; sleep 1
  for pr in 1000 1010; do ip rule del pref $pr 2>/dev/null; done; ip route flush table 101 2>/dev/null; ip route flush table 102 2>/dev/null
  ip link del wgdA 2>/dev/null; ip link del wgdB 2>/dev/null; rm -rf /root/rq/wgl
  iptables -D OUTPUT -j WGL 2>/dev/null; iptables -F WGL 2>/dev/null; iptables -X WGL 2>/dev/null
  echo "$MFROLE 정리: wgdual $(pgrep -xc wgdual.t) wgdA/B $(ip -br link show type wireguard | grep -c wgd) rule $(ip rule | grep -c "proto 244") t101 $(ip route show table 101 2>/dev/null | wc -l) t102 $(ip route show table 102 2>/dev/null | wc -l) WGL $(iptables -S | grep -c WGL) enp1s0 $(cat /sys/class/net/enp1s0/operstate) $(ip -br -4 addr show enp1s0 | cut -c40-)"'
trap 'for h in $C $S; do rsr $h "$CLEAN"; done; restore; rsr $C "ping -c 2 -W 2 -q 172.31.20.1 | sed -n 4p"' EXIT

# keys: private keys never leave their host; PSKs made on sv2 and piped in (not printed)
for h in $C $S; do rsr $h 'umask 077; mkdir -p /root/rq/wgl && cd /root/rq/wgl && wg genkey > a.key && wg genkey > b.key && echo "$(wg pubkey < a.key) $(wg pubkey < b.key)"' > /tmp/wgl_pub_$(role $h); done
read CA CB < /tmp/wgl_pub_client92; read SA SB < /tmp/wgl_pub_server93; rm -f /tmp/wgl_pub_*
PA=$(wg genpsk); PB=$(wg genpsk)
for h in $C $S; do printf '%s\n%s\n' "$PA" "$PB" | rsh $h 'umask 077; cd /root/rq/wgl; { read a; read b; echo "$a" > a.psk; echo "$b" > b.psk; }; echo "$MFROLE psk $(wc -c < a.psk)/$(wc -c < b.psk)"'; done
unset PA PB
rsr $S "cd /root/rq/wgl; ip link add wgdA type wireguard && wg set wgdA listen-port 51911 private-key a.key peer $CA preshared-key a.psk allowed-ips 10.92.1.2/32,10.88.1.0/24 && ip addr add 10.92.1.1 peer 10.92.1.2/32 dev wgdA && ip link set mtu 1300 up dev wgdA
  ip link add wgdB type wireguard && wg set wgdB listen-port 51912 private-key b.key peer $CB preshared-key b.psk allowed-ips 10.92.2.2/32,10.88.1.0/24 && ip addr add 10.92.2.1 peer 10.92.2.2/32 dev wgdB && ip link set mtu 1300 up dev wgdB; echo \"\$MFROLE wgdA/B \$(ip -br link show type wireguard | grep -c wgd)\""
rsr $C "cd /root/rq/wgl; ip link add wgdA type wireguard && wg set wgdA fwmark 0x51 private-key a.key peer $SA preshared-key a.psk endpoint 172.31.10.1:51911 allowed-ips 10.92.1.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.1.2 peer 10.92.1.1/32 dev wgdA && ip link set mtu 1300 up dev wgdA
  ip link add wgdB type wireguard && wg set wgdB fwmark 0x52 private-key b.key peer $SB preshared-key b.psk endpoint 172.31.10.1:51912 allowed-ips 10.92.2.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.2.2 peer 10.92.2.1/32 dev wgdB && ip link set mtu 1300 up dev wgdB; echo \"\$MFROLE wgdA/B \$(ip -br link show type wireguard | grep -c wgd)\""
KEY=$($BIN --genkey)
rsr $C "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = wl-c\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.90.0.0/24\nadopt = yes\nline = L1 dev enp4s0 table 101 fwmark 0x51 gw 172.31.10.1 src 172.31.10.2\nline = L2 dev enp1s0 table 102 fwmark 0x52 gw 172.31.20.1 src 172.31.20.2\npath = A dev wgdA local 10.92.1.2 peer 10.92.1.1 line L1 endpoint 172.31.10.1\npath = B dev wgdB local 10.92.2.2 peer 10.92.2.1 line L2 endpoint 172.31.10.1\nexclude-dev = ue0\n' > /root/rq/wgl/c.conf"
rsr $S "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = wl-s\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.88.1.0/24\nadopt = yes\npath = A dev wgdA local 10.92.1.1 peer 10.92.1.2\npath = B dev wgdB local 10.92.2.1 peer 10.92.2.2\nexclude-dev = hq0\n' > /root/rq/wgl/s.conf"
unset KEY
echo "== ① --check $(date +%T)"
rsr $C "/root/rq/wgdual.t --config /root/rq/wgl/c.conf --check | sed -n '/checks:/,\$p'"
rsr $S "sleep 2; /root/rq/wgdual.t --config /root/rq/wgl/s.conf --check | sed -n '/checks:/,\$p'"

for h in $C $S; do rsr $h "cd /root/rq; for f in *.pid; do kill \$(cat \$f) 2>/dev/null; done; pkill -x iperf3; sleep 1"; done
rsr $S "cd /root/rq; (setsid timeout 1800 ip netns exec hq iperf3 -s > iperf_hq_${RUN}.log 2>&1 < /dev/null &)"
rsr $C 'iptables -N WGL && iptables -I OUTPUT 1 -j WGL && for n in enp4s0 enp1s0; do for pt in 51911 51912; do iptables -A WGL -o $n -p udp -d 172.31.10.1 --dport $pt -j RETURN; done; done; echo "$MFROLE WGL 카운터 4줄"'
setrps 0
echo "== ② 기동 $(date +%T)"
rsr $C "cd /root/rq/wgl; (setsid timeout 900 /root/rq/wgdual.t --config /root/rq/wgl/c.conf > wd.log 2>&1 < /dev/null &)"
rsr $S "cd /root/rq/wgl; (setsid timeout 900 /root/rq/wgdual.t --config /root/rq/wgl/s.conf > wd.log 2>&1 < /dev/null &)"
sleep 8
rsr $C 'ip rule | grep -E "fwmark|lookup 10[12]"; for t in 101 102; do echo "  table $t:"; ip route show table $t | sed "s/^/    /"; done
  for m in 0x51 0x52; do echo "  route get 172.31.10.1 mark $m: $(ip route get 172.31.10.1 mark $m ipproto udp | head -1)"; done
  echo "  managed: $(ip route show 10.90.0.0/24 | tr -s " \n" " ")"; cat /root/rq/wgl/st/wl-c.status | cut -c1-240; echo; wg show wgdA latest-handshakes | cut -f2 | xargs echo "  wgdA hs"; wg show wgdB latest-handshakes | cut -f2 | xargs echo "  wgdB hs"; date +%s'
rsr $S 'echo "  server managed: $(ip route show 10.88.1.0/24 | tr -s " \n" " ")"; wg show wgdB endpoints'
rsr $C "ip netns exec ue ping -c 5 -i 0.3 -q 10.90.0.10 | tail -2 | paste -sd' '"
WGLC='iptables -L WGL -v -x -n | awk "NR>2 {printf \"%s/%s:%s \", \$7, \$11, \$2}"'
echo "== ③ 회선 B 단절 (ECMP 하향 60 s, 20 s 에 .92 enp1s0 down, 30 s 에 up) $(date +%T)"
rsr $C "iptables -Z WGL"
rsh $C "cd /root/rq; (ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -t 60 -R -i 1 --forceflush --timestamps='%T ' > ${RUN}_cut.txt 2>&1 < /dev/null &); (ip netns exec ue ping -D -i 0.1 -c 650 -W 1 10.90.0.10 > ${RUN}_ping.txt 2>&1 < /dev/null &)"
T0=$(date +%s); at() { while [ $(( $(date +%s) - T0 )) -lt $1 ]; do sleep 0.2; done; }
at 19; echo "  19 s 카운터(대상/포트:패킷) $(rsh $C "$WGLC")"; rsr $C 'iptables -Z WGL; echo "$MFROLE $(date +%T.%3N) enp1s0 down"; ip link set enp1s0 down'
at 25; rsh $C "echo \"  \$MFROLE \$(date +%T) table102: \$(ip route show table 102 | tr -s ' \n' ' ') | managed: \$(ip route show 10.90.0.0/24 | tr -s ' \n' ' ')\""
at 30; echo "  20~30 s(단절 중) 카운터 $(rsh $C "$WGLC")"; rsr $C 'iptables -Z WGL; ip link set enp1s0 up; echo "$MFROLE $(date +%T.%3N) enp1s0 up"'
at 40; rsh $C "echo \"  \$MFROLE \$(date +%T) table102: \$(ip route show table 102 | tr -s ' \n' ' ') | managed: \$(ip route show 10.90.0.0/24 | tr -s ' \n' ' ')\""; echo "  30~40 s 카운터 $(rsh $C "$WGLC")"
at 68
rsr $C "cat /root/rq/${RUN}_cut.txt" > $RAW/cut.txt; rsr $C "cat /root/rq/${RUN}_ping.txt" > $RAW/ping.txt
grep -E 'SUM' $RAW/cut.txt | grep -v -E 'sender|receiver' | awk '{printf "%s %s%s  ", $1, $(NF-3), substr($(NF-2),1,1)} NR%6==0{print ""}'; echo
grep -E 'SUM.*(sender|receiver)' $RAW/cut.txt
echo "-- ping(0.1 s) loss: $(tail -2 $RAW/ping.txt | head -1)"
for h in $C $S; do echo "-- $(role $h) wgdual log"; rsh $h "cut -c1-170 /root/rq/wgl/wd.log"; done
stopall; rget
echo "done $(date +%T)"
