#!/bin/bash
# Prepare the golden box for dongle-test.sh. Run on the golden Pi, as root.
#
#   sudo ./golden-prep.sh          check radios, add link IPs, start iperf3 servers
#   sudo ./golden-prep.sh --stop   stop the iperf3 servers
#
# The golden Pi runs ROLE=ap with known-good dongles on hl0..hl3 (the normal
# mimohl-radio@hlN services). Each link N gets $NET.N.1/24 and an iperf3
# server bound to it, so a DUT that joins SSID mimohl-N can reach it.
#
# Environment: LINKS ["0:1 1:2 2:4 3:8"], NET [10.10], PEER_HOST [1]
set -uo pipefail
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo $0 $*" >&2; exit 2; }
CONF=/etc/mimohl/mimohl.conf
IF_PREFIX=hl
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"
LINKS=${LINKS:-"0:1 1:2 2:4 3:8"}
NET=${NET:-10.10}
PEER_HOST=${PEER_HOST:-1}
PIDDIR=/run/dongle-golden

if [ "${1:-}" = --stop ]; then
	for p in "$PIDDIR"/iperf3-*.pid; do [ -e "$p" ] && kill "$(cat "$p")" 2>/dev/null; rm -f "$p"; done
	echo "iperf3 servers stopped"; exit 0
fi

[ "${ROLE:-}" = ap ] || echo "WARNING: ROLE=${ROLE:-unset} in $CONF; the golden box must be ROLE=ap" >&2
command -v iperf3 >/dev/null || { echo "iperf3 missing: sudo apt install iperf3 (see pi-image notes on the gateway)" >&2; exit 1; }
mkdir -p "$PIDDIR"
bad=0
for l in $LINKS; do
	n=${l%%:*}; bw=${l#*:}; IF=$IF_PREFIX$n; ip=$NET.$n.$PEER_HOST
	plan_var=RADIO$n; plan=${!plan_var:-?}
	if [ ! -e "/sys/class/net/$IF" ]; then echo "link $n: $IF missing"; bad=1; continue; fi
	if ! systemctl is-active --quiet "mimohl-radio@$IF"; then echo "link $n: mimohl-radio@$IF not active"; bad=1; continue; fi
	read -r pbw pch <<<"$plan"
	[ "$pbw" = "$bw" ] || { echo "link $n: $CONF has RADIO$n=\"$plan\" but LINKS says $bw MHz"; bad=1; }
	case "$pbw:$pch" in 1:1|1:51|2:2|2:50)
		echo "link $n: $pbw MHz ch $pch is disabled in the US BCF (band edge); e.g. RADIO$n=\"1 5\" or \"2 6\""; bad=1 ;;
	esac
	ip addr show dev "$IF" | grep -q "inet $ip/" || ip addr add "$ip/24" dev "$IF"
	if [ ! -e "$PIDDIR/iperf3-$n.pid" ] || ! kill -0 "$(cat "$PIDDIR/iperf3-$n.pid")" 2>/dev/null; then
		iperf3 -s -D -B "$ip" -I "$PIDDIR/iperf3-$n.pid"
	fi
	ch=$(morse_cli -i "$IF" channel -j 2>/dev/null | tr -d ' \n')
	echo "link $n: $IF $ip ssid ${SSID_BASE:-mimohl}-$n plan \"$plan\" chip: ${ch:-?} iperf3 up"
done
if [ "$bad" = 0 ]; then echo "Golden box ready."; else echo "Fix the lines above before testing dongles."; exit 1; fi
