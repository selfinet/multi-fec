#!/bin/bash
# install-server.sh — 본사(한국) 서버에 wgdual 본사 쪽 구성을 설치한다. 터널은 올리지 않는다(설치만).
#   실행 전에 아래 "정할 값" 을 채우고, 지사에서 a.psk · b.psk · probe.key 를 /etc/wgdual/ 로 옮겨 둔다.
#   sudo ./install-server.sh          실제 설치
#   DESTDIR=/tmp/x ./install-server.sh  시험 설치(지정한 폴더 아래에만 쓰고 시스템은 건드리지 않음)
set -euo pipefail

# ---------------- 정할 값 ----------------
BRANCH_ROUTES="10.7.210.0/24"      # 지사 쪽 대역(공백으로 여러 개). 시험만 할 때는 "10.7.200.0/24"
EXCLUDE_DEVS=""                    # wgdual 이 건드리면 안 되는 이 서버의 다른 WireGuard 인터페이스(공백으로 여러 개)
FORWARD=no                         # yes = 이 서버가 터널과 본사 내부망 사이를 중계한다(ip_forward 를 켠다)
BRANCH_PUB_A=""                    # 지사 터널 A 공개키 (지사에서 wg pubkey < /etc/wgdual/a.key)
BRANCH_PUB_B=""                    # 지사 터널 B 공개키
# -----------------------------------------

D=${DESTDIR:-}; HERE=$(cd "$(dirname "$0")" && pwd)
[ -n "$D" ] || [ "$(id -u)" = 0 ] || { echo "root 로 실행하세요 (또는 DESTDIR 로 시험 설치)"; exit 1; }
command -v wg >/dev/null || { echo "wireguard-tools 가 없습니다: apt-get install wireguard-tools"; exit 1; }
[ -x "$HERE/wgdual" ] || { echo "이 폴더에 wgdual 실행 파일이 없습니다 (상위 폴더에서 make 후 복사)"; exit 1; }
[ ${#BRANCH_PUB_A} -eq 44 ] && [ ${#BRANCH_PUB_B} -eq 44 ] || { echo "BRANCH_PUB_A / BRANCH_PUB_B 를 채우세요 (44자)"; exit 1; }
bak() { [ -e "$1" ] && cp -p "$1" "$1.bak-$(date +%m%d-%H%M%S)" || true; }

install -d -m 700 "$D/etc/wgdual" "$D/etc/wireguard"
install -d "$D/usr/sbin" "$D/etc/systemd/system" "$D/etc/sysctl.d"
bak "$D/usr/sbin/wgdual"; install -m 755 "$HERE/wgdual" "$D/usr/sbin/wgdual"
install -m 644 "$HERE/wgdual.service" "$D/etc/systemd/system/wgdual.service"
install -m 644 "$HERE/90-wgdual.conf" "$D/etc/sysctl.d/90-wgdual.conf"
[ "$FORWARD" = yes ] && install -m 644 "$HERE/91-wgdual-forward.conf" "$D/etc/sysctl.d/91-wgdual-forward.conf"

# 서버 개인키: 없을 때만 새로 만든다(있으면 그대로 둔다)
umask 077
for k in a b; do
    f="$D/etc/wgdual/$k.key"
    [ -s "$f" ] && echo "기존 $k.key 유지" || { wg genkey > "$f"; echo "$k.key 새로 생성"; }
done

routes=""; allowed=""
for r in $BRANCH_ROUTES; do routes="${routes}route       = $r"$'\n'; allowed="$allowed, $r"; done
excl=""; for e in $EXCLUDE_DEVS; do excl="${excl}exclude-dev = $e"$'\n'; done
f="$D/etc/wgdual/nfhq-nf01.conf"; bak "$f"
awk -v r="${routes%$'\n'}" -v e="${excl%$'\n'}" '$0=="@ROUTES@"{print r; next} $0=="@EXCLUDES@"{if(e!="")print e; next} {print}' "$HERE/nfhq-nf01.conf.template" > "$f"
for t in A B; do
    f="$D/etc/wireguard/NFHQ-NF01-$t.conf"; bak "$f"
    pub=BRANCH_PUB_$t
    sed -e "s#@ALLOWED@#$allowed#" -e "s#@BRANCH_PUB_$t@#${!pub}#g" "$HERE/NFHQ-NF01-$t.conf.template" > "$f"
done
chmod 600 "$D"/etc/wgdual/* "$D"/etc/wireguard/NFHQ-NF01-*.conf

echo
echo "설치 끝 (터널은 아직 올리지 않았습니다)"
echo "  서버 공개키 A: $(wg pubkey < "$D/etc/wgdual/a.key")"
echo "  서버 공개키 B: $(wg pubkey < "$D/etc/wgdual/b.key")"
miss=""; for s in a.psk b.psk probe.key; do [ -s "$D/etc/wgdual/$s" ] || miss="$miss $s"; done
[ -z "$miss" ] || echo "  ! 아직 없는 파일(지사에서 옮겨 와야 함):$miss"
[ -n "$D" ] && { echo "  (DESTDIR 시험 설치 — 시스템은 바뀌지 않았습니다)"; exit 0; }
systemctl daemon-reload
sysctl -q --system
echo "다음 순서: README 의 '5. 전환 절차' — 방화벽 UDP 51921·51922 열기 → 지사 설정 변경 → 터널 기동"
