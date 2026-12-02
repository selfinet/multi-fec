#!/bin/bash
# w32_client.sh <031|032> — .92 에서 통째로 도는 시간표(ssh 지연과 무관하게). 결과 /root/rq/w32_<V>_*
#  0 s  mvB(enp1s0 위 macvlan) 내려가 있고 주소 없음 → wgdual 기동            … ① 회선 down 인 터널의 시작 상태
# 10 s  mvB link up (주소 없음)   13 s  주소 172.31.20.3/24 추가               … ② 주소가 링크보다 늦게 붙는 회선
# 45 s  경로 A 의 WG UDP 차단(iptables)   55 s 해제   65 s 끝                   … ③ 기존 절단·복귀
V=$1; cd /root/rq/wgl || exit 1; O=/root/rq/w32_$V; rm -f ${O}_*
ts() { date +%T.%3N; }
ev() { echo "$(ts) $*" >> ${O}_events.txt; }
clean() { for p in $(pgrep -x wgdual.t); do kill $p; done; sleep 1
  iptables -D OUTPUT -o enp4s0 -p udp --dport 51911 -j DROP 2>/dev/null
  ip link del mvB 2>/dev/null; for pr in 1000 1010; do ip rule del pref $pr 2>/dev/null; done
  ip route flush table 101 2>/dev/null; ip route flush table 102 2>/dev/null; }
clean
cp /root/rq/wgdual.$V /root/rq/wgdual.t
ip link add mvB link enp1s0 type macvlan mode bridge || { echo "mvB 생성 실패" > ${O}_done; exit 1; }
ev "mvB 생성 (down, 주소 없음) $(/root/rq/wgdual.t --version)"
( for i in $(seq 1 620); do echo "$(ts) $(ip route show 10.90.0.0/24 | tr -s ' \n\t' ' ')| t102: $(ip route show table 102 2>/dev/null | tr -s ' \n\t' ' ')"; sleep 0.1; done > ${O}_routes.txt 2>&1 & )
( ip netns exec ue ping -D -i 0.2 -c 330 -W 1 10.90.0.10 > ${O}_ping.txt 2>&1 & )
sleep 1
ev "wgdual 기동"
( setsid timeout 300 /root/rq/wgdual.t --config /root/rq/wgl/c.conf > ${O}_wd.log 2>&1 < /dev/null & )
sleep 10; ev "mvB link up (주소 없음)"; ip link set mvB up
sleep 3;  ev "mvB 주소 추가 172.31.20.3/24"; ip addr add 172.31.20.3/24 dev mvB
sleep 32; ev "A 차단"; iptables -I OUTPUT 1 -o enp4s0 -p udp --dport 51911 -j DROP
sleep 10; ev "A 해제"; iptables -D OUTPUT -o enp4s0 -p udp --dport 51911 -j DROP
sleep 10; ev "끝"
cat /root/rq/wgl/st/w32-c.status > ${O}_status.txt 2>/dev/null
clean
echo ok > ${O}_done
