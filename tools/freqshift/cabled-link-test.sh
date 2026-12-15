#!/bin/bash
# Cabled link test of driver patch 0003 on one Pi, at full TX power.
# Two dongles joined by coax + 60 dB or more of attenuation (first one >= 1 W).
# NEVER run with antennas fitted: shifted channels fall in mobile bands.
#
#   sudo ./cabled-link-test.sh <ap_usb_port> <sta_usb_port> ["<shift_khz> ..."]
#   env TXPOWER fixed TX dBm on both radios [empty = full power]
#       PLANS   "<bw>:<us_ch> ..." logical US channels per window ["8:28 4:24 1:37"]
#       BASE_S / CHECK_S  passed to soak4 check [20 / 60]
#       SOAK4   path of soak4.sh (PR 6 version) [~pi/dongle/soak4.sh]
# Default shifts "-52000 -26000 0 20000" cover 850-948 MHz.
# Uses soak4.sh check with its own temporary config (the soak config is untouched).
# The driver is reloaded for every shift and left with no shift at the end.
set -uo pipefail
APP=${1:?ap port}; STP=${2:?sta port}
SHIFTS=${3:-"-52000 -26000 0 20000"}
PLANS=${PLANS:-"8:28 4:24 1:37"}
BASE_S=${BASE_S:-20}; CHECK_S=${CHECK_S:-60}
RUN_USER=${SUDO_USER:-pi}; RUN_HOME=$(getent passwd "$RUN_USER" | cut -d: -f6)
SOAK4=${SOAK4:-$RUN_HOME/dongle/soak4.sh}
RES=$RUN_HOME/freqshift/cabled-$(date +%Y%m%d-%H%M%S)
OPT=/etc/modprobe.d/zz-freqshift.conf
W=/tmp/fs-soak4
mkdir -p "$RES" "$W"
cp "$SOAK4" "$(dirname "$SOAK4")/soak4-report.py" "$W/"
sed -i "s#^CONF=/etc/mimohl/soak4.conf#CONF=$W/link.conf#; s#^ENVF=.*#ENVF=$W/soak4.env#" "$W/soak4.sh"
grep -q "^CONF=$W/link.conf" "$W/soak4.sh" || { echo "could not retarget soak4 CONF" >&2; exit 1; }

reload() {
	systemctl stop 'mimohl-radio@*.service' >/dev/null 2>&1 || true
	pkill -f 'hostapd_s1g|wpa_supplicant_s1g' 2>/dev/null || true; sleep 1
	modprobe -r morse 2>/dev/null || rmmod morse; sleep 1
	modprobe morse; sleep 8
}
cleanup() { rm -f "$OPT"; reload; echo "driver back to no shift" | tee -a "$RES/summary.txt"; }
trap cleanup EXIT

echo "shift_khz,bw,us_ch,rf_centre_mhz,report" > "$RES/summary.csv"
for s in $SHIFTS; do
	if [ "$s" = 0 ]; then rm -f "$OPT"; else echo "options morse s1g_freq_shift=$s" > "$OPT"; fi
	reload
	echo "== shift $s kHz: param=$(cat /sys/module/morse/parameters/s1g_freq_shift)" | tee -a "$RES/summary.txt"
	for p in $PLANS; do
		bw=${p%%:*}; ch=${p##*:}
		rf=$(awk -v c="$ch" -v s="$s" 'BEGIN{printf "%.1f", 902 + c/2 + s/1000}')
		# PEER= : never drive another Pi, even if the soak config names one
		printf 'PEER=\nLINK0="%s %s %s %s fs-ap fs-sta"\n' "$bw" "$ch" "$APP" "$STP" > "$W/link.conf"
		out=$RES/shift${s}_bw${bw}_ch${ch}
		echo "-- $bw MHz US ch $ch -> RF $rf MHz" | tee -a "$RES/summary.txt"
		PEER= OUT_ROOT=$out BASE_S=$BASE_S CHECK_S=$CHECK_S TXPOWER=${TXPOWER:-} bash "$W/soak4.sh" check > "$out.log" 2>&1
		dmesg | grep -E 's1g_freq_shift|set_channel|txpower' | tail -5 >> "$out.log"
		iw dev 2>/dev/null | grep -E 'Interface|txpower' >> "$out.log"
		rep=$(find "$out" -name report.txt | head -1)
		tail -15 "${rep:-/dev/null}" | tee -a "$RES/summary.txt"
		echo "$s,$bw,$ch,$rf,${rep:-none}" >> "$RES/summary.csv"
	done
done
chown -R "$RUN_USER": "$RES"
echo "results: $RES"
