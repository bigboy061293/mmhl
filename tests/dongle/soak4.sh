#!/bin/bash
# Four MM8108 links at once on one Pi, for hours: does the multi-dongle driver
# hold up (patch 0002), does the rare lockup come back, does 4 MHz join?
# Run as root. Full instructions: soak4.md next to this script.
#
#   sudo ./soak4.sh prep [--undo]   once: lockup -> auto-reboot, crash logs that survive
#                                   the reboot (ramoops, persistent journal), boot unit
#   sudo ./soak4.sh learn           plug the 8 dongles in one at a time; writes $CONF
#   sudo ./soak4.sh check           bring all links up, each alone then together (~5 min)
#   sudo ./soak4.sh start <hours>   soak in the background; resumes after a lockup reboot
#   sudo ./soak4.sh status | stop
#   python3 ./soak4-report.py [run_dir]
#
# Layout: link i = a "box" radio as AP (normal namespace) + a partner radio as
# station in its own network namespace (soak4-s<i>), so every byte goes over
# the air. 4 links = 8 dongles. Each link has its own channel and width
# (PLAN), its own SSID, subnet 10.10.<30+i>.0/24 and iperf3 port 5310+i.
#
# Two Pis: put PEER=pi@<other Pi> in $CONF (or PEER=... before learn). Then
# the box radios are on this Pi and the partners on PEER, driven over SSH
# (key login + passwordless sudo on PEER). This Pi runs everything; PEER
# only needs soak4.sh prep. A PEER reboot (lockup) is logged as
# "PEER REBOOTED", its last kernel log is fetched and its links rejoined.
#
# Environment (defaults in brackets):
#   PLAN       "<bw>:<ch>" per link, used by learn  ["8:44 4:24 2:10 1:5"]
#   CHUNK_S    iperf3 run length; restarted back to back       [300]
#   RATE       per-direction cap per link, e.g. 2M; empty = flat out  []
#   BASE_S     seconds per link in the "alone" baseline        [30]
#   CHECK_S    seconds of all-links traffic in "check"         [120]
#   MAX_REBOOTS  stop resuming after this many lockup reboots  [6]
#   LINK_REBUILD_S  rebuild a link that stays unassociated this long [90]
#   TXPOWER    TX power in dBm on every radio (box and partner), e.g. 5;
#              empty = driver default (regulatory max, 19-22 dBm)  []
#              A 7th field in LINK<i> in $CONF sets it for that link only.
#   COUNTRY    [US]
set -uo pipefail

CONF=/etc/mimohl/soak4.conf
ENVF=/etc/mimohl/soak4.env          # exists while a soak is scheduled; read at boot
UNIT=soak4.service
VID=325b PID=8100
COUNTRY=${COUNTRY:-US}
PLAN=${PLAN:-"8:44 4:24 2:10 1:5"}
CHUNK_S=${CHUNK_S:-300}
RATE=${RATE:-}
BASE_S=${BASE_S:-30}
CHECK_S=${CHECK_S:-120}
MAX_REBOOTS=${MAX_REBOOTS:-6}
TXPOWER=${TXPOWER:-}
LINK_REBUILD_S=${LINK_REBUILD_S:-90}
HOSTAPD=${HOSTAPD:-hostapd_s1g}
HOSTAPD_CLI=${HOSTAPD_CLI:-hostapd_cli_s1g}
WPA=${WPA:-wpa_supplicant_s1g}
WPACLI=${WPACLI:-wpa_cli_s1g}
MORSE_CLI=${MORSE_CLI:-morse_cli}
RUNDIR=/run/soak4
PEER=${PEER:-}
PRUN=/var/tmp/soak4      # partner-side files when PEER is set (fetched at the end)
SELF=$(readlink -f "$0")
HERE=$(dirname "$SELF")
RUN_USER=${SUDO_USER:-$(stat -c %U "$SELF")}
RUN_HOME=$(getent passwd "$RUN_USER" | cut -d: -f6)
OUT_ROOT=${OUT_ROOT:-$RUN_HOME/soak-results}
PASS=soak4-$(hostname)

usage() { sed -n '2,/^set -uo/p' "$SELF" | sed 's/^# \{0,1\}//; /^set -uo/d'; exit 2; }
[ $# -ge 1 ] || usage
case "$1" in -h|--help|help) usage ;; esac
[ "$(id -u)" = 0 ] || { echo "Run as root: sudo $0 $*" >&2; exit 2; }

now() { date +%s; }
usb_ports() {
	local d
	for d in /sys/bus/usb/devices/*; do
		[ -r "$d/idVendor" ] || continue
		[ "$(cat "$d/idVendor")" = "$VID" ] && [ "$(cat "$d/idProduct")" = "$PID" ] && basename "$d"
	done | sort -V
}
iface_of_port() {
	local n
	for n in /sys/bus/usb/devices/"$1":*/net/*; do [ -e "$n" ] && { basename "$n"; return 0; }; done
	return 1
}

# ---- partner side: local, or on PEER over SSH
SSHOPT=()
ssh_setup() {
	[ -n "$PEER" ] || return 0
	mkdir -p "$RUNDIR"
	local k
	SSHOPT=(-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3
		-o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$RUN_HOME/.ssh/known_hosts"
		-o ControlMaster=auto -o "ControlPath=$RUNDIR/ssh-%C" -o ControlPersist=120)
	for k in "$RUN_HOME"/.ssh/id_ed25519 "$RUN_HOME"/.ssh/id_rsa; do [ -r "$k" ] && SSHOPT+=(-i "$k"); done
}
P() {   # run a command on the partner host as root
	if [ -n "$PEER" ]; then ssh "${SSHOPT[@]}" "$PEER" "sudo -n $(printf '%q ' "$@")"
	else "$@"; fi
}
PSH() { local scr=$1; shift; P bash -c "$scr" _ "$@"; }
p_iface_of_port() { PSH 'for n in /sys/bus/usb/devices/"$1":*/net/*; do [ -e "$n" ] && { basename "$n"; exit 0; }; done; exit 1' "$1"; }
p_usb_ports() {
	PSH 'for d in /sys/bus/usb/devices/*; do [ -r "$d/idVendor" ] || continue; [ "$(cat "$d/idVendor")" = "$1" ] && [ "$(cat "$d/idProduct")" = "$2" ] && basename "$d"; done | sort -V' "$VID" "$PID"
}

# ================================================================ prep
SYSCTL_F=/etc/sysctl.d/99-soak4-lockup.conf   # after the Pi's 98-rpi.conf (printk 3)
SYSCTL_OLD=/etc/sysctl.d/90-soak4-lockup.conf
JOURNAL_F=/etc/systemd/journald.conf.d/90-soak4.conf
WDOG_F=/etc/systemd/system.conf.d/90-soak4-watchdog.conf
UNIT_F=/etc/systemd/system/$UNIT
RAMOOPS_LINE="dtoverlay=ramoops,total-size=0x20000,record-size=0x8000,console-size=0x8000 # soak4"
boot_config() { for f in /boot/firmware/config.txt /boot/config.txt; do [ -f "$f" ] && { echo "$f"; return; }; done; }

cmd_prep() {
	local cfg; cfg=$(boot_config)
	if [ "${1:-}" = --undo ]; then
		rm -f "$SYSCTL_F" "$SYSCTL_OLD" "$JOURNAL_F" "$WDOG_F"
		systemctl disable --now "$UNIT" 2>/dev/null; rm -f "$UNIT_F" "$ENVF"
		[ -n "$cfg" ] && sed -i '/# soak4$/d' "$cfg"
		systemctl daemon-reload; systemctl daemon-reexec; systemctl restart systemd-journald
		echo "Removed. Kernel panic settings and ramoops go away after the next reboot."
		return
	fi
	# A lockup should reboot the Pi by itself and leave evidence behind.
	rm -f "$SYSCTL_OLD"
	cat > "$SYSCTL_F" <<'EOF'
# soak4: turn any kernel lockup into a panic, and any panic into a reboot after 10 s.
# The Raspberry Pi kernel has no soft/hard lockup detector (keys skipped, "-"):
# a CPU spinning in the driver is caught only by the 15 s hardware watchdog.
-kernel.softlockup_panic = 1
-kernel.softlockup_all_cpu_backtrace = 1
-kernel.hardlockup_panic = 1
kernel.hung_task_panic = 1
kernel.panic_on_oops = 1
kernel.panic = 10
# Every kernel message to the consoles, so ramoops' console record has it all.
kernel.printk = 7 4 1 7
EOF
	# apply key by key: one missing key must not stop the rest (printk!)
	local k v
	while IFS='=' read -r k v; do
		k=${k#-}; k=${k// /}; v=$(echo "$v" | xargs)
		[ -n "$k" ] && [ -e "/proc/sys/${k//.//}" ] && sysctl -q -w "$k=$v"
	done < <(grep -v '^#' "$SYSCTL_F" | grep '=')
	[ -e /proc/sys/kernel/softlockup_panic ] || echo "Note: this kernel has no soft-lockup detector; the hardware watchdog (15 s) is the lockup catch."
	# Journal on disk, flushed every 10 s (default 5 min loses the run-up to a freeze).
	mkdir -p "$(dirname "$JOURNAL_F")" /var/log/journal
	printf '[Journal]\nStorage=persistent\nSyncIntervalSec=10s\n' > "$JOURNAL_F"
	systemd-tmpfiles --create --prefix /var/log/journal >/dev/null 2>&1
	systemctl restart systemd-journald
	# Hardware watchdog: catches the "silent" freeze where the kernel cannot even panic.
	if [ -e /dev/watchdog ] || [ -e /dev/watchdog0 ]; then
		mkdir -p "$(dirname "$WDOG_F")"
		printf '[Manager]\nRuntimeWatchdogSec=15s\nRebootWatchdogSec=2min\n' > "$WDOG_F"
		systemctl daemon-reexec
		echo "Hardware watchdog: on (15 s)."
	else
		echo "WARNING: no /dev/watchdog; a silent freeze will NOT reboot the Pi. Add dtparam=watchdog=on to $cfg." >&2
	fi
	# ramoops keeps the last kernel log in RAM across the reset; systemd-pstore
	# saves it to /var/lib/systemd/pstore/ at the next boot.
	local need_reboot=0
	if [ -n "$cfg" ] && ! grep -q '# soak4$' "$cfg"; then
		printf '\n[all]\n%s\n' "$RAMOOPS_LINE" >> "$cfg"; need_reboot=1
	fi
	systemctl enable systemd-pstore >/dev/null 2>&1
	cat > "$UNIT_F" <<EOF
[Unit]
Description=MM8108 multi-radio soak (soak4.sh); resumes after a reboot
ConditionPathExists=$ENVF
After=network.target systemd-udev-settle.service
Wants=systemd-udev-settle.service

[Service]
Type=simple
Environment=SUDO_USER=$RUN_USER
ExecStart=$SELF run
KillMode=control-group
TimeoutStopSec=60

[Install]
WantedBy=multi-user.target
EOF
	systemctl daemon-reload
	systemctl enable "$UNIT" >/dev/null 2>&1
	echo "Lockup -> panic -> reboot after 10 s: on. Persistent journal: on. Boot unit $UNIT: installed."
	[ "$need_reboot" = 1 ] && echo "ramoops added to $cfg. Reboot once now:  sudo reboot"
	[ "$need_reboot" = 0 ] && { [ -d /sys/fs/pstore ] && { [ -d /sys/module/ramoops ] || dmesg | grep -q 'Registered ramoops'; } && echo "ramoops: active." || echo "ramoops: configured; active after the next reboot."; }
}

# ================================================================ learn
cmd_learn() {
	local n=0 i role label p before after t entries=() l lister
	ssh_setup
	if [ -n "$PEER" ]; then
		P true || { echo "Cannot run sudo on $PEER over SSH (key login + passwordless sudo needed)" >&2; exit 1; }
		echo "Two Pis: box radios go on THIS Pi, partners on $PEER."
	fi
	echo "Unplug ALL MM8108 dongles (Pi ports and hubs$( [ -n "$PEER" ] && echo ", on both Pis")), then press Enter."
	read -r _
	while [ -n "$(usb_ports)$(p_usb_ports)" ]; do echo "Still see: $(usb_ports | tr '\n' ' ')$(p_usb_ports | tr '\n' ' ')- unplug them, then Enter."; read -r _; done
	for l in $PLAN; do
		for role in box partner; do
			if [ "$role" = box ]; then
				printf '\nLink %d (%s MHz ch %s): plug in the BOX radio (side A). Label on the dongle: ' "$n" "${l%%:*}" "${l#*:}"
			else
				printf 'Link %d: plug in its PARTNER radio (side B, 2-3 m away). Label: ' "$n"
			fi
			read -r label
			[ -n "$label" ] || label=$role$n
			if [ "$role" = box ]; then lister=usb_ports; else lister=p_usb_ports; fi
			before=$($lister); p=''
			for t in $(seq 60); do
				after=$($lister)
				p=$(echo "$after" | grep -vxF -f <(echo "$before") | grep . | head -1)
				[ -n "$p" ] && break; sleep 1
			done
			[ -n "$p" ] || { echo "No new dongle seen in 60 s. Start learn again." >&2; exit 1; }
			if [ "$role" = box ]; then
				for t in $(seq 30); do iface_of_port "$p" >/dev/null && break; sleep 1; done
				echo "  -> $label on USB $p ($(iface_of_port "$p" || echo 'no interface yet'))"
			else
				for t in $(seq 30); do p_iface_of_port "$p" >/dev/null && break; sleep 1; done
				echo "  -> $label on ${PEER:-this Pi} USB $p ($(p_iface_of_port "$p" || echo 'no interface yet'))"
			fi
			eval "${role}_p=\$p ${role}_l=\$label"
		done
		# shellcheck disable=SC2154
		entries+=("LINK$n=\"${l%%:*} ${l#*:} $box_p $partner_p $box_l $partner_l\"")
		n=$((n + 1))
	done
	mkdir -p "$(dirname "$CONF")"
	{
		echo "# soak4 links, written by 'soak4.sh learn' on $(date -Iseconds)."
		echo "# LINK<i>=\"<bw MHz> <S1G ch> <box USB port> <partner USB port> <box label> <partner label>\""
		echo "# Box = AP in the normal namespace; partner = station in namespace soak4-s<i>."
		echo "# Optional 7th field: TX power in dBm for that link. PEER=user@host puts the partners on another Pi."
		[ -n "$PEER" ] && echo "PEER=$PEER"
		printf '%s\n' "${entries[@]}"
	} > "$CONF"
	echo; cat "$CONF"; echo "Saved $CONF. Next: sudo $0 check"
}

# ================================================================ link plumbing
declare -a BW CH APP STP APL STL TXP AIF SIF NSN APIP STIP PORT AP_PID WPA_PID
NL=0
load_conf() {
	[ -r "$CONF" ] || { echo "No $CONF: run  sudo $0 learn  first" >&2; exit 1; }
	# shellcheck disable=SC1090
	. "$CONF"
	local i v
	for i in 0 1 2 3 4 5 6 7; do
		v=LINK$i; [ -n "${!v:-}" ] || break
		read -r "BW[i]" "CH[i]" "APP[i]" "STP[i]" "APL[i]" "STL[i]" "TXP[i]" <<<"${!v}"
		NSN[i]=soak4-s$i APIP[i]=10.10.$((30 + i)).1 STIP[i]=10.10.$((30 + i)).2 PORT[i]=$((5310 + i))
		AP_PID[i]='' WPA_PID[i]='' AIF[i]='' SIF[i]=''
		NL=$((i + 1))
	done
	[ "$NL" -gt 0 ] || { echo "$CONF has no LINK0" >&2; exit 1; }
}
OUT=''
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$OUT/events.log"; }
kv() { printf '%s=%s\n' "$1" "$(printf '%s' "$2" | tr '\n' ' ')" >> "$OUT/meta.env"; }
D() { local i=$1; shift; P ip netns exec "${NSN[i]}" "$@"; }     # partner's namespace
SRUN() { if [ -n "$PEER" ]; then echo "$PRUN"; else echo "$RUNDIR"; fi; }   # partner ctrl dir root
SLOG() { if [ -n "$PEER" ]; then echo "$PRUN/log"; else echo "$OUT"; fi; }   # partner log dir
wcli() { P "$WPACLI" -p "$(SRUN)/sta$1" -i "${SIF[$1]}" "${@:2}" 2>/dev/null; }
wstate() { wcli "$1" status | sed -n 's/^wpa_state=//p'; }

unmanage() {   # unmanage <if> [partner]
	[ -n "${1:-}" ] || return 0
	local scr='systemctl mask --runtime --now "mimohl-radio@$1.service" >/dev/null 2>&1; command -v nmcli >/dev/null && nmcli dev set "$1" managed no >/dev/null 2>&1; true'
	if [ -n "${2:-}" ]; then PSH "$scr" "$1"; else bash -c "$scr" _ "$1"; fi
}

wait_dongles() {   # all configured ports present with interfaces (boot / replug)
	local i t miss
	for t in $(seq 90); do
		miss=''
		for i in $(seq 0 $((NL - 1))); do
			iface_of_port "${APP[i]}" >/dev/null || miss+=" ${APP[i]}(${APL[i]})"
			# a partner already in its namespace is invisible here
			P ip netns list 2>/dev/null | grep -qw "${NSN[i]}" || p_iface_of_port "${STP[i]}" >/dev/null || miss+=" ${STP[i]}(${STL[i]})"
		done
		[ -z "$miss" ] && return 0
		sleep 1
	done
	log "MISSING dongles after 90 s:$miss"; return 1
}

ns_release() {   # move a partner's wiphy back to the normal namespace and drop the ns
	# (runs on the partner host; the wiphy is moved by hand: deleting the
	# namespace left the radio stuck in it on the Pi)
	PSH 'ns=$1
	ip netns list 2>/dev/null | grep -qw "$ns" || exit 0
	for p in $(ip netns pids "$ns" 2>/dev/null); do kill "$p" 2>/dev/null; done
	sleep 0.5
	for n in $(ip netns exec "$ns" ls /sys/class/net 2>/dev/null); do
		phy=$(ip netns exec "$ns" cat "/sys/class/net/$n/phy80211/name" 2>/dev/null) || continue
		ip netns exec "$ns" iw phy "$phy" set netns 1 2>/dev/null
	done
	ip netns del "$ns" 2>/dev/null; true' "${NSN[$1]}"
}
ns_take() {
	local i=$1 phy err
	SIF[i]=$(p_iface_of_port "${STP[i]}") || { log "link$i: partner ${STL[i]} on ${PEER:-this Pi} ${STP[i]} has no interface"; return 1; }
	unmanage "${SIF[i]}" partner
	phy=$(P cat "/sys/class/net/${SIF[i]}/phy80211/name") || return 1
	P ip netns add "${NSN[i]}" || return 1
	if ! err=$(P iw phy "$phy" set netns name "${NSN[i]}" 2>&1); then log "link$i: iw phy $phy set netns: $err"; P ip netns del "${NSN[i]}"; return 1; fi
	D "$i" ip link set lo up; D "$i" ip link set "${SIF[i]}" up
	echo "${SIF[i]}" > "$RUNDIR/sif$i"   # for the traffic loops (name can change after a PEER reboot)
	set_txpower "$i" "${SIF[i]}" ns
}

# set_txpower <link> <if> [ns]: fixed TX power (dBm) from the link's 7th conf
# field, else TXPOWER. The driver keeps it across channel changes (min with the
# channel's regulatory limit). It only takes effect once the radio is on a channel.
set_txpower() {
	local i=$1 dbm=${TXP[$1]:-$TXPOWER} mbm err
	[ -n "$dbm" ] || return 0
	mbm=$(awk -v d="$dbm" 'BEGIN{printf "%d", d * 100}')
	if [ -n "${3:-}" ]; then err=$(D "$i" iw dev "$2" set txpower fixed "$mbm" 2>&1)
	else err=$(iw dev "$2" set txpower fixed "$mbm" 2>&1); fi
	[ -z "$err" ] || log "link$i: set txpower $dbm dBm on $2: $err"
}
# fix_txpower <link> <if> [ns]: after the join, read the power back. If the
# driver lost it (seen on a 4 MHz partner: set before the join, 22 dBm after),
# set auto then fixed again; mac80211 skips a "fixed" equal to its old value.
fix_txpower() {
	local i=$1 dbm=${TXP[$1]:-$TXPOWER} got
	[ -n "$dbm" ] || return 0
	got=$(txpower_of "$2" ${3:+"$i"})
	awk -v a="$got" -v b="$dbm" 'BEGIN{exit !(a != "" && a + 0 == b + 0)}' && return 0
	if [ -n "${3:-}" ]; then D "$i" iw dev "$2" set txpower auto 2>/dev/null; else iw dev "$2" set txpower auto 2>/dev/null; fi
	sleep 0.5
	set_txpower "$i" "$2" ${3:+ns}
	sleep 0.5
	log "link$i: $2 TX power was ${got:-?} dBm, wanted $dbm; re-set, now $(txpower_of "$2" ${3:+"$i"}) dBm"
}
txpower_of() {   # txpower_of <if> [ns-index] -> "5.00" (dBm, as the driver reports it)
	if [ -n "${2:-}" ]; then D "$2" iw dev "$1" info 2>/dev/null; else iw dev "$1" info 2>/dev/null; fi | awk '/txpower/{print $2; exit}'
}
ap_stop() { local i=$1; [ -n "${AP_PID[i]}" ] && kill "${AP_PID[i]}" 2>/dev/null && wait "${AP_PID[i]}" 2>/dev/null; AP_PID[i]=''; rm -f "$RUNDIR/ap$i/${AIF[i]}"; }
sta_stop() {
	local i=$1
	[ -n "${WPA_PID[i]}" ] && P kill "${WPA_PID[i]}" 2>/dev/null && sleep 0.5
	WPA_PID[i]=''; D "$i" ip addr flush dev "${SIF[i]}" 2>/dev/null; P rm -f "$(SRUN)/sta$i/${SIF[i]}"
}

ap_start() {   # ap_start <i> <prim> <tag>
	local i=$1 prim=$2 tag=$3 op t cfg
	case "${BW[i]}" in 1) op=68 ;; 2) op=69 ;; 4) op=70 ;; 8) op=71 ;; *) log "link$i: bad bandwidth ${BW[i]}"; return 1 ;; esac
	AIF[i]=$(iface_of_port "${APP[i]}") || { log "link$i: box ${APL[i]} on ${APP[i]} has no interface"; return 1; }
	unmanage "${AIF[i]}"
	cfg=$OUT/hostapd-L$i.conf
	mkdir -p "$RUNDIR/ap$i"; chmod 700 "$RUNDIR/ap$i"
	cat > "$cfg" <<EOC
interface=${AIF[i]}
driver=nl80211
ctrl_interface=$RUNDIR/ap$i
country_code=$COUNTRY
hw_mode=a
ieee80211ah=1
channel=${CH[i]}
op_class=$op
s1g_prim_chwidth=$prim
s1g_prim_1mhz_chan_index=0
s1g_capab=[SHORT-GI-ALL]
ssid=soak4-L$i-${BW[i]}M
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
	ip addr flush dev "${AIF[i]}"; ip link set "${AIF[i]}" up
	set_txpower "$i" "${AIF[i]}"
	"$HOSTAPD" -t "$cfg" >> "$OUT/hostapd-L$i-$tag.log" 2>&1 &
	AP_PID[i]=$!
	for t in $(seq 60); do
		"$HOSTAPD_CLI" -p "$RUNDIR/ap$i" -i "${AIF[i]}" status 2>/dev/null | grep -q '^state=ENABLED' && break
		sleep 0.5
	done
	"$HOSTAPD_CLI" -p "$RUNDIR/ap$i" -i "${AIF[i]}" status 2>/dev/null | grep -q '^state=ENABLED' || return 1
	ip addr add "${APIP[i]}/24" dev "${AIF[i]}"
}
sta_start() {   # sta_start <i> <tag>: wpa_supplicant on the partner, detached
	local i=$1 t ctl log cfg
	ctl=$(SRUN)/sta$i; log=$(SLOG)/wpa-L$i-$2.log; cfg=$(SLOG)/wpa-L$i.conf
	P mkdir -p "$ctl" "$(SLOG)"; P chmod 700 "$ctl"
	printf 'ctrl_interface=%s\ncountry=%s\nnetwork={\n\tssid="soak4-L%s-%sM"\n\tkey_mgmt=SAE\n\tsae_password="%s"\n\tieee80211w=2\n}\n' \
		"$ctl" "$COUNTRY" "$i" "${BW[i]}" "$PASS" | P tee "$cfg" >/dev/null
	WPA_PID[i]=$(PSH 'nohup ip netns exec "$1" "$2" -D nl80211 -i "$3" -c "$4" -t >> "$5" 2>&1 < /dev/null & echo $!' \
		"${NSN[i]}" "$WPA" "${SIF[i]}" "$cfg" "$log")
	for t in $(seq 30); do P test -S "$ctl/${SIF[i]}" && return 0; sleep 0.2; done
	return 1
}
# p_rejoin <i>: partner side only (after a PEER reboot); AP keeps running.
p_rejoin() {
	local i=$1 t
	WPA_PID[i]=''
	ns_release "$i"; ns_take "$i" || return 1
	sta_start "$i" rejoin || return 1
	for t in $(seq 90); do [ "$(wstate "$i")" = COMPLETED ] && break; sleep 0.5; done
	[ "$(wstate "$i")" = COMPLETED ] || return 1
	D "$i" ip addr add "${STIP[i]}/24" dev "${SIF[i]}"
	fix_txpower "$i" "${SIF[i]}" ns
}

# link_up <i>: bring link i up. If it will not join, retry, then try the
# other primary-channel width (this is the 4 MHz join diagnosis).
link_up() {
	local i=$1 prim t try cands='1 0' t0
	[ "${BW[i]}" = 1 ] && cands=0
	ns_take "$i" || return 1
	for prim in $cands; do
		for try in 1 2 3; do
			log "link$i: ${BW[i]} MHz ch ${CH[i]}, box ${APL[i]} -> partner ${STL[i]}, primary $((prim + 1)) MHz, try $try"
			ap_start "$i" "$prim" "p$prim" || { log "link$i: hostapd would not start (hostapd-L$i-p$prim.log)"; ap_stop "$i"; continue; }
			t0=$(now)
			sta_start "$i" "p$prim" || { log "link$i: wpa_supplicant would not start"; sta_stop "$i"; ap_stop "$i"; continue; }
			for t in $(seq 90); do [ "$(wstate "$i")" = COMPLETED ] && break; sleep 0.5; done
			if [ "$(wstate "$i")" = COMPLETED ]; then
				D "$i" ip addr add "${STIP[i]}/24" dev "${SIF[i]}"
				kv "link${i}_join_s" "$(($(now) - t0))"; kv "link${i}_prim_mhz" "$((prim + 1))"; kv "link${i}_join_tries" "$try"
				kv "link${i}_channel" "$(D "$i" "$MORSE_CLI" -i "${SIF[i]}" channel -j 2>&1 | tr -d ' \n')"
				fix_txpower "$i" "${AIF[i]}"; fix_txpower "$i" "${SIF[i]}" ns
				kv "link${i}_txpower_dbm" "box $(txpower_of "${AIF[i]}") partner $(txpower_of "${SIF[i]}" "$i")"
				log "link$i: joined in $(($(now) - t0)) s, TX power box $(txpower_of "${AIF[i]}") / partner $(txpower_of "${SIF[i]}" "$i") dBm"
				return 0
			fi
			log "link$i: no join in 45 s, last state $(wstate "$i")"
			sta_stop "$i"; ap_stop "$i"
		done
	done
	kv "link${i}_join_s" fail
	return 1
}

# ================================================================ traffic + sampling
iperf_chunk() {   # iperf_chunk <i> <seconds> <phase>: one bidirectional run, appends intervals.csv
	local i=$1 s=$2 phase=$3 js
	js=$OUT/iperf-L$i.json
	# shellcheck disable=SC2086
	# timeouts: when the dongles dropped off USB, iperf3 hung forever
	D "$i" timeout $((s + 60)) iperf3 -c "${APIP[i]}" -p "${PORT[i]}" --bidir -t "$s" -i 10 -J \
		--connect-timeout 5000 --rcv-timeout 30000 ${RATE:+-b $RATE} > "$js" 2>&1
	python3 -I - "$js" "$i" "$phase" >> "$OUT/intervals.csv" 2>/dev/null <<'EOF' || { cp "$js" "$OUT/iperf-L$i-fail-$(date +%s).json"; return 1; }
import json, sys
j = json.load(open(sys.argv[1]))
if "error" in j and not j.get("intervals"):
    sys.exit(1)
t0 = j["start"]["timestamp"]["timesecs"]
for iv in j["intervals"]:
    up, dn = iv["sum"], iv["sum_bidir_reverse"]
    print("%d,%s,%s,%.3f,%.3f,%d" % (t0 + up["end"], sys.argv[2], sys.argv[3],
          up["bits_per_second"] / 1e6, dn["bits_per_second"] / 1e6, up.get("retransmits", 0)))
EOF
}
server_up() {   # (re)start link i's iperf3 server; prints its pid
	local i=$1
	iperf3 -s -p "${PORT[i]}" -B "${APIP[i]}" >> "$OUT/iperf-server-L$i.log" 2>&1 &
	echo $!
}
traffic_loop() {   # runs in the background until END
	local i=$1 end=$2 srv s
	local fails=0
	srv=$(server_up "$i"); sleep 1
	while [ "$(now)" -lt "$end" ] && [ ! -e "$RUNDIR/stop" ]; do
		SIF[i]=$(cat "$RUNDIR/sif$i" 2>/dev/null || echo "${SIF[i]}")
		if [ "$(wstate "$i")" != COMPLETED ]; then sleep 5; continue; fi
		s=$((end - $(now))); [ "$s" -gt "$CHUNK_S" ] && s=$CHUNK_S
		[ "$s" -lt 10 ] && break
		if iperf_chunk "$i" "$s" soak; then fails=0
		else
			fails=$((fails + 1))
			echo "$(date '+%F %T') link$i: iperf3 chunk failed ($fails in a row)" >> "$OUT/events.log"
			# associated but carrying nothing (seen: dongle hung, "HW restart failed"):
			# ask the main loop to rebuild the link with a USB reset
			[ "$fails" -ge 3 ] && touch "$RUNDIR/dead$i" && fails=0
			kill -0 "$srv" 2>/dev/null || srv=$(server_up "$i")
			sleep 5
		fi
	done
	kill "$srv" 2>/dev/null
}

sample() {   # one line per link + one Pi line; fsync so the last line survives a freeze
	local i t st rs as tr ar thr
	t=$(now)
	for i in $(seq 0 $((NL - 1))); do
		if [ "$PEER_DOWN" = 1 ]; then echo "$t,$i,peer_down,,,,," >> "$OUT/samples.csv"; continue; fi
		st=$(wstate "$i"); st=${st:-none}
		rs=$(D "$i" iw dev "${SIF[i]}" link 2>/dev/null | awk '/signal:/{print $2; exit}')
		tr=$(D "$i" iw dev "${SIF[i]}" link 2>/dev/null | sed -n 's/.*tx bitrate: *//p' | head -1 | tr ', ' ';_')
		as=''; ar=''
		local mac; mac=$(D "$i" cat "/sys/class/net/${SIF[i]}/address" 2>/dev/null)
		if [ -n "$mac" ] && [ -n "${AIF[i]}" ]; then
			as=$(iw dev "${AIF[i]}" station get "$mac" 2>/dev/null | awk '/signal:/{print $2; exit}')
			ar=$(iw dev "${AIF[i]}" station get "$mac" 2>/dev/null | sed -n 's/.*tx bitrate: *//p' | head -1 | tr ', ' ';_')
		fi
		local up=0; [ -n "${AIF[i]}" ] && [ -e "/sys/class/net/${AIF[i]}" ] && up=1
		echo "$t,$i,$st,${rs:-},${as:-},${tr:-},${ar:-},$up" >> "$OUT/samples.csv"
	done
	thr=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)
	local peer=''
	if [ -n "$PEER" ] && [ "$PEER_DOWN" = 0 ]; then
		peer=$(P sh -c 'printf "%s,%s,%s" "$(vcgencmd measure_temp | tr -dc 0-9.)" "$(vcgencmd get_throttled | cut -d= -f2)" "$(grep -l 325b /sys/bus/usb/devices/*/idVendor 2>/dev/null | wc -l)"' 2>/dev/null)
	fi
	[ -n "$peer" ] || peer=',,'
	echo "$t,$(vcgencmd measure_temp 2>/dev/null | tr -dc '0-9.'),${thr:-},$(awk '/MemAvailable/{print $2}' /proc/meminfo),$(cut -d' ' -f1 /proc/loadavg),$(usb_ports | wc -l),$peer" >> "$OUT/pi.csv"
	sync "$OUT/samples.csv" "$OUT/pi.csv" 2>/dev/null
}

BG_PIDS=''
declare -a PING_PID
start_ping() {
	local i=$1
	[ -n "${PING_PID[i]:-}" ] && kill "${PING_PID[i]}" 2>/dev/null
	D "$i" ping -D -O -i 1 -W 1 "${APIP[i]}" >> "$OUT/ping-L$i.txt" 2>&1 &
	PING_PID[i]=$!
}
PEER_BOOT='' PEER_DOWN=0 PEER_CRASHES=0
start_peer_kmsg() {
	[ -n "$PEER" ] || return 0
	[ -n "${PEER_KMSG_PID:-}" ] && kill "$PEER_KMSG_PID" 2>/dev/null
	P dmesg -w --time-format iso >> "$OUT/peer-kmsg.txt" 2>&1 &
	PEER_KMSG_PID=$!
}
# peer_watch: called every sample. A changed boot id = PEER went down and came back.
peer_watch() {
	[ -n "$PEER" ] || return 0
	local b i d
	b=$(timeout 15 ssh "${SSHOPT[@]}" "$PEER" cat /proc/sys/kernel/random/boot_id 2>/dev/null)
	if [ -z "$b" ]; then
		[ "$PEER_DOWN" = 0 ] && log "PEER DOWN: $PEER not answering"
		PEER_DOWN=1; return 0
	fi
	[ "$b" = "$PEER_BOOT" ] && { PEER_DOWN=0; return 0; }
	PEER_CRASHES=$((PEER_CRASHES + 1)); PEER_DOWN=0; PEER_BOOT=$b
	d=$OUT/peer-crash-$PEER_CRASHES
	mkdir -p "$d"
	log "PEER REBOOTED: $PEER up since $(P uptime -s); saving its previous boot's kernel log in $(basename "$d"), rejoining links"
	P journalctl -k -b -1 --no-pager -o short-iso 2>/dev/null | tail -400 > "$d/prev-boot-kernel.txt"
	PSH 'cd /var/lib/systemd/pstore 2>/dev/null && tar -cf - . 2>/dev/null' | tar -C "$d" -xf - 2>/dev/null
	P vcgencmd get_throttled > "$d/throttled.txt" 2>&1
	start_peer_kmsg
	for i in $(seq 0 $((NL - 1))); do
		if p_rejoin "$i"; then log "link$i: partner rejoined"; start_ping "$i"
		else log "link$i: partner did NOT rejoin after PEER reboot"; fi
	done
}
# link_watch: a link not associated for LINK_REBUILD_S (e.g. its dongles fell
# off USB and came back as new interfaces) is torn down and brought up again.
declare -a LDOWN
link_watch() {
	[ "$PEER_DOWN" = 1 ] && return 0
	local i t; t=$(now)
	for i in $(seq 0 $((NL - 1))); do
		if [ -e "$RUNDIR/dead$i" ]; then
			rm -f "$RUNDIR/dead$i"
			log "link$i: LINK DOWN (associated but 3 iperf3 runs in a row failed); USB-resetting both dongles and rebuilding"
			sta_stop "$i"; ap_stop "$i"; ns_release "$i"
			usb_reset "${APP[i]}"; p_usb_reset "${STP[i]}"
			sleep 15
			if link_up "$i"; then log "link$i: rebuilt"; start_ping "$i"; else log "link$i: rebuild failed; will retry"; fi
			LDOWN[i]=''; continue
		fi
		if [ "$(wstate "$i")" = COMPLETED ]; then LDOWN[i]=''; continue; fi
		[ -n "${LDOWN[i]:-}" ] || { LDOWN[i]=$t; continue; }
		[ $((t - LDOWN[i])) -ge "$LINK_REBUILD_S" ] || continue
		log "link$i: LINK DOWN for $((t - LDOWN[i])) s; rebuilding (box $(iface_of_port "${APP[i]}" || echo none), partner $(p_iface_of_port "${STP[i]}" || echo '?'))"
		sta_stop "$i"; ap_stop "$i"; ns_release "$i"
		if link_up "$i"; then log "link$i: rebuilt"; start_ping "$i"; LDOWN[i]=''
		else log "link$i: rebuild failed; will retry"; LDOWN[i]=$t; fi
	done
}
# usb_reset <port>: re-enumerate one dongle (firmware reload), like a replug
usb_reset() { local a=/sys/bus/usb/devices/$1/authorized; [ -w "$a" ] || return 0; echo 0 > "$a"; sleep 2; echo 1 > "$a"; }
p_usb_reset() { PSH 'a=/sys/bus/usb/devices/$1/authorized; [ -w "$a" ] || exit 0; echo 0 > "$a"; sleep 2; echo 1 > "$a"' "$1"; }
fetch_peer_logs() {
	[ -n "$PEER" ] || return 0
	PSH 'cd "$1" 2>/dev/null && tar -cf - . 2>/dev/null' "$PRUN/log" | tar -C "$OUT" -xf - 2>/dev/null
	P rm -rf "$PRUN/log"
}
teardown() {
	local i
	[ -n "$OUT" ] && [ -d "$OUT" ] && kv teardown_epoch "$(now)"
	touch "$RUNDIR/stop" 2>/dev/null
	for p in $BG_PIDS; do kill "$p" 2>/dev/null; done
	pkill -f "iperf3 -s -p 531[0-9] -B 10.10.3" 2>/dev/null
	for i in $(seq 0 $((NL - 1))); do kill "${PING_PID[i]:-}" 2>/dev/null; sta_stop "$i"; ap_stop "$i"; ns_release "$i"; [ -n "${AIF[i]}" ] && ip addr flush dev "${AIF[i]}" 2>/dev/null; done
	kill "${PEER_KMSG_PID:-}" 2>/dev/null
	fetch_peer_logs
	[ -n "$PEER" ] && ssh "${SSHOPT[@]}" -O exit "$PEER" 2>/dev/null
	wait 2>/dev/null
	chown -R "$RUN_USER": "$OUT_ROOT" 2>/dev/null
}

# A segment that never wrote "done" ended with the Pi going down under it.
note_crash() {   # note_crash <previous segment dir>
	local prev=$1 last
	last=$(tail -1 "$prev/pi.csv" 2>/dev/null | cut -d, -f1)
	mkdir -p "$prev/crash"
	echo "crash" > "$prev/state"
	{
		echo "last_sample_epoch=${last:-}"
		echo "last_sample=$( [ -n "$last" ] && date -d "@$last" '+%F %T')"
		echo "boot_now=$(uptime -s)"
		echo "rsts=$(od -An -tx1 /proc/device-tree/chosen/bootloader/rsts 2>/dev/null | tr -d ' \n')"
	} > "$prev/crash/info.env"
	journalctl -k -b -1 --no-pager -o short-iso 2>/dev/null | tail -400 > "$prev/crash/prev-boot-kernel.txt"
	journalctl -b -1 --no-pager -o short-iso 2>/dev/null | tail -200 > "$prev/crash/prev-boot-tail.txt"
	cp -a /var/lib/systemd/pstore/. "$prev/crash/pstore/" 2>/dev/null
	cp -a /sys/fs/pstore/. "$prev/crash/pstore-live/" 2>/dev/null
	find "$prev/crash" -type d -empty -delete 2>/dev/null
}

# ================================================================ run (one boot's worth)
cmd_run() {   # cmd_run [check]
	local mode=${1:-soak} end run seg i ok=0 reboots=0 alone
	load_conf
	if [ "$mode" = check ]; then
		run=$OUT_ROOT/check-$(date +%Y%m%d-%H%M%S); end=0
	else
		[ -r "$ENVF" ] || { echo "No soak scheduled ($ENVF missing)"; exit 0; }
		# shellcheck disable=SC1090
		. "$ENVF"
		run=$RUN; end=$END
		[ "$(now)" -lt "$end" ] || { rm -f "$ENVF"; echo "Soak already finished"; exit 0; }
	fi
	mkdir -p "$run"
	# previous segment of this run died with the Pi?
	for seg in "$run"/seg*; do
		[ -d "$seg" ] && [ "$(cat "$seg/state" 2>/dev/null)" = running ] && note_crash "$seg"
	done
	reboots=$(grep -lx crash "$run"/seg*/state 2>/dev/null | wc -l)
	if [ "$mode" != check ] && [ "$reboots" -gt "$MAX_REBOOTS" ]; then
		echo "$reboots lockup reboots: not resuming any more." | tee -a "$run/events.log"; rm -f "$ENVF"; exit 1
	fi
	OUT=$run/seg$(printf '%02d' $(( $(find "$run" -maxdepth 1 -name 'seg*' | wc -l) + 1 )))
	mkdir -p "$OUT"; echo running > "$OUT/state"; sync
	mkdir -p "$RUNDIR"; rm -f "$RUNDIR/stop"
	trap 'teardown' EXIT
	trap 'echo stopped > "$OUT/state"; exit 0' INT TERM

	log "segment $OUT, mode $mode, $NL links, reboots so far $reboots"
	kv mode "$mode"; kv kernel "$(uname -r)"; kv boot "$(uptime -s)"; kv links "$NL"; kv rate "$RATE"; kv chunk_s "$CHUNK_S"; kv txpower "${TXPOWER:-default}"
	kv driver "$(cat /sys/module/morse/version 2>/dev/null)"; kv end "$end"
	kv sysctl "$(sysctl -n kernel.softlockup_panic kernel.hung_task_panic kernel.panic 2>/dev/null | tr '\n' ' ')"
	for i in $(seq 0 $((NL - 1))); do kv "link$i" "${BW[i]} MHz ch ${CH[i]} box ${APL[i]}@${APP[i]} partner ${STL[i]}@${STP[i]}"; done
	echo "epoch,link,phase,up_mbps,down_mbps,retrans" > "$OUT/intervals.csv"
	echo "epoch,link,state,sta_rssi,ap_rssi,sta_txrate,ap_txrate,box_if_present" > "$OUT/samples.csv"
	echo "epoch,soc_c,throttled,memavail_kb,load1,usb_dongles,peer_soc_c,peer_throttled,peer_usb_dongles" > "$OUT/pi.csv"
	dmesg -w --time-format iso > "$OUT/kmsg.txt" 2>&1 &
	BG_PIDS+=" $!"
	ssh_setup
	if [ -n "$PEER" ]; then
		local t
		for t in $(seq 60); do P true 2>/dev/null && break; sleep 5; done   # PEER may still be booting
		P true || { log "PEER $PEER: no SSH + sudo; giving up"; exit 1; }
		PEER_BOOT=$(P cat /proc/sys/kernel/random/boot_id)
		kv peer "$PEER"; kv peer_kernel "$(P uname -r)"; kv peer_driver "$(P cat /sys/module/morse/version 2>/dev/null)"
		P rm -rf "$PRUN/log"; P mkdir -p "$PRUN/log"
		P systemctl stop 'mimohl-radio@*.service' >/dev/null 2>&1
		start_peer_kmsg
		log "two Pis: box radios here, partners on $PEER"
	fi

	systemctl stop 'mimohl-radio@*.service' >/dev/null 2>&1
	for i in $(seq 0 $((NL - 1))); do ns_release "$i"; done   # leftovers from an aborted run
	wait_dongles || true
	for i in $(seq 0 $((NL - 1))); do link_up "$i" && ok=$((ok + 1)); done
	kv links_up "$ok"
	log "$ok/$NL links up"

	# Baseline: each link alone, so co-located interference shows up later as a drop.
	for i in $(seq 0 $((NL - 1))); do
		[ "$(wstate "$i")" = COMPLETED ] || continue
		alone=$(server_up "$i"); sleep 1
		iperf_chunk "$i" "$BASE_S" alone || log "link$i: baseline iperf3 failed"
		kill "$alone" 2>/dev/null; sleep 1
	done
	sample

	[ "$mode" = check ] && end=$(( $(now) + CHECK_S ))
	log "all links together until $(date -d "@$end" '+%F %T')"
	for i in $(seq 0 $((NL - 1))); do
		start_ping "$i"
		traffic_loop "$i" "$end" &
		BG_PIDS+=" $!"
	done
	while [ "$(now)" -lt "$end" ] && [ ! -e "$RUNDIR/stop" ]; do
		sleep 30 & wait $! 2>/dev/null
		peer_watch
		link_watch
		sample
	done
	log "segment finished"
	echo "done" > "$OUT/state"
	[ "$mode" != check ] && rm -f "$ENVF"
	teardown; trap - EXIT
	python3 -I "$HERE/soak4-report.py" "$run" | tee "$run/report.txt"
	chown -R "$RUN_USER": "$OUT_ROOT" 2>/dev/null
}

# ================================================================ start / stop / status
cmd_start() {
	local h=${1:-}
	[[ "$h" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "usage: $0 start <hours>" >&2; exit 2; }
	[ -f "$UNIT_F" ] || { echo "Run  sudo $0 prep  first" >&2; exit 1; }
	load_conf
	systemctl is-active --quiet "$UNIT" && { echo "A soak is already running: sudo $0 status" >&2; exit 1; }
	local run end
	run=$OUT_ROOT/soak-$(date +%Y%m%d-%H%M%S)
	end=$(awk -v n="$(now)" -v h="$h" 'BEGIN{printf "%d", n + h * 3600}')
	mkdir -p "$run"; chown "$RUN_USER": "$OUT_ROOT" "$run"
	# knobs given on the command line go with the run (the service has no shell env)
	printf 'RUN=%s\nEND=%s\nRATE=%s\nCHUNK_S=%s\nBASE_S=%s\nMAX_REBOOTS=%s\nTXPOWER=%s\n' \
		"$run" "$end" "$RATE" "$CHUNK_S" "$BASE_S" "$MAX_REBOOTS" "$TXPOWER" > "$ENVF"
	systemctl start "$UNIT"
	echo "Soak started: $NL links until $(date -d "@$end" '+%F %T'). Results: $run"
	echo "You can log out; it keeps running and resumes after a lockup reboot."
	echo "Check:  sudo $0 status      Stop early:  sudo $0 stop"
}
cmd_stop() {
	rm -f "$ENVF"
	touch "$RUNDIR/stop" 2>/dev/null
	systemctl stop "$UNIT" 2>/dev/null
	echo "Stopped. Report:  python3 $HERE/soak4-report.py"
}
cmd_status() {
	local run
	if [ -r "$ENVF" ]; then
		# shellcheck disable=SC1090
		. "$ENVF"; echo "Scheduled until $(date -d "@$END" '+%F %T'); unit: $(systemctl is-active "$UNIT")"
	else echo "No soak scheduled; unit: $(systemctl is-active "$UNIT")"; fi
	run=${RUN:-$(ls -1dt "$OUT_ROOT"/soak-* "$OUT_ROOT"/check-* 2>/dev/null | head -1)}
	[ -n "$run" ] && python3 -I "$HERE/soak4-report.py" "$run"
}

case "$1" in
	prep) cmd_prep "${2:-}" ;;
	learn) cmd_learn ;;
	check) cmd_run check ;;
	run) cmd_run soak ;;
	start) cmd_start "${2:-}" ;;
	stop) cmd_stop ;;
	status) cmd_status ;;
	ports)
		[ -r "$CONF" ] && { PEER=$(sed -n 's/^PEER=//p' "$CONF" | tr -d '"'); }
		ssh_setup
		echo "This Pi:"; for p in $(usb_ports); do echo "  $p $(iface_of_port "$p" || echo -)"; done
		if [ -n "$PEER" ]; then echo "$PEER:"; for p in $(p_usb_ports); do echo "  $p $(p_iface_of_port "$p" || echo -)"; done; fi ;;
	*) usage ;;
esac
