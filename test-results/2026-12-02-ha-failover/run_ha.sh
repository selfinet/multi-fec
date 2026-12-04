#!/bin/bash
# run_ha — 장비 이중화 절체 시험 (2026-12-02, 사용자 "시험망에서 절체 시험 먼저 진행해 줘")
#   지사 두 장비 = .92 안의 netns hM(우선순위 110)·hB(100), 본사 = .93. keepalived(nopreempt, advert 1 s) + wgdual 0.3.2.
#   E1 MASTER 의 회선 하나 down(절체 없어야 함) · E2 MASTER 장비 장애 · E3 MASTER 의 두 회선 모두 down.  ping 0.1 s (hpc → hq 10.90.0.10).
#   본사 쪽 관리 라우트는 새 대역 10.88.2.0/24 — 기존 라우트(10.88.1.0/24·10.90.0.0/24)·터널은 건드리지 않는다. 부하 없음.
RUN=ha; RAW=rawha
cd "$(dirname "$0")"; . ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/lib.sh
J="-o ConnectTimeout=30 $J -o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm-%C -o ControlPersist=900"
rsr() { local t; for t in 1 2 3 4 5 6; do rsh "$@" && return 0; echo "  (ssh 재시도 $t)" >&2; sleep 4; done; echo "!! ssh 6회 실패" >&2; return 1; }
put() { local t; for t in 1 2 3 4 5; do scp -q $J "$1" "$2" 2>/dev/null && return 0; sleep 3; done; echo "!! 업로드 실패 $1"; return 1; }
BIN=~/wgdual-wt/wgdual/wgdual; HA=~/wgdual-wt/wgdual/ha
echo "== setup $(date +%T) $($BIN --version) $(md5sum $BIN | cut -c1-8)"
SNAP='ip route show table all | grep -v "table local" | grep -v "proto ra" | sort > /root/rq/ha_routes_$1.txt; ip -o addr | awk "{print \$2,\$4}" | sort > /root/rq/ha_addr_$1.txt; ip -br link | awk "{print \$1}" | sort > /root/rq/ha_link_$1.txt'
for h in $C $S; do rsr $h "mkdir -p /root/rq/ha; set -- before; $SNAP; echo \"\$MFROLE 스냅샷 \$(wc -l < /root/rq/ha_routes_before.txt)/\$(wc -l < /root/rq/ha_addr_before.txt)/\$(wc -l < /root/rq/ha_link_before.txt) keepalived \$(pgrep -xc keepalived) netns \$(ip netns list | wc -l)\""; done
[ "${DRY:-0}" = 1 ] && exit 0
AFTER="set -- after; $SNAP"'; r=0; for k in routes addr link; do diff -q /root/rq/ha_${k}_before.txt /root/rq/ha_${k}_after.txt >/dev/null || { r=1; echo "$MFROLE $k 불일치"; diff /root/rq/ha_${k}_before.txt /root/rq/ha_${k}_after.txt; }; done; [ $r = 0 ] && echo "$MFROLE 라우트·주소·인터페이스 시험 전과 일치"; true'
SCLEAN='[ -f /root/rq/ha/wd.pid ] && kill $(cat /root/rq/ha/wd.pid) 2>/dev/null; sleep 1; ip link del wgdA 2>/dev/null; ip link del wgdB 2>/dev/null; rm -rf /root/rq/ha
  echo "$MFROLE 정리: wgdual $(pgrep -xc wgdual.t) wgdA/B $(ip -br link show type wireguard | grep -c wgd) 10.88.2 $(ip route show 10.88.2.0/24 | wc -l)"'
trap 'rsr $C "[ -f /root/rq/ha/ha_branch.sh ] && bash /root/rq/ha/ha_branch.sh clean; true"; rsr $S "$SCLEAN"; for h in $C $S; do rsr $h "$AFTER"; done' EXIT

for h in $C $S; do put $BIN $h:/root/rq/wgdual.t; [ "$(rsr $h 'md5sum /root/rq/wgdual.t | cut -c1-8')" = "$(md5sum $BIN | cut -c1-8)" ] || { echo "!! md5 불일치 $h"; exit 1; }; done
for f in $HA/chk-wgdual.sh $HA/notify-wgdual.sh ha_branch.sh; do put $f $C:/root/rq/ha/; done
# 키: 개인키는 각 호스트에서 만든다. PSK·탐침 키는 여기서 만들어 파이프로만 넣는다(출력 안 함)
for h in $C $S; do rsr $h 'umask 077; cd /root/rq/ha && wg genkey > a.key && wg genkey > b.key && echo "$(wg pubkey < a.key) $(wg pubkey < b.key)"' > /tmp/ha_pub_$(role $h); done
read CA CB < /tmp/ha_pub_client92; read SA SB < /tmp/ha_pub_server93; rm -f /tmp/ha_pub_*
PA=$(wg genpsk); PB=$(wg genpsk); KEY=$($BIN --genkey)
for h in $C $S; do printf '%s\n%s\n%s\n' "$PA" "$PB" "$KEY" | rsh $h 'umask 077; cd /root/rq/ha; { read a; read b; read k; echo "$a" > a.psk; echo "$b" > b.psk; echo "$k" > probe.key; }; echo "$MFROLE psk·probe key $(wc -c < a.psk)/$(wc -c < b.psk)/$(wc -c < probe.key)"'; done
unset PA PB KEY
rsr $S "cd /root/rq/ha; ip link add wgdA type wireguard && wg set wgdA listen-port 51911 private-key a.key peer $CA preshared-key a.psk allowed-ips 10.92.1.2/32,10.88.2.0/24 && ip addr add 10.92.1.1 peer 10.92.1.2/32 dev wgdA && ip link set mtu 1300 up dev wgdA
  ip link add wgdB type wireguard && wg set wgdB listen-port 51912 private-key b.key peer $CB preshared-key b.psk allowed-ips 10.92.2.2/32,10.88.2.0/24 && ip addr add 10.92.2.1 peer 10.92.2.2/32 dev wgdB && ip link set mtu 1300 up dev wgdB
  printf 'name = ha-s\nkey-file = /root/rq/ha/probe.key\nstatus-dir = /root/rq/ha/st\nroute = 10.88.2.0/24\npath = A dev wgdA local 10.92.1.1 peer 10.92.1.2\npath = B dev wgdB local 10.92.2.1 peer 10.92.2.2\nexclude-dev = hq0\nloss-down-pct = 0\n' > s.conf
  (setsid /root/rq/wgdual.t --config /root/rq/ha/s.conf > /root/rq/ha/wd.log 2>&1 < /dev/null & echo \$! > /root/rq/ha/wd.pid); sleep 1; echo \"\$MFROLE wgdA/B \$(ip -br link show type wireguard | grep -c wgd) wgdual pid \$(cat /root/rq/ha/wd.pid)\""
echo "== 시간표 시작 $(date +%T)"
rsr $C "rm -rf /root/rq/ha_out; (setsid bash /root/rq/ha/ha_branch.sh run $SA $SB > /root/rq/ha/branch.out 2>&1 < /dev/null &); echo \"\$MFROLE 시작\""
for i in $(seq 1 50); do sleep 5; [ -n "$(rsh $C 'cat /root/rq/ha_out/done 2>/dev/null')" ] && break; done
echo "== 끝 표시: $(rsr $C 'cat /root/rq/ha_out/done 2>/dev/null; true') $(date +%T)"
mkdir -p $RAW; rsr $C 'tar -C /root/rq -cf - ha_out ha/branch.out 2>/dev/null' | tar -xf - -C $RAW
rsr $S 'cat /root/rq/ha/wd.log' > $RAW/hq_wd.log
echo "-- 사건"; cat $RAW/ha_out/events.txt
echo "-- ping: $(grep 'packets transmitted' $RAW/ha_out/ping.txt)"
echo "done $(date +%T)"
