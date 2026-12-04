#!/bin/sh
# chk-wgdual.sh — keepalived vrrp_script (interval 2, fall 3, rise 2, weight 0 → 실패가 이어지면 FAULT)
#   MASTER 가 아니면 판정하지 않는다(대기 장비에는 터널이 없다). MASTER 가 된 뒤 GRACE 초는 유예.
#   그 뒤: wgdual 상태 파일이 STALE 초 넘게 안 바뀌었거나 살아 있는 경로가 0 이면 실패.
#   MASTER 에서 FAULT 로 떨어진 장비는 HOLD 초 동안 계속 실패 → 두 장비 사이 빠른 왕복 방지(notify 가 .hold 를 쓴다).
D=$(dirname "$0"); . "$D/ha.conf"
now=$(date +%s)
if [ -f "$STATE_FILE.hold" ]; then
    h=$(cat "$STATE_FILE.hold" 2>/dev/null); [ -n "$h" ] && [ $((now - h)) -lt "${HOLD:-60}" ] && exit 1
    rm -f "$STATE_FILE.hold"
fi
read st since < "$STATE_FILE" 2>/dev/null || exit 0
[ "$st" = MASTER ] || exit 0
[ $((now - since)) -lt "${GRACE:-20}" ] && exit 0
[ -f "$STATUS_FILE" ] || exit 1
[ $((now - $(stat -c %Y "$STATUS_FILE"))) -gt "${STALE:-5}" ] && exit 1
grep -q '"alive":true' "$STATUS_FILE" || exit 1
exit 0
