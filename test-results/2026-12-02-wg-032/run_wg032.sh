#!/bin/bash
# run_wg032 — wgdual 0.3.2 시험망 확인 (2026-12-02, 사용자 "시험망에서 0.3.2 시험 진행해 줘")
#   0.3.1(bbc1349c) 과 0.3.2 를 같은 시간표로 번갈아 돌린다. 부하 없음(ping 0.2 s 만).
#   ① 회선이 내려간 채 기동 → 그 터널이 라우트에 들어가 있는 시간   ② 링크 up 3 s 뒤 주소 추가 → 회선 테이블·터널 복귀 시각
#   ③ 경로 A 차단 10 s → DOWN·UP 시각(기존 동작 그대로인지)
#   .92 enp1s0 자체는 건드리지 않는다 — 그 위 macvlan mvB 를 회선 L2 로 쓴다(주소 172.31.20.3, gw 172.31.20.1, src 자동).
#   시험용 WG wgdA·wgdB(새 키·PSK, 51911·51912) — 기존 wgp1·wgp2·rq-wg* 무변경. 끝나면 전부 삭제 + lib.sh restore.
RUN=w32; RAW=raww32
cd "$(dirname "$0")"; . ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/lib.sh
J="-o ConnectTimeout=30 $J -o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm-%C -o ControlPersist=900"
rsr() { local t; for t in 1 2 3 4 5 6; do rsh "$@" && return 0; echo "  (ssh 재시도 $t)" >&2; sleep 4; done; echo "!! ssh 6회 실패" >&2; return 1; }
B31=~/mt/wgdual-trial/wgdual.0.3.1; B32=~/wgdual-wt/wgdual/wgdual
echo "== setup $(date +%T) $($B31 --version) $(md5sum $B31 | cut -c1-8) / $($B32 --version) $(md5sum $B32 | cut -c1-8)"
for v in 031:$B31 032:$B32; do n=${v%%:*} b=${v#*:} m=$(md5sum $b | cut -c1-8)
  for h in $C $S; do ok=0; for t in 1 2 3 4 5; do scp -q $J $b $h:/root/rq/wgdual.$n 2>/dev/null && [ "$(rsr $h "md5sum /root/rq/wgdual.$n | cut -c1-8")" = "$m" ] && { ok=1; break; }; sleep 3; done; [ $ok = 1 ] || { echo "!! 업로드 실패 $n $h"; exit 1; }; done; done
for t in 1 2 3 4 5; do scp -q $J w32_client.sh $C:/root/rq/w32_client.sh 2>/dev/null && break; sleep 3; done
PRE='echo "$MFROLE wgdA/B $(ip -br link show type wireguard | grep -c wgd) mvB $(ip -br link show mvB 2>/dev/null | wc -l) wgdual $(pgrep -xc wgdual.t) rule244 $(ip rule | grep -c "proto 244") t101 $(ip route show table 101 2>/dev/null | wc -l) t102 $(ip route show table 102 2>/dev/null | wc -l) mf $(pgrep -c multi-fec) iperf $(pgrep -xc iperf3) rp_filter $(sysctl -n net.ipv4.conf.all.rp_filter) | 10.90: $(ip route show 10.90.0.0/24 | tr -s " \n\t" " ")| 10.88.1: $(ip route show 10.88.1.0/24 | tr -s " \n\t" " ")"'
for h in $C $S; do rsr $h "$PRE; ip route show table all | grep -v 'table local' | grep -v 'proto ra' | sort > /root/rq/w32_routes_before.txt; ip -o addr | awk '{print \$2,\$4}' | sort > /root/rq/w32_addr_before.txt; wc -l < /root/rq/w32_routes_before.txt | xargs echo '  라우트 스냅샷 줄'"; done
[ "${DRY:-0}" = 1 ] && { trap - EXIT; exit 0; }

CLEAN='for p in $(pgrep -x wgdual.t); do kill $p; done; for p in $(pgrep -f "[w]32_client"); do kill $p; done; sleep 1   # 2026-12-02 실행본은 pkill -f w32_client.sh 였고 ssh 원격 셸 자신을 죽여 정리가 실패했다(수동 정리, REPORT 원복 절)
  iptables -D OUTPUT -o enp4s0 -p udp --dport 51911 -j DROP 2>/dev/null
  ip link del mvB 2>/dev/null; for pr in 1000 1010; do ip rule del pref $pr 2>/dev/null; done; ip route flush table 101 2>/dev/null; ip route flush table 102 2>/dev/null
  ip link del wgdA 2>/dev/null; ip link del wgdB 2>/dev/null; rm -rf /root/rq/wgl
  echo "$MFROLE 정리: wgdual $(pgrep -xc wgdual.t) wgdA/B $(ip -br link show type wireguard | grep -c wgd) mvB $(ip -br link show mvB 2>/dev/null | wc -l) rule244 $(ip rule | grep -c "proto 244") t101 $(ip route show table 101 2>/dev/null | wc -l) t102 $(ip route show table 102 2>/dev/null | wc -l) DROP $(iptables -S OUTPUT | grep -c 51911)"'
AFTER='ip route show table all | grep -v "table local" | grep -v "proto ra" | sort > /root/rq/w32_routes_after.txt; ip -o addr | awk "{print \$2,\$4}" | sort > /root/rq/w32_addr_after.txt
  diff -q /root/rq/w32_routes_before.txt /root/rq/w32_routes_after.txt >/dev/null && echo "$MFROLE 라우트 시험 전과 일치" || { echo "$MFROLE 라우트 불일치"; diff /root/rq/w32_routes_before.txt /root/rq/w32_routes_after.txt; }
  diff -q /root/rq/w32_addr_before.txt /root/rq/w32_addr_after.txt >/dev/null && echo "$MFROLE 주소 시험 전과 일치" || { echo "$MFROLE 주소 불일치"; diff /root/rq/w32_addr_before.txt /root/rq/w32_addr_after.txt; }; true'
trap 'for h in $C $S; do rsr $h "$CLEAN"; done; restore; for h in $C $S; do rsr $h "$AFTER"; done' EXIT

# 키: 개인키는 각 호스트에서 만들고 밖으로 안 나온다. PSK 는 여기서 만들어 파이프로만 넣는다(출력 안 함)
for h in $C $S; do rsr $h 'umask 077; mkdir -p /root/rq/wgl && cd /root/rq/wgl && wg genkey > a.key && wg genkey > b.key && echo "$(wg pubkey < a.key) $(wg pubkey < b.key)"' > /tmp/w32_pub_$(role $h); done
read CA CB < /tmp/w32_pub_client92; read SA SB < /tmp/w32_pub_server93; rm -f /tmp/w32_pub_*
PA=$(wg genpsk); PB=$(wg genpsk)
for h in $C $S; do printf '%s\n%s\n' "$PA" "$PB" | rsh $h 'umask 077; cd /root/rq/wgl; { read a; read b; echo "$a" > a.psk; echo "$b" > b.psk; }; echo "$MFROLE psk $(wc -c < a.psk)/$(wc -c < b.psk)"'; done
unset PA PB
rsr $S "cd /root/rq/wgl; ip link add wgdA type wireguard && wg set wgdA listen-port 51911 private-key a.key peer $CA preshared-key a.psk allowed-ips 10.92.1.2/32,10.88.1.0/24 && ip addr add 10.92.1.1 peer 10.92.1.2/32 dev wgdA && ip link set mtu 1300 up dev wgdA
  ip link add wgdB type wireguard && wg set wgdB listen-port 51912 private-key b.key peer $CB preshared-key b.psk allowed-ips 10.92.2.2/32,10.88.1.0/24 && ip addr add 10.92.2.1 peer 10.92.2.2/32 dev wgdB && ip link set mtu 1300 up dev wgdB; echo \"\$MFROLE wgdA/B \$(ip -br link show type wireguard | grep -c wgd)\""
rsr $C "cd /root/rq/wgl; ip link add wgdA type wireguard && wg set wgdA fwmark 0x51 private-key a.key peer $SA preshared-key a.psk endpoint 172.31.10.1:51911 allowed-ips 10.92.1.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.1.2 peer 10.92.1.1/32 dev wgdA && ip link set mtu 1300 up dev wgdA
  ip link add wgdB type wireguard && wg set wgdB fwmark 0x52 private-key b.key peer $SB preshared-key b.psk endpoint 172.31.10.1:51912 allowed-ips 10.92.2.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.2.2 peer 10.92.2.1/32 dev wgdB && ip link set mtu 1300 up dev wgdB; echo \"\$MFROLE wgdA/B \$(ip -br link show type wireguard | grep -c wgd)\""
KEY=$($B32 --genkey)
rsr $C "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = w32-c\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.90.0.0/24\nadopt = yes\nline = L1 dev enp4s0 table 101 fwmark 0x51 gw 172.31.10.1 src 172.31.10.2\nline = L2 dev mvB table 102 fwmark 0x52 gw 172.31.20.1\npath = A dev wgdA local 10.92.1.2 peer 10.92.1.1 line L1 endpoint 172.31.10.1\npath = B dev wgdB local 10.92.2.2 peer 10.92.2.1 line L2 endpoint 172.31.10.1\nloss-down-pct = 0\n' > /root/rq/wgl/c.conf"
rsr $S "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = w32-s\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.88.1.0/24\nadopt = yes\npath = A dev wgdA local 10.92.1.1 peer 10.92.1.2\npath = B dev wgdB local 10.92.2.1 peer 10.92.2.2\nexclude-dev = hq0\nloss-down-pct = 0\n' > /root/rq/wgl/s.conf"
unset KEY

for V in 031 032; do
  echo "== 회차 $V $(date +%T)"
  rsr $S "for p in \$(pgrep -x wgdual.t); do kill \$p; done; sleep 1; cp /root/rq/wgdual.$V /root/rq/wgdual.t; cd /root/rq/wgl; (setsid timeout 300 /root/rq/wgdual.t --config /root/rq/wgl/s.conf > /root/rq/w32_${V}_srv.log 2>&1 < /dev/null &); sleep 1; echo \"\$MFROLE \$(/root/rq/wgdual.t --version) pid \$(pgrep -x wgdual.t)\""
  rsr $C "rm -f /root/rq/w32_${V}_done; (setsid bash /root/rq/w32_client.sh $V > /root/rq/w32_${V}_script.out 2>&1 < /dev/null &); echo \"\$MFROLE 시간표 시작\""
  for i in $(seq 1 30); do sleep 5; [ -n "$(rsh $C "cat /root/rq/w32_${V}_done 2>/dev/null")" ] && break; done
  echo "  끝 표시: $(rsr $C "cat /root/rq/w32_${V}_done 2>/dev/null") $(date +%T)"
  rsr $S "for p in \$(pgrep -x wgdual.t); do kill \$p; done; echo -n"
  mkdir -p $RAW
  for f in events.txt wd.log routes.txt ping.txt status.txt script.out; do rsr $C "cat /root/rq/w32_${V}_$f 2>/dev/null; true" > $RAW/c_${V}_$f; done
  rsr $S "cat /root/rq/w32_${V}_srv.log" > $RAW/s_${V}_wd.log
  echo "-- 사건"; cat $RAW/c_${V}_events.txt
  echo "-- client wgdual 로그"; cut -c1-200 $RAW/c_${V}_wd.log
  echo "-- server wgdual 로그"; grep -E 'DOWN|UP|route|wgdual 0' $RAW/s_${V}_wd.log | cut -c1-170
  echo "-- ping: $(grep -E 'packets transmitted' $RAW/c_${V}_ping.txt)"
done
echo "done $(date +%T)"
