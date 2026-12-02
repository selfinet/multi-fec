#!/bin/bash
# run_wgloss2 — 1차(wl) 결과: 포화 큐 손실을 회선 손실로 오판해 양 끝이 서로 다른 경로를 강등(BL1 96.5·AL3 46 Mbps) → RTT 큐잉 게이트 + 기본 10 %/10 s 로 고친 0.3.1(2175007c)만 다시.
# (원 머리말) run_wgloss — wgdual 0.3.1 손실률 강등 시험망 확인 (2026-11-30, 사용자 "wgdual 0.3.1 손실률 강등 구현해서 시험망에서 확인해 줘")
#   배경: 실회선 aging(11-30) 03:37~03:52 경로 A 상향 간헐 손실(~25 %, 70 s×3) 동안 A 가 ECMP 에 남아 상향 50→11~13 Mbps.
#   0.3.0 과 0.3.1 을 같은 조건에서 번갈아 돌린다(가중치 A 2 : B 1, 0.3.1 기본값 loss 5/1 %, 창 5 s, hold 10 s, grace 1 s).
#   T1 실회선 재현: 상향(ue→hq) -P30 --fq-rate 1667k(합 50 Mbps) 80 s, 20~50 s 에 A(enp4s0 1:1) 손실 25 %.
#   T2 하향 -R -P30 무제한 30 s: 기준(포화 오강등 확인) · B(.91 br-loss) 손실 1/3/10/30 %.  T3 A 손실 3 %.
#   끝나면 netem 기준선 복원(스냅샷 비교) · .91 delay 0 0 · wgdA/B·wgdual 삭제 · lib.sh restore.
RUN=wl2; RAW=rawwl2
cd "$(dirname "$0")"; mkdir -p $RAW; . ~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/lib.sh
J="-o ConnectTimeout=30 $J -o ControlMaster=auto -o ControlPath=$HOME/.ssh/cm-%C -o ControlPersist=900"
rsr() { local t; for t in 1 2 3 4 5 6; do rsh "$@" && return 0; echo "  (ssh 재시도 $t)"; sleep 4; done; echo "!! ssh 6회 실패"; return 1; }
B30=~/mt/wgdual-trial/wgdual.0.3.0; B31=~/wgdual-wt/wgdual/wgdual; BIN=$B31; MD5=$(md5sum $BIN | cut -c1-8)
echo "== setup $(date +%T) $($B30 --version) $(md5sum $B30 | cut -c1-8) / $($B31 --version) $MD5"
for v in 030:$B30 031:$B31; do n=${v%%:*} b=${v#*:} m=$(md5sum $b | cut -c1-8); echo "  업로드 $n $m"
  for h in $C $S; do ok=0; for t in 1 2 3 4; do scp -q $J $b $h:/root/rq/wgdual.$n 2>/dev/null && [ "$(rsr $h "md5sum /root/rq/wgdual.$n | cut -c1-8")" = "$m" ] && { ok=1; break; }; sleep 3; done; [ $ok = 1 ] || { echo "!! 업로드 실패 $h"; exit 1; }; done; done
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
# conf <weightA> <weightB> <ver 030|031> : 양쪽 설정을 다시 쓰고 해당 버전으로 wgdual 재기동
conf() { local wa=$1 wb=$2 v=$3
  rsr $C "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = wl-c\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.90.0.0/24\nadopt = yes\nline = L1 dev enp4s0 table 101 fwmark 0x51 gw 172.31.10.1 src 172.31.10.2\nline = L2 dev enp1s0 table 102 fwmark 0x52 gw 172.31.20.1 src 172.31.20.2\npath = A dev wgdA local 10.92.1.2 peer 10.92.1.1 line L1 endpoint 172.31.10.1 weight $wa\npath = B dev wgdB local 10.92.2.2 peer 10.92.2.1 line L2 endpoint 172.31.10.1 weight $wb\nexclude-dev = ue0\n' > /root/rq/wgl/c.conf"
  rsr $S "umask 077; echo $KEY > /root/rq/wgl/probe.key; printf 'name = wl-s\nkey-file = /root/rq/wgl/probe.key\nstatus-dir = /root/rq/wgl/st\nroute = 10.88.1.0/24\nadopt = yes\npath = A dev wgdA local 10.92.1.1 peer 10.92.1.2 weight $wa\npath = B dev wgdB local 10.92.2.1 peer 10.92.2.2 weight $wb\nexclude-dev = hq0\n' > /root/rq/wgl/s.conf"
  for h in $C $S; do local f=c; [ $h = $S ] && f=s
    rsr $h "for p in \$(pgrep -x wgdual.t); do kill \$p; done; sleep 1; cp /root/rq/wgdual.$v /root/rq/wgdual.t; cd /root/rq/wgl; echo '=== start $v' >> wd.log; (setsid timeout 3000 /root/rq/wgdual.t --config /root/rq/wgl/$f.conf >> wd.log 2>&1 < /dev/null &)"; done
  sleep 8
  rsr $C 'echo "  $MFROLE $(/root/rq/wgdual.t --version) managed: $(ip route show 10.90.0.0/24 | tr -s " \n" " ")"'
  rsr $S 'echo "  $MFROLE managed: $(ip route show 10.88.1.0/24 | tr -s " \n" " ")"'; }

for h in $C $S; do rsr $h "cd /root/rq; for f in *.pid; do kill \$(cat \$f) 2>/dev/null; done; pkill -x iperf3; sleep 1"; done
rsr $S "cd /root/rq; (setsid timeout 3000 ip netns exec hq iperf3 -s > iperf_hq_${RUN}.log 2>&1 < /dev/null &)"
setrps 0
M91=~/mmulti-fec/test-results/2026-11-18-m2-aggwindow/m91_bridge.sh
TB='printf "%s %s %s %s" $(cat /sys/class/net/wgdA/statistics/tx_bytes) $(cat /sys/class/net/wgdB/statistics/tx_bytes) $(cat /sys/class/net/wgdA/statistics/rx_bytes) $(cat /sys/class/net/wgdB/statistics/rx_bytes)'
A_NET() { for hh in $C $S; do rsr $hh "tc qdisc change dev enp4s0 parent 1:1 handle 10: netem limit 20000 delay 30ms loss $1"; done; }
echo "== check $(date +%T)"; conf 2 1 031
rsr $C "/root/rq/wgdual.t --config /root/rq/wgl/c.conf --check | sed -n '1,4p;/checks:/,\$p'" | grep -E 'loss demotion|ERR|FAIL'
rsr $C "ip netns exec ue ping -c 5 -i 0.3 -q 10.90.0.10 | tail -2 | paste -sd' '"
echo "== .91 br-loss $($M91 status | tr -s ' \n' ' ' | cut -c1-200)"; $M91 delay 0 0 | tail -1
EV='grep -E "DOWN|UP —|LOSSY|cleared|lossy|queueing|route 10" /root/rq/wgl/wd.log | awk -v t="$(date -d "-$1 sec" "+%F %T")" "substr(\$0,2,19) >= t" | cut -c13-170'
ev() { for hh in $C $S; do rsh $hh "$(echo "$EV" | sed "s/\$1/$1/")" | sed "s/^/    $(role $hh) /"; done; }

# t1 <ver> : 상향 50 Mbps 고정 레이트, 20~50 s 에 A 손실 25 %
t1() { local v=$1 n=T1_$1 b0 b1 T0
  echo "== $n $(date +%T)"; A_NET 0%
  b0=$(rsr $C "$TB")
  rsh $C "cd /root/rq; (ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -t 80 --fq-rate 1667k -i 1 --forceflush > ${RUN}_$n.ip 2>&1 < /dev/null &)"
  T0=$(date +%s); at() { while [ $(( $(date +%s) - T0 )) -lt $1 ]; do sleep 0.2; done; }
  at 20; A_NET 25%; echo "  $(date +%T) A 손실 25 %"
  at 50; A_NET 0%;  echo "  $(date +%T) A 손실 0"
  at 84; b1=$(rsr $C "$TB")
  rsr $C "cat /root/rq/${RUN}_$n.ip" > $RAW/$n.ip
  echo "  초별 합계: $(grep SUM $RAW/$n.ip | grep -v -E 'sender|receiver' | awk '{v=$(NF-2); if($(NF-1) ~ /^K/) v/=1000; printf "%.0f ", v}')"
  grep SUM $RAW/$n.ip | grep -v -E 'sender|receiver' | awk '{v=$(NF-2); if($(NF-1) ~ /^K/) v/=1000; s=substr($2,1,index($2,"-")-1)+0; if(s<20)a+=v; else if(s<50){b+=v; nb++} else if(s<80){c+=v; nc++}} END{printf "  평균 Mbps: 손실 전 %.1f · 손실 중(20~50 s) %.1f · 손실 뒤(50~80 s) %.1f\n", a/20, b/nb, c/nc}'
  echo "  $(grep -E 'SUM.*(sender|receiver)' $RAW/$n.ip | tr -s ' ' | cut -c1-80 | paste -sd'|')"
  echo "$b0 $b1" | awk '{a=$5-$1; b=$6-$2; printf "  클라 송신 A %d MB · B %d MB (B 몫 %.0f %%)\n", a/1e6, b/1e6, 100*b/(a+b)}'
  ev 90; sleep 5; }
# t1d <ver> : 하향 50 Mbps 고정 레이트(hq 가 송신, 서버 쪽 경로 = 가중 2:1), 20~50 s 에 A 손실 25 %
t1d() { local v=$1 n=T1d_$1 b0 b1 T0
  echo "== $n $(date +%T)"; A_NET 0%
  rsr $C "cd /root/rq; (setsid timeout 200 ip netns exec ue iperf3 -s -1 -p 5301 > /dev/null 2>&1 < /dev/null &)"; sleep 1
  b0=$(rsr $S "$TB")
  rsh $S "cd /root/rq; (ip netns exec hq iperf3 -c 10.88.1.10 -p 5301 -P 30 -t 80 --fq-rate 1667k -i 1 --forceflush > ${RUN}_$n.ip 2>&1 < /dev/null &)"
  T0=$(date +%s); at() { while [ $(( $(date +%s) - T0 )) -lt $1 ]; do sleep 0.2; done; }
  at 20; A_NET 25%; echo "  $(date +%T) A 손실 25 %"
  at 50; A_NET 0%;  echo "  $(date +%T) A 손실 0"
  at 84; b1=$(rsr $S "$TB")
  rsr $S "cat /root/rq/${RUN}_$n.ip" > $RAW/$n.ip
  echo "  초별 합계: $(grep SUM $RAW/$n.ip | grep -v -E 'sender|receiver' | awk '{v=$(NF-2); if($(NF-1) ~ /^K/) v/=1000; printf "%.0f ", v}')"
  grep SUM $RAW/$n.ip | grep -v -E 'sender|receiver' | awk '{v=$(NF-2); if($(NF-1) ~ /^K/) v/=1000; s=substr($2,1,index($2,"-")-1)+0; if(s<20)a+=v; else if(s<50){b+=v; nb++} else if(s<80){c+=v; nc++}} END{printf "  평균 Mbps: 손실 전 %.1f · 손실 중(20~50 s) %.1f · 손실 뒤(50~80 s) %.1f\n", a/20, b/nb, c/nc}'
  echo "  $(grep -E 'SUM.*(sender|receiver)' $RAW/$n.ip | tr -s ' ' | cut -c1-80 | paste -sd'|')"
  echo "$b0 $b1" | awk '{a=$5-$1; b=$6-$2; printf "  서버 송신 A %d MB · B %d MB (B 몫 %.0f %%)\n", a/1e6, b/1e6, 100*b/(a+b)}'
  ev 90; sleep 5; }
# deg <ver> <name> <설명> <적용 명령> : 하향 -P30 무제한 30 s
deg() { local v=$1 n=$2_$1 note=$3 cmd=$4 b0 b1 r p
  eval "$cmd" >/dev/null; sleep 3
  b0=$(rsr $S "$TB"); rsh $C "(ip netns exec ue ping -i 0.2 -c 170 -W 1 -q 10.90.0.10 > /root/rq/${RUN}_$n.ping 2>&1 < /dev/null &)"
  r=$(rsh $C "timeout 70 ip netns exec ue iperf3 -c 10.90.0.10 -P 30 -O 5 -t 30 -R 2>&1 | grep -E 'SUM.*(sender|receiver)' | tr -s ' '"); b1=$(rsr $S "$TB"); sleep 2
  p=$(rsh $C "tail -2 /root/rq/${RUN}_$n.ping | tr '\n' ' '")
  echo "$b0 $b1" | awk -v n="$n" -v note="$note" -v r="$(echo "$r" | awk '/receiver/{print $(NF-2), $(NF-1)}')" -v rt="$(echo "$r" | awk '/sender/{print $(NF-1)}')" -v p="$(echo "$p" | grep -oE '[0-9.]+% packet loss|= [0-9./]+' | tr '\n' ' ')" '{a=$5-$1; b=$6-$2; printf "DEG %-9s %-14s %s 재전송 %s | A %.0f%% B %.0f%% | ping %s\n", n, note, r, rt, 100*a/(a+b), 100*b/(a+b), p}'
  ev 45; sleep 3; }
for v in 031; do
  echo "######## wgdual $v $(date +%T)"; $M91 delay 0 0 >/dev/null; A_NET 0%; conf 2 1 $v; sleep 10
  t1 $v
  t1d $v
  deg $v D0   "기준(포화)"   '$M91 delay 0 0'
  deg $v BL1  "B 손실 1 %"   '$M91 delay 0 1'
  deg $v BL3  "B 손실 3 %"   '$M91 delay 0 3'
  deg $v BL10 "B 손실 10 %"  '$M91 delay 0 10'
  deg $v BL30 "B 손실 30 %"  '$M91 delay 0 30'
  $M91 delay 0 0 >/dev/null; sleep 25
  deg $v AL3  "A 손실 3 %"   'A_NET 3%'
  A_NET 0%; sleep 25
  deg $v AL25 "A 손실 25 %"  'A_NET 25%'
  A_NET 0%; sleep 25
  deg $v D0b  "기준(복귀)"   'true'
  rsr $C "cat /root/rq/wgl/st/wl-c.status"; echo
done
for h in $C $S; do echo "-- $(role $h) wgdual log"; rsr $h "grep -E 'start|DOWN|UP —|LOSSY|cleared|lossy|queueing' /root/rq/wgl/wd.log | cut -c1-170 | tail -60"; done
echo "done $(date +%T)"
