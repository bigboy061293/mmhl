#!/bin/bash
# Put driver patch 0003 on a Pi's DKMS morse build, or take it off again,
# keeping the exact previous morse.ko so the Pi returns to the same build.
#
#   sudo ./pi-driver-0003.sh install <path/to/0003-s1g-freq-shift-lab.patch>
#   sudo ./pi-driver-0003.sh restore
#
# Source tree: /usr/src/morse-* (the one DKMS uses). Backup: /var/backups/morse-pre-0003/
set -euo pipefail
BK=/var/backups/morse-pre-0003
SRC=$(ls -d /usr/src/morse-* | head -1)
MODNAME=$(basename "$SRC" | sed 's/-\([0-9][^-]*\)-.*//; s/-[0-9].*//')
VER=${SRC#/usr/src/$MODNAME-}
KO_DIR=/lib/modules/$(uname -r)
kos() { find "$KO_DIR" -name 'morse.ko*' | grep -E 'updates|extra'; }

reload() {
	systemctl stop 'mimohl-radio@*.service' >/dev/null 2>&1 || true
	pkill -f 'hostapd_s1g|wpa_supplicant_s1g' 2>/dev/null || true
	sleep 1
	modprobe -r morse 2>/dev/null || rmmod morse
	sleep 1
	modprobe morse
	sleep 5
	echo "loaded: $(cat /sys/module/morse/version 2>/dev/null) shift=$(cat /sys/module/morse/parameters/s1g_freq_shift 2>/dev/null || echo n/a)"
}

case "${1:-}" in
install)
	P=$(readlink -f "${2:?patch path}")
	[ -d "$BK" ] && { echo "backup $BK already exists: restore first" >&2; exit 1; }
	mkdir -p "$BK"
	for k in $(kos); do cp -a --parents "$k" "$BK/"; sha256sum "$k"; done | tee "$BK/sha256.txt"
	[ -s "$BK/sha256.txt" ] || { echo "no installed morse.ko found" >&2; exit 1; }
	echo "$SRC $MODNAME $VER" > "$BK/src.txt"
	patch -d "$SRC" -p1 --dry-run < "$P" >/dev/null
	patch -d "$SRC" -p1 < "$P"
	cp "$P" "$BK/0003.patch"
	dkms build -m "$MODNAME" -v "$VER" --force
	dkms install -m "$MODNAME" -v "$VER" --force
	reload
	;;
restore)
	[ -d "$BK" ] || { echo "no backup at $BK" >&2; exit 1; }
	rm -f /etc/modprobe.d/zz-freqshift.conf
	patch -d "$SRC" -p1 -R < "$BK/0003.patch"
	while read -r sum k; do cp -a "$BK$k" "$k"; done < "$BK/sha256.txt"
	depmod -a
	sha256sum -c "$BK/sha256.txt"
	reload
	mv "$BK" "$BK.done-$(date +%Y%m%d-%H%M%S)"
	;;
*) sed -n '2,8p' "$0"; exit 2 ;;
esac
