#!/bin/sh
# pppoe-gate.sh — PPPoE 세션 1개(ISP 가 동시 접속 시도를 막는다)를 두 장비가 안전하게 넘겨받기 위한 연동 (2026-12-04)
#   down : PPPoE 를 정상 종료하고, 끝난 것을 확인한 뒤 직결 링크에 "끊었음" 표시 주소(PPP_MARK_SELF)를 붙인다.
#   up   : PPP_DELAY 초 뒤, 상대의 표시 주소(PPP_MARK_PEER)가 보일 때만 PPPoE 를 건다.
#          안 보이면(상대 급사·직결 링크 고장·상대가 아직 물고 있음) 걸지 않는다 → 사람이 확인하고 `systemctl start pppoe-isp`.
#   표시는 런타임 주소라 재부팅하면 사라지고, 부팅 뒤 keepalived 의 첫 BACKUP 통지(SVC_DOWN)가 다시 붙인다.
D=$(dirname "$0"); . "$D/ha.conf"
DEV=${PPP_MARK_DEV:?}; SELF=${PPP_MARK_SELF:?}; PEER=${PPP_MARK_PEER:?}
log() { echo "$(date '+%F %T.%3N') pppoe-gate $1: $2" >> "${HA_LOG:-/dev/null}"; }
running() { pgrep -f '^/usr/sbin/pppd call isp' >/dev/null; }

case "$1" in
down)
    systemctl stop pppoe-isp
    i=0; while running && [ $i -lt 10 ]; do sleep 0.5; i=$((i+1)); done
    if running; then
        ip addr del "$SELF/32" dev "$DEV" 2>/dev/null
        log down "pppd 가 아직 살아 있음 — 표시 안 붙임"
    else
        ip addr replace "$SELF/32" dev "$DEV" && log down "PPPoE 종료 확인, 표시 $SELF 붙임"
    fi ;;
up)
    sleep "${PPP_DELAY:-10}"
    i=0
    while :; do
        grep -q '^MASTER' "$STATE_FILE" 2>/dev/null || { log up "MASTER 아님 — PPPoE 안 올림"; exit 0; }
        ping -c1 -W1 -I "$DEV" "$PEER" >/dev/null 2>&1 && break
        i=$((i+1))
        [ $i -ge "${PPP_WAIT_TRIES:-10}" ] && { log up "상대 표시 $PEER 안 보임 — PPPoE 안 올림(상대 세션 해제를 확인한 뒤 수동: systemctl start pppoe-isp)"; exit 0; }
        sleep 3
    done
    grep -q '^MASTER' "$STATE_FILE" 2>/dev/null || { log up "MASTER 아님 — PPPoE 안 올림"; exit 0; }
    ip addr del "$SELF/32" dev "$DEV" 2>/dev/null
    log up "상대 표시 $PEER 확인 — PPPoE 시작"
    systemctl start pppoe-isp ;;
*)  echo "usage: $0 up|down" >&2; exit 2 ;;
esac
