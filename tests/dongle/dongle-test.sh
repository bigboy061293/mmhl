#!/bin/bash
# Test one newly built MM8108 USB dongle (the DUT) against one known-good
# "golden" dongle, both plugged into the same Pi. Run as root.
#
#   sudo ./dongle-test.sh --set-golden      once, with ONLY the golden dongle plugged in
#   sudo ./dongle-test.sh <label> [test ...]
#
# label   what is written on the DUT, e.g. nd03. Results go to
#         ~/dongle-results/<label>/<date-time>/
# tests   any of: usb probe info reprobe link soak
#         default: usb probe info reprobe link   ("all" adds soak)
#
# How the over-the-air part works on one Pi: the golden dongle runs as an AP
# (hostapd_s1g) in the normal network namespace; the DUT is moved into its
# own namespace and joins as a station. Traffic between the two namespaces can
# only go over the air. The golden AP is retuned for each bandwidth in LINKS.
# See README.md here for the test plan and the pass/fail limits.
#
# Environment (defaults in brackets):
#   GOLDEN_PORT  USB port of the golden dongle         [saved by --set-golden]
#   USB_PORT     USB port of the DUT                   [the other 325b:8100 device]
#   LINKS        "<bandwidth MHz>:<S1G channel>" list  ["1:5 2:10 4:24 8:44"]
#   COUNTRY      regulatory domain                     [US]
#   NET          test subnet, golden .1, DUT .2        [10.10.9]
#   EXPECT_FW    expected firmware version substring   [2.2.3]
#   EXPECT_HW    expected chip substring               [MM8108]
#   REPROBE_N    unbind/bind cycles                    [5]
#   SCAN_N       scans to take the median RSSI over    [3]
#   PING_N       pings per link                        [50]
#   PING_MAX_LOSS  max ping loss per link, %           [2]
#   IPERF_S      seconds per iperf3 direction          [10]
#   IPERF_PORT   iperf3 port for the test server       [5299]
#   MIN_MBPS     "<bw>:<Mbps>" TCP floor per bandwidth ["1:1 2:2 4:4 8:6"]  [guess]
#   SOAK_LINK    "<bw>:<ch>" for the soak              [last entry of LINKS]
#   SOAK_S       soak length in seconds                [1800]
#   IDLE_MA TX_MA TEMP_C NOTES   manual readings to store with the run
set -uo pipefail

usage() { sed -n '2,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//; /^set -uo/d'; exit 2; }
[ $# -ge 1 ] || usage
case "$1" in -h|--help) usage ;; esac
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo $0 $*" >&2; exit 2; }

VID=325b PID=8100
GOLDEN_FILE=/etc/mimohl/golden-port

dut_ports() {
	local d
	for d in /sys/bus/usb/devices/*; do
		[ -r "$d/idVendor" ] || continue
		[ "$(cat "$d/idVendor")" = "$VID" ] && [ "$(cat "$d/idProduct")" = "$PID" ] && basename "$d"
	done
}

if [ "$1" = --set-golden ]; then
	mapfile -t ports < <(dut_ports)
	[ "${#ports[@]}" -eq 1 ] || { echo "Plug in ONLY the golden dongle (found ${#ports[@]}: ${ports[*]:-none})" >&2; exit 1; }
	mkdir -p "$(dirname "$GOLDEN_FILE")"; echo "${ports[0]}" > "$GOLDEN_FILE"
	echo "Golden dongle is on USB port ${ports[0]} (saved in $GOLDEN_FILE). Label that port and always use it."
	exit 0
fi

LABEL=$1; shift
TESTS=${*:-"usb probe info reprobe link"}
[ "$TESTS" = all ] && TESTS="usb probe info reprobe link soak"

COUNTRY=${COUNTRY:-US}
LINKS=${LINKS:-"1:5 2:10 4:24 8:44"}
NET=${NET:-10.10.9}
EXPECT_FW=${EXPECT_FW:-2.2.3}
EXPECT_HW=${EXPECT_HW:-MM8108}
REPROBE_N=${REPROBE_N:-5}
SCAN_N=${SCAN_N:-3}
PING_N=${PING_N:-50}
PING_MAX_LOSS=${PING_MAX_LOSS:-2}
IPERF_S=${IPERF_S:-10}
# Own port: installing iperf3 on Debian also enables a system server on 5201.
IPERF_PORT=${IPERF_PORT:-5299}
MIN_MBPS=${MIN_MBPS:-"1:1 2:2 4:4 8:6"}
SOAK_LINK=${SOAK_LINK:-${LINKS##* }}
SOAK_S=${SOAK_S:-1800}
HOSTAPD=${HOSTAPD:-hostapd_s1g}
HOSTAPD_CLI=${HOSTAPD_CLI:-hostapd_cli_s1g}
WPA=${WPA:-wpa_supplicant_s1g}
WPACLI=${WPACLI:-wpa_cli_s1g}
MORSE_CLI=${MORSE_CLI:-morse_cli}
NS=dongle-dut
SSID_BASE=dongle-test
SSID=$SSID_BASE
PASS=dongle-test-$(hostname)
CTRL=/run/dongle-test
GOLD_IP=$NET.1 DUT_IP=$NET.2

# Kernel messages that mean a dongle, its USB link or its power is unhealthy.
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
	local c
	case "$2" in PASS) c=$G ;; FAIL) c=$R ;; *) c=$Y ;; esac
	printf '%-12s %s%-4s%s  %s\n' "$1" "$c" "$2" "$N" "$3" | tee -a "$OUT/run.log"
	printf '%-12s %-4s  %s\n' "$1" "$2" "$3" >> "$VERDICT"
	kv "t_${1//[^a-zA-Z0-9]/_}" "$2"
}
RUN_ID="$LABEL-$TS"
mark() { echo "dongle-test: $RUN_ID $1" > /dev/kmsg; }
dmesg_since() { dmesg | awk -v m="dongle-test: $RUN_ID $1" 'f; index($0, m) {f=1}'; }

# ---------------------------------------------------------------- dongles
iface_of_port() {
	local n
	for n in /sys/bus/usb/devices/"$1":*/net/*; do [ -e "$n" ] && { basename "$n"; return 0; }; done
	return 1
}
MASKED='' WAS_ACTIVE=''
unmanage() {   # unmanage <iface>: keep mimohl-radio and NetworkManager off it
	[ -n "${1:-}" ] || return 0
	systemctl is-active --quiet "mimohl-radio@$1.service" && WAS_ACTIVE+=" mimohl-radio@$1.service"
	systemctl mask --runtime --now "mimohl-radio@$1.service" >/dev/null 2>&1 || true
	MASKED+=" mimohl-radio@$1.service"
	command -v nmcli >/dev/null && nmcli dev set "$1" managed no >/dev/null 2>&1 || true
}

GOLDEN_PORT=${GOLDEN_PORT:-$(cat "$GOLDEN_FILE" 2>/dev/null)}
[ -n "$GOLDEN_PORT" ] || { echo "Golden port unknown: run  sudo $0 --set-golden  with only the golden dongle plugged in" >&2; exit 1; }
mapfile -t ports < <(dut_ports)
printf '%s\n' "${ports[@]}" | grep -qxF "$GOLDEN_PORT" || { echo "Golden dongle not found on USB port $GOLDEN_PORT (dongles on: ${ports[*]:-none})" >&2; exit 1; }
if [ -z "${USB_PORT:-}" ]; then
	mapfile -t others < <(printf '%s\n' "${ports[@]}" | grep -vxF "$GOLDEN_PORT")
	if [ "${#others[@]}" -ne 1 ]; then
		echo "Need exactly one dongle besides the golden one on $GOLDEN_PORT; found ${#others[@]} (${others[*]:-none})." >&2
		[ "${#others[@]}" -eq 0 ] && { lsusb | tee -a "$OUT/run.log"; res usb FAIL "DUT not seen on USB (no second $VID:$PID device)"; }
		exit 1
	fi
	USB_PORT=${others[0]}
fi
UDEV=/sys/bus/usb/devices/$USB_PORT
IF=$(iface_of_port "$USB_PORT" || true)
GIF=$(iface_of_port "$GOLDEN_PORT" || true)
[ -n "$GIF" ] || { echo "Golden dongle on $GOLDEN_PORT has no network interface; check dmesg" >&2; exit 1; }

# ---------------------------------------------------------------- cleanup
WPA_PID='' AP_PID='' SRV_PID='' IN_NS=0
D() { ip netns exec "$NS" "$@"; }       # run in the DUT's namespace
wpa_stop() {
	[ -n "$WPA_PID" ] && kill "$WPA_PID" 2>/dev/null && wait "$WPA_PID" 2>/dev/null
	WPA_PID=''
	[ "$IN_NS" = 1 ] && D ip addr flush dev "$IF" 2>/dev/null
	rm -f "$CTRL/$IF"
}
ap_stop() {
	[ -n "$AP_PID" ] && kill "$AP_PID" 2>/dev/null && wait "$AP_PID" 2>/dev/null
	AP_PID=''
	rm -f "$CTRL-ap/$GIF"
}
dut_out_of_ns() {
	wpa_stop
	if ip netns list | grep -qw "$NS"; then
		local p phy n
		for p in $(ip netns pids "$NS"); do kill "$p" 2>/dev/null; done
		# Move the wiphy back by hand: on the Pi, deleting the namespace left
		# the DUT's radio stuck in it (invisible until replugged).
		for n in $(ip netns exec "$NS" ls /sys/class/net 2>/dev/null); do
			phy=$(ip netns exec "$NS" cat "/sys/class/net/$n/phy80211/name" 2>/dev/null) || continue
			ip netns exec "$NS" iw phy "$phy" set netns 1 2>/dev/null
		done
		ip netns del "$NS"
		sleep 1
	fi
	IN_NS=0
	IF=$(iface_of_port "$USB_PORT" || true)
}
cleanup() {
	[ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
	ap_stop
	dut_out_of_ns
	ip addr flush dev "$GIF" 2>/dev/null
	local u
	for u in $MASKED; do systemctl unmask --runtime "$u" >/dev/null 2>&1; done
	for u in $WAS_ACTIVE; do systemctl start "$u" >/dev/null 2>&1; done
	chown -R "$RUN_USER": "$OUT_ROOT" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM

dut_out_of_ns   # leftover namespace from an aborted run
mark start
unmanage "$IF"; unmanage "$GIF"
log "DUT $LABEL on USB $USB_PORT (${IF:-no interface}); golden on USB $GOLDEN_PORT ($GIF); results in $OUT"
kv label "$LABEL"; kv run "$TS"; kv usb_port "$USB_PORT"; kv golden_port "$GOLDEN_PORT"; kv host "$(hostname)"
kv kernel "$(uname -r)"; kv tests "$TESTS"; kv links "$LINKS"
kv golden_fw "$("$MORSE_CLI" -i "$GIF" version 2>&1 | sed -n 's/^FW Version: //p')"
for v in IDLE_MA TX_MA TEMP_C NOTES; do [ -n "${!v:-}" ] && kv "manual_${v,,}" "${!v}"; done

# ---------------------------------------------------------------- helpers
# morse_cli fails with "Network is down" unless the interface is up.
mc() {
	if [ "$IN_NS" = 1 ]; then D ip link set "$IF" up 2>/dev/null; D "$MORSE_CLI" -i "$IF" "$@" 2>&1
	else ip link set "$IF" up 2>/dev/null; "$MORSE_CLI" -i "$IF" "$@" 2>&1; fi
}
min_mbps() { local kvp; for kvp in $MIN_MBPS; do [ "${kvp%%:*}" = "$1" ] && { echo "${kvp#*:}"; return; }; done; echo 0; }
ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 >= b+0)}'; }
median() { sort -n | awk '{a[NR]=$1} END{if (NR) print a[int((NR+1)/2)]}'; }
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
need_if() {   # need_if <test>: SKIP when the DUT has no interface
	[ -n "$IF" ] && return 0
	res "$1" SKIP "DUT has no network interface (probe failed)"; return 1
}

# Move the DUT into its own namespace, so golden<->DUT traffic must go over the air.
dut_into_ns() {
	[ "$IN_NS" = 1 ] && return 0
	local phy err
	IF=$(iface_of_port "$USB_PORT" || true)
	phy=$(cat "/sys/class/net/$IF/phy80211/name" 2>/dev/null) || { log "no wiphy for DUT interface '$IF'"; return 1; }
	ip netns add "$NS" || return 1
	if ! err=$(iw phy "$phy" set netns name "$NS" 2>&1); then log "iw phy $phy set netns: $err"; ip netns del "$NS"; return 1; fi
	IN_NS=1
	D ip link set lo up
	D ip link set "$IF" up
}

# golden_ap <bw> <ch>: (re)start the golden AP on that channel.
golden_ap() {
	local bw=$1 ch=$2 op prim cfg=$OUT/hostapd-$1M-ch$2.conf t
	case "$bw" in 1) op=68 prim=0 ;; 2) op=69 prim=1 ;; 4) op=70 prim=1 ;; 8) op=71 prim=1 ;; *) return 1 ;; esac
	ap_stop
	# New SSID per bandwidth: with one SSID/BSSID the DUT tried to rejoin on the old channel.
	SSID=$SSID_BASE-${bw}M
	mkdir -p "$CTRL-ap"; chmod 700 "$CTRL-ap"
	cat > "$cfg" <<EOC
interface=$GIF
driver=nl80211
ctrl_interface=$CTRL-ap
country_code=$COUNTRY
hw_mode=a
ieee80211ah=1
channel=$ch
op_class=$op
s1g_prim_chwidth=$prim
s1g_prim_1mhz_chan_index=0
s1g_capab=[SHORT-GI-ALL]
ssid=$SSID
beacon_int=100
dtim_period=1
wmm_enabled=1
auth_algs=1
wpa=2
wpa_key_mgmt=SAE
rsn_pairwise=CCMP
ieee80211w=2
sae_password=$PASS
EOC
	ip addr flush dev "$GIF"
	ip link set "$GIF" up
	"$HOSTAPD" "$cfg" > "$OUT/hostapd-${bw}M.log" 2>&1 &
	AP_PID=$!
	for t in $(seq 60); do
		"$HOSTAPD_CLI" -p "$CTRL-ap" -i "$GIF" status 2>/dev/null | grep -q '^state=ENABLED' && break
		sleep 0.5
	done
	"$HOSTAPD_CLI" -p "$CTRL-ap" -i "$GIF" status 2>/dev/null | grep -q '^state=ENABLED' || return 1
	ip addr add "$GOLD_IP/24" dev "$GIF"
	if [ -z "$SRV_PID" ] && command -v iperf3 >/dev/null; then
		iperf3 -s -p "$IPERF_PORT" -B "$GOLD_IP" > "$OUT/iperf3-server.log" 2>&1 &
		SRV_PID=$!
	fi
	sleep 2   # a few beacons out
}

# wpa_start <logname> [scan]: wpa_supplicant_s1g on the DUT, in its namespace.
wpa_start() {
	local cfg=$OUT/wpa-$1.conf t
	mkdir -p "$CTRL"; chmod 700 "$CTRL"
	{
		echo "ctrl_interface=$CTRL"
		echo "country=$COUNTRY"
		[ "${2:-}" = scan ] || printf 'network={\n\tssid="%s"\n\tkey_mgmt=SAE\n\tsae_password="%s"\n\tieee80211w=2\n}\n' "$SSID" "$PASS"
	} > "$cfg"
	D "$WPA" -D nl80211 -i "$IF" -c "$cfg" -t > "$OUT/wpa-$1.log" 2>&1 &
	WPA_PID=$!
	for t in $(seq 50); do [ -S "$CTRL/$IF" ] && return 0; sleep 0.1; done
	return 1
}
wcli() { "$WPACLI" -p "$CTRL" -i "$IF" "$@" 2>/dev/null; }
wpa_state() { wcli status | sed -n 's/^wpa_state=//p'; }

# associate <tag>: join the golden AP, give the DUT its IP. Sets ASSOC_S.
associate() {
	local t
	wpa_start "$1" || return 1
	for t in $(seq 90); do [ "$(wpa_state)" = COMPLETED ] && break; sleep 0.5; done
	[ "$(wpa_state)" = COMPLETED ] || return 1
	ASSOC_S=$(awk -v t="$t" 'BEGIN{printf "%.1f", t/2}')
	D ip addr add "$DUT_IP/24" dev "$IF"
	sleep 1
}
dut_mac() { D cat "/sys/class/net/$IF/address"; }
golden_hears() { iw dev "$GIF" station get "$(dut_mac)" 2>/dev/null | awk '/signal:/{print $2; exit}'; }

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
		res usb FAIL "$port_errs enumeration errors on $USB_PORT, $any_oc over-current messages since boot (usb-errors.txt)"
	else
		res usb PASS "$VID:$PID at 480 Mb/s, declares $maxp, no enumeration errors"
	fi
}

t_probe() {
	local drv lines fw errs
	dmesg | grep -F "$USB_PORT:" > "$OUT/dmesg-port.txt"
	# Only the most recent probe matters: keep what follows the last firmware load.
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
	if [[ "${fwv//_/.}" != *"$EXPECT_FW"* ]]; then   # firmware reports e.g. rel_mm8108_2_2_3_2026_Oct_13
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
	local i ok=0 t0 dt worst=0 errs t
	dut_out_of_ns
	mark reprobe
	for i in $(seq "$REPROBE_N"); do
		echo "$USB_PORT" > /sys/bus/usb/drivers/usb/unbind 2>/dev/null
		sleep 2
		t0=$(date +%s.%N)
		echo "$USB_PORT" > /sys/bus/usb/drivers/usb/bind 2>/dev/null
		IF=''
		for t in $(seq 300); do IF=$(iface_of_port "$USB_PORT") && break; sleep 0.1; done
		if [ -n "$IF" ]; then
			sleep 2; udevadm settle -t 5 2>/dev/null   # mimohl udev rules may rename wlanX -> hlN
			IF=$(iface_of_port "$USB_PORT" || echo "$IF")
			unmanage "$IF"
			dt=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}')
			ge "$dt" "$worst" && worst=$dt
			local h=0
			for t in 1 2 3 4 5; do mc health | grep -q success && { h=1; break; }; sleep 1; done
			if [ "$h" = 1 ]; then ok=$((ok + 1)); log "reprobe $i: up in ${dt}s as $IF"
			else log "reprobe $i: $IF up in ${dt}s but health check failed"; fi
		else
			log "reprobe $i: no interface within 30 s"
		fi
	done
	dmesg_since reprobe > "$OUT/dmesg-reprobe.txt"
	errs=$(grep -F "$USB_PORT" "$OUT/dmesg-reprobe.txt" | grep -E "$ERR_RE" | grep -c .)
	kv reprobe_ok "$ok/$REPROBE_N"; kv reprobe_worst_s "$worst"; kv reprobe_errors "$errs"
	if [ "$ok" -eq "$REPROBE_N" ] && [ "$errs" -eq 0 ]; then
		res reprobe PASS "$ok/$REPROBE_N re-probes, slowest ${worst}s, no driver/USB errors"
	else
		res reprobe FAIL "$ok/$REPROBE_N re-probes healthy, $errs error lines (dmesg-reprobe.txt)"
	fi
}

t_link() {
	need_if link || return
	dut_into_ns || { res link FAIL "could not move the DUT into its own network namespace"; return; }
	local l bw ch tag scan rssi ping loss rtt sig gsig up down chj chbw chf floor why summary
	for l in $LINKS; do
		bw=${l%%:*}; ch=${l#*:}; tag=${bw}M; why=''
		log "link $tag (ch $ch): golden AP up"
		if ! golden_ap "$bw" "$ch"; then
			res "link$tag" FAIL "golden AP would not start on $bw MHz ch $ch (hostapd-${bw}M.log); not the DUT's fault"; continue
		fi
		# RX check: median RSSI of the golden beacon over SCAN_N scans.
		scan=$OUT/scan-$tag.txt; : > "$scan"
		if wpa_start "scan-$tag" scan; then
			for _ in $(seq "$SCAN_N"); do
				wcli scan >/dev/null; sleep "${SCAN_WAIT:-8}"
				wcli scan_results >> "$scan"
			done
		fi
		wpa_stop
		rssi=$(awk -F'\t' -v s="$SSID" '$5==s {print $3}' "$scan" | median)
		kv "link${tag}_scan_rssi" "${rssi:-none}"
		if [ -z "$rssi" ]; then
			res "link$tag" FAIL "$bw MHz ch $ch: golden beacon not heard in $SCAN_N scans (RX path)"; continue
		fi
		if ! associate "link-$tag"; then
			res "link$tag" FAIL "$bw MHz ch $ch: beacon heard at ${rssi} dBm but no association (wpa-link-$tag.log)"; wpa_stop; continue
		fi
		chj=$(mc channel -j)
		chbw=$(echo "$chj" | tr -d ' \n' | sed -n 's/.*"bw_mhz":\([0-9]*\).*/\1/p')
		chf=$(echo "$chj" | tr -d ' \n' | sed -n 's/.*"channel_frequency":\([0-9]*\).*/\1/p')
		ping=$(D ping -c "$PING_N" -i 0.2 -W 1 "$GOLD_IP" 2>&1)
		echo "$ping" > "$OUT/ping-$tag.txt"
		loss=$(echo "$ping" | sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p')
		rtt=$(echo "$ping" | sed -n 's|^rtt.* = [0-9.]*/\([0-9.]*\)/.*|\1|p')
		D iw dev "$IF" link > "$OUT/iw-link-$tag.txt" 2>&1
		sig=$(awk '/signal:/{print $2; exit}' "$OUT/iw-link-$tag.txt")
		gsig=$(golden_hears)
		up=skip; down=skip
		if [ -n "$SRV_PID" ]; then
			D iperf3 -c "$GOLD_IP" -p "$IPERF_PORT" -t "$IPERF_S" -J > "$OUT/iperf-up-$tag.json" 2>&1
			up=$(iperf_mbps "$OUT/iperf-up-$tag.json")
			D iperf3 -c "$GOLD_IP" -p "$IPERF_PORT" -t "$IPERF_S" -R -J > "$OUT/iperf-down-$tag.json" 2>&1
			down=$(iperf_mbps "$OUT/iperf-down-$tag.json")
		fi
		kv "link${tag}_assoc_s" "$ASSOC_S"; kv "link${tag}_bw" "${chbw:-?}"; kv "link${tag}_freq_khz" "${chf:-?}"
		kv "link${tag}_loss" "${loss:-100}"; kv "link${tag}_rtt_ms" "${rtt:-}"
		kv "link${tag}_rssi" "${sig:-}"; kv "link${tag}_golden_rssi" "${gsig:-}"
		kv "link${tag}_up_mbps" "$up"; kv "link${tag}_down_mbps" "$down"
		wpa_stop

		floor=$(min_mbps "$bw")
		[ "${chbw:-0}" = "$bw" ] || why+=" width ${chbw:-?} MHz not $bw;"
		ge "$PING_MAX_LOSS" "${loss:-100}" || why+=" ping loss ${loss:-100}%;"
		if [ "$up" = fail ] || [ "$down" = fail ]; then why+=" iperf3 failed;"
		elif [ "$up" != skip ]; then
			ge "$up" "$floor" || why+=" up (DUT TX) $up < $floor Mbps;"
			ge "$down" "$floor" || why+=" down (DUT RX) $down < $floor Mbps;"
		fi
		summary="$bw MHz @ ${chf:-?} kHz, DUT hears ${sig:-?} dBm, golden hears ${gsig:-?} dBm, loss ${loss:-?}%, up $up / down $down Mbps"
		if [ -n "$why" ]; then res "link$tag" FAIL "$summary:${why%;}"
		elif [ "$up" = skip ]; then res "link$tag" WARN "$summary (iperf3 not installed, throughput not tested)"
		else res "link$tag" PASS "$summary"; fi
	done
}

t_soak() {
	need_if soak || return
	command -v iperf3 >/dev/null || { res soak SKIP "iperf3 not installed"; return; }
	dut_into_ns || { res soak FAIL "could not move the DUT into its own network namespace"; return; }
	local bw=${SOAK_LINK%%:*} ch=${SOAK_LINK#*:} why='' t0 thr loss disc errs stats bad_state=0 uv=0 med mn avg
	log "soak: $bw MHz ch $ch for ${SOAK_S}s, bidirectional TCP + 1/s ping"
	golden_ap "$bw" "$ch" || { res soak FAIL "golden AP would not start"; return; }
	associate soak || { res soak FAIL "no association"; wpa_stop; return; }
	mark soak
	D ping -D -i 1 "$GOLD_IP" > "$OUT/soak-ping.txt" 2>&1 &
	local ping_pid=$!
	D iperf3 -c "$GOLD_IP" -p "$IPERF_PORT" --bidir -t "$SOAK_S" -i 10 -J > "$OUT/soak-iperf.json" 2>&1 &
	local ip_pid=$!
	t0=$(date +%s)
	echo "# t_s state dut_rssi golden_rssi soc_temp throttled" > "$OUT/soak-samples.txt"
	while kill -0 "$ip_pid" 2>/dev/null; do
		thr=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)
		printf '%s %s %s %s %s %s\n' "$(($(date +%s) - t0))" "$(wpa_state)" \
			"$(D iw dev "$IF" link 2>/dev/null | awk '/signal:/{print $2; exit}')" "$(golden_hears)" \
			"$(vcgencmd measure_temp 2>/dev/null | cut -d= -f2)" "${thr:-?}" >> "$OUT/soak-samples.txt"
		[ "$(wpa_state)" = COMPLETED ] || bad_state=$((bad_state + 1))
		[ -n "$thr" ] && (( thr & 0x1 )) && uv=$((uv + 1))
		sleep 30 & wait $! 2>/dev/null
	done
	wait "$ip_pid"
	kill "$ping_pid" 2>/dev/null; wait "$ping_pid" 2>/dev/null
	disc=$(grep -c 'CTRL-EVENT-DISCONNECTED' "$OUT/wpa-soak.log")
	wpa_stop
	dmesg_since soak > "$OUT/dmesg-soak.txt"
	errs=$(grep -E "$ERR_RE" "$OUT/dmesg-soak.txt" | grep -c .)
	loss=$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' "$OUT/soak-ping.txt")
	stats=$(python3 -I - "$OUT/soak-iperf.json" <<'EOF' 2>/dev/null || echo "fail fail fail"
import json, statistics, sys
j = json.load(open(sys.argv[1]))
v = [(i["sum"]["bits_per_second"] + i["sum_bidir_reverse"]["bits_per_second"]) / 1e6 for i in j["intervals"]]
e = j["end"]
print("%.2f %.2f %.2f" % (statistics.median(v), min(v),
      (e["sum_received"]["bits_per_second"] + e["sum_received_bidir_reverse"]["bits_per_second"]) / 1e6))
EOF
)
	read -r med mn avg <<<"$stats"
	kv soak_link "$SOAK_LINK"; kv soak_s "$SOAK_S"; kv soak_median_mbps "$med"; kv soak_min_mbps "$mn"; kv soak_avg_mbps "$avg"
	kv soak_loss "${loss:-100}"; kv soak_disconnects "$disc"; kv soak_errors "$errs"; kv soak_undervolt_samples "$uv"
	kv soak_max_soc_temp "$(awk 'NR>1{gsub(/[^0-9.]/,"",$5); if($5>m)m=$5} END{print m}' "$OUT/soak-samples.txt")"
	if [ "$med" = fail ]; then why+=" iperf3 failed;"
	elif ! ge "$mn" "$(awk -v m="$med" 'BEGIN{print m/2}')"; then why+=" a 10 s interval fell to $mn Mbps (median $med);"; fi
	ge 1 "${loss:-100}" || why+=" ping loss ${loss:-100}%;"
	[ "$disc" -eq 0 ] && [ "$bad_state" -eq 0 ] || why+=" $disc disconnects;"
	[ "$errs" -eq 0 ] || why+=" $errs driver/USB error lines (dmesg-soak.txt; check whether they name the DUT or the golden port);"
	[ "$uv" -eq 0 ] || why+=" Pi under-voltage in $uv samples;"
	if [ -n "$why" ]; then res soak FAIL "$bw MHz:${why%;}"
	else res soak PASS "$bw MHz ${SOAK_S}s: median $med Mbps (both ways), worst 10 s $mn, loss ${loss}%, no disconnects or errors"; fi
}

# ---------------------------------------------------------------- run
for t in $TESTS; do
	case "$t" in
		usb|probe|info|reprobe|link|soak) log "== $t"; "t_$t" ;;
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
