#!/bin/bash
# ha_branch.sh <run SA SB | clean> — .92 안에서 지사 두 장비(netns hM·hB)·PC(hpc)·스위치(hsw)를 만들고 절체 시간표를 돈다.
#   hM/hB: lan0(10.88.2.2/.3, VRRP·VIP 10.88.2.1) · lineA(enp4s0 위 macvlan, 172.31.10.12/.13) · lineB(enp1s0 위 macvlan, 172.31.20.12/.13)
#   MASTER 만 WG wgdA·wgdB(두 장비가 같은 키·같은 터널 주소) + wgdual 을 띄운다 — keepalived notify/track 은 wgdual/ha/ 의 스크립트 그대로.
#   .92 의 기존 인터페이스·라우트·netns(ue)는 건드리지 않는다. 결과 /root/rq/ha_out/
R=/root/rq/ha; O=/root/rq/ha_out
ts() { date +%T.%3N; }
ev() { echo "$(ts) $*" >> $O/events.txt; }
nsclean() { local n p; for n in hM hB hpc hsw; do for p in $(ip netns pids $n 2>/dev/null); do kill -9 $p 2>/dev/null; done; done; sleep 0.5
  for n in hM hB hpc hsw; do ip netns del $n 2>/dev/null; done; rm -rf $R/M $R/B; }
if [ "$1" = clean ]; then nsclean; rm -rf $R; echo "ns $(ip netns list | grep -cE '^h(M|B|pc|sw)') macvlan $(ip -br link | grep -cE '^l[ab][MB]@') ka $(pgrep -xc keepalived)"; exit 0; fi
SA=$2; SB=$3; mkdir -p $O; rm -f $O/*; nsclean
ip netns add hsw; ip -n hsw link set lo up; ip -n hsw link add br0 type bridge; ip -n hsw link set br0 up
mk() { local X=$1 last=$2 prio=$3 peer=$4 ns=h$1 d=$R/$1
  ip netns add $ns; ip -n $ns link set lo up
  ip link add lan$X type veth peer name sw$X; ip link set lan$X netns $ns name lan0; ip link set sw$X netns hsw; ip -n hsw link set sw$X master br0 up
  ip -n $ns addr add 10.88.2.$last/24 dev lan0; ip -n $ns link set lan0 up
  ip link add la$X link enp4s0 type macvlan mode bridge; ip link set la$X netns $ns name lineA; ip -n $ns addr add 172.31.10.1$last/24 dev lineA; ip -n $ns link set lineA up
  ip link add lb$X link enp1s0 type macvlan mode bridge; ip link set lb$X netns $ns name lineB; ip -n $ns addr add 172.31.20.1$last/24 dev lineB; ip -n $ns link set lineB up
  ip -n $ns route add default via 10.88.2.254 dev lan0 metric 1000   # 운영 장비처럼 main 에 default 가 하나 있게(1차: 없어서 회선 A down 때 B 응답이 rp_filter=2 에 걸려 두 터널이 같이 죽었다)
  ip netns exec $ns sysctl -qw net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.default.rp_filter=2 net.ipv4.fib_multipath_hash_policy=1
  mkdir -p $d/st; cp $R/chk-wgdual.sh $R/notify-wgdual.sh $d/; chmod 755 $d/*.sh
  cat > $d/ha.conf <<E2
STATE_FILE=$d/state
STATUS_FILE=$d/st/ha-$X.status
HA_LOG=$d/ha.log
GRACE=12
HOLD=30
STALE=5
SVC_UP='sh $d/svc-up.sh'
SVC_DOWN='sh $d/svc-down.sh'
E2
  cat > $d/svc-up.sh <<E2
cd $R; ip link del wgdA 2>/dev/null; ip link del wgdB 2>/dev/null
ip link add wgdA type wireguard && wg set wgdA fwmark 0x51 private-key a.key peer $SA preshared-key a.psk endpoint 172.31.10.1:51911 allowed-ips 10.92.1.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.1.2 peer 10.92.1.1/32 dev wgdA && ip link set mtu 1300 up dev wgdA
ip link add wgdB type wireguard && wg set wgdB fwmark 0x52 private-key b.key peer $SB preshared-key b.psk endpoint 172.31.10.1:51912 allowed-ips 10.92.2.1/32,10.90.0.0/24 persistent-keepalive 25 && ip addr add 10.92.2.2 peer 10.92.2.1/32 dev wgdB && ip link set mtu 1300 up dev wgdB
setsid /root/rq/wgdual.t --config $d/c.conf >> $d/wd.log 2>&1 < /dev/null &
echo \$! > $d/wd.pid
E2
  cat > $d/svc-down.sh <<E2
[ -f $d/wd.pid ] && kill \$(cat $d/wd.pid) 2>/dev/null; rm -f $d/wd.pid
ip link del wgdA 2>/dev/null; ip link del wgdB 2>/dev/null; true
E2
  printf 'name = ha-%s\nkey-file = %s/probe.key\nstatus-dir = %s/st\nroute = 10.90.0.0/24\nline = L1 dev lineA table 101 fwmark 0x51 gw 172.31.10.1\nline = L2 dev lineB table 102 fwmark 0x52 gw 172.31.20.1\npath = A dev wgdA local 10.92.1.2 peer 10.92.1.1 line L1 endpoint 172.31.10.1\npath = B dev wgdB local 10.92.2.2 peer 10.92.2.1 line L2 endpoint 172.31.10.1\nloss-down-pct = 0\n' $X $R $d > $d/c.conf
  cat > $d/keepalived.conf <<E2
global_defs {
    router_id ha$X
    script_user root
    enable_script_security
}
vrrp_script chk_wgdual {
    script "$d/chk-wgdual.sh"
    interval 2
    fall 3
    rise 2
}
vrrp_instance ha {
    state BACKUP
    nopreempt
    interface lan0
    virtual_router_id 77
    priority $prio
    advert_int 1
    unicast_src_ip 10.88.2.$last
    unicast_peer {
        10.88.2.$peer
    }
    virtual_ipaddress {
        10.88.2.1/24 dev lan0
    }
    track_script {
        chk_wgdual
    }
    notify "$d/notify-wgdual.sh"
}
E2
}
ka() { local X=$1 d=$R/$1; ( ip netns exec h$X setsid keepalived -f $d/keepalived.conf -p $d/ka.pid -r $d/vrrp.pid -c $d/chk.pid --vrrp --dont-fork --log-console --log-detail >> $d/ka.log 2>&1 < /dev/null & ); }
mk M 2 110 3; mk B 3 100 2
ip netns add hpc; ip -n hpc link set lo up; ip link add pc0 type veth peer name swP; ip link set pc0 netns hpc; ip link set swP netns hsw; ip -n hsw link set swP master br0 up
ip -n hpc addr add 10.88.2.10/24 dev pc0; ip -n hpc link set pc0 up; ip -n hpc route add default via 10.88.2.1
ev "구성 끝 $(/root/rq/wgdual.t --version) $(keepalived --version 2>&1 | head -1 | cut -d' ' -f1-2)"
ev "hM keepalived 기동"; ka M; sleep 8
ev "hB keepalived 기동"; ka B; sleep 10
st() { local X=$1; echo "$(cut -d' ' -f1 $R/$X/state 2>/dev/null)/vip$(ip -n h$X -br addr show lan0 2>/dev/null | grep -c '10.88.2.1/')/$(grep -o '"alive":[a-z]*' $R/$X/st/ha-$X.status 2>/dev/null | cut -d: -f2 | tr '\n' ',')"; }
( for i in $(seq 1 300); do echo "$(ts) M=$(st M) B=$(st B)"; sleep 0.5; done > $O/state.txt 2>&1 & )
( ip netns exec hpc ping -D -i 0.1 -c 1400 -W 1 10.90.0.10 > $O/ping.txt 2>&1 & )
ev "T0 ping 시작  M=$(st M) B=$(st B)"
sleep 10; ev "E1 hM 회선 A down";   ip -n hM link set lineA down
sleep 10; ev "E1 hM 회선 A up";     ip -n hM link set lineA up
sleep 15; ev "E2 hM 장비 장애(프로세스 kill -9 + 인터페이스 전부 down)"
          for p in $(ip netns pids hM); do kill -9 $p 2>/dev/null; done; for i in lan0 lineA lineB; do ip -n hM link set $i down; done
sleep 20; ev "hM 재기동(터널·rule 없는 새 부팅 상태로)"
          ip -n hM link del wgdA 2>/dev/null; ip -n hM link del wgdB 2>/dev/null; for pr in 1000 1010; do ip -n hM rule del pref $pr 2>/dev/null; done; ip -n hM route flush table 101 2>/dev/null; ip -n hM route flush table 102 2>/dev/null
          rm -f $R/M/state* $R/M/wd.pid $R/M/st/*; for i in lan0 lineA lineB; do ip -n hM link set $i up; done; ka M
sleep 15; ev "E3 hB 두 회선 모두 down  M=$(st M) B=$(st B)"; ip -n hB link set lineA down; ip -n hB link set lineB down
sleep 25; ev "hB 두 회선 up  M=$(st M) B=$(st B)";          ip -n hB link set lineA up;   ip -n hB link set lineB up
sleep 45; ev "끝  M=$(st M) B=$(st B)"
sleep 2
for X in M B; do for f in ka.log wd.log ha.log; do cp $R/$X/$f $O/${X}_$f 2>/dev/null; done; done
nsclean
echo ok > $O/done
