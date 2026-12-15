#!/bin/bash
# Ask the MM8108 firmware which RF centre frequencies it will tune to.
# Uses only stock morse_cli (no driver patch). SET_CHANNEL by itself does not
# transmit, but run it on an idle dongle: no hostapd/wpa_supplicant on it, and
# preferably with a 50 ohm load or an attenuator on the antenna port.
#
# Usage: sudo tools/freqshift/probe-fw-range.sh <iface> [start_khz] [end_khz] [step_khz] [bw_mhz]
#   default: 840000 960000 1000 1      -> CSV on stdout: freq_khz,bw,result,readback_khz
# The original channel is restored at the end.
set -uo pipefail
IF="${1:?usage: $0 <iface> [start_khz] [end_khz] [step_khz] [bw_mhz]}"
START="${2:-840000}"; END="${3:-960000}"; STEP="${4:-1000}"; BW="${5:-1}"
CLI="${MORSE_CLI:-morse_cli}"
PRI=$(( BW == 1 ? 1 : 2 ))

if pgrep -af 'hostapd|wpa_supplicant' | grep -qw -- "$IF"; then
	echo "refusing: $IF is used by hostapd/wpa_supplicant; stop it first" >&2
	exit 1
fi

orig=$("$CLI" -i "$IF" channel -j 2>/dev/null)
o_f=$(sed -n 's/.*"channel_frequency":\([0-9]*\).*/\1/p' <<<"$orig")
o_bw=$(sed -n 's/.*"channel_op_bw":\([0-9]*\).*/\1/p' <<<"$orig")
o_p=$(sed -n 's/.*"channel_primary_bw":\([0-9]*\).*/\1/p' <<<"$orig")
o_i=$(sed -n 's/.*"channel_index":\([0-9]*\).*/\1/p' <<<"$orig")
[ -n "$o_f" ] || { echo "cannot read current channel on $IF" >&2; exit 1; }
echo "# $IF original: ${o_f} kHz bw ${o_bw} pri ${o_p} idx ${o_i}" >&2
restore() { "$CLI" -i "$IF" channel -c "$o_f" -o "$o_bw" -p "$o_p" -n "$o_i" >/dev/null 2>&1; }
trap restore EXIT

echo "freq_khz,bw_mhz,result,readback_khz"
for ((f = START; f <= END; f += STEP)); do
	out=$("$CLI" -i "$IF" channel -c "$f" -o "$BW" -p "$PRI" -n 0 -j 2>&1); rc=$?
	rb=$(sed -n 's/.*"channel_frequency":\([0-9]*\).*/\1/p' <<<"$out")
	if [ $rc -eq 0 ] && [ "$rb" = "$f" ]; then res=accepted
	elif [ $rc -eq 0 ]; then res=changed
	elif grep -qi invalid <<<"$out"; then res=invalid
	else res="error_$rc"; fi
	echo "$f,$BW,$res,${rb:-}"
done
