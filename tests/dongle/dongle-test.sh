#!/bin/bash
# Test one newly built MM8108 USB dongle (the DUT) against a known-good
# "golden" box. Run on the Pi the DUT is plugged into, as root.
#
#   sudo ./dongle-test.sh <label> [test ...]
#
# label   what is written on the dongle, e.g. nd03. Results go to
#         ~/dongle-results/<label>/<date-time>/
# tests   any of: usb probe info reprobe scan link soak
#         default: usb probe info reprobe scan link   ("all" adds soak)
#
# The golden box is a Pi with ROLE=ap and four known-good dongles serving
# SSIDs mimohl-0..3, prepared with golden-prep.sh. See README.md here for the
# full test plan and the pass/fail limits.
#
# Environment (defaults in brackets):
#   USB_PORT     USB port of the DUT, e.g. 1-1.3  [the only 325b:8100 device]
#   LINKS        "<golden link>:<bandwidth MHz>" list ["0:1 1:2 2:4 3:8"]
#   SSID_BASE PASSPHRASE COUNTRY   [read from /etc/mimohl/mimohl.conf]
#   NET          link subnets are $NET.<link>.0/24     [10.10]
#   PEER_HOST    golden's host number on each link     [1]
#   DUT_HOST     DUT's host number on each link        [2]
#   EXPECT_FW    expected firmware version substring   [2.2.3]
#   EXPECT_HW    expected chip substring               [MM8108]
#   REPROBE_N    unbind/bind cycles                    [5]
#   SCAN_N       scans to take the median RSSI over    [3]
#   PING_N       pings per link                        [50]
#   PING_MAX_LOSS  max ping loss per link, %           [2]
#   IPERF_S      seconds per iperf3 direction          [10]
#   MIN_MBPS     "<bw>:<Mbps>" TCP floor per bandwidth ["1:1.5 2:3 4:8 8:15"]  [guess]
#   SOAK_LINK    golden link for the soak              [last link in LINKS]
#   SOAK_S       soak length in seconds                [1800]
#   GOLDEN_SSH   ssh target of the golden box, e.g. pi@192.168.1.50. If set,
#                also records how strong the DUT's own TX is at the golden
#                end (TX path check). Needs key-based ssh as root's user.
#   IDLE_MA TX_MA TEMP_C NOTES   manual readings to store with the run
set -uo pipefail

usage() { sed -n '2,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//; /^set -uo/d'; exit 2; }
[ $# -ge 1 ] || usage
case "$1" in -h|--help) usage ;; esac
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo $0 $*" >&2; exit 2; }

LABEL=$1; shift
TESTS=${*:-"usb probe info reprobe scan link"}
[ "$TESTS" = all ] && TESTS="usb probe info reprobe scan link soak"

CONF=/etc/mimohl/mimohl.conf
SSID_BASE_ENV=${SSID_BASE:-}; PASSPHRASE_ENV=${PASSPHRASE:-}; COUNTRY_ENV=${COUNTRY:-}
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"
SSID_BASE=${SSID_BASE_ENV:-${SSID_BASE:-mimohl}}
PASSPHRASE=${PASSPHRASE_ENV:-${PASSPHRASE:-}}
COUNTRY=${COUNTRY_ENV:-${COUNTRY:-US}}

LINKS=${LINKS:-"0:1 1:2 2:4 3:8"}
NET=${NET:-10.10}
PEER_HOST=${PEER_HOST:-1}
DUT_HOST=${DUT_HOST:-2}
EXPECT_FW=${EXPECT_FW:-2.2.3}
EXPECT_HW=${EXPECT_HW:-MM8108}
REPROBE_N=${REPROBE_N:-5}
SCAN_N=${SCAN_N:-3}
PING_N=${PING_N:-50}
PING_MAX_LOSS=${PING_MAX_LOSS:-2}
IPERF_S=${IPERF_S:-10}
MIN_MBPS=${MIN_MBPS:-"1:1.5 2:3 4:8 8:15"}
SOAK_LINK=${SOAK_LINK:-$(echo "$LINKS" | awk '{split($NF,a,":"); print a[1]}')}
SOAK_S=${SOAK_S:-1800}
GOLDEN_SSH=${GOLDEN_SSH:-}
GOLDEN_IF_PREFIX=${GOLDEN_IF_PREFIX:-hl}
WPA=${WPA:-wpa_supplicant_s1g}
WPACLI=${WPACLI:-wpa_cli_s1g}
MORSE_CLI=${MORSE_CLI:-morse_cli}
CTRL=/run/dongle-test
VID=325b PID=8100

# Kernel messages that mean the dongle, its USB link or its power is unhealthy.
ERR_RE='failsafe|Firmware .* not found|BCF .* not found|FW magic mismatch|secure boot failed|Chip ID read|Restarting HW|HW restart|restart required|driver reset|Resetting Bus|morse_mac_create failed|MORSE_USB_RESET|device descriptor read|not accepting address|unable to enumerate|over-current|reset high-speed USB device|cannot reset|Under-voltage|Undervoltage'

# ---------------------------------------------------------------- output
RUN_USER=${SUDO_USER:-root}
RUN_HOME=$(getent passwd "$RUN_USER" | cut -d: -f6)
OUT_ROOT=${OUT_ROOT:-$RUN_HOME/dongle-results}
TS=$(date +%Y%m%d-%H%M%S)
OUT=$OUT_ROOT/$LABEL/$TS
mkdir -p "$OUT"
RES=$OUT/result.env
VERDICT=$OUT/verdict.txt
: > "$RES"; : > "$VERDICT"

if [ -t 1 ]; then G=$'\e[32m' R=$'\e[31m' Y=$'\e[33m' N=$'\e[0m'; else G='' R='' Y='' N=''; fi
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$OUT/run.log"; }
kv() { printf '%s=%s\n' "$1" "$(printf '%s' "$2" | tr '\n' ' ')" >> "$RES"; }
# res <test> PASS|FAIL|SKIP|WARN <detail>
res() {
	local c=$N
	case "$2" in PASS) c=$G ;; FAIL) c=$R ;; *) c=$Y ;; esac
	printf '%-12s %s%-4s%s  %s\n' "$1" "$c" "$2" "$N" "$3" | tee -a "$OUT/run.log"
	printf '%-12s %-4s  %s\n' "$1" "$2" "$3" >> "$VERDICT"
	kv "t_${1//[^a-zA-Z0-9]/_}" "$2"
}

# Mark the kernel log so later checks only look at what this run caused.
mark() { echo "dongle-test: $RUN_ID $1" > /dev/kmsg; }
dmesg_since() { dmesg | awk -v m="dongle-test: $RUN_ID $1" 'f; index($0, m) {f=1}'; }
RUN_ID="$LABEL-$TS"

# ---------------------------------------------------------------- DUT lookup
dut_ports() {
	local d
	for d in /sys/bus/usb/devices/*; do
		[ -r "$d/idVendor" ] || continue
		[ "$(cat "$d/idVendor")" = "$VID" ] && [ "$(cat "$d/idProduct")" = "$PID" ] && basename "$d"
	done
}
iface_of_port() {
	local n
	for n in /sys/bus/usb/devices/"$1":*/net/*; do [ -e "$n" ] && { basename "$n"; return 0; }; done
	return 1
}
wait_iface() {   # wait_iface <seconds>; sets IF
	local t=0
	while [ "$t" -lt "$(($1 * 10))" ]; do
		IF=$(iface_of_port "$USB_PORT") && return 0
		sleep 0.1; t=$((t + 1))
	done
	IF=; return 1
}
unmanage() {
	[ -n "$IF" ] || return 0
	systemctl mask --runtime --now "mimohl-radio@$IF.service" >/dev/null 2>&1 || true
	MASKED+=" mimohl-radio@$IF.service"
	command -v nmcli >/dev/null && nmcli dev set "$IF" managed no >/dev/null 2>&1 || true
}

if [ -z "${USB_PORT:-}" ]; then
	mapfile -t ports < <(dut_ports)
	if [ "${#ports[@]}" -ne 1 ]; then
		echo "Found ${#ports[@]} MM8108 dongles (${ports[*]:-none}). Plug in only the DUT, or set USB_PORT=<port>." >&2
		echo "Ports with dongles: ${ports[*]:-none}; see also: sudo mimohl-map-ports --show" >&2
		[ "${#ports[@]}" -eq 0 ] && { lsusb | tee -a "$OUT/run.log"; res usb FAIL "no $VID:$PID device on USB"; }
		exit 1
	fi
	USB_PORT=${ports[0]}
fi
UDEV=/sys/bus/usb/devices/$USB_PORT
IF=$(iface_of_port "$USB_PORT" || true)
MASKED=
WAS_ACTIVE=
[ -n "$IF" ] && systemctl is-active --quiet "mimohl-radio@$IF.service" && WAS_ACTIVE="mimohl-radio@$IF.service"

WPA_PID=
wpa_stop() {
	[ -n "$WPA_PID" ] && kill "$WPA_PID" 2>/dev/null && wait "$WPA_PID" 2>/dev/null
	WPA_PID=
	[ -n "$IF" ] && ip addr flush dev "$IF" 2>/dev/null
	rm -f "$CTRL/$IF"
}
cleanup() {
	wpa_stop
	local u
	for u in $MASKED; do systemctl unmask --runtime "$u" >/dev/null 2>&1; done
	[ -n "$WAS_ACTIVE" ] && systemctl start "$WAS_ACTIVE" >/dev/null 2>&1
	chown -R "$RUN_USER": "$OUT_ROOT" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM

mark start
unmanage
log "DUT $LABEL on USB port $USB_PORT, interface ${IF:-none}; results in $OUT"
kv label "$LABEL"; kv run "$TS"; kv usb_port "$USB_PORT"; kv host "$(hostname)"
kv kernel "$(uname -r)"; kv tests "$TESTS"; kv links "$LINKS"
for v in IDLE_MA TX_MA TEMP_C NOTES; do [ -n "${!v:-}" ] && kv "manual_${v,,}" "${!v}"; done

# ---------------------------------------------------------------- helpers
mc() { "$MORSE_CLI" -i "$IF" "$@" 2>&1; }
min_mbps() { local kvp; for kvp in $MIN_MBPS; do [ "${kvp%%:*}" = "$1" ] && { echo "${kvp#*:}"; return; }; done; echo 0; }
ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 >= b+0)}'; }
iperf_mbps() {   # iperf_mbps <json> [bidir]  -> Mbps received, "fail" on error
	python3 -I - "$1" "${2:-}" <<'EOF' 2>/dev/null || echo fail
import json, sys
j = json.load(open(sys.argv[1]))
e = j["end"]
if sys.argv[2] == "bidir":
    print("%.2f" % ((e["sum_received"]["bits_per_second"] + e["sum_received_bidir_reverse"]["bits_per_second"]) / 1e6))
else:
    print("%.2f" % (e["sum_received"]["bits_per_second"] / 1e6))
EOF
}

# wpa_start <logname> [ssid]: run wpa_supplicant_s1g on the DUT (scan only
# when no SSID is given).
wpa_start() {
	local cfg=$OUT/wpa-$1.conf
	mkdir -p "$CTRL"; chmod 700 "$CTRL"
	{
		echo "ctrl_interface=$CTRL"
		echo "country=$COUNTRY"
		if [ -n "${2:-}" ]; then
			printf 'network={\n\tssid="%s"\n\tkey_mgmt=SAE\n\tsae_password="%s"\n\tieee80211w=2\n}\n' "$2" "$PASSPHRASE"
		fi
	} > "$cfg"
	chmod 600 "$cfg"
	ip link set "$IF" up 2>/dev/null
	"$WPA" -D nl80211 -i "$IF" -c "$cfg" -t > "$OUT/wpa-$1.log" 2>&1 &
	WPA_PID=$!
	local t
	for t in $(seq 50); do [ -S "$CTRL/$IF" ] && return 0; sleep 0.1; done
	return 1
}
wcli() { "$WPACLI" -p "$CTRL" -i "$IF" "$@" 2>/dev/null; }
wpa_state() { wcli status | sed -n 's/^wpa_state=//p'; }

need_if() {   # need_if <test>: SKIP the test when the DUT has no interface
	[ -n "$IF" ] && [ -e "/sys/class/net/$IF" ] && return 0
	res "$1" SKIP "no network interface (probe failed)"; return 1
}

# ---------------------------------------------------------------- tests
t_usb() {
	local speed maxp port_errs any_oc
	speed=$(cat "$UDEV/speed" 2>/dev/null || echo ?)
	maxp=$(cat "$UDEV/bMaxPower" 2>/dev/null || echo ?)
	kv usb_speed "$speed"; kv usb_maxpower "$maxp"
	kv usb_product "$(cat "$UDEV/product" 2>/dev/null)"
	kv usb_serial "$(cat "$UDEV/serial" 2>/dev/null)"
	# Enumeration errors since boot on this port (a disconnect alone is normal on replug).
	port_errs=$(dmesg | grep -F "usb $USB_PORT: " | grep -E "$ERR_RE" | tee "$OUT/usb-errors.txt" | wc -l)
	any_oc=$(dmesg | grep -ci 'over-current')
	kv usb_enum_errors "$port_errs"
	if [ "$speed" != 480 ]; then
		res usb FAIL "USB speed ${speed} Mb/s, need 480 (12 = D+/D- or USB connector joint bad)"
	elif [ "$port_errs" -gt 0 ] || [ "$any_oc" -gt 0 ]; then
		res usb FAIL "$port_errs enumeration errors on $USB_PORT, $any_oc over-current messages (see usb-errors.txt)"
	else
		res usb PASS "$VID:$PID at 480 Mb/s, declares $maxp, no enumeration errors"
	fi
}

t_probe() {
	local drv lines fw errs
	dmesg | grep -F "$USB_PORT:" > "$OUT/dmesg-port.txt"
	# Only the most recent probe matters: cut at the last firmware load.
	lines=$(awk '/Loaded firmware from/{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$OUT/dmesg-port.txt")
	fw=$(grep -o 'Loaded firmware from [^,]*' "$OUT/dmesg-port.txt" | tail -1)
	errs=$(printf '%s' "$lines" | grep -E "$ERR_RE" | head -5)
	kv probe_fw_line "$fw"
	if [ -z "$IF" ]; then
		res probe FAIL "USB device present but no network interface; see dmesg-port.txt"; return
	fi
	drv=$(basename "$(readlink -f "/sys/class/net/$IF/device/driver")")
	kv iface "$IF"; kv driver "$drv"; kv mac "$(cat "/sys/class/net/$IF/address")"
	if [ "$drv" != morse_usb ]; then
		res probe FAIL "$IF is bound to '$drv', not morse_usb"
	elif [ -z "$fw" ]; then
		res probe FAIL "no 'Loaded firmware' line for $USB_PORT in dmesg"
	elif [ -n "$errs" ]; then
		res probe FAIL "driver errors: $(echo "$errs" | head -1)"
	else
		res probe PASS "$IF on morse_usb, ${fw#Loaded firmware from }"
	fi
}

t_info() {
	need_if info || return
	local fwv hwv mac bt health
	fwv=$(mc version | sed -n 's/^FW Version: //p')
	hwv=$(mc hw_version | sed -n 's/^HW Version: //p')
	mac=$(mc macaddr | sed -n 's/^Chip MAC address: //p')
	bt=$(mc boardtype | tail -1)
	health=$(mc health | tail -1)
	kv fw_version "$fwv"; kv hw_version "$hwv"; kv chip_mac "$mac"; kv otp_boardtype "$bt"; kv health "$health"
	kv driver_version "$(cat /sys/module/morse/version 2>/dev/null || modinfo -F version morse 2>/dev/null)"
	kv bcf_param "$(cat /sys/module/morse/parameters/bcf 2>/dev/null)"
	kv country_param "$(cat /sys/module/morse/parameters/country 2>/dev/null)"
	if [[ "$fwv" != *"$EXPECT_FW"* ]]; then
		res info FAIL "firmware '$fwv', expected *$EXPECT_FW*"
	elif [[ "$hwv" != *"$EXPECT_HW"* ]]; then
		res info FAIL "chip '$hwv', expected *$EXPECT_HW*"
	elif [[ "$health" != *success* ]]; then
		res info FAIL "health check: $health"
	else
		res info PASS "fw $fwv, $hwv, MAC $mac, OTP board type: $bt"
	fi
}

t_reprobe() {
	local i ok=0 t0 dt worst=0 errs
	mark reprobe
	for i in $(seq "$REPROBE_N"); do
		wpa_stop
		echo "$USB_PORT" > /sys/bus/usb/drivers/usb/unbind 2>/dev/null
		sleep 2
		t0=$(date +%s.%N)
		echo "$USB_PORT" > /sys/bus/usb/drivers/usb/bind 2>/dev/null
		if wait_iface 30; then
			unmanage
			sleep 1
			dt=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}')
			ge "$dt" "$worst" && worst=$dt
			if mc health | grep -q success; then ok=$((ok + 1)); log "reprobe $i: up in ${dt}s as $IF"
			else log "reprobe $i: $IF up in ${dt}s but health check failed"; fi
		else
			log "reprobe $i: no interface within 30 s"
		fi
	done
	dmesg_since reprobe > "$OUT/dmesg-reprobe.txt"
	errs=$(grep -E "$ERR_RE" "$OUT/dmesg-reprobe.txt" | grep -c .)
	kv reprobe_ok "$ok/$REPROBE_N"; kv reprobe_worst_s "$worst"; kv reprobe_errors "$errs"
	if [ "$ok" -eq "$REPROBE_N" ] && [ "$errs" -eq 0 ]; then
		res reprobe PASS "$ok/$REPROBE_N re-probes, slowest ${worst}s, no driver/USB errors"
	else
		res reprobe FAIL "$ok/$REPROBE_N re-probes healthy, $errs error lines (dmesg-reprobe.txt)"
	fi
}

t_scan() {
	need_if scan || return
	if ! wpa_start scan; then res scan FAIL "wpa_supplicant_s1g did not start (wpa-scan.log)"; wpa_stop; return; fi
	local k miss=0 l ssid med detail=
	: > "$OUT/scan.txt"
	for k in $(seq "$SCAN_N"); do
		wcli scan >/dev/null
		sleep "${SCAN_WAIT:-10}"
		wcli scan_results | sed "s/^/scan$k /" >> "$OUT/scan.txt"
	done
	wpa_stop
	for l in $LINKS; do
		ssid=$SSID_BASE-${l%%:*}
		# scan_results: bssid / frequency / signal level / flags / ssid
		med=$(awk -F'\t' -v s="$ssid" '$5==s {print $3}' "$OUT/scan.txt" | sort -n |
			awk '{a[NR]=$1} END{if (NR) print a[int((NR+1)/2)]}')
		kv "scan_rssi_${l%%:*}" "${med:-none}"
		if [ -z "$med" ]; then miss=$((miss + 1)); detail+=" $ssid=missing"; else detail+=" $ssid=${med}dBm"; fi
	done
	if [ "$miss" -eq 0 ]; then res scan PASS "median RSSI:$detail"
	else res scan FAIL "golden SSIDs not heard:$detail"; fi
}

# link_up <n>: associate with golden link n and give the DUT its IP.
link_up() {
	local n=$1 t
	wpa_start "link$n" "$SSID_BASE-$n" || return 1
	for t in $(seq "$((${ASSOC_TIMEOUT:-45} * 2))"); do
		[ "$(wpa_state)" = COMPLETED ] && break
		sleep 0.5
	done
	[ "$(wpa_state)" = COMPLETED ] || return 1
	ASSOC_S=$(awk -v t="$t" 'BEGIN{printf "%.1f", t/2}')
	ip addr add "$NET.$n.$DUT_HOST/24" dev "$IF"
	sleep 1
}

t_link() {
	need_if link || return
	if [ -z "$PASSPHRASE" ] || [ "$PASSPHRASE" = change-me-please ]; then
		res link SKIP "no PASSPHRASE (set it, or fill in $CONF)"; return
	fi
	local l n bw peer ch chbw chf ping loss rtt sig up down gsig floor why
	for l in $LINKS; do
		n=${l%%:*}; bw=${l#*:}; peer=$NET.$n.$PEER_HOST; why=
		log "link $n ($bw MHz): associating with $SSID_BASE-$n"
		if ! link_up "$n"; then
			res "link$n" FAIL "$bw MHz: no association with $SSID_BASE-$n (wpa-link$n.log)"; wpa_stop; continue
		fi
		ch=$(mc channel -j)
		chbw=$(echo "$ch" | sed -n 's/.*"bw_mhz":\([0-9]*\).*/\1/p')
		chf=$(echo "$ch" | sed -n 's/.*"channel_frequency":\([0-9]*\).*/\1/p')
		ping=$(ping -I "$IF" -c "$PING_N" -i 0.2 -W 1 "$peer" 2>&1)
		echo "$ping" > "$OUT/ping-link$n.txt"
		loss=$(echo "$ping" | sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p')
		rtt=$(echo "$ping" | sed -n 's|^rtt.* = [0-9.]*/\([0-9.]*\)/.*|\1|p')
		iw dev "$IF" link > "$OUT/iw-link$n.txt" 2>&1
		sig=$(awk '/signal:/{print $2; exit}' "$OUT/iw-link$n.txt")
		up=skip; down=skip
		if command -v iperf3 >/dev/null; then
			iperf3 -c "$peer" -B "$NET.$n.$DUT_HOST" -t "$IPERF_S" -J > "$OUT/iperf-up-link$n.json" 2>&1
			up=$(iperf_mbps "$OUT/iperf-up-link$n.json")
			iperf3 -c "$peer" -B "$NET.$n.$DUT_HOST" -t "$IPERF_S" -R -J > "$OUT/iperf-down-link$n.json" 2>&1
			down=$(iperf_mbps "$OUT/iperf-down-link$n.json")
		fi
		gsig=
		if [ -n "$GOLDEN_SSH" ]; then
			gsig=$(ssh -o BatchMode=yes -o ConnectTimeout=5 "$GOLDEN_SSH" \
				"iw dev $GOLDEN_IF_PREFIX$n station get $(cat "/sys/class/net/$IF/address")" 2>/dev/null |
				awk '/signal:/{print $2; exit}')
		fi
		kv "link${n}_assoc_s" "$ASSOC_S"; kv "link${n}_bw" "${chbw:-?}"; kv "link${n}_freq_khz" "${chf:-?}"
		kv "link${n}_loss" "${loss:-100}"; kv "link${n}_rtt_ms" "${rtt:-}"; kv "link${n}_rssi" "${sig:-}"
		kv "link${n}_up_mbps" "$up"; kv "link${n}_down_mbps" "$down"; kv "link${n}_golden_rssi" "${gsig:-}"
		wpa_stop

		floor=$(min_mbps "$bw")
		[ "${chbw:-0}" = "$bw" ] || why+=" width ${chbw:-?} MHz not $bw;"
		ge "$PING_MAX_LOSS" "${loss:-100}" || why+=" ping loss ${loss:-100}%;"
		if [ "$up" = fail ] || [ "$down" = fail ]; then why+=" iperf3 failed (is golden-prep.sh running?);"
		elif [ "$up" != skip ]; then
			ge "$up" "$floor" || why+=" up $up < $floor Mbps;"
			ge "$down" "$floor" || why+=" down $down < $floor Mbps;"
		fi
		local summary="$bw MHz @ ${chf:-?} kHz, RSSI ${sig:-?} dBm${gsig:+ (golden hears ${gsig} dBm)}, loss ${loss:-?}%, up $up / down $down Mbps"
		if [ -n "$why" ]; then res "link$n" FAIL "$summary:${why%;}"
		elif [ "$up" = skip ]; then res "link$n" WARN "$summary (iperf3 not installed, throughput not tested)"
		else res "link$n" PASS "$summary"; fi
	done
}

t_soak() {
	need_if soak || return
	command -v iperf3 >/dev/null || { res soak SKIP "iperf3 not installed"; return; }
	local n=$SOAK_LINK peer=$NET.$SOAK_LINK.$PEER_HOST why='' t0 thr loss disc errs stats bad_state=0 uv=0
	log "soak: link $n for ${SOAK_S}s, bidirectional TCP + 1/s ping"
	link_up "$n" || { res soak FAIL "no association with $SSID_BASE-$n"; wpa_stop; return; }
	mark soak
	ping -D -I "$IF" -i 1 "$peer" > "$OUT/soak-ping.txt" 2>&1 &
	local ping_pid=$!
	iperf3 -c "$peer" -B "$NET.$n.$DUT_HOST" --bidir -t "$SOAK_S" -i 10 -J > "$OUT/soak-iperf.json" 2>&1 &
	local ip_pid=$!
	t0=$(date +%s)
	echo "# t_s state rssi_dbm soc_temp throttled" > "$OUT/soak-samples.txt"
	while kill -0 "$ip_pid" 2>/dev/null; do
		thr=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)
		printf '%s %s %s %s %s\n' "$(($(date +%s) - t0))" "$(wpa_state)" \
			"$(iw dev "$IF" link 2>/dev/null | awk '/signal:/{print $2; exit}')" \
			"$(vcgencmd measure_temp 2>/dev/null | cut -d= -f2)" "${thr:-?}" >> "$OUT/soak-samples.txt"
		[ "$(wpa_state)" = COMPLETED ] || bad_state=$((bad_state + 1))
		[ -n "$thr" ] && (( thr & 0x1 )) && uv=$((uv + 1))
		sleep 30 & wait $! 2>/dev/null
	done
	wait "$ip_pid"
	kill "$ping_pid" 2>/dev/null; wait "$ping_pid" 2>/dev/null
	disc=$(grep -c 'CTRL-EVENT-DISCONNECTED' "$OUT/wpa-link$n.log")
	wpa_stop
	dmesg_since soak > "$OUT/dmesg-soak.txt"
	errs=$(grep -E "$ERR_RE" "$OUT/dmesg-soak.txt" | grep -c .)
	loss=$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' "$OUT/soak-ping.txt")
	stats=$(python3 -I - "$OUT/soak-iperf.json" <<'EOF' 2>/dev/null || echo "fail fail fail"
import json, statistics, sys
j = json.load(open(sys.argv[1]))
v = [(i["sum"]["bits_per_second"] + i["sum_bidir_reverse"]["bits_per_second"]) / 1e6 for i in j["intervals"]]
print("%.2f %.2f %.2f" % (statistics.median(v), min(v), j["end"]["sum_received"]["bits_per_second"] / 1e6 + j["end"]["sum_received_bidir_reverse"]["bits_per_second"] / 1e6))
EOF
)
	read -r med mn avg <<<"$stats"
	kv soak_link "$n"; kv soak_s "$SOAK_S"; kv soak_median_mbps "$med"; kv soak_min_mbps "$mn"; kv soak_avg_mbps "$avg"
	kv soak_loss "${loss:-100}"; kv soak_disconnects "$disc"; kv soak_errors "$errs"; kv soak_undervolt_samples "$uv"
	kv soak_max_soc_temp "$(awk 'NR>1{gsub(/[^0-9.]/,"",$4); if($4>m)m=$4} END{print m}' "$OUT/soak-samples.txt")"
	[ "$med" = fail ] && why+=" iperf3 failed;"
	[ "$med" != fail ] && ! ge "$mn" "$(awk -v m="$med" 'BEGIN{print m/2}')" && why+=" a 10 s interval fell to $mn Mbps (median $med);"
	ge 1 "${loss:-100}" || why+=" ping loss ${loss:-100}%;"
	[ "$disc" -eq 0 ] && [ "$bad_state" -eq 0 ] || why+=" $disc disconnects;"
	[ "$errs" -eq 0 ] || why+=" $errs driver/USB error lines (dmesg-soak.txt);"
	[ "$uv" -eq 0 ] || why+=" Pi under-voltage in $uv samples;"
	if [ -n "$why" ]; then res soak FAIL "link $n:${why%;}"
	else res soak PASS "link $n ${SOAK_S}s: median $med Mbps (both ways), worst 10 s $mn, loss ${loss}%, no disconnects or errors"; fi
}

# ---------------------------------------------------------------- run
for t in $TESTS; do
	case "$t" in
		usb|probe|info|reprobe|scan|link|soak) log "== $t"; "t_$t" ;;
		*) echo "unknown test '$t'" >&2 ;;
	esac
done

dmesg_since start > "$OUT/dmesg-run.txt"
nfail=$(awk '$2=="FAIL"' "$VERDICT" | grep -c .)
if [ "$nfail" -eq 0 ]; then overall=PASS; else overall=FAIL; fi
kv overall "$overall"
echo
echo "==== $LABEL: $overall"
cat "$VERDICT"
echo "Results: $OUT"
[ "$overall" = PASS ]
