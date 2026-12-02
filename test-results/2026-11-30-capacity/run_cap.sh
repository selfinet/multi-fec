#!/bin/bash
# 2026-11-30 실회선 용량 측정: 터널 A·B·ECMP × 상·하향, 각 10 s (iperf3 TCP)
# sv2 = 서버(-1, 한 번 받고 종료), NF01M = 클라이언트(ssh nf01)
cd "$(dirname "$0")"
run() { # 이름 서버주소 클라주소 포트 P 방향(up|dn)
  local n=$1 s=$2 c=$3 p=$4 P=$5 dir=$6 R=; [ $dir = dn ] && R=-R
  timeout 40 iperf3 -s -1 -B $s -p $p > srv_${n}_$dir.txt 2>&1 & local S=$!
  sleep 1
  timeout 35 ssh -o ConnectTimeout=15 -o ServerAliveInterval=5 nf01 \
    "iperf3 -c $s -B $c -p $p -P $P -t 10 -O 2 $R -J --connect-timeout 5000" > ${n}_$dir.json 2> ${n}_$dir.err
  echo "$n $dir rc=$? $(date +%T)"
  wait $S 2>/dev/null; sleep 3
}
date +%T
for d in up dn; do run A 10.7.1.1 10.7.1.2 5301 8 $d; done
for d in up dn; do run B 10.7.2.1 10.7.2.2 5302 8 $d; done
for d in up dn; do run E 10.7.100.1 10.7.200.1 5303 30 $d; done
