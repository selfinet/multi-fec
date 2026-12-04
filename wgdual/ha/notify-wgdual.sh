#!/bin/sh
# notify-wgdual.sh — keepalived `notify`. 인자: INSTANCE <이름> <MASTER|BACKUP|FAULT|STOP> <우선순위>
#   MASTER: SVC_UP (PPPoE → WG A·B → wgdual).  그 밖: SVC_DOWN (wgdual → WG → PPPoE; WG 를 내려야 커널이 ECMP 라우트를 지운다).
#   MASTER 였다가 FAULT 가 되면 .hold 를 써서 chk 가 HOLD 초 동안 실패를 돌려주게 한다.
#   SVC 명령에는 잠금 fd(9)를 닫아서 넘긴다 — 안 닫으면 SVC_UP 이 띄운 데몬이 잠금을 물고 있어 다음 notify 가 영영 멈춘다(2026-12-02 시험망 1차).
D=$(dirname "$0"); . "$D/ha.conf"
STATE=$3; now=$(date +%s)
exec 9>"$STATE_FILE.lock"; flock 9
prev=$(cut -d' ' -f1 "$STATE_FILE" 2>/dev/null)
echo "$STATE $now" > "$STATE_FILE"
echo "$(date '+%F %T.%3N') $prev -> $STATE" >> "${HA_LOG:-/dev/null}"
case "$STATE" in
    MASTER) sh -c "$SVC_UP" >> "${HA_LOG:-/dev/null}" 2>&1 9>&- ;;
    *)  [ "$STATE" = FAULT ] && [ "$prev" = MASTER ] && echo "$now" > "$STATE_FILE.hold"
        sh -c "$SVC_DOWN" >> "${HA_LOG:-/dev/null}" 2>&1 9>&- ;;
esac
echo "$(date '+%F %T.%3N') $STATE 처리 끝" >> "${HA_LOG:-/dev/null}"
