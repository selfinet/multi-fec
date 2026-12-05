#!/bin/bash
# check-server.sh — 본사 서버 구성 점검(읽기만). sudo ./check-server.sh
ok() { echo "  [OK]   $*"; }; ng() { echo "  [확인] $*"; }
echo "== 파일"
for f in /usr/sbin/wgdual /etc/systemd/system/wgdual.service /etc/wgdual/nfhq-nf01.conf /etc/wgdual/a.key /etc/wgdual/b.key \
         /etc/wgdual/a.psk /etc/wgdual/b.psk /etc/wgdual/probe.key /etc/wireguard/NFHQ-NF01-A.conf /etc/wireguard/NFHQ-NF01-B.conf; do
    [ -s "$f" ] && ok "$f ($(stat -c %a "$f"))" || ng "$f 없음"
done
echo "   wgdual: $(/usr/sbin/wgdual --version 2>&1 | head -1)  md5 $(md5sum < /usr/sbin/wgdual 2>/dev/null | cut -c1-8)  (지사와 같은 버전이어야 함)"
echo "   probe.key md5 앞 8자: $(md5sum < /etc/wgdual/probe.key 2>/dev/null | cut -c1-8)  (지사의 probe.key 와 같아야 함)"
echo "   서버 공개키 A: $(wg pubkey < /etc/wgdual/a.key 2>/dev/null)"
echo "   서버 공개키 B: $(wg pubkey < /etc/wgdual/b.key 2>/dev/null)"
echo "== sysctl"
for kv in net.ipv4.fib_multipath_hash_policy=1 net.ipv4.conf.all.rp_filter=2; do
    k=${kv%=*}; v=${kv#*=}; [ "$(sysctl -n $k 2>/dev/null)" = "$v" ] && ok "$k = $v" || ng "$k = $(sysctl -n $k 2>/dev/null) (기대 $v)"
done
echo "   net.ipv4.ip_forward = $(sysctl -n net.ipv4.ip_forward)  (내부망으로 중계하는 서버면 1 이어야 함)"
echo "== 포트"
for p in 51921 51922; do ss -uln 2>/dev/null | grep -q ":$p " && ok "UDP $p 리슨 중" || ng "UDP $p 리슨 없음(터널을 아직 안 올렸으면 정상)"; done
echo "== 터널·wgdual"
for t in A B; do
    i=NFHQ-NF01-$t
    if ip link show $i >/dev/null 2>&1; then
        hs=$(wg show $i latest-handshakes 2>/dev/null | cut -f2); now=$(date +%s)
        [ "${hs:-0}" -gt 0 ] && ok "$i 핸드셰이크 $((now-hs))초 전, 상대 $(wg show $i endpoints | cut -f2)" || ng "$i 핸드셰이크 없음"
    else ng "$i 없음"; fi
done
systemctl is-active --quiet wgdual && ok "wgdual 동작" || ng "wgdual $(systemctl is-active wgdual 2>&1)"
[ -f /run/wgdual/nfhq-nf01/nfhq-nf01.status ] && grep -o '"name":"[AB]"[^}]*"alive":[a-z]*' /run/wgdual/nfhq-nf01/nfhq-nf01.status | sed -E 's/"name":"(.)".*"alive":(.*)/   경로 \1 alive=\2/'
echo "== 지사로 가는 경로"
grep -E '^route' /etc/wgdual/nfhq-nf01.conf 2>/dev/null | awk '{print $3}' | while read r; do echo "   $r → $(ip -o route show "$r" | tr -s ' ' | cut -c1-110)"; done
[ -x /usr/sbin/wgdual ] && /usr/sbin/wgdual --config /etc/wgdual/nfhq-nf01.conf --check 2>&1 | tail -4
