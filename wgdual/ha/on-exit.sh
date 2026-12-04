#!/bin/sh
# on-exit.sh — keepalived.service 의 ExecStopPost (2026-12-04)
#   keepalived 가 비정상 종료했는데 장비는 살아 있으면, PPPoE·터널·wgdual 이 계속 돌아 상대 장비와 동시에 서비스하게 된다.
#   그 경우에만 VIP 를 떼고 SVC_DOWN 을 실행한다. 정상 정지(systemctl stop/restart)는 keepalived 의 STOP 통지가 이미 처리했으므로 건너뛴다.
#   상태 파일도 STOP 으로 고쳐 둔다 — 옛 "MASTER" 가 남으면 다시 뜬 keepalived 의 chk 가 곧바로 실패해 FAULT + HOLD 에 걸린다.
[ "$SERVICE_RESULT" = success ] && exit 0
D=$(dirname "$0"); . "$D/ha.conf"
now=$(date +%s)
exec 9>"$STATE_FILE.lock"; flock 9
prev=$(cut -d' ' -f1 "$STATE_FILE" 2>/dev/null)
echo "STOP $now" > "$STATE_FILE"; rm -f "$STATE_FILE.hold"
echo "$(date '+%F %T.%3N') on-exit: keepalived 비정상 종료($SERVICE_RESULT/$EXIT_CODE/$EXIT_STATUS) $prev -> STOP, 서비스 정리" >> "${HA_LOG:-/dev/null}"
[ -n "$HA_VIP_CLEAN" ] && sh -c "$HA_VIP_CLEAN" 9>&-
sh -c "$SVC_DOWN" >> "${HA_LOG:-/dev/null}" 2>&1 9>&-
echo "$(date '+%F %T.%3N') on-exit: 처리 끝" >> "${HA_LOG:-/dev/null}"
exit 0
